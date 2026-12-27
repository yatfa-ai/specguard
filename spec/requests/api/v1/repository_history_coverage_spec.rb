# frozen_string_literal: true

require "rails_helper"

# `history[].coverage` on `GET /api/v1/repository` (SPGD-2167) — the run-over-time coverage
# series the roadmap asked for: every history row carries its OWN run's stored coverage totals,
# or its own null when CI never reported one for that run. The single-run figure was already
# served as `latest_run.coverage` (SPGD-2159); this key makes it a series without changing that
# block, and the newer-run rule stays exactly as it was there: `latest_run.coverage` reads the
# NEWEST run, so a newer run without a report reads null even when an older run's history row
# carries its figures.
#
# Operands only, per-run provenance only; `null` — the key PRESENT — for a run with no report,
# never a zeroed block; the branch pair null when no file of the report carried branch data.
# Reports are built through the real ingest endpoint (`POST /api/v1/coverage`), so the served
# block reads back counts a real client built.
RSpec.describe "GET /api/v1/repository — history[].coverage", type: :request do
  let(:repository) { create_repository }
  let(:api_key) { repository.api_keys.create! }

  def upload_coverage(files, commit_sha:, ci_run_id: nil)
    body = { commit_sha: commit_sha, coverage: files }
    body[:ci_run_id] = ci_run_id unless ci_run_id.nil?

    post "/api/v1/coverage", params: body.to_json,
                             headers: { "Content-Type" => "application/json" }
                               .merge(bearer(api_key.raw_token))
  end

  # The wire shape the ingest endpoint accepts — the coverage FORMATTER form, one file per
  # entry (`repository_coverage_spec.rb` pins the derivation into stored counts).
  def file(lines:, branches: nil)
    { "lines" => lines, "branches" => branches }.compact
  end

  def create_run(commit_sha, created_at:)
    create_test_run(repository: repository, commit_sha: commit_sha, branch: "main", created_at: created_at)
  end

  # Twelve runs, each with its own report sized by its index, so every row's figures are
  # distinguishable from its neighbours'.
  def twelve_reported_runs
    12.times do |i|
      commit = "pagedrun#{i.to_s.rjust(4, '0')}"
      create_run(commit, created_at: (12 - i).minutes.ago)
      upload_coverage((1..i + 1).to_h { |j| ["a/f#{j}.rb", file(lines: [1, 0])] }, commit_sha: commit)
    end
  end

  def rows_by_commit(body) = body["history"].index_by { |row| row["commit_sha"] }

  # The run-detail half of the same figures: `latest_run.coverage.totals` for one named run.
  def detail_totals(commit_sha)
    get_repository(query: { commit_sha: commit_sha }).dig("latest_run", "coverage", "totals")
  end

  describe "runs with and without reports" do
    # Newest first: A carries a report, B carries none, C carries one.
    # @intent: { entity: "history coverage", action: "serve a per-run series", behavior: "history serves coverage non-null for the report-carrying runs and present-and-null for the report-less run between them, and the older block equals CoverageReport#totals for its own report", layer: "request" }
    it "serves each run its own report or its own null" do
      c = create_run("creport00001", created_at: 3.minutes.ago)
      b = create_run("noreport0002", created_at: 2.minutes.ago)
      a = create_run("areport00003", created_at: 1.minute.ago)
      upload_coverage({ "a/b/x.rb" => file(lines: [1, 0, 3]) }, commit_sha: "creport00001")
      upload_coverage({ "app/models/user.rb" => file(lines: [1, 0]) }, commit_sha: "areport00003")

      body = get_repository

      expect(body["history"].map { |row| row["commit_sha"] }).to eq(%w[areport00003 noreport0002 creport00001])
      rows = rows_by_commit(body)

      expect(rows.fetch("areport00003")["coverage"]["files"]).to eq(1)
      expect(rows.fetch("noreport0002")).to have_key("coverage")
      expect(rows.fetch("noreport0002")["coverage"]).to be_nil
      expect(rows.fetch("creport00001")["coverage"]).to be_present

      # C's block equals `CoverageReport#totals` over C's own report — the same aggregation
      # the upload's `202` renders — computed here against the model, not a hand-typed copy.
      expect(rows.fetch("creport00001")["coverage"].except("commit_sha", "received_at"))
        .to eq(c.reload.coverage_reports.first.totals.stringify_keys)

      # The provenance pair first, the operands after, on every measured row.
      rows.fetch("creport00001")["coverage"].then do |block|
        expect(block.keys).to eq(%w[commit_sha received_at files lines_relevant lines_covered
                                    branches_total branches_covered])
        expect(block["commit_sha"]).to eq("creport00001")
        expect(block["received_at"]).to be_present
      end
    end

    # The newer-run rule is unchanged and per-run: `latest_run.coverage` still reads the NEWEST
    # run, so it stays null while the older run's history row honestly carries its figures —
    # the series is where the older measurement can appear.
    # @intent: { entity: "history coverage", action: "keep the newer-run rule per run", behavior: "a newest run without a report keeps latest_run.coverage null while an older run's history row carries its own figures", layer: "request" }
    it "keeps latest_run.coverage null while the older run's row carries its figures" do
      create_run("oldreport001", created_at: 2.minutes.ago)
      create_run("newnoreport1", created_at: 1.minute.ago)
      upload_coverage({ "app/models/user.rb" => file(lines: [1, 0]) }, commit_sha: "oldreport001")

      body = get_repository

      expect(body.dig("latest_run", "commit_sha")).to eq("newnoreport1")
      expect(body.dig("latest_run", "coverage")).to be_nil
      expect(rows_by_commit(body).fetch("oldreport001")["coverage"]["files"]).to eq(1)
    end
  end

  describe "the branch pair" do
    # @intent: { entity: "history coverage", action: "serve the branch-pair rules", behavior: "with branch data in some files only the pair sums over reporting files, with none anywhere it is null, and an empty report serves files 0 with zero line operands", layer: "request" }
    it "serves summed, null and empty-report rows each by their own rule" do
      mixed = create_run("branchmix0001", created_at: 3.minutes.ago)
      quiet = create_run("branchless01", created_at: 2.minutes.ago)
      empty = create_run("emptyreport01", created_at: 1.minute.ago)
      upload_coverage({ "a.rb" => file(lines: [1], branches: [{ "coverage" => 1 }]),
                        "b.rb" => file(lines: [0], branches: [{ "coverage" => 0 }, { "coverage" => 0 }]),
                        "c.rb" => file(lines: [1]) }, commit_sha: "branchmix0001")
      upload_coverage({ "a.rb" => file(lines: [1, 0]) }, commit_sha: "branchless01")
      upload_coverage({}, commit_sha: "emptyreport01")

      rows = rows_by_commit(get_repository)

      expect(rows.fetch("branchmix0001")["coverage"]["branches_total"]).to eq(3)
      expect(rows.fetch("branchmix0001")["coverage"]["branches_covered"]).to eq(1)
      expect(rows.fetch("branchmix0001")["coverage"]["files"]).to eq(3)

      expect(rows.fetch("branchless01")["coverage"]["branches_total"]).to be_nil
      expect(rows.fetch("branchless01")["coverage"]["branches_covered"]).to be_nil

      expect(rows.fetch("emptyreport01")["coverage"]).to eq(
        "commit_sha" => "emptyreport01",
        "received_at" => rows.fetch("emptyreport01")["coverage"]["received_at"],
        "files" => 0, "lines_relevant" => 0, "lines_covered" => 0,
        "branches_total" => nil, "branches_covered" => nil
      )
    end
  end

  describe "redelivery" do
    # The replace contract read from the series: the row shows the newest delivery, never an
    # accumulation of the two.
    # @intent: { entity: "history coverage", action: "serve the replacement report", behavior: "after a redelivery the row carries the newest delivery's figures with none of the first delivery's rows left", layer: "request" }
    it "serves the newest delivery's figures with no accumulation" do
      create_run("redeliver0001", created_at: 1.minute.ago)
      upload_coverage({ "app/models/user.rb" => file(lines: [1, 0]),
                        "app/services/billing.rb" => file(lines: [nil, 5]) },
                      commit_sha: "redeliver0001")
      upload_coverage({ "elsewhere/only.rb" => file(lines: [1], branches: [{ "coverage" => 1 }]) },
                      commit_sha: "redeliver0001")

      block = get_repository["history"].sole["coverage"]

      expect(block).to include("files" => 1, "lines_relevant" => 1, "lines_covered" => 1,
                               "branches_total" => 1, "branches_covered" => 1)
      expect(block["commit_sha"]).to eq("redeliver0001")
    end
  end

  describe "the window shapes" do
    def operand_slice(block)
      block.slice("files", "lines_relevant", "lines_covered", "branches_total", "branches_covered")
    end

    # AC: the branch-narrowed window and a `?runs_before=` page serve the same per-run figures
    # the default window serves — priming must ride both history sites or a paged history
    # would silently differ.
    # @intent: { entity: "history coverage", action: "match across window shapes", behavior: "each run's coverage figures are identical under the default window, under ?branch= and under a ?runs_before= page", layer: "request" }
    it "serves the same figures under ?branch= and under a ?runs_before= page" do
      twelve_reported_runs

      default = get_repository
      branch_window = get_repository(query: { branch: "main" })
      cursor_page = get_repository(query: { runs_before: default["history_window"]["next_runs_before"].to_s })

      expect(default["history"].length).to eq(10)
      expect(branch_window["history"].length).to eq(12)
      expect(cursor_page["history"].length).to eq(2)

      (default["history"] + branch_window["history"] + cursor_page["history"]).each do |row|
        expect(operand_slice(row["coverage"])).to eq(detail_totals(row["commit_sha"]))
        expect(row["coverage"]["commit_sha"]).to eq(row["commit_sha"])
      end
      # Page two is genuinely the older runs, and its figures still match their own runs.
      expect(cursor_page["history"].map { |row| row["commit_sha"] })
        .to eq(%w[pagedrun0001 pagedrun0000])
    end
  end

  describe "the statement count" do
    # AC: the history read gains exactly ONE statement for a window of 1 row and for 10 rows —
    # the grouped LEFT JOIN read, distinguishable in the SQL from the single-run lookups
    # `latest_run.coverage` already paid.
    # @intent: { entity: "history coverage", action: "prime once", behavior: "the history read issues exactly one grouped coverage_reports statement at one row and at ten", layer: "request" }
    it "pays exactly one grouped coverage statement, at one row and at ten" do
      grouped = lambda do
        executed_sql { get_repository }.grep(/FROM "coverage_reports" LEFT OUTER JOIN "coverage_file_totals"/)
                                       .grep(/GROUP BY "coverage_reports"\."id"/)
      end

      create_run("onerow000001", created_at: 1.minute.ago)
      upload_coverage({ "a.rb" => file(lines: [1, 0]) }, commit_sha: "onerow000001")
      expect(get_repository["history"].length).to eq(1)
      expect(grouped.call.length).to eq(1)

      9.times do |i|
        commit = "morerow#{i.to_s.rjust(4, '0')}"
        create_run(commit, created_at: (11 - i).minutes.ago)
        upload_coverage({ "a.rb" => file(lines: [1]) }, commit_sha: commit)
      end
      expect(get_repository["history"].length).to eq(10)
      expect(grouped.call.length).to eq(1)
    end

    # The `?runs_before=` site primes through its own call: an unprimed row falls back to
    # `TestRun#coverage_totals`, which reads the SAME values one lookup per row, so only the
    # statement count can tell a paged window that lost its priming. The page holds two rows,
    # so a per-row fallback would issue two grouped statements, not one.
    # @intent: { entity: "history coverage", action: "prime once on a paged window", behavior: "a ?runs_before= page of more than one row issues exactly one grouped coverage_reports statement", layer: "request" }
    it "pays exactly one grouped coverage statement on a ?runs_before= page" do
      twelve_reported_runs
      cursor = get_repository["history_window"]["next_runs_before"].to_s
      grouped = lambda do |query|
        executed_sql { get_repository(query: query) }
          .grep(/FROM "coverage_reports" LEFT OUTER JOIN "coverage_file_totals"/)
          .grep(/GROUP BY "coverage_reports"\."id"/)
      end

      expect(get_repository(query: { runs_before: cursor })["history"].length).to eq(2)
      expect(grouped.call({ runs_before: cursor }).length).to eq(1)
      expect(grouped.call({ branch: "main" }).length).to eq(1)
    end

    # A repository CI never reported coverage for: the key stays present and null on every
    # row, with nothing to prime and no error.
    # @intent: { entity: "history coverage", action: "serve null without reports", behavior: "a repository with no reports serves coverage present-and-null on every history row", layer: "request" }
    it "serves coverage null on every row of a repository with no reports" do
      3.times { |i| create_run("norep#{i.to_s.rjust(8, '0')}", created_at: (3 - i).minutes.ago) }

      body = get_repository

      expect(body["history"].length).to eq(3)
      body["history"].each do |row|
        expect(row).to have_key("coverage")
        expect(row["coverage"]).to be_nil
      end
    end

    # Scoped by the window's run ids, which are already repository-scoped: another
    # repository's report names none of them.
    # @intent: { entity: "history coverage", action: "keep repositories apart", behavior: "another repository's report never appears on this repository's history rows", layer: "request" }
    it "never serves another repository's coverage" do
      create_run("ownrepo00001", created_at: 1.minute.ago)
      upload_coverage({ "a.rb" => file(lines: [1, 0]) }, commit_sha: "ownrepo00001")
      other = create_repository(user: create_user(github_uid: "3003", github_handle: "octoother"),
                                github_full_name: "acme/other-service")
      other_run = create_test_run(repository: other, commit_sha: "otherrepo0001")
      CoverageIngest::ReportRecorder.record(
        other_run, [{ source_path: "a.rb", lines_relevant: 99, lines_covered: 99,
                      branches_total: nil, branches_covered: nil }],
        commit_sha: other_run.commit_sha
      )

      block = get_repository["history"].sole["coverage"]

      expect(block["files"]).to eq(1)
      expect(block["lines_relevant"]).to eq(2)
      expect(block["lines_covered"]).to eq(1)
    end
  end
end
