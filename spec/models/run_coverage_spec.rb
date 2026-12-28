# frozen_string_literal: true

require "rails_helper"

# `RunCoverage` — the shared reader behind the two surfaces that serve one run's stored coverage:
# the API's `latest_run.coverage` block and the dashboard's "What is exercised" section. What is
# this file's to pin is the CONTRACT between those surfaces, not either surface's shape (the
# serializer's hash is `spec/requests/api/v1/repository_coverage_spec.rb`'s, the section's HTML is
# `spec/requests/repository_coverage_section_spec.rb`'s):
#
#   * one run, one report — the newest-run rule both surfaces inherit: `nil` for a run whose own
#     report is missing, with NO fallback to an older run's;
#   * the one aggregation — totals are `CoverageReport#totals`, the method the upload's `202`
#     renders, never re-derived here;
#   * the rollup rides the limit the caller asks for and no other — the serializer forwards its
#     clamped `?limit=`, the page serves the default, and neither can silently widen the other.
#
# Reports are written through `CoverageIngest::ReportRecorder` directly, on the rule every
# sibling model spec on a recorder-backed table states: the counts' derivation is slice 1's
# contract, and this file tests the reader over counts handed to the recorder in their stored
# shape.
RSpec.describe RunCoverage do
  let(:repository) { create_repository }
  let(:run) { create_test_run(repository: repository) }

  def report_for(files)
    CoverageIngest::ReportRecorder.record(run, files, commit_sha: run.commit_sha)
  end

  def file(path, lines_relevant:, lines_covered:, branches_total: nil, branches_covered: nil)
    { source_path: path, lines_relevant: lines_relevant, lines_covered: lines_covered,
      branches_total: branches_total, branches_covered: branches_covered }
  end

  describe "a run with no report" do
    # The rule both surfaces inherit whole: the nil IS the answer, and an older run's report
    # never attaches to a run that has none.
    # @intent: { entity: "RunCoverage", action: "serve nil for a report-less run", behavior: "a run with no report reads nil even when an older run of the same repository has one", layer: "unit" }
    it "reads nil, with no fallback to an older run's report" do
      older = create_test_run(repository: repository, created_at: Time.current - 1.minute)
      CoverageIngest::ReportRecorder.record(
        older, [file("app/models/user.rb", lines_relevant: 2, lines_covered: 1)],
        commit_sha: older.commit_sha
      )

      expect(described_class.for(run)).to be_nil
    end
  end

  describe "a run with a report" do
    before do
      report_for([
                   file("a/b/x.rb", lines_relevant: 4, lines_covered: 1,
                        branches_total: 2, branches_covered: 1),
                   file("a/z.rb", lines_relevant: 2, lines_covered: 2)
                 ])
    end

    # The stored row is served, not re-derived — this is what makes the page and the JSON unable
    # to disagree about which report a run's coverage is.
    # @intent: { entity: "RunCoverage", action: "serve the run's own report", behavior: "the reader serves the run's own report row and totals equal to CoverageReport#totals over it", layer: "unit" }
    it "serves the run's own report with totals read off it" do
      snapshot = described_class.for(run)

      expect(snapshot.report).to eq(run.coverage_reports.first)
      expect(snapshot.totals).to eq(snapshot.report.totals)
      expect(snapshot.totals[:files]).to eq(2)
    end

    # @intent: { entity: "RunCoverage", action: "serve the rollup", behavior: "directory_totals is the report's CoverageDirectoryTotals rollup in ranking order", layer: "unit" }
    it "serves the report's area rollup" do
      snapshot = described_class.for(run)

      expect(snapshot.directory_totals).to be_a(CoverageDirectoryTotals)
      expect(snapshot.directory_totals.rows.map(&:path)).to eq(%w[a/b a])
    end

    # The caller's ask decides the cap, and nothing else: the page serves the default (a
    # two-area report lists both at the default and shows one at a narrowed ask) without either
    # surface being able to widen the other's.
    # @intent: { entity: "RunCoverage", action: "honour the limit ask", behavior: "the default serves at most ten areas and an explicit limit narrows the rollup the caller receives", layer: "unit" }
    it "caps the rollup at the limit the caller asks for" do
      expect(described_class.for(run).directory_totals.rows.size).to eq(2)
      expect(described_class.for(run, limit: 1).directory_totals.rows.size).to eq(1)
      expect(described_class.for(run, limit: 1).directory_totals.directory_count).to eq(2)
    end

    # @intent: { entity: "RunCoverage", action: "serve the file list", behavior: "file_totals is the report's CoverageFileTotals list cut at the same limit the caller asks for, read only when asked", layer: "unit" }
    it "serves the report's file list at the caller's limit, read only on ask" do
      snapshot = nil
      built = queries_against(/FROM "coverage_file_totals"/) { snapshot = described_class.for(run, limit: 1) }

      # Building the reader reads the area rollup (one statement) and not the file list.
      expect(built.grep(/OVER \(\)/).size).to eq(1)
      expect(built.grep(/ORDER BY \(lines_relevant - lines_covered\)/).size).to eq(0)
      expect(snapshot.file_totals).to be_a(CoverageFileTotals)
      expect(snapshot.file_totals.rows.map(&:path)).to eq(%w[a/b/x.rb])
      expect(snapshot.file_totals.file_count).to eq(2)
    end
  end
end
