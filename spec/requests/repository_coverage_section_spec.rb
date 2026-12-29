# frozen_string_literal: true

require "rails_helper"

# The "What is exercised" section of repositories#show (SPGD-2163) — the dashboard panel the
# stored coverage report never had. Slice 1 stores the report (`POST /api/v1/coverage`), slice 2
# serves it as `latest_run.coverage` on `GET /api/v1/repository`; this file covers the page, and
# mirrors those two where their honesty rules are the page's: the newest-run rule (no fallback to
# an older run's report), the branch pair's null rule (not-reported is never zeroed), the
# stated truncation, and the zero-file report as a measured empty rather than an absence.
#
# Its own file rather than examples in spec/requests/repositories_spec.rb, on the precedent
# every per-example panel here sets (`repository_unannotated_directories_spec.rb` among them):
# this Overview/API-keys file is edited by sibling slices, and these fixtures all need
# `coverage_reports` rows.
#
# Reports are written through `CoverageIngest::ReportRecorder` directly, on the same rule that
# file states for its own rows: the counts' DERIVATION is slice 1's contract
# (`spec/requests/api/v1/coverage_spec.rb`), and this file tests the page over counts handed to
# the recorder in their stored shape.
RSpec.describe "Repository coverage section", type: :request do
  before { @user = sign_in_via_github }

  def page_text = Capybara.string(response.body).text.gsub(/\s+/, " ")

  def section? = Capybara.string(response.body).has_css?("#coverage")

  # The section-index entry. `href="#coverage"` is the NAV's spelling — the section element
  # itself carries `id="coverage"` — so this distinguishes "the page links it" from "the page
  # renders it", which is exactly the pair the index's own rule separates.
  def index_linked? = response.body.include?('href="#coverage"')

  def totals_panel = Capybara.string(response.body).find("#coverage-totals")

  def directories_panel = Capybara.string(response.body).find("#coverage-directories")

  def files_panel = Capybara.string(response.body).find("#coverage-files")

  def file_rows
    files_panel.all("tbody tr").map do |row|
      path, lines, branches = row.all("td").map { squished_text(it) }
      { path: path, lines: lines, branches: branches }
    end
  end

  def directory_rows
    directories_panel.all("tbody tr").map do |row|
      path, files, lines, branches = row.all("td").map { squished_text(it) }
      { path: path, files: files, lines: lines, branches: branches }
    end
  end

  def report_for(run, files, commit_sha: run.commit_sha)
    CoverageIngest::ReportRecorder.record(run, files, commit_sha: commit_sha)
  end

  # One stored row, in the recorder's own shape — every operand explicit, because an omitted
  # branch operand must mean "not reported" (nil) and a defaulted one would blur the rule this
  # file exists to pin.
  def file(path, lines_relevant:, lines_covered:, branches_total: nil, branches_covered: nil)
    { source_path: path, lines_relevant: lines_relevant, lines_covered: lines_covered,
      branches_total: branches_total, branches_covered: branches_covered }
  end

  describe "a run with a report" do
    def reported_run
      repository = create_repository(user: @user)
      run = create_test_run(repository: repository, total_specs_count: 12, annotated_specs_count: 4)
      report_for(run, [
                   # The ranking fixture, built so no other list on this page can order the same:
                   # app/models holds the most uncovered lines, app/services is fully covered and
                   # app/workers sits between.
                   file("app/models/user.rb", lines_relevant: 5, lines_covered: 1),
                   file("app/models/invoice.rb", lines_relevant: 2, lines_covered: 1,
                        branches_total: 4, branches_covered: 3),
                   file("app/services/billing.rb", lines_relevant: 3, lines_covered: 3)
                 ])
      repository
    end

    # @intent: { entity: "GET /repositories/:id", action: "render coverage section", behavior: "a run whose report is stored shows the What is exercised section linked from the index, with a totals panel and the report's operands", layer: "request" }
    it "renders the section, links it from the index, and states the operands" do
      get repository_path(reported_run)

      expect(response).to have_http_status(:ok)
      expect(section?).to be(true)
      expect(index_linked?).to be(true)
      expect(totals_panel).to have_text(/Files 3 Lines covered 5 of 10 relevant/, normalize_ws: true)
      expect(directories_panel).to have_text("app/models", normalize_ws: true)
    end

    # @intent: { entity: "GET /repositories/:id", action: "rank coverage areas", behavior: "directory rows come back app/models 2 files 3 of 7 lines, app/services 1 of 3, ranked most uncovered lines first", layer: "request" }
    it "ranks the areas most uncovered first, operands beside denominators" do
      get repository_path(reported_run)

      expect(directory_rows).to eq([
                                     { path: "app/models", files: "2", lines: "2 of 7 relevant",
                                       branches: "3 of 4 reported" },
                                     { path: "app/services", files: "1", lines: "3 of 3 relevant",
                                       branches: "—" }
                                   ])
    end

    # The totals the page renders ARE the totals the API serves for the same run — read off
    # `CoverageReport#totals` at both surfaces through `RunCoverage`, and pinned by reading
    # BOTH in one example, so a second derivation on either side turns this red.
    # @intent: { entity: "GET /repositories/:id", action: "agree with the API", behavior: "the page's totals figures equal latest_run.coverage.totals from GET /api/v1/repository for the same run, read side by side in one example", layer: "request" }
    it "renders the same totals the API serves for the run" do
      repository = reported_run
      api_key = repository.api_keys.create!
      served = get_repository(key: api_key).dig("latest_run", "coverage")

      get repository_path(repository)

      expect(served["totals"]).to eq("files" => 3, "lines_relevant" => 10, "lines_covered" => 5,
                                     "branches_total" => 4, "branches_covered" => 3)
      expect(totals_panel).to have_text(/Files #{served['totals']['files']} Lines covered/, normalize_ws: true)
      expect(totals_panel)
        .to have_text("#{served['totals']['lines_covered']} of #{served['totals']['lines_relevant']} relevant",
                      normalize_ws: true)
      expect(totals_panel)
        .to have_text("#{served['totals']['branches_covered']} of #{served['totals']['branches_total']} reported",
                      normalize_ws: true)
    end

    # @intent: { entity: "GET /repositories/:id", action: "state provenance", behavior: "the totals panel shows the report's received time and its claimed commit labelled as the report's claim, which may differ from the run's own sha", layer: "request" }
    it "dates the report and shows its commit as the report's claim" do
      repository = create_repository(user: @user)
      run = create_test_run(repository: repository, commit_sha: "runownshaaa")
      report_for(run, [file("app/models/user.rb", lines_relevant: 2, lines_covered: 1)],
                 commit_sha: "claimed0deadbee")

      get repository_path(repository)

      expect(totals_panel).to have_text("claimed0deadbee")
      expect(totals_panel).to have_text("the report's claim", normalize_ws: true)
      expect(totals_panel).to have_text("less than a minute ago", normalize_ws: true)
      # And the claim's seat holds the claim, never the run's own sha — the run's sha is
      # elsewhere on the page, but the panel reports what CI said, not a substitution.
      expect(totals_panel).to have_no_text("runownsha")
    end

    # The rule the API's coverage block pins at its grain: a percentage is a claim about
    # coverage the platform did not make, and no verdict colour or good/bad reading rides the
    # section either.
    # @intent: { entity: "GET /repositories/:id", action: "render operands only", behavior: "the coverage section contains no percentage figure anywhere", layer: "request" }
    it "renders no percentage anywhere in the section" do
      get repository_path(reported_run)

      expect(Capybara.string(response.body).find("#coverage")).to have_no_text("%")
      expect(files_panel).to have_no_text("%")
    end

    # @intent: { entity: "GET /repositories/:id", action: "state truncation", behavior: "past the cap the note says the listed count of the touched count, using directory_count rather than the list length", layer: "request" }
    it "states the truncation as N of M areas" do
      repository = create_repository(user: @user)
      run = create_test_run(repository: repository)
      files = (1..12).map do |i|
        file("spec/area_#{format('%02d', i)}/x.rb", lines_relevant: i, lines_covered: 0)
      end
      report_for(run, files)

      get repository_path(repository)

      expect(directory_rows.size).to eq(CoverageDirectoryTotals::DEFAULT_LIMIT)
      expect(directories_panel)
        .to have_text("The 10 areas holding the most uncovered lines, of the 12 this report touched",
                      normalize_ws: true)
    end

    # @intent: { entity: "GET /repositories/:id", action: "rank least-covered files", behavior: "the Least-covered files panel lists the report's source files most uncovered lines first then path, each with lines covered of relevant and the branch pair, a dash where branches were not reported", layer: "request" }
    it "lists the least-covered files, operands beside denominators" do
      get repository_path(reported_run)

      expect(file_rows).to eq([
                                { path: "app/models/user.rb", lines: "1 of 5 relevant", branches: "—" },
                                { path: "app/models/invoice.rb", lines: "1 of 2 relevant",
                                  branches: "3 of 4 reported" },
                                { path: "app/services/billing.rb", lines: "3 of 3 relevant", branches: "—" }
                              ])
      expect(files_panel).to have_text("All 3 files", normalize_ws: true)
    end

    # Page-vs-JSON agreement for the per-file grain, read in one example so a second ranking on
    # either side turns it red.
    # @intent: { entity: "GET /repositories/:id", action: "agree with the API on files", behavior: "the page's file rows equal latest_run.coverage.files.rows from GET /api/v1/repository for the same run, in the same order", layer: "request" }
    it "renders the same file rows the API serves for the run" do
      repository = reported_run
      served = get_repository(key: repository.api_keys.create!).dig("latest_run", "coverage", "files")

      get repository_path(repository)

      expect(served["rows"].size).to eq(3)
      expect(file_rows).to eq(served["rows"].map do |row|
        { path: row["path"],
          lines: "#{row['lines_covered']} of #{row['lines_relevant']} relevant",
          branches: row["branches_total"].nil? ? "—" : "#{row['branches_covered']} of #{row['branches_total']} reported" }
      end)
    end

    # @intent: { entity: "GET /repositories/:id", action: "state file truncation", behavior: "past the cap the files note says the 10 files holding the most uncovered lines of the 12 the report holds, using file_count rather than the list length", layer: "request" }
    it "states the file truncation as N of M files" do
      repository = create_repository(user: @user)
      run = create_test_run(repository: repository)
      report_for(run, (1..12).map { |i| file("spec/f#{format('%02d', i)}.rb", lines_relevant: i, lines_covered: 0) })

      get repository_path(repository)

      expect(file_rows.size).to eq(CoverageFileTotals::DEFAULT_LIMIT)
      expect(file_rows.first[:path]).to eq("spec/f12.rb")
      expect(files_panel)
        .to have_text("The 10 files holding the most uncovered lines, of 12", normalize_ws: true)
      expect(files_panel).to have_no_text("All 12")
    end

    # @intent: { entity: "GET /repositories/:id", action: "cost the file ranking flatly", behavior: "a 60-file report and a 4-file report each issue exactly one file-ranking statement against coverage_file_totals, the larger page rendering its capped ten rows", layer: "request" }
    it "issues exactly one file-ranking statement at 60 files as at 4" do
      ranking = ->(sql) { sql.match?(/ORDER BY \(lines_relevant - lines_covered\) DESC, "coverage_file_totals"."source_path"/) && !sql.include?("GROUP BY") }
      small = create_repository(user: @user, github_full_name: "acme/four-files")
      report_for(create_test_run(repository: small),
                 (1..4).map { |n| file("spec/f#{n}.rb", lines_relevant: 2, lines_covered: 1) })
      large = create_repository(user: @user, github_full_name: "acme/sixty-files")
      report_for(create_test_run(repository: large),
                 (1..60).map { |n| file("spec/f#{format('%02d', n)}.rb", lines_relevant: 2, lines_covered: 1) })

      get repository_path(small)
      small_reads = queries_against("coverage_file_totals") { get repository_path(small) }.select(&ranking)
      large_reads = queries_against("coverage_file_totals") { get repository_path(large) }.select(&ranking)

      expect(file_rows.size).to eq(CoverageFileTotals::DEFAULT_LIMIT)
      expect(small_reads.size).to eq(1)
      expect(large_reads.size).to eq(1)
    end

    # THE COST PIN. The panel renders one row per area and the page renders a capped ten, so an
    # N+1 against the report's file rows would be invisible to any absolute page budget — this
    # is the equality across two report sizes that catches it, mirroring the per-example
    # panels' own cost examples. The lookup is pinned beside it: one report read per page.
    # @intent: { entity: "GET /repositories/:id", action: "scale coverage reads flatly", behavior: "a 60-file report and a 4-file report cost the same number of coverage_file_totals queries, the larger page rendering its capped ten rows, with exactly one coverage_reports lookup", layer: "request" }
    it "costs the same number of coverage reads at 60 files as at 4" do
      small = create_repository(user: @user, github_full_name: "acme/two-areas")
      small_run = create_test_run(repository: small)
      report_for(small_run,
                 (1..2).flat_map { |i| (1..2).map { |n| file("spec/d#{i}/f#{n}.rb", lines_relevant: 2, lines_covered: 1) } })
      large = create_repository(user: @user, github_full_name: "acme/twenty-areas")
      large_run = create_test_run(repository: large)
      report_for(large_run,
                 (1..20).flat_map { |i| (1..3).map { |n| file("spec/d#{format('%02d', i)}/f#{n}.rb", lines_relevant: 2, lines_covered: 1) } })

      get repository_path(small)
      small_rollups = queries_against("coverage_file_totals") { get repository_path(small) }
      get repository_path(large)
      large_rollups = queries_against("coverage_file_totals") { get repository_path(large) }

      # Both pages rendered the panel — an equality is satisfied by two pages that render nothing.
      expect(directory_rows.size).to eq(CoverageDirectoryTotals::DEFAULT_LIMIT)
      expect(large_rollups.size).to eq(small_rollups.size)
      # TWO statements against `coverage_reports` since SPGD-2193, and they are different reads:
      # the section's one report lookup, and the "Recent runs" panel's one grouped totals read for
      # its whole window (`CoverageReport.totals_for`). Still a constant — the window's read is
      # one statement whatever its rows (spec/requests/repository_recent_runs_coverage_spec.rb).
      expect(queries_against("coverage_reports") { get repository_path(large) }.size).to eq(2)
    end
  end

  describe "the branch pair" do
    # AC's null rule at the page's grain, mirroring the API's: no file carried a `branches`
    # key, so the pair reads as not reported — a dash — never as a zero that would assert
    # "no branches covered".
    # @intent: { entity: "GET /repositories/:id", action: "keep an unreported branch pair null", behavior: "when no file of the report carried branch data the totals and every row read not reported with a dash, never a zero", layer: "request" }
    it "reads not reported, never zero, when no file carried branches" do
      repository = create_repository(user: @user)
      run = create_test_run(repository: repository)
      report_for(run, [
                   file("app/models/user.rb", lines_relevant: 3, lines_covered: 2),
                   file("app/services/billing.rb", lines_relevant: 2, lines_covered: 1)
                 ])

      get repository_path(repository)

      expect(totals_panel).to have_text("— (not reported)", normalize_ws: true)
      expect(directory_rows.map { |row| row[:branches] }).to all(eq("—"))
      expect(file_rows.map { |row| row[:branches] }).to all(eq("—"))
      # And no zeroed branch figure anywhere in the section — the fixture's line cells carry no
      # "0 of" either, so this pins the column, not just the rows above.
      expect(Capybara.string(response.body).find("#coverage")).to have_no_text("0 of")
    end

    # The measured zero: a file whose client sent an EMPTY branches array measured branches and
    # found none, which stores 0/0 and reads 0 at both grains — a different fact from the dash
    # above, and the pair this file exists to keep apart.
    # @intent: { entity: "GET /repositories/:id", action: "count a measured zero branch pair", behavior: "a report whose only file measured zero branches renders 0 of 0 reported on the totals and on its row", layer: "request" }
    it "renders a real 0 where a file measured zero branches" do
      repository = create_repository(user: @user)
      run = create_test_run(repository: repository)
      report_for(run, [file("app/models/user.rb", lines_relevant: 2, lines_covered: 1,
                            branches_total: 0, branches_covered: 0)])

      get repository_path(repository)

      expect(totals_panel).to have_text("0 of 0 reported", normalize_ws: true)
      expect(directory_rows.sole[:branches]).to eq("0 of 0 reported")
      expect(file_rows.sole[:branches]).to eq("0 of 0 reported")
    end
  end

  describe "the Since previous run line" do
    # Methods, not constants: a constant declared in a describe block lands on Object and collides
    # with the same-named ones other request specs declare.
    def prev_sha = "prevcov0000001"

    def late_sha = "latecov0000001"

    def growth_line = Capybara.string(response.body).find("#coverage-run-growth")

    def growth_line? = Capybara.string(response.body).has_css?("#coverage-run-growth")

    def pair(previous_files, latest_files, repository: create_repository(user: @user), previous_branch: "main")
      previous = create_test_run(repository: repository, commit_sha: prev_sha, branch: previous_branch,
                                 created_at: 2.hours.ago)
      latest = create_test_run(repository: repository, commit_sha: late_sha, branch: "main", created_at: 1.hour.ago)
      report_for(previous, previous_files) if previous_files
      report_for(latest, latest_files) if latest_files
      repository
    end

    # @intent: { entity: "GET /repositories/:id", action: "state coverage movement", behavior: "two same-branch runs with reports show the lines covered and lines relevant movement as signed differences of the stored totals, naming the previous run's linked sha and branch", layer: "request" }
    it "states signed lines-covered and lines-relevant movement against the previous run" do
      repository = pair([file("a.rb", lines_relevant: 10, lines_covered: 5)],
                        [file("a.rb", lines_relevant: 22, lines_covered: 17)])

      get repository_path(repository)

      expect(growth_line).to have_text("Since #{prev_sha.first(7)} on main", normalize_ws: true)
      expect(growth_line).to have_text("Lines covered +12 (of relevant +12)", normalize_ws: true)
      expect(growth_line.all("a").map { |a| a.text.squish }).to eq([prev_sha.first(7)])
      expect(growth_line).to have_no_text("asked for")
      expect(growth_line).to have_no_text("%")
      expect(growth_line).to have_no_css(".delta-good, .delta-bad")
      expect(growth_line).to have_css(".delta-info", text: "+12")
    end

    # @intent: { entity: "GET /repositories/:id", action: "state an unmoved coverage", behavior: "a measured zero movement reads ±0 with the flat tone, never +0 and never absent", layer: "request" }
    it "reads a measured zero as ±0" do
      files = [file("a.rb", lines_relevant: 10, lines_covered: 5)]
      repository = pair(files, files)

      get repository_path(repository)

      expect(growth_line).to have_text("Lines covered ±0 (of relevant ±0)", normalize_ws: true)
      expect(growth_line).to have_css(".delta-flat", text: "±0")
      expect(growth_line).to have_no_text("+0")
    end

    # @intent: { entity: "GET /repositories/:id", action: "word an unreported branch movement", behavior: "branch data on one side only words the branch movement as not reported on one side while the line movement still shows and no branch figure is zeroed", layer: "request" }
    it "words the branch movement as not reported when only one side measured branches" do
      repository = pair([file("a.rb", lines_relevant: 10, lines_covered: 5)],
                        [file("a.rb", lines_relevant: 10, lines_covered: 8, branches_total: 4, branches_covered: 3)])

      get repository_path(repository)

      expect(growth_line).to have_text("Lines covered +3 (of relevant ±0)", normalize_ws: true)
      expect(growth_line).to have_text("branches: not reported on one side", normalize_ws: true)
      expect(growth_line).to have_no_text("branches covered")
    end

    # @intent: { entity: "GET /repositories/:id", action: "state branch movement", behavior: "branch data on both sides shows branches covered and total as signed movements", layer: "request" }
    it "states the branch movement when both reports measured branches" do
      repository = pair([file("a.rb", lines_relevant: 10, lines_covered: 5, branches_total: 4, branches_covered: 1)],
                        [file("a.rb", lines_relevant: 10, lines_covered: 5, branches_total: 6, branches_covered: 5)])

      get repository_path(repository)

      expect(growth_line).to have_text("branches covered +4 (of total +2)", normalize_ws: true)
      expect(growth_line).to have_no_text("not reported")
    end

    # @intent: { entity: "GET /repositories/:id", action: "disclose a different source set", behavior: "two reports over different file sets add a clause that they measured different source sets, and the same file set adds none", layer: "request" }
    it "says so when the two reports measured different source sets" do
      repository = pair([file("a.rb", lines_relevant: 10, lines_covered: 5)],
                        [file("a.rb", lines_relevant: 10, lines_covered: 5), file("b.rb", lines_relevant: 4, lines_covered: 4)])

      get repository_path(repository)

      expect(growth_line).to have_text("measured different source sets", normalize_ws: true)

      same = pair([file("a.rb", lines_relevant: 10, lines_covered: 5)],
                  [file("a.rb", lines_relevant: 10, lines_covered: 6)],
                  repository: create_repository(user: @user, github_full_name: "acme/same-sources"))
      get repository_path(same)

      expect(growth_line).to have_no_text("different source sets")
    end

    # @intent: { entity: "GET /repositories/:id", action: "state a previous run without a report", behavior: "a previous run with no report renders the no-coverage-report sentence and no signed figure", layer: "request" }
    it "states a previous run with no report as an absence, with no figures" do
      repository = pair(nil, [file("a.rb", lines_relevant: 10, lines_covered: 5)])

      get repository_path(repository)

      expect(growth_line).to have_text("The previous run on main has no coverage report, so there is no movement to read.",
                                       normalize_ws: true)
      expect(growth_line).to have_no_css(".delta")
      expect(growth_line).to have_no_text("Lines covered")
    end

    # @intent: { entity: "GET /repositories/:id", action: "omit the line on a first run", behavior: "the first run on a branch with a report renders the coverage panel and no since-previous line", layer: "request" }
    it "renders no line for the first run on the branch" do
      repository = create_repository(user: @user)
      report_for(create_test_run(repository: repository, branch: "main"),
                 [file("a.rb", lines_relevant: 2, lines_covered: 1)])

      get repository_path(repository)

      expect(section?).to be(true)
      expect(growth_line?).to be(false)
    end

    # @intent: { entity: "GET /repositories/:id", action: "omit coverage when the latest run has no report", behavior: "a latest run without a report renders no coverage section and no since-previous line even when the previous run has a report", layer: "request" }
    it "renders no coverage section when only the previous run has a report" do
      repository = pair([file("a.rb", lines_relevant: 10, lines_covered: 5)], nil)

      get repository_path(repository)

      expect(section?).to be(false)
      expect(growth_line?).to be(false)
    end

    # @intent: { entity: "GET /repositories/:id", action: "name an asked-for baseline", behavior: "under ?compare_to=main a first run on a feature branch names main's run and says asked for", layer: "request" }
    it "names the asked-for branch under ?compare_to=" do
      repository = create_repository(user: @user)
      main = create_test_run(repository: repository, commit_sha: prev_sha, branch: "main", created_at: 2.hours.ago)
      report_for(main, [file("a.rb", lines_relevant: 10, lines_covered: 5)])
      feature = create_test_run(repository: repository, commit_sha: late_sha, branch: "feature", created_at: 1.hour.ago)
      report_for(feature, [file("a.rb", lines_relevant: 10, lines_covered: 9)])

      get repository_path(repository)
      expect(growth_line?).to be(false)

      get repository_path(repository, params: { compare_to: "main" })

      expect(growth_line).to have_text("Since #{prev_sha.first(7)} on main (asked for)", normalize_ws: true)
      expect(growth_line).to have_text("Lines covered +4 (of relevant ±0)", normalize_ws: true)
    end

    # @intent: { entity: "GET /repositories/:id", action: "agree with the API on coverage movement", behavior: "the sentence's lines covered and lines relevant movements equal coverage_run_growth.rows from GET /api/v1/repository for the same pair", layer: "request" }
    it "renders the same operands the API serves as coverage_run_growth" do
      repository = pair([file("a.rb", lines_relevant: 1500, lines_covered: 900, branches_total: 10, branches_covered: 2)],
                        [file("a.rb", lines_relevant: 1500, lines_covered: 400, branches_total: 30, branches_covered: 20)])
      served = get_repository(key: repository.api_keys.create!)["coverage_run_growth"]

      get repository_path(repository)

      change = ->(operand) { served.dig(operand, "change") }
      label = ->(n) { (n.zero? ? "±0" : "#{n.negative? ? '−' : '+'}#{ActiveSupport::NumberHelper.number_to_delimited(n.abs)}") }
      expect(change.call("lines_covered")).to eq(-500)
      expect(growth_line).to have_text(
        "Lines covered #{label.call(change.call('lines_covered'))} (of relevant #{label.call(change.call('lines_relevant'))})" \
        "; branches covered #{label.call(change.call('branches_covered'))} (of total #{label.call(change.call('branches_total'))})",
        normalize_ws: true
      )
    end
  end

  describe "a run with no report" do
    # @intent: { entity: "GET /repositories/:id", action: "omit section without report", behavior: "a run whose client sent no coverage report renders neither the coverage section nor its index entry", layer: "request" }
    it "renders neither section nor index entry" do
      repository = create_repository(user: @user)
      create_test_run(repository: repository, total_specs_count: 12, annotated_specs_count: 4)

      get repository_path(repository)

      expect(response).to have_http_status(:ok)
      expect(section?).to be(false)
      expect(index_linked?).to be(false)
      expect(response.body).not_to include('id="coverage-files"')
    end

    # The newest-run rule the API's coverage block states and the page inherits whole: CI's
    # measurement of one commit is not a measurement of another, so an older run's report never
    # attaches to the newer run the page is anchored on.
    # @intent: { entity: "GET /repositories/:id", action: "refuse an older run's report", behavior: "a newer run without a report renders neither section nor index entry even when an older run of the repository has one", layer: "request" }
    it "renders neither for a newer run even when an older run has a report" do
      repository = create_repository(user: @user)
      older = create_test_run(repository: repository, created_at: Time.current - 1.minute)
      report_for(older, [file("app/models/user.rb", lines_relevant: 2, lines_covered: 1)])
      create_test_run(repository: repository, commit_sha: "newerrun00000",
                      created_at: Time.current + 1.minute)

      get repository_path(repository)

      expect(section?).to be(false)
      expect(index_linked?).to be(false)
    end

    # The page's half of the cost pin: with no report to render, no rollup read is issued at
    # all — the lookup misses and stops there. The query-count equality above is the half an
    # absolute count on a fixture that HAS a report cannot see.
    # @intent: { entity: "GET /repositories/:id", action: "skip the rollup without a report", behavior: "a GET for a run with no report issues zero queries against coverage_file_totals", layer: "request" }
    it "issues no rollup read for a run whose report is missing" do
      repository = create_repository(user: @user)
      create_test_run(repository: repository)

      get repository_path(repository)

      # The "Recent runs" panel's grouped totals read (SPGD-2193, `CoverageReport.totals_for`)
      # LEFT JOINs `coverage_file_totals` and is the one statement that names it here: it is not
      # the section's rollup, which is the half this example pins absent.
      reads = queries_against("coverage_file_totals") { get repository_path(repository) }
      expect(reads.size).to eq(1)
      expect(reads.first).to include('GROUP BY "coverage_reports"."id"')
      expect(reads.first).to include('WHERE "coverage_reports"."test_run_id"')
    end
  end

  describe "a repository with no run at all" do
    # @intent: { entity: "GET /repositories/:id", action: "omit section without run", behavior: "a repository CI has never reported for renders 200 with no coverage section and no index entry", layer: "request" }
    it "renders neither section nor index entry" do
      get repository_path(create_repository(user: @user))

      expect(response).to have_http_status(:ok)
      expect(section?).to be(false)
      expect(index_linked?).to be(false)
    end

    # And costs nothing to not render: the whole read is gated on the run, so a page for a
    # never-reported repository issues no coverage query of any kind.
    # @intent: { entity: "GET /repositories/:id", action: "skip coverage reads without run", behavior: "a GET for a never-reported repository issues zero queries against coverage_reports or coverage_file_totals", layer: "request" }
    it "issues no coverage read for a repository that has never reported" do
      repository = create_repository(user: @user)

      expect(queries_against("coverage_") { get repository_path(repository) }).to be_empty
    end
  end

  describe "a report with no files" do
    # `coverage: {}` is a valid delivery (`CoverageIngest::Payload`): an honest empty report
    # stores the header and no file rows. The section renders — "0 files" is a MEASURED zero
    # from a stored report, and letting the section vanish here would make measured-empty
    # indistinguishable from "this run has no report at all".
    # @intent: { entity: "GET /repositories/:id", action: "render measured-empty report", behavior: "a stored report with an empty coverage map renders the section with Files 0, a no-files empty state and a measured-zero sentence, distinct from the absent section a report-less run renders", layer: "request" }
    it "renders 0 files as a measured empty, not an absence" do
      repository = create_repository(user: @user)
      run = create_test_run(repository: repository)
      report_for(run, [])

      get repository_path(repository)

      expect(section?).to be(true)
      expect(totals_panel).to have_text(/Files 0 Lines covered 0 of 0 relevant/, normalize_ws: true)
      expect(directories_panel).to have_text("No files in this report", normalize_ws: true)
      expect(directories_panel).to have_text("measured zero", normalize_ws: true)
      expect(directories_panel).to have_no_css("tbody tr")
      # The measured zero is stated ONCE, by the area panel — the file panel adds no second claim.
      expect(response.body).not_to include('id="coverage-files"')
      expect(page_text.scan("measured zero").size).to eq(1)
    end
  end
end
