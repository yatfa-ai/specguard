# frozen_string_literal: true

# How the run's STORED COVERAGE TOTALS moved between the latest run and the previous run ON THE SAME
# BRANCH — per operand (`files`, `lines_relevant`, `lines_covered`, `branches_total`,
# `branches_covered`): the figure then, the figure now, and the signed movement between them.
#
# `TestRun#coverage_totals` answers "what did CI report for THIS run" and `history[].coverage` serves
# it as a series, but a client that wants "did my last push move coverage?" had to difference two
# rows itself and rediscover that the two reports may not describe the same source set. This is the
# "versus the previous run" companion every other headline figure already has (see {LayerRunGrowth}),
# view-free, so `GET /api/v1/repository`'s `coverage_run_growth` reads ONE object.
#
# == It subtracts operands; it states no verdict
#
# No percentage and no good/bad reading: a report over more files can lower a ratio while covering
# more lines, and which of those is "better" is the reader's call. {#same_source_set?} discloses the
# one fact that decides whether the subtraction means anything — whether both reports measured the
# same files and the same number of relevant lines.
#
# == The gate is the reports themselves
#
# Only `coverage_totals` of each run is read. `suite_size_measured?` and `assembled_like?` are
# shard-assembly predicates about how a suite's size was reported and have nothing to say about a
# coverage report, so they are deliberately NOT consulted. A run with no report has `coverage_totals`
# nil — never a fallback to an older run's report — and differencing against it would render the
# whole report as appearing from nothing, so each missing side is its own state.
#
# The branch pair is `nil` — not 0 — in a row's `change` unless BOTH sides measured branches: "no
# file of this report carried branch data" is a different fact from "zero branches covered", and a
# subtraction across that boundary would fabricate a movement. Both sides are still served.
#
# The caller guards the nil previous run, as {LayerRunGrowth}'s does — this object has no "no
# previous run" state of its own.
class CoverageRunGrowth
  STATES = %i[latest_unreported previous_unreported neither_reported comparable].freeze

  OPERANDS = %i[files lines_relevant lines_covered branches_total branches_covered].freeze

  BRANCH_OPERANDS = %i[branches_total branches_covered].freeze

  def self.for(test_run, previous_test_run)
    latest = test_run.coverage_totals
    previous = previous_test_run.coverage_totals
    return new(state: :neither_reported) if latest.nil? && previous.nil?
    return new(state: :previous_unreported) if previous.nil?
    return new(state: :latest_unreported) if latest.nil?

    branches_measured = BRANCH_OPERANDS.all? { |key| !latest[key].nil? && !previous[key].nil? }
    rows = OPERANDS.index_with do |operand|
      Row.new(operand: operand, baseline: previous[operand], anchor: latest[operand],
              measured: BRANCH_OPERANDS.exclude?(operand) || branches_measured)
    end

    new(state: :comparable, rows: rows,
        same_source_set: latest[:files] == previous[:files] && latest[:lines_relevant] == previous[:lines_relevant])
  end

  def initialize(state:, rows: {}, same_source_set: nil)
    @state = state
    @rows = rows
    @same_source_set = same_source_set
  end

  # `comparable` or one of the not-comparable states — different facts about the two runs, so the
  # one that applies is named rather than collapsed into "cannot compare".
  attr_reader :state

  # `{files: Row, … branches_covered: Row}` in {OPERANDS} order; empty in every non-comparable state.
  attr_reader :rows

  def comparable? = state == :comparable

  # `files` AND `lines_relevant` equal on both sides; `nil` (not false) when not comparable.
  def same_source_set? = @same_source_set

  Row = Struct.new(:operand, :baseline, :anchor, :measured, keyword_init: true) do
    # Signed, anchor − baseline. `nil` for the branch pair unless both sides measured branches.
    def change = measured ? anchor - baseline : nil

    # `change` as the page words it: `±0` for a measured zero ("compared, and it did not move" — `+0`
    # would claim a direction), a true minus (U+2212) and a plus otherwise, the spelling
    # {LayerRunGrowth::Row#change_label} uses. `nil` — never "±0" — when the movement is unmeasured.
    def change_label
      return nil if change.nil?
      return "±0" if change.zero?

      "#{change.negative? ? "−" : "+"}#{ActiveSupport::NumberHelper.number_to_delimited(change.abs)}"
    end
  end
end
