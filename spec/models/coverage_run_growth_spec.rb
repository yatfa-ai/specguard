# frozen_string_literal: true

require "rails_helper"

# `CoverageRunGrowth` — how the run's stored coverage totals moved against the previous run on the
# branch. Reports are written through `CoverageIngest::ReportRecorder` directly, on the rule
# `coverage_report_totals_for_spec.rb` states: this file tests the comparison over counts in their
# stored shape.
RSpec.describe CoverageRunGrowth do
  let(:repository) { create_repository }
  let(:previous_run) { create_test_run(repository: repository, commit_sha: "prevcov00001", created_at: 2.hours.ago) }
  let(:latest_run) { create_test_run(repository: repository, commit_sha: "latecov00001", created_at: 1.hour.ago) }

  def report(run, files)
    CoverageIngest::ReportRecorder.record(run, files, commit_sha: run.commit_sha, received_at: run.created_at)
  end

  def file(path, relevant, covered, branches_total: nil, branches_covered: nil)
    { source_path: path, lines_relevant: relevant, lines_covered: covered,
      branches_total: branches_total, branches_covered: branches_covered }
  end

  def growth = described_class.for(latest_run.reload, previous_run.reload)

  describe "states" do
    # @intent: { entity: "CoverageRunGrowth", action: "state a missing previous report", behavior: "a previous run with no report and a latest run with one is previous_unreported with no rows", layer: "unit" }
    it "is previous_unreported when only the latest run has a report" do
      report(latest_run, [file("a.rb", 4, 2)])

      expect(growth).to have_attributes(state: :previous_unreported, rows: {}, same_source_set?: nil)
      expect(growth).not_to be_comparable
    end

    # @intent: { entity: "CoverageRunGrowth", action: "state a missing latest report", behavior: "a latest run with no report and a previous run with one is latest_unreported with no rows", layer: "unit" }
    it "is latest_unreported when only the previous run has a report" do
      report(previous_run, [file("a.rb", 4, 2)])

      expect(growth).to have_attributes(state: :latest_unreported, rows: {})
    end

    # @intent: { entity: "CoverageRunGrowth", action: "state two missing reports", behavior: "two runs with no report are neither_reported", layer: "unit" }
    it "is neither_reported when neither run has a report" do
      expect(growth).to have_attributes(state: :neither_reported, rows: {})
    end

    # @intent: { entity: "CoverageRunGrowth", action: "ignore shard-assembly predicates", behavior: "runs that reported no tests still compare when both carry a report", layer: "unit" }
    it "does not consult the suite-size gate" do
      [previous_run, latest_run].each { |run| run.update!(total_specs_count: 0) }
      report(previous_run, [file("a.rb", 4, 2)])
      report(latest_run, [file("a.rb", 4, 3)])

      expect(growth.state).to eq(:comparable)
    end
  end

  describe "a comparable pair" do
    # @intent: { entity: "CoverageRunGrowth", action: "subtract operands", behavior: "each operand is baseline, anchor and anchor minus baseline in operand order, a decrease is negative and an unmoved operand is a measured zero", layer: "unit" }
    it "serves baseline, anchor and signed change per operand" do
      report(previous_run, [file("a.rb", 10, 5, branches_total: 4, branches_covered: 1), file("b.rb", 6, 6)])
      report(latest_run, [file("a.rb", 10, 9, branches_total: 4, branches_covered: 0), file("b.rb", 6, 6)])

      rows = growth.rows
      expect(rows.keys).to eq(%i[files lines_relevant lines_covered branches_total branches_covered])
      expect(rows[:files]).to have_attributes(baseline: 2, anchor: 2, change: 0)
      expect(rows[:lines_covered]).to have_attributes(baseline: 11, anchor: 15, change: 4)
      expect(rows[:branches_covered]).to have_attributes(baseline: 1, anchor: 0, change: -1)
      expect(growth).to be_comparable
    end

    # @intent: { entity: "CoverageRunGrowth", action: "refuse a branch delta across unmeasured branches", behavior: "when one side reported no branch data the branch pair change is nil, both sides are still served and the line operands still compare", layer: "unit" }
    it "has a nil branch change, not 0, unless both sides measured branches" do
      report(previous_run, [file("a.rb", 10, 5)])
      report(latest_run, [file("a.rb", 10, 8, branches_total: 4, branches_covered: 2)])

      rows = growth.rows
      expect(rows[:branches_total]).to have_attributes(baseline: nil, anchor: 4, change: nil)
      expect(rows[:branches_covered]).to have_attributes(baseline: nil, anchor: 2, change: nil)
      expect(rows[:lines_covered].change).to eq(3)
    end

    # @intent: { entity: "CoverageRunGrowth", action: "keep a measured zero", behavior: "two sides that both measured branches and found none serve change 0 rather than nil", layer: "unit" }
    it "serves a measured zero when both sides measured zero branches" do
      report(previous_run, [file("a.rb", 2, 1, branches_total: 0, branches_covered: 0)])
      report(latest_run, [file("a.rb", 2, 1, branches_total: 0, branches_covered: 0)])

      expect(growth.rows[:branches_total].change).to eq(0)
    end

    # @intent: { entity: "CoverageRunGrowth", action: "disclose the source set", behavior: "same_source_set is true only when files and lines_relevant are equal on both sides", layer: "unit" }
    it "discloses whether both reports measured the same source set" do
      report(previous_run, [file("a.rb", 10, 5)])
      report(latest_run, [file("a.rb", 10, 9)])
      expect(growth.same_source_set?).to be(true)

      CoverageReport.find_by!(test_run: latest_run).destroy!
      report(latest_run, [file("a.rb", 10, 9), file("b.rb", 3, 3)])
      expect(growth.same_source_set?).to be(false)
    end

    # @intent: { entity: "CoverageRunGrowth", action: "disclose the source set", behavior: "an equal file count with different lines_relevant is not the same source set while the state stays comparable", layer: "unit" }
    it "is not the same source set when the file count is equal but lines_relevant differs" do
      report(previous_run, [file("a.rb", 10, 5)])
      report(latest_run, [file("a.rb", 12, 5)])

      expect(growth.state).to eq(:comparable)
      expect(growth.same_source_set?).to be(false)
    end
  end

  describe "Row#change_label" do
    # @intent: { entity: "CoverageRunGrowth::Row", action: "word a signed change", behavior: "a rise reads +N, a fall reads with a true minus, a measured zero reads ±0 and an unmeasured branch pair reads nil", layer: "unit" }
    it "spells the movement the way LayerRunGrowth does and never words an unmeasured one" do
      report(previous_run, [file("a.rb", 100, 50), file("b.rb", 10, 9)])
      report(latest_run, [file("a.rb", 100, 50), file("b.rb", 10, 4)])
      rows = growth.rows

      expect(rows[:lines_relevant].change_label).to eq("±0")
      expect(rows[:lines_covered].change_label).to eq("−5")
      expect(rows[:branches_covered].change).to be_nil
      expect(rows[:branches_covered].change_label).to be_nil

      CoverageReport.find_by!(test_run: latest_run).destroy!
      report(latest_run, [file("a.rb", 2100, 50), file("b.rb", 10, 9)])
      expect(growth.rows[:lines_relevant].change_label).to eq("+2,000")
    end
  end

  describe "reads" do
    # @intent: { entity: "CoverageRunGrowth", action: "read only the two reports", behavior: "building the comparison issues exactly one report lookup per run", layer: "unit" }
    it "reads each run's totals once" do
      report(previous_run, [file("a.rb", 10, 5)])
      report(latest_run, [file("a.rb", 10, 9)])
      latest = TestRun.find(latest_run.id)
      previous = TestRun.find(previous_run.id)

      expect(queries_against("coverage_reports") { described_class.for(latest, previous) }.size).to eq(2)
    end
  end
end
