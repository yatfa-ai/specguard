# frozen_string_literal: true

require "rails_helper"

# `CoverageReport.totals_for` — the history window's grouped coverage read: one LEFT JOIN and
# one GROUP BY answering many runs' report totals, keyed by run id, so a window of history rows
# pays one statement instead of one lookup plus one aggregation per row.
#
# What is this file's to pin is the CONTRACT with `CoverageReport#totals` (the aggregation the
# upload's `202` renders), not either caller's shape (the history row is
# `spec/requests/api/v1/repository_history_coverage_spec.rb`'s, the single-run block is
# `spec/models/run_coverage_spec.rb`'s):
#
#   * the grouped figures EQUAL `#totals` over the same report, on every operand, including
#     the two NULL rules — the branch pair null when no file carried branch data, the line
#     operands a measured zero on the empty report;
#   * the header columns ride the same statement (`commit_sha` is what the report CLAIMED,
#     `received_at` the newest delivery's instant);
#   * a run with no report is ABSENT (nil for the caller, never a zeroed block);
#   * redelivery replaces — the newest delivery's figures, never an accumulation;
#   * another repository's reports never appear;
#   * ONE statement for a window of one and of ten.
#
# Reports are written through `CoverageIngest::ReportRecorder` directly, on the rule every
# sibling model spec on a recorder-backed table states: the counts' derivation is slice 1's
# contract, and this file tests the read over counts handed to the recorder in their stored
# shape.
RSpec.describe CoverageReport do
  let(:repository) { create_repository }

  def report_for(run, files, commit_sha: run.commit_sha, received_at: nil)
    CoverageIngest::ReportRecorder.record(
      run, files, commit_sha: commit_sha,
                  received_at: received_at || (run.created_at || Time.current)
    )
  end

  def file(path, lines_relevant:, lines_covered:, branches_total: nil, branches_covered: nil)
    { source_path: path, lines_relevant: lines_relevant, lines_covered: lines_covered,
      branches_total: branches_total, branches_covered: branches_covered }
  end

  describe "empty ids" do
    # @intent: { entity: "CoverageReport.totals_for", action: "pay nothing on an empty ask", behavior: "empty ids answer an empty hash with no query issued", layer: "unit" }
    it "answers {} with no query" do
      queries = count_queries { expect(described_class.totals_for([])).to eq({}) }

      expect(queries).to eq(0)
    end
  end

  describe "a run with a report" do
    let(:run) { create_test_run(repository: repository, commit_sha: "feedfacecafebabe") }
    let(:received_at) { Time.zone.parse("2026-12-27 01:02:03 UTC") }

    before do
      report_for(run,
                 [file("a/b/x.rb", lines_relevant: 4, lines_covered: 1,
                       branches_total: 2, branches_covered: 1),
                  file("a/z.rb", lines_relevant: 2, lines_covered: 2)])
    end

    # THE contract pin: the grouped operands are `CoverageReport#totals` over the same report,
    # so the history series and the single-run block can never disagree about what a report's
    # totals are. Computed here against the MODEL's own aggregation, not a hand-typed literal
    # beside it.
    # @intent: { entity: "CoverageReport.totals_for", action: "equal the per-report aggregation", behavior: "the grouped entry equals CoverageReport#totals over the same report on every operand, including a null branch pair over branch-less files", layer: "unit" }
    it "equals CoverageReport#totals over the same report" do
      totals = described_class.totals_for([run.id]).fetch(run.id)

      expect(totals.except(:commit_sha, :received_at)).to eq(run.coverage_reports.first.totals)
      # The fixture itself carries branch data, so this pin exercises the SUMMED pair, not the
      # null rule — the null rule is its own example below.
      expect(totals[:branches_total]).to eq(2)
    end

    # @intent: { entity: "CoverageReport.totals_for", action: "serve the provenance pair", behavior: "commit_sha is the report's claim and received_at is the newest delivery's instant, read off the same grouped statement", layer: "unit" }
    it "serves the report's claimed commit and delivery instant" do
      report = report_for(run, [file("x.rb", lines_relevant: 1, lines_covered: 0)],
                          commit_sha: "claimed0deadbee", received_at: received_at)

      totals = described_class.totals_for([run.id]).fetch(run.id)

      expect(totals[:commit_sha]).to eq("claimed0deadbee")
      expect(totals[:commit_sha]).to eq(report.reload.commit_sha)
      expect(totals[:received_at]).to eq(received_at)
    end

    describe "the branch pair" do
      # The null rule at window grain: no file carried branch data, so the pair is NULL —
      # "no branches reported anywhere in this report", never a zero that would assert
      # "zero branches covered".
      # @intent: { entity: "CoverageReport.totals_for", action: "keep an unreported branch pair null", behavior: "a report whose files sent no branch data serves a null pair, matching CoverageReport#totals", layer: "unit" }
      it "serves null when no file carried branch data" do
        report_for(run, [file("a.rb", lines_relevant: 2, lines_covered: 1),
                         file("b.rb", lines_relevant: 3, lines_covered: 0)])

        totals = described_class.totals_for([run.id]).fetch(run.id)

        expect(totals[:branches_total]).to be_nil
        expect(totals[:branches_covered]).to be_nil
        expect(totals[:branches_total]).to eq(run.coverage_reports.first.totals[:branches_total])
      end

      # The measured-zero rule: a file that measured branches and found none (stored 0/0)
      # contributes a real 0 while silent neighbours contribute nothing.
      # @intent: { entity: "CoverageReport.totals_for", action: "count a measured zero branch pair", behavior: "a file with stored zero branch counts makes the pair zero while branch-less neighbours contribute nothing", layer: "unit" }
      it "serves a measured zero when a file measured branches and found none" do
        report_for(run, [file("a.rb", lines_relevant: 1, lines_covered: 1),
                         file("b.rb", lines_relevant: 1, lines_covered: 0,
                              branches_total: 0, branches_covered: 0)])

        totals = described_class.totals_for([run.id]).fetch(run.id)

        expect(totals[:branches_total]).to eq(0)
        expect(totals[:branches_covered]).to eq(0)
        expect(totals[:branches_total]).to eq(run.coverage_reports.first.totals[:branches_total])
      end

      # Mixed reporting: the pair sums over the files that reported only, matching `#totals`.
      # @intent: { entity: "CoverageReport.totals_for", action: "sum only reporting files", behavior: "with branch data in some files only, the pair sums over the reporting files and matches CoverageReport#totals", layer: "unit" }
      it "sums the pair over reporting files only" do
        report_for(run, [file("a.rb", lines_relevant: 1, lines_covered: 0,
                              branches_total: 3, branches_covered: 1),
                         file("b.rb", lines_relevant: 1, lines_covered: 1),
                         file("c.rb", lines_relevant: 1, lines_covered: 1,
                              branches_total: 4, branches_covered: 2)])

        totals = described_class.totals_for([run.id]).fetch(run.id)

        expect(totals[:branches_total]).to eq(7)
        expect(totals[:branches_covered]).to eq(3)
        expect(totals.except(:commit_sha, :received_at))
          .to eq(run.coverage_reports.first.totals)
      end
    end

    describe "an empty report" do
      # `CoverageIngest::Payload` accepts `coverage: {}` — an honest empty report stores the
      # header and no file rows. The LEFT JOIN keeps the group: files 0, lines 0, pair null.
      # @intent: { entity: "CoverageReport.totals_for", action: "measure the empty report", behavior: "a report with no file rows serves files 0, zero line operands and a null branch pair, equal to CoverageReport#totals", layer: "unit" }
      it "serves a measured zero report with a null branch pair" do
        report_for(run, [])

        totals = described_class.totals_for([run.id]).fetch(run.id)

        expect(totals).to eq(commit_sha: "feedfacecafebabe", received_at: run.coverage_reports.first.received_at,
                             files: 0, lines_relevant: 0, lines_covered: 0,
                             branches_total: nil, branches_covered: nil)
        expect(totals.except(:commit_sha, :received_at))
          .to eq(run.coverage_reports.first.totals)
      end
    end
  end

  describe "a run with no report" do
    let(:run) { create_test_run(repository: repository) }

    # Absent means NIL for the caller — never a zeroed block that would assert CI measured
    # an empty codebase.
    # @intent: { entity: "CoverageReport.totals_for", action: "omit a report-less run", behavior: "a run with no report is absent from the result while a sibling run's entry stays present", layer: "unit" }
    it "is absent from the result" do
      sibling = create_test_run(repository: repository, commit_sha: "sibling00feed")
      report_for(sibling, [file("a.rb", lines_relevant: 1, lines_covered: 1)])

      totals = described_class.totals_for([run.id, sibling.id])

      expect(totals).not_to have_key(run.id)
      expect(totals.keys).to eq([sibling.id])
    end
  end

  describe "redelivery" do
    let(:run) { create_test_run(repository: repository) }

    # The replace contract read from the window side: the second delivery's figures are the
    # only figures — no accumulation of the two deliveries' counts.
    # @intent: { entity: "CoverageReport.totals_for", action: "serve the replacement report", behavior: "after a redelivery the entry carries the newest delivery's figures with none of the first delivery's rows left", layer: "unit" }
    it "carries the newest delivery's figures, never an accumulation" do
      report_for(run, [file("a/b/x.rb", lines_relevant: 4, lines_covered: 2)])
      second = report_for(run, [file("elsewhere/only.rb", lines_relevant: 1, lines_covered: 1)],
                          received_at: 5.minutes.from_now)

      totals = described_class.totals_for([run.id]).fetch(run.id)

      expect(totals).to eq(commit_sha: run.commit_sha, received_at: second.received_at,
                           files: 1, lines_relevant: 1, lines_covered: 1,
                           branches_total: nil, branches_covered: nil)
      expect(totals.except(:commit_sha, :received_at))
        .to eq(run.coverage_reports.first.totals)
    end
  end

  describe "another repository's reports" do
    let(:run) { create_test_run(repository: repository, commit_sha: "feedfacecafebabe") }

    # Scoped by the ids handed in, and those are already repository-scoped: a report names one
    # run through the unique test_run_id index, so a foreign report names none of them.
    # @intent: { entity: "CoverageReport.totals_for", action: "keep repositories apart", behavior: "another repository's report never appears, and each id in a shared ask carries its own run's figures", layer: "unit" }
    it "never appears, and each id carries its own run's figures" do
      other = create_repository(user: create_user(github_uid: "2002", github_handle: "octoother"),
                                github_full_name: "acme/elsewhere-service")
      other_run = create_test_run(repository: other, commit_sha: "otherfacecafebabe")
      report_for(run, [file("a.rb", lines_relevant: 5, lines_covered: 4)])
      report_for(other_run, [file("a.rb", lines_relevant: 9, lines_covered: 8)])

      only_own = described_class.totals_for([run.id])
      both = described_class.totals_for([run.id, other_run.id])

      expect(only_own.fetch(run.id)[:files]).to eq(1)
      expect(only_own.keys).to eq([run.id])
      expect(both.fetch(run.id)[:lines_relevant]).to eq(5)
      expect(both.fetch(other_run.id)[:lines_relevant]).to eq(9)
    end
  end

  describe "the statement count" do
    let(:run) { create_test_run(repository: repository) }

    before do
      report_for(run, [file("a.rb", lines_relevant: 1, lines_covered: 0)])
    end

    # The window's whole point: ONE grouped statement at one run and at ten, never one per row.
    # @intent: { entity: "CoverageReport.totals_for", action: "read one statement", behavior: "the grouped read issues exactly one statement for one id and for ten", layer: "unit" }
    it "issues exactly one statement, at one id and at ten" do
      one = count_queries { described_class.totals_for([run.id]) }
      expect(one).to eq(1)

      ten_ids = Array.new(9) { |i|
        r = create_test_run(repository: repository, commit_sha: "more#{i.to_s.rjust(10, '0')}")
        report_for(r, [file("a.rb", lines_relevant: 1, lines_covered: 0)])
        r.id
      }.prepend(run.id)
      ten = count_queries { described_class.totals_for(ten_ids) }

      expect(ten).to eq(1)
    end
  end
end
