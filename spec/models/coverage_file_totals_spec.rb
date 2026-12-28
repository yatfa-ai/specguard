# frozen_string_literal: true

require "rails_helper"

# The coverage report's per-file list (`CoverageFileTotals`), the file-grain sibling of
# `CoverageDirectoryTotals`. Its structural risks are the tuple contract with
# `CoverageFileTotal.file_totals_in` (the pre-LIMIT file count rides `COUNT(*) OVER ()`, read by
# INDEX), the branch pair's nil-versus-zero rule, and the one-statement cost.
#
# Reports are written through `CoverageIngest::ReportRecorder` directly, on the rule every
# sibling model spec on a recorder-backed table states: the counts' derivation is slice 1's
# contract, and this file tests the list over counts handed to the recorder in their stored shape.
RSpec.describe CoverageFileTotals do
  let(:repository) { create_repository }
  let(:run) { create_test_run(repository: repository) }

  def report_for(files)
    CoverageIngest::ReportRecorder.record(run, files, commit_sha: run.commit_sha)
  end

  def file(path, lines_relevant:, lines_covered:, branches_total: nil, branches_covered: nil)
    { source_path: path, lines_relevant: lines_relevant, lines_covered: lines_covered,
      branches_total: branches_total, branches_covered: branches_covered }
  end

  describe "the ranking" do
    # @intent: { entity: "CoverageFileTotals", action: "rank by uncovered lines", behavior: "files rank by lines_relevant minus lines_covered descending with path ascending breaking ties", layer: "unit" }
    it "ranks by uncovered lines descending, path ascending breaking ties" do
      report = report_for([
                            file("lib/zz.rb", lines_relevant: 3, lines_covered: 1),
                            file("app/heavy.rb", lines_relevant: 10, lines_covered: 4),
                            file("lib/aa.rb", lines_relevant: 3, lines_covered: 1),
                            file("a.rb", lines_relevant: 4, lines_covered: 4)
                          ])

      expect(described_class.for(report).rows.map(&:path))
        .to eq(%w[app/heavy.rb lib/aa.rb lib/zz.rb a.rb])
    end

    # @intent: { entity: "CoverageFileTotals", action: "serve stored operands", behavior: "each row carries the file's own stored line operands with no rate or re-read", layer: "unit" }
    it "serves each file's own operands" do
      report = report_for([file("app/a.rb", lines_relevant: 5, lines_covered: 2)])

      row = described_class.for(report).rows.sole

      expect([row.path, row.lines_relevant, row.lines_covered]).to eq(["app/a.rb", 5, 2])
    end
  end

  describe "the branch pair" do
    # @intent: { entity: "CoverageFileTotals", action: "keep nil and zero branch pairs apart", behavior: "a file that sent no branches serves nil on the pair while a file that measured zero branches serves real zeros", layer: "unit" }
    it "serves nil for a silent file and a real zero for a measured-zero file" do
      report = report_for([
                            file("a/silent.rb", lines_relevant: 4, lines_covered: 0),
                            file("a/zero.rb", lines_relevant: 3, lines_covered: 0,
                                 branches_total: 0, branches_covered: 0),
                            file("a/some.rb", lines_relevant: 2, lines_covered: 0,
                                 branches_total: 3, branches_covered: 1)
                          ])

      by_path = described_class.for(report).rows.index_by(&:path)

      expect([by_path["a/silent.rb"].branches_total, by_path["a/silent.rb"].branches_covered])
        .to eq([nil, nil])
      expect([by_path["a/zero.rb"].branches_total, by_path["a/zero.rb"].branches_covered])
        .to eq([0, 0])
      expect([by_path["a/some.rb"].branches_total, by_path["a/some.rb"].branches_covered])
        .to eq([3, 1])
    end
  end

  describe "the cap" do
    # @intent: { entity: "CoverageFileTotals", action: "cap the list and keep the count", behavior: "the list serves ten files by default with file_count counted before the limit, so a cut list reports the population it hides", layer: "unit" }
    it "caps at the default limit with file_count counted before the cut" do
      report = report_for((1..12).map { |i| file("f/f#{format('%02d', i)}.rb", lines_relevant: i, lines_covered: 0) })

      list = described_class.for(report)

      expect(list.rows.size).to eq(10)
      expect(list.file_count).to eq(12)
      expect(list).to be_truncated
      # The ten served are the ten MOST uncovered.
      expect(list.rows.map(&:lines_relevant)).to eq((3..12).to_a.reverse)
    end

    # @intent: { entity: "CoverageFileTotals", action: "honour a limit ask", behavior: "an explicit limit widens or narrows the served list while file_count keeps the whole population", layer: "unit" }
    it "honours an explicit limit" do
      report = report_for((1..5).map { |i| file("f/f#{i}.rb", lines_relevant: i, lines_covered: 0) })

      expect(described_class.for(report, limit: 3).rows.size).to eq(3)
      expect(described_class.for(report, limit: 3).file_count).to eq(5)
      expect(described_class.for(report, limit: 20).rows.size).to eq(5)
      expect(described_class.for(report, limit: 20)).not_to be_truncated
    end
  end

  # @intent: { entity: "CoverageFileTotals", action: "serve an empty report", behavior: "a report with no file rows serves an empty list with a zero file count", layer: "unit" }
  it "serves an empty list with a zero count for a report with no file rows" do
    list = described_class.for(report_for([]))

    expect(list.rows).to eq([])
    expect(list.file_count).to eq(0)
    expect(list).not_to be_truncated
  end

  # @intent: { entity: "CoverageFileTotals", action: "read in one statement", behavior: "the list is one statement against coverage_file_totals whatever the report's size", layer: "unit" }
  it "issues exactly one statement against coverage_file_totals regardless of report size" do
    small = report_for([file("a.rb", lines_relevant: 1, lines_covered: 0)])
    small_statements = queries_against("coverage_file_totals") { described_class.for(small) }

    other_run = create_test_run(repository: repository, commit_sha: "otherrun0000")
    big = CoverageIngest::ReportRecorder.record(
      other_run, (1..15).map { |i| file("d/f#{i}.rb", lines_relevant: i, lines_covered: 0) },
      commit_sha: other_run.commit_sha
    )
    big_statements = queries_against("coverage_file_totals") { described_class.for(big) }

    expect(small_statements.size).to eq(1)
    expect(big_statements.size).to eq(1)
  end
end
