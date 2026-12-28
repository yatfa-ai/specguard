# frozen_string_literal: true

require "rails_helper"

# The `coverage_run_growth` pair on `GET /api/v1/repository` — how the run's STORED COVERAGE totals
# moved against the previous run on the same branch. Both blocks are built from one
# `CoverageRunGrowth`; the operands are asserted against the `history[].coverage` rows of the SAME
# response, so the delta cannot drift from the series it differences.
#
# Reports go through the real ingest endpoint (`POST /api/v1/coverage`), so the served figures read
# back counts a real client built.
RSpec.describe "GET /api/v1/repository — coverage_run_growth", type: :request do
  include FreshKeyRepositoryReads

  before { @user = sign_in_via_github }

  let(:repository) { create_repository(user: @user) }
  let(:operands) { %w[files lines_relevant lines_covered branches_total branches_covered] }

  def blocks(**)
    body = get_repository(**)
    [body["coverage_run_growth_window"], body["coverage_run_growth"], body]
  end

  def create_run(commit_sha, created_at:, branch: "main")
    create_test_run(repository: repository, commit_sha: commit_sha, branch: branch, created_at: created_at)
  end

  def upload_coverage(files, commit_sha:)
    post "/api/v1/coverage", params: { commit_sha: commit_sha, coverage: files }.to_json,
                             headers: { "Content-Type" => "application/json" }
                               .merge(bearer(repository.api_keys.create!.raw_token))
    expect(response).to have_http_status(:accepted)
  end

  def file(lines:, branches: nil) = { "lines" => lines, "branches" => branches }.compact

  def branch_data(covered:, missed:)
    Array.new(covered) { { "coverage" => 1 } } + Array.new(missed) { { "coverage" => 0 } }
  end

  def history_coverage(body, commit_sha)
    body["history"].find { |row| row["commit_sha"] == commit_sha }["coverage"]
  end

  def comparable_runs(previous_files:, latest_files:)
    create_run("previouscov01", created_at: 20.minutes.ago)
    create_run("latestcov0001", created_at: 10.minutes.ago)
    upload_coverage(previous_files, commit_sha: "previouscov01")
    upload_coverage(latest_files, commit_sha: "latestcov0001")
  end

  describe "two runs on a branch, both with a report" do
    before do
      comparable_runs(
        previous_files: { "a.rb" => file(lines: [1, 0, 1, nil]), "b.rb" => file(lines: [1, 1]) },
        latest_files: { "a.rb" => file(lines: [1, 1, 1, nil]), "b.rb" => file(lines: [1, 1]) }
      )
    end

    # @intent: { entity: "coverage_run_growth", action: "serve the coverage movement", behavior: "two reported runs serve comparable with baseline, anchor and change per operand equal to the two history rows and their difference", layer: "request" }
    it "serves each operand equal to the history rows and their difference" do
      window, block, body = blocks

      expect(window).to include("basis" => "previous_run_on_branch", "branch" => "main", "state" => "comparable",
                                "comparable" => true, "anchor_commit_sha" => "latestcov0001",
                                "baseline_commit_sha" => "previouscov01", "same_source_set" => true)
      expect(block.keys).to eq(operands)

      baseline = history_coverage(body, "previouscov01")
      anchor = history_coverage(body, "latestcov0001")
      %w[files lines_relevant lines_covered].each do |operand|
        expect(block[operand]).to eq("baseline" => baseline[operand], "anchor" => anchor[operand],
                                     "change" => anchor[operand] - baseline[operand])
      end
      expect(block["lines_covered"]["change"]).to eq(1)
      expect(block["files"]["change"]).to eq(0)
    end

    # @intent: { entity: "coverage_run_growth", action: "withhold branch change without branch data", behavior: "reports carrying no branch data serve a null branch change with null sides while the line figures still compare", layer: "request" }
    it "serves a null branch change when neither report carried branch data" do
      _window, block = blocks

      expect(block["branches_total"]).to eq("baseline" => nil, "anchor" => nil, "change" => nil)
      expect(block["branches_covered"]).to eq("baseline" => nil, "anchor" => nil, "change" => nil)
      expect(block["lines_relevant"]["change"]).to eq(0)
    end

    # @intent: { entity: "coverage_run_growth", action: "be top level", behavior: "the pair is a top-level key and is not inside latest_run", layer: "request" }
    it "is top-level and not inside latest_run" do
      _window, _block, body = blocks

      expect(body["latest_run"]).not_to have_key("coverage_run_growth")
    end
  end

  describe "branch data on only one side" do
    # @intent: { entity: "coverage_run_growth", action: "refuse a delta across unmeasured branches", behavior: "branch data on the latest report only serves the latest side with a null change and still compares lines", layer: "request" }
    it "serves the measured side and a null change" do
      comparable_runs(
        previous_files: { "a.rb" => file(lines: [1, 0]) },
        latest_files: { "a.rb" => file(lines: [1, 1], branches: branch_data(covered: 1, missed: 1)) }
      )

      _window, block = blocks

      expect(block["branches_total"]).to eq("baseline" => nil, "anchor" => 2, "change" => nil)
      expect(block["lines_covered"]["change"]).to eq(1)
    end
  end

  describe "differing source sets" do
    # @intent: { entity: "coverage_run_growth", action: "disclose differing source sets", behavior: "reports over different file sets serve same_source_set false while staying comparable", layer: "request" }
    it "serves same_source_set false" do
      comparable_runs(
        previous_files: { "a.rb" => file(lines: [1, 0]) },
        latest_files: { "a.rb" => file(lines: [1, 0]), "b.rb" => file(lines: [1]) }
      )

      window, block = blocks

      expect(window).to include("state" => "comparable", "same_source_set" => false)
      expect(block["files"]).to eq("baseline" => 1, "anchor" => 2, "change" => 1)
    end
  end

  describe "every non-comparable state" do
    def expect_withheld(state)
      window, block = blocks

      expect(window).to include("state" => state, "comparable" => false, "same_source_set" => nil)
      expect(block).to be_nil
    end

    before do
      create_run("previouscov01", created_at: 20.minutes.ago)
      create_run("latestcov0001", created_at: 10.minutes.ago)
    end

    # @intent: { entity: "coverage_run_growth", action: "withhold when the previous run has no report", behavior: "a reported latest run against an unreported previous run serves previous_unreported and a null body", layer: "request" }
    it "serves previous_unreported" do
      upload_coverage({ "a.rb" => file(lines: [1]) }, commit_sha: "latestcov0001")

      expect_withheld("previous_unreported")
    end

    # @intent: { entity: "coverage_run_growth", action: "withhold when the latest run has no report", behavior: "an unreported latest run against a reported previous run serves latest_unreported and a null body", layer: "request" }
    it "serves latest_unreported" do
      upload_coverage({ "a.rb" => file(lines: [1]) }, commit_sha: "previouscov01")

      expect_withheld("latest_unreported")
    end

    # @intent: { entity: "coverage_run_growth", action: "withhold when neither run has a report", behavior: "two unreported runs serve neither_reported and a null body", layer: "request" }
    it "serves neither_reported" do
      expect_withheld("neither_reported")
    end

    # @intent: { entity: "coverage_run_growth", action: "withhold on a first run", behavior: "the first run on a branch serves no_previous_run and a null body", layer: "request" }
    it "serves no_previous_run on the first run on a branch" do
      create_run("firstonfeat01", created_at: 1.minute.ago, branch: "feature")

      window, block = blocks

      expect(window).to include("state" => "no_previous_run", "comparable" => false, "branch" => "feature")
      expect(block).to be_nil
    end

    # @intent: { entity: "coverage_run_growth", action: "withhold with no runs", behavior: "a repository CI has never reported on serves no_latest_run and a null body", layer: "request" }
    it "serves no_latest_run when CI has never reported" do
      other = create_repository(user: create_user(github_uid: "2002", github_handle: "other"),
                                github_full_name: "acme/other")

      body = get_repository(repo: other)

      expect(body["coverage_run_growth_window"]).to include("state" => "no_latest_run", "comparable" => false)
      expect(body["coverage_run_growth"]).to be_nil
    end

    # @intent: { entity: "coverage_run_growth", action: "state a missed ask", behavior: "compare_to naming a branch with no run serves baseline_unavailable with the ask echoed, a null body and no fallback to the same-branch predecessor", layer: "request" }
    it "serves baseline_unavailable on a compare_to miss without falling back" do
      upload_coverage({ "a.rb" => file(lines: [1]) }, commit_sha: "previouscov01")
      upload_coverage({ "a.rb" => file(lines: [1]) }, commit_sha: "latestcov0001")

      window, block = blocks(query: { compare_to: "stale" })

      expect(window).to include("basis" => "named_branch_baseline", "state" => "baseline_unavailable",
                                "comparable" => false, "baseline_commit_sha" => nil,
                                "baseline_branch" => "stale", "requested_compare_to" => "stale")
      expect(window.keys.last(2)).to eq(%w[baseline_branch requested_compare_to])
      expect(block).to be_nil
    end
  end

  describe "compare_to naming a branch that has a report" do
    # @intent: { entity: "coverage_run_growth", action: "serve the asked baseline", behavior: "compare_to=main compares the feature branch's run against main's report under the named basis", layer: "request" }
    it "compares against the named branch's run" do
      create_run("mainrun00001", created_at: 20.minutes.ago)
      create_run("featurerun01", created_at: 1.minute.ago, branch: "feature")
      upload_coverage({ "a.rb" => file(lines: [1, 0]) }, commit_sha: "mainrun00001")
      upload_coverage({ "a.rb" => file(lines: [1, 1]) }, commit_sha: "featurerun01")

      window, block = blocks(query: { compare_to: "main" })

      expect(window).to include("basis" => "named_branch_baseline", "state" => "comparable",
                                "baseline_commit_sha" => "mainrun00001", "requested_compare_to" => "main")
      expect(block["lines_covered"]).to eq("baseline" => 1, "anchor" => 2, "change" => 1)
    end
  end

  describe "a repository with no coverage reports" do
    # @intent: { entity: "coverage_run_growth", action: "serve null on an unreported repository", behavior: "two unreported runs serve both keys present with a null body", layer: "request" }
    it "serves both keys present and the body null" do
      create_run("previouscov01", created_at: 20.minutes.ago)
      create_run("latestcov0001", created_at: 10.minutes.ago)

      body = get_repository

      expect(body).to have_key("coverage_run_growth_window")
      expect(body).to have_key("coverage_run_growth")
      expect(body["coverage_run_growth"]).to be_nil
    end
  end
end
