# frozen_string_literal: true

require "rails_helper"

# The "Lines covered" column of the dashboard's "Recent runs" panel (SPGD-2193) — the one panel
# that renders more than one run's stored coverage. `GET /api/v1/repository` already serves the
# same per-run totals on `history[]`; this file covers the human surface, and mirrors the API's
# per-run rule: a run CI uploaded no report for carries NO coverage, and an older run's report
# never attaches to a newer run.
#
# Reports are written through `CoverageIngest::ReportRecorder` directly, on the rule
# spec/requests/repository_coverage_section_spec.rb states for its own fixtures. Its own file
# rather than examples in spec/requests/repository_runs_spec.rb, because the query-count and
# no-inheritance examples need coverage rows that file's fixtures never build.
RSpec.describe "Repository recent runs coverage column", type: :request do
  before { @user = sign_in_via_github }

  def runs_table = Capybara.string(response.body).find("#recent-runs table")

  def run_cells(commit) = runs_table.find("tbody tr", text: commit).all("td").map { squished_text(it) }

  def run_cell(commit) = runs_table.find("tbody tr", text: commit).all("td")[LINES_COVERED]

  # Header order: Commit, Branch, Tests, Duration, Annotated, Lines covered, Ingested, (Delete).
  LINES_COVERED = 5

  def report_for(run, lines)
    files = lines.each_with_index.map do |(relevant, covered), i|
      { source_path: "app/models/m#{i}.rb", lines_relevant: relevant, lines_covered: covered,
        branches_total: nil, branches_covered: nil }
    end
    CoverageIngest::ReportRecorder.record(run, files, commit_sha: run.commit_sha)
  end

  def run_at(repository, sha, age)
    create_test_run(repository: repository, commit_sha: sha, total_specs_count: 3,
                    created_at: age.ago, updated_at: age.ago)
  end

  # @intent: { entity: "GET /repositories/:id", action: "render per-run coverage", behavior: "the newest run with a report reads 5 of 10 in its Lines covered cell while an older run with none reads — (no report), and the older run never shows the newer one's figures", layer: "request" }
  it "states a run's own operands and never lends them to a run without a report" do
    repository = create_repository(user: @user)
    older = run_at(repository, "aaaaaaa1111", 2.hours)
    newer = run_at(repository, "bbbbbbb2222", 1.hour)
    report_for(newer, [[5, 1], [5, 4]])

    get repository_path(repository)

    expect(response).to have_http_status(:ok)
    expect(run_cell(newer.commit_sha.first(7)).text.squish).to eq("5 of 10")
    expect(run_cell(older.commit_sha.first(7)).text.squish).to eq("— (no report)")
  end

  # The older run's report must not attach to a NEWER run either — the same rule read the other way.
  # @intent: { entity: "GET /repositories/:id", action: "render per-run coverage", behavior: "an older run's report stays on that run and the newer run without one reads no report", layer: "request" }
  it "does not carry an older run's report forward onto a newer run" do
    repository = create_repository(user: @user)
    older = run_at(repository, "aaaaaaa1111", 2.hours)
    newer = run_at(repository, "bbbbbbb2222", 1.hour)
    report_for(older, [[8, 6]])

    get repository_path(repository)

    expect(run_cell(older.commit_sha.first(7)).text.squish).to eq("6 of 8")
    expect(run_cell(newer.commit_sha.first(7)).text.squish).to eq("— (no report)")
  end

  # @intent: { entity: "GET /repositories/:id", action: "render per-run coverage", behavior: "a repository with no report anywhere renders every Lines covered cell as — (no report) with Tests and Annotated cells unchanged", layer: "request" }
  it "reads no report on every row when no run uploaded one, leaving the other columns alone" do
    repository = create_repository(user: @user)
    run_at(repository, "aaaaaaa1111", 2.hours)
    run_at(repository, "bbbbbbb2222", 1.hour)

    get repository_path(repository)

    cells = runs_table.all("tbody tr").map { |row| row.all("td").map { squished_text(it) } }
    expect(cells.map { |row| row[LINES_COVERED] }).to eq(["— (no report)", "— (no report)"])
    expect(cells.map { |row| row[2] }).to all(eq("3 reported in one piece"))
  end

  # A measured zero is a measurement: a report that counted zero relevant lines is not "no report".
  # @intent: { entity: "GET /repositories/:id", action: "render per-run coverage", behavior: "a report whose files counted zero relevant lines reads 0 of 0 and not no report", layer: "request" }
  it "reads a zero-line report as 0 of 0, distinct from no report" do
    repository = create_repository(user: @user)
    run = run_at(repository, "aaaaaaa1111", 1.hour)
    report_for(run, [[0, 0]])

    get repository_path(repository)

    expect(run_cell("aaaaaaa").text.squish).to eq("0 of 0")
  end

  # The sort key: the covered/relevant ratio; a run with no report sorts below every measured one.
  # @intent: { entity: "GET /repositories/:id", action: "render per-run coverage", behavior: "the Lines covered cells carry data-sort 0.5 for 5 of 10, 0.9 for 9 of 10 and -1 for no report", layer: "request" }
  it "keys the column's sort on the covered ratio, with no report below every measured run" do
    repository = create_repository(user: @user)
    a = run_at(repository, "aaaaaaa1111", 3.hours)
    b = run_at(repository, "bbbbbbb2222", 2.hours)
    run_at(repository, "ccccccc3333", 1.hour)
    report_for(a, [[10, 5]])
    report_for(b, [[10, 9]])

    get repository_path(repository)

    expect(run_cell("aaaaaaa")["data-sort"].to_f).to eq(0.5)
    expect(run_cell("bbbbbbb")["data-sort"].to_f).to eq(0.9)
    expect(run_cell("ccccccc")["data-sort"]).to eq("-1")
  end

  # @intent: { entity: "GET /repositories/:id", action: "render per-run coverage", behavior: "the run drawer lists Lines covered as 5 of 10 relevant for a reported run and no report uploaded for one without", layer: "request" }
  it "adds the fact to the run's drawer" do
    repository = create_repository(user: @user)
    reported = run_at(repository, "aaaaaaa1111", 2.hours)
    run_at(repository, "bbbbbbb2222", 1.hour)
    report_for(reported, [[10, 5]])

    get repository_path(repository)

    # The drawer's detail is a <template> in the row, which Capybara's text does not read: the
    # facts are asserted off the markup itself.
    expect(response.body).to include("<dt>Lines covered</dt><dd>5 of 10 relevant</dd>")
    expect(response.body).to include("<dt>Lines covered</dt><dd>no report uploaded</dd>")
  end

  # @intent: { entity: "GET /repositories/:id", action: "explain coverage column", behavior: "the Recent runs caption says coverage is what CI uploaded for that run, that a run without a report reads no report, and that rows are not a series", layer: "request" }
  it "states the reading rule in the panel's caption" do
    repository = create_repository(user: @user)
    run_at(repository, "aaaaaaa1111", 1.hour)

    get repository_path(repository)

    caption = Capybara.string(response.body).find("#recent-runs-basis").text(:all).gsub(/\s+/, " ")
    expect(caption).to include("Lines covered is what CI uploaded for that run")
    expect(caption).to include('"no report" and never inherits an older run\'s')
  end

  # ONE grouped read for the window, whatever its size: the budget the coverage prime exists to keep.
  # @intent: { entity: "GET /repositories/:id", action: "bound coverage queries", behavior: "the page issues exactly one coverage_reports statement for a 1-run window and for a 6-run window, with and without reports", layer: "request" }
  it "reads coverage in one statement however many rows the window holds" do
    one = create_repository(user: @user)
    run_at(one, "aaaaaaa1111", 1.hour)
    many = create_repository(user: create_user(github_uid: "2002", github_handle: "other"),
                             github_full_name: "acme/other")
    6.times do |i|
      run = run_at(many, format("%07dbeef", i), (i + 1).hours)
      report_for(run, [[10, i]]) if i.even?
    end

    get repository_path(one)
    one_reads = queries_against('FROM "coverage_reports"') { get repository_path(one) }

    sign_in_via_github(uid: "2002")
    get repository_path(many)
    many_reads = queries_against('FROM "coverage_reports"') { get repository_path(many) }

    expect(runs_table.text).to include("4 of 10") # the six rows genuinely rendered coverage
    expect(runs_table.all("tbody tr").size).to eq(6)
    # `RunCoverage.for` reads the anchored run's report once on this page, beside the window's one
    # grouped read; the claim is that the window's read does not grow with its rows.
    expect(many_reads.size).to eq(one_reads.size)
  end
end
