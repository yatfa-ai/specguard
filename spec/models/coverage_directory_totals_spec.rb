# frozen_string_literal: true

require "rails_helper"

# The coverage report's per-directory rollup (`CoverageDirectoryTotals`), the coverage analogue
# of the by-area duration presenter's spec (`spec_directory_durations_spec.rb`). Its structural
# risks are the tuple contract with `CoverageFileTotal.directory_totals_in` (the pre-LIMIT area
# count rides `COUNT(*) OVER ()`, read by INDEX) and the branch pair's null rule, which `SUM`
# implements in SQL and which must survive the trip as `nil` — never a zero for silence.
#
# Reports are written through `CoverageIngest::ReportRecorder` directly, on the rule every
# sibling model spec on a recorder-backed table states: the counts' DERIVATION is slice 1's
# contract (`spec/requests/api/v1/coverage_spec.rb`, through the real endpoint), and this file
# tests the rollup over counts handed to the recorder in their stored shape.
RSpec.describe CoverageDirectoryTotals do
  let(:repository) { create_repository }
  let(:run) { create_test_run(repository: repository) }

  def report_for(files)
    CoverageIngest::ReportRecorder.record(run, files, commit_sha: run.commit_sha)
  end

  # One stored row, in the recorder's own shape — every operand explicit, because an omitted
  # branch operand must mean "not reported" (nil) and a defaulted one would blur the rule this
  # file exists to pin.
  def file(path, lines_relevant:, lines_covered:, branches_total: nil, branches_covered: nil)
    { source_path: path, lines_relevant: lines_relevant, lines_covered: lines_covered,
      branches_total: branches_total, branches_covered: branches_covered }
  end

  describe "the grouping" do
    # The acceptance fixture: immediate parent, root files under ".". The counts are chosen so
    # the ranking is deterministic too — `a/b` holds the most uncovered lines, `a` the least
    # uncovered of the two subdirectory areas, and the root file is fully covered — so this one
    # example pins the grouping AND the order the ticket names.
    # @intent: { entity: "CoverageDirectoryTotals", action: "group by immediate parent", behavior: "files roll up to their immediate parent directory and repository-root files group under dot, ranked by uncovered lines", layer: "unit" }
    it "rolls files up to their immediate parent, with root files under ." do
      report = report_for([
                            file("a/b/x.rb", lines_relevant: 4, lines_covered: 0),
                            file("a/b/y.rb", lines_relevant: 2, lines_covered: 2),
                            file("a/z.rb", lines_relevant: 3, lines_covered: 2),
                            file("top.rb", lines_relevant: 1, lines_covered: 1)
                          ])

      rollup = described_class.for(report)

      expect(rollup.rows.map(&:path)).to eq(%w[a/b a .])
      expect(rollup.directory_count).to eq(3)
    end

    # @intent: { entity: "CoverageDirectoryTotals", action: "sum operands per area", behavior: "each row's operands are the sums of its files' own operands, never a rate or a re-read", layer: "unit" }
    it "sums the operands of the files each area holds" do
      report = report_for([
                            file("a/b/x.rb", lines_relevant: 4, lines_covered: 0),
                            file("a/b/y.rb", lines_relevant: 2, lines_covered: 2),
                            file("a/z.rb", lines_relevant: 3, lines_covered: 2)
                          ])

      rollup = described_class.for(report)

      expect(rollup.rows.map { |row| [row.path, row.files] })
        .to eq([["a/b", 2], ["a", 1]])
      expect(rollup.rows.map { |row| [row.lines_relevant, row.lines_covered] })
        .to eq([[6, 2], [3, 2]])
    end
  end

  describe "the branch pair" do
    # The NULL rule the totals state one grain up: a directory none of whose files reported
    # branches reads nil on BOTH operands, never a zero that would assert "no branches covered
    # anywhere in this area".
    # @intent: { entity: "CoverageDirectoryTotals", action: "keep an unreported branch pair null", behavior: "a directory whose files all sent no branches key serves null on both branch operands", layer: "unit" }
    it "serves null for a directory none of whose files reported branches" do
      report = report_for([
                            file("app/models/user.rb", lines_relevant: 3, lines_covered: 2),
                            file("app/models/invoice.rb", lines_relevant: 2, lines_covered: 1)
                          ])

      row = described_class.for(report).rows.sole

      expect(row.branches_total).to be_nil
      expect(row.branches_covered).to be_nil
    end

    # The measured-zero file beside the silent one: `branches: []` stored as 0/0 contributes a
    # real 0 to the sum, and the neighbours that sent nothing contribute nothing — the pair is
    # the reporting files' sum, which is `CoverageReport#totals`'s rule one grain down.
    # @intent: { entity: "CoverageDirectoryTotals", action: "sum the reporting files only", behavior: "a file with measured zero branches contributes zero while silent files contribute nothing, the pair being the reporting files' sum", layer: "unit" }
    it "sums the files that reported branches, with a measured zero contributing zero" do
      report = report_for([
                            file("app/models/user.rb", lines_relevant: 3, lines_covered: 2),
                            file("app/models/invoice.rb", lines_relevant: 2, lines_covered: 1,
                                 branches_total: 0, branches_covered: 0),
                            file("app/models/payment.rb", lines_relevant: 5, lines_covered: 4,
                                 branches_total: 3, branches_covered: 1)
                          ])

      row = described_class.for(report).rows.sole

      expect(row.branches_total).to eq(3)
      expect(row.branches_covered).to eq(1)
    end
  end

  describe "the ranking" do
    # @intent: { entity: "CoverageDirectoryTotals", action: "rank by uncovered lines", behavior: "areas rank by lines_relevant minus lines_covered descending with path ascending breaking ties", layer: "unit" }
    it "ranks by uncovered lines descending, path ascending breaking ties" do
      report = report_for([
                            # 6 uncovered — leads.
                            file("spec/heavy/a.rb", lines_relevant: 10, lines_covered: 4),
                            # 2 uncovered, alphabetically second of the tie.
                            file("spec/zz/x.rb", lines_relevant: 3, lines_covered: 1),
                            # 2 uncovered, alphabetically first of the tie — but ranks second.
                            file("spec/aa/x.rb", lines_relevant: 3, lines_covered: 1),
                            # 0 uncovered — last despite being the smallest path.
                            file("app.rb", lines_relevant: 4, lines_covered: 4)
                          ])

      expect(described_class.for(report).rows.map(&:path))
        .to eq(%w[spec/heavy spec/aa spec/zz .])
    end
  end

  describe "the cap" do
    # Twelve areas, one past the default cap: the list stops at ten, and the count is the
    # whole population — read off the window function, counted BEFORE the limit, so a
    # truncated list never wears the shape of a complete one.
    # @intent: { entity: "CoverageDirectoryTotals", action: "cap the list and keep the count", behavior: "the rollup serves ten rows by default with directory_count counted before the limit, so a cut list reports the population it hides", layer: "unit" }
    it "caps at the default limit with directory_count counted before the cut" do
      files = (1..12).map do |i|
        file("spec/area_#{format('%02d', i)}/x.rb", lines_relevant: i, lines_covered: 0)
      end
      report = report_for(files)

      rollup = described_class.for(report)

      expect(rollup.rows.size).to eq(10)
      expect(rollup.directory_count).to eq(12)
      expect(rollup).to be_truncated
    end

    # @intent: { entity: "CoverageDirectoryTotals", action: "honour a limit ask", behavior: "an explicit limit widens or narrows the served list, the applied figure being the caller's", layer: "unit" }
    it "honours an explicit limit" do
      files = (1..5).map do |i|
        file("spec/area_#{i}/x.rb", lines_relevant: i, lines_covered: 0)
      end
      report = report_for(files)

      expect(described_class.for(report, limit: 3).rows.size).to eq(3)
      expect(described_class.for(report, limit: 20).rows.size).to eq(5)
      expect(described_class.for(report, limit: 20)).not_to be_truncated
    end
  end

  # An honest empty report — the header landed, no file rows exist. `rows: []` and a zero count
  # is the MEASURED answer here (the report exists and touched no directories), not an absence:
  # the nil that means "no report" is decided by the caller, before this object is built.
  # @intent: { entity: "CoverageDirectoryTotals", action: "serve an empty report", behavior: "a report with no file rows serves an empty list with a zero directory count", layer: "unit" }
  it "serves an empty list with a zero count for a report with no file rows" do
    report = report_for([])

    rollup = described_class.for(report)

    expect(rollup.rows).to eq([])
    expect(rollup.directory_count).to eq(0)
    expect(rollup).not_to be_truncated
  end
end
