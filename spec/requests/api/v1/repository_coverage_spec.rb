# frozen_string_literal: true

require "rails_helper"

# SPGD-2159 — `latest_run.coverage` on `GET /api/v1/repository`: the first reader of the stored
# coverage report (SPGD-2152 stores it; nothing read it back until this block). Run totals beside
# a per-directory rollup of the report's SOURCE files, operands only, served at full depth and
# from `CoverageReport#totals` itself — the same aggregation the `202` response renders, so the
# endpoint and storage cannot disagree about what a report's totals are.
#
# The rule this block inherits from every other `latest_run` key: `null` — the key PRESENT — is
# the answer when the anchored run has no report, never a zeroed block; and the anchored run is
# the NEWEST run, so a newer run without a report reads null even when an older run has one.
# There is no fallback to the last report that exists: attaching CI's measurement of commit A to
# commit B would fabricate provenance this endpoint does not own.
RSpec.describe "GET /api/v1/repository — latest_run.coverage", type: :request do
  let(:repository) { create_repository }
  let(:api_key) { repository.api_keys.create! }

  def coverage(**query) = get_repository(**query).dig("latest_run", "coverage")

  def upload_coverage(files, commit_sha: "feedfacecafebabe", ci_run_id: nil)
    body = { commit_sha: commit_sha, coverage: files }
    body[:ci_run_id] = ci_run_id unless ci_run_id.nil?

    post "/api/v1/coverage", params: body.to_json,
                             headers: { "Content-Type" => "application/json" }
                               .merge(bearer(api_key.raw_token))
  end

  # The wire shape the ingest endpoint accepts, one file per argument — the coverage FORMATTER
  # form (the derivation of the stored counts is slice 1's contract, exercised through the real
  # endpoint here so the served block reads back what a real client built).
  def file(lines:, branches: nil)
    { "lines" => lines, "branches" => branches }.compact
  end

  describe "a run with no report" do
    before do
      create_test_run(repository: repository, commit_sha: "feedfacecafebabe",
                      total_specs_count: 12, annotated_specs_count: 4)
    end

    # @intent: { entity: "latest_run.coverage", action: "serve null for a report-less run", behavior: "the coverage key is present and null when the run has no report, never a zeroed block", layer: "request" }
    it "serves null with the key present" do
      body = get_repository

      expect(body["latest_run"]).to have_key("coverage")
      expect(coverage).to be_nil
    end

    # The newest-run rule the block's null argues: the older run's report must not attach to the
    # newer run, because CI's measurement of one commit is not a measurement of another.
    # @intent: { entity: "latest_run.coverage", action: "refuse an older run's report", behavior: "a newer run without a report reads null even when an older run of the repository has one", layer: "request" }
    it "reads null for a newer run even when an older run has a report" do
      upload_coverage({ "app/models/user.rb" => file(lines: [1, 0]) })
      expect(coverage).to be_present

      create_test_run(repository: repository, commit_sha: "newerrun00000",
                      created_at: Time.current + 1.minute)

      expect(coverage).to be_nil
    end
  end

  describe "a run with a report" do
    let!(:test_run) do
      create_test_run(repository: repository, commit_sha: "feedfacecafebabe",
                      total_specs_count: 12, annotated_specs_count: 4)
    end

    # The stored-and-served identity: totals read off `CoverageReport#totals`, the same
    # aggregation the upload's `202` renders — pinned by reading BOTH off the same upload, so a
    # re-derivation on either side turns this red.
    # @intent: { entity: "latest_run.coverage", action: "serve the stored totals", behavior: "the block's totals equal the 202 response's totals for the same upload, with the report's received time and claimed commit served beside them", layer: "request" }
    it "serves totals equal to the 202 response's, with the report's provenance" do
      upload_coverage({ "app/models/user.rb" => file(lines: [nil, 1, 0, 3],
                                                     branches: [{ "coverage" => 1 },
                                                                { "coverage" => 0 }]) })
      accepted = response.parsed_body

      block = coverage

      expect(block["totals"]).to eq(accepted.except("test_run_id", "coverage_report_id", "repository"))
      expect(block.keys).to contain_exactly("received_at", "commit_sha", "totals", "directories",
                                        "files")
      expect(block["commit_sha"]).to eq("feedfacecafebabe")
      expect(block["received_at"]).to be_present
      # The rollup is present beside the totals even on a single-directory report — the shape is
      # unconditional, and `directory_count` is what tells a client the list is complete.
      expect(block["directories"].keys).to contain_exactly("rows", "directory_count", "limit")
      expect(block["directories"]["directory_count"]).to eq(1)
      expect(block["files"].keys).to contain_exactly("rows", "file_count", "limit")
    end

    # @intent: { entity: "latest_run.coverage", action: "serve the claimed commit", behavior: "commit_sha is the report's claim, which can differ from the run's own sha when the run was named by ci_run_id", layer: "request" }
    it "serves the report's claimed commit, not a substitution" do
      create_test_run(repository: repository, commit_sha: "feedfacecafebabe",
                      ci_run_id: "ci-build-77", created_at: Time.current + 1.minute)
      upload_coverage({ "app/models/user.rb" => file(lines: [1]) },
                      commit_sha: "claimed0deadbee", ci_run_id: "ci-build-77")

      # The run answers by its own sha; the report named it by id and CLAIMED another.
      expect(test_run.reload.commit_sha).to eq("feedfacecafebabe")
      expect(coverage["commit_sha"]).to eq("claimed0deadbee")
    end

    describe "the branch pair" do
      # AC2's first half, at both grains: no file sent a `branches` key, so the pair is null on
      # the totals AND on the directory row — not a zero that would assert "no branches covered".
      # @intent: { entity: "latest_run.coverage", action: "keep an unreported branch pair null", behavior: "when no file carried a branches key the pair is null on the totals and on every directory row", layer: "request" }
      it "serves null on totals and rows when no file reported branches" do
        upload_coverage({ "app/models/user.rb" => file(lines: [1, 0]),
                          "app/models/invoice.rb" => file(lines: [nil, 2]) })

        block = coverage

        expect(block["totals"]["branches_total"]).to be_nil
        expect(block["totals"]["branches_covered"]).to be_nil
        block["directories"]["rows"].each do |row|
          expect(row["branches_total"]).to be_nil
          expect(row["branches_covered"]).to be_nil
        end
      end

      # AC2's second half: an EMPTY branches array is a measured zero — stored as 0/0, it
      # contributes a real 0 to the sums while its silent neighbours contribute nothing, so the
      # pair reads 0 and not null. Pinned at both grains, in one upload.
      # @intent: { entity: "latest_run.coverage", action: "count a measured zero branch pair", behavior: "a file with an empty branches array stores measured zeros that make the pair zero rather than null on totals and rows", layer: "request" }
      it "serves a measured zero when a file with an empty branches array contributes" do
        upload_coverage({ "app/models/user.rb" => file(lines: [1]),
                          "app/models/invoice.rb" => file(lines: [0], branches: []) })

        block = coverage

        expect(block["totals"]["branches_total"]).to eq(0)
        expect(block["totals"]["branches_covered"]).to eq(0)
        row = block["directories"]["rows"].sole
        expect(row["branches_total"]).to eq(0)
        expect(row["branches_covered"]).to eq(0)
      end
    end

    describe "the directory rollup" do
      # The grouping fixture, uploaded through the real endpoint so the rows read back counts a
      # real client built: immediate parent of `source_path`, root files under ".".
      # @intent: { entity: "latest_run.coverage", action: "roll files up by directory", behavior: "the report's files group to their immediate parent directories with root files under dot, each row carrying summed operands", layer: "request" }
      it "groups to immediate parents with root files under ." do
        upload_coverage({ "a/b/x.rb" => file(lines: [0, 1, 0, 3]),
                          "a/b/y.rb" => file(lines: [1, 0]),
                          "a/z.rb" => file(lines: [1, 0, nil]),
                          "top.rb" => file(lines: [5]) })

        block = coverage

        expect(block["directories"]["rows"].map do |row|
          [row["path"], row["files"], row["lines_relevant"], row["lines_covered"]]
        end).to eq([["a/b", 2, 6, 3], ["a", 1, 2, 1], [".", 1, 1, 1]])
        expect(block["directories"]["directory_count"]).to eq(3)
      end

      # @intent: { entity: "latest_run.coverage", action: "honour the limit ask", behavior: "an explicit limit narrows or widens the rollup and is published as the applied figure, clamped like the duration rollups", layer: "request" }
      it "honours the clamped limit ask and publishes it as the applied figure" do
        upload_coverage((1..3).to_h { |i| ["spec/area_#{i}/x.rb", file(lines: [0])] })

        expect(coverage.dig("directories", "limit")).to eq(10)

        narrowed = coverage(query: { limit: "1" })["directories"]
        expect(narrowed["rows"].size).to eq(1)
        expect(narrowed["limit"]).to eq(1)

        clamped = coverage(query: { limit: "100000" })["directories"]
        expect(clamped["limit"]).to eq(RequestedLimitParam::MAX_LIMIT)
      end

      # @intent: { entity: "latest_run.coverage", action: "report truncation", behavior: "past the cap the list stops at ten while directory_count counts the whole population before the cut", layer: "request" }
      it "caps the rows at ten with directory_count counted before the cut" do
        files = (1..12).to_h { |i| ["spec/area_#{format('%02d', i)}/x.rb", file(lines: [0])] }
        upload_coverage(files)

        directories = coverage["directories"]

        expect(directories["rows"].size).to eq(10)
        expect(directories["directory_count"]).to eq(12)
        expect(directories["limit"]).to eq(10)
      end
    end

    describe "the file list" do
      # @intent: { entity: "latest_run.coverage", action: "rank files by uncovered lines", behavior: "files.rows serve each source file ordered by uncovered lines descending then path ascending, with file_count counting every file in the report", layer: "request" }
      it "orders by uncovered lines then path and counts every file" do
        upload_coverage({ "lib/zz.rb" => file(lines: [0, 1]),
                          "lib/aa.rb" => file(lines: [0, 1]),
                          "app/big.rb" => file(lines: [0, 0, 0, 1]),
                          "full.rb" => file(lines: [1, 1]) })

        files = coverage["files"]

        expect(files["rows"].map { |row| row["path"] }).to eq(%w[app/big.rb lib/aa.rb lib/zz.rb full.rb])
        expect(files["rows"].first).to eq("path" => "app/big.rb", "lines_relevant" => 4,
                                          "lines_covered" => 1, "branches_total" => nil,
                                          "branches_covered" => nil)
        expect(files["file_count"]).to eq(4)
        expect(files["limit"]).to eq(10)
      end

      # @intent: { entity: "latest_run.coverage", action: "cap the file list", behavior: "the file list serves ten rows by default, narrows to the limit ask and keeps file_count counted before the cut", layer: "request" }
      it "caps at ten by default and narrows with the limit ask, keeping file_count" do
        upload_coverage((1..12).to_h { |i| ["src/f#{format('%02d', i)}.rb", file(lines: [0])] })

        default = coverage["files"]
        expect(default["rows"].size).to eq(10)
        expect(default["file_count"]).to eq(12)
        expect(default["limit"]).to eq(10)

        narrowed = coverage(query: { limit: "1" })["files"]
        expect(narrowed["rows"].size).to eq(1)
        expect(narrowed["file_count"]).to eq(12)
        expect(narrowed["limit"]).to eq(1)
      end

      # @intent: { entity: "latest_run.coverage", action: "keep a file's branch pair nil or zero", behavior: "a file with no branches key serves null on its branch pair while a file with an empty branches array serves zeros", layer: "request" }
      it "serves null for a file with no branches key and 0/0 for an empty branches array" do
        upload_coverage({ "a/silent.rb" => file(lines: [0, 0, 0]),
                          "a/zero.rb" => file(lines: [0, 0], branches: []),
                          "a/some.rb" => file(lines: [0], branches: [{ "coverage" => 1 },
                                                                      { "coverage" => 0 }]) })

        rows = coverage["files"]["rows"].index_by { |row| row["path"] }

        expect(rows["a/silent.rb"].values_at("branches_total", "branches_covered")).to eq([nil, nil])
        expect(rows["a/zero.rb"].values_at("branches_total", "branches_covered")).to eq([0, 0])
        expect(rows["a/some.rb"].values_at("branches_total", "branches_covered")).to eq([2, 1])
      end

      # The cost half: the file list is ONE statement of its own — recognisable by the per-file
      # ranking it orders by — and the block's total number of coverage_file_totals statements
      # does not grow with the report, so there are no per-row reads.
      # @intent: { entity: "latest_run.coverage", action: "read files in one aggregate query", behavior: "the coverage block issues exactly one per-file ranking statement and its coverage_file_totals statement count is the same at one file as at fifteen", layer: "request" }
      it "adds exactly one per-file statement, constant in the report's size" do
        file_list = /ORDER BY \(lines_relevant - lines_covered\) DESC/

        upload_coverage({ "a.rb" => file(lines: [0]) })
        small = queries_against("coverage_file_totals") { get_repository }

        upload_coverage((1..15).to_h { |i| ["d#{i}/f.rb", file(lines: [0])] })
        big = queries_against("coverage_file_totals") { get_repository }

        expect(small.count { |sql| sql.match?(file_list) }).to eq(1)
        expect(big.count { |sql| sql.match?(file_list) }).to eq(1)
        expect(big.size).to eq(small.size)
      end
    end

    describe "redelivery" do
      # Slice 1's replace contract, read from the serving side: the second delivery's rows are
      # the only rows served — no stale directory and no stale operand from the first.
      # @intent: { entity: "latest_run.coverage", action: "serve the replacement report", behavior: "re-uploading a different report changes the served figures with none of the first delivery's rows left", layer: "request" }
      it "serves the second delivery's figures with no stale rows" do
        upload_coverage({ "app/models/user.rb" => file(lines: [1, 0]),
                          "app/services/billing.rb" => file(lines: [nil, 5]) })
        expect(coverage["directories"]["rows"].map { |row| row["path"] })
          .to eq(%w[app/models app/services])
        first_received_at = coverage["received_at"]

        upload_coverage({ "elsewhere/only.rb" => file(lines: [1], branches: [{ "coverage" => 1 }]) })

        block = coverage

        expect(block["totals"]).to eq("files" => 1, "lines_relevant" => 1, "lines_covered" => 1,
                                      "branches_total" => 1, "branches_covered" => 1)
        expect(block["directories"]["rows"].map { |row| row["path"] }).to eq(%w[elsewhere])
        expect(block["directories"]["directory_count"]).to eq(1)
        # The replace re-writes the received time — the newest delivery's instant, never a
        # first-received stamp.
        expect(block["received_at"]).to be_present
        expect(Time.zone.parse(block["received_at"])).to be >= Time.zone.parse(first_received_at)
      end
    end

    describe "the run-removal path" do
      # AC6, read from the serving side: deleting the run through the existing route takes its
      # report with it (the cascade slice 1 pinned), and the endpoint keeps serving — no FK
      # error, `latest_run` null for a repository with no runs left.
      # @intent: { entity: "latest_run.coverage", action: "survive run deletion", behavior: "deleting the run through the existing removal route takes its report and leaves the endpoint serving", layer: "request" }
      it "serves after the run is deleted" do
        upload_coverage({ "app/models/user.rb" => file(lines: [1, 0]) })
        expect(coverage).to be_present

        delete "/api/v1/repositories/#{repository.id}/runs/#{test_run.id}",
               headers: bearer(create_user_api_key(user: repository.user).raw_token)

        expect(response).to have_http_status(:no_content)
        body = get_repository
        expect(body["latest_run"]).to be_nil
      end
    end
  end

  describe "the list depth" do
    # `coverage` is a full-depth key: the list entry is a run-level scan across repositories, and
    # fanning a capped per-report rollup out over an unpaginated list is exactly what `shards`
    # stays nested for. Pinned on the entry for a repository whose run HAS a report.
    # @intent: { entity: "repository list", action: "keep coverage off the list depth", behavior: "the repositories list entry's latest_run carries no coverage key even when the run has a report", layer: "request" }
    it "serves no coverage key on the list entry" do
      person = create_user(github_uid: "1001", github_handle: "octocat")
      listed = create_repository(user: person, github_full_name: "acme/billing-service")
      create_user_api_key(user: person)
      run = create_test_run(repository: listed, commit_sha: "feedfacecafebabe")
      CoverageIngest::ReportRecorder.record(
        run, [{ source_path: "app/models/user.rb", lines_relevant: 2, lines_covered: 1,
                branches_total: nil, branches_covered: nil }],
        commit_sha: run.commit_sha
      )

      get "/api/v1/repositories",
          headers: bearer(create_user_api_key(user: person).raw_token)

      entry = response.parsed_body["repositories"].find do |row|
        row["full_name"] == "acme/billing-service"
      end
      expect(entry["latest_run"]).to be_present
      expect(entry["latest_run"].keys).not_to include("coverage")
    end
  end
end
