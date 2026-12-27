# frozen_string_literal: true

# Where ONE coverage report's counts sit, rolled up by code AREA — the immediate parent
# directory of each counted SOURCE file — together with the figure the surface listing it has
# to state: how many areas the report touched in total, beside the capped list it serves.
#
# The coverage analogue of `SpecDirectoryDurations`, and deliberately its own object rather
# than a variant of it. That rollup answers "which TEST areas cost the most wall clock" over
# `spec_observations` rows naming TEST files; this one answers "which SOURCE areas hold the
# most uncovered code" over `coverage_file_totals` rows naming SOURCE files. The populations
# never match (a report is keyed by what CI instrumented, a run's rows by what ran as a test),
# so nothing here joins them and no constant of theirs is imported — `directory_totals_in`
# states what is shared and what is not. The ranking quantity differs too, and with it every
# NULL question the duration rollups argue: coverage operands are `NOT NULL` integers, so an
# area is never ranked on a figure it did not report, and the branch pair is the one nullable
# column pair here (the rule is `SUM`'s, stated on the query).
#
# == Operands, and nothing derived from them
#
# Same rule as the duration rollups, for the same reason: a coverage RATE is a claim about the
# code a reader would have to trust this platform to have measured, and SpecGuard never
# measures — CI does, and this object stores and ranks what it sent. Every figure here is an
# operand (`lines_relevant` beside `lines_covered`, the branch pair beside them), the ranking
# key is the subtraction the query makes, and there is no percentage, no rate and no verdict
# anywhere on this object — no `#poorly_covered?` to be tempted by.
#
# == Why the count rides the list
#
# `SpecDirectoryDurations#directory_count`'s argument, unchanged by the grain: the list is
# capped, so its own length answers "how many areas am I looking at" and nothing else. A
# truncated list silently wearing the shape of a complete one is the reading this figure
# exists to refuse — `directory_count` is counted in the same pass as the sums (the query's
# `COUNT(*) OVER ()`), so it cannot describe a different row set from the one listed.
class CoverageDirectoryTotals
  # The cap the unasked surface applies. Its own constant rather than a reuse of
  # `SpecObservation::HEAVIEST_DIRECTORIES_LIMIT`: that constant states how many TEST areas a
  # duration panel shows, this one how many SOURCE areas a coverage rollup lists — the same
  # number today for the same reason (ten rows is a page a reader can hold), not because one
  # is derived from the other. A client widens the ask through `?limit=` (clamped by
  # `RequestedLimitParam`), and the APPLIED figure is what the API publishes beside the rows.
  DEFAULT_LIMIT = 10

  # Where `COUNT(*) OVER ()` sits in one tuple of
  # `CoverageFileTotal.directory_totals_in`. Named here, beside the only read of it, so the
  # tuple shape is a stated contract between the two objects rather than a positional habit —
  # the same discipline `SpecDirectoryDurations::DIRECTORY_COUNT_INDEX` keeps for its own read.
  DIRECTORY_COUNT_INDEX = 6

  def self.for(coverage_report, limit: DEFAULT_LIMIT)
    tuples = CoverageFileTotal.directory_totals_in(coverage_report, limit: limit)
    rows = tuples.map do |path, files, lines_relevant, lines_covered, branches_total, branches_covered, _|
      Row.new(path: path, files: files.to_i, lines_relevant: lines_relevant.to_i,
              lines_covered: lines_covered.to_i, branches_total: branches_total,
              branches_covered: branches_covered)
    end

    # Off any row, because the window carries the same count on all of them; `to_i` on the nil
    # of an empty read, where "no directories" is the honest count.
    #
    # BY INDEX, not by `.last` — `SpecDirectoryDurations.for`'s note carries over verbatim, and
    # for the same reason: reading the end of the tuple was correct only for as long as the
    # window function happened to be the last expression plucked, and `fetch` is what makes the
    # next column added to this read fail here loudly instead of silently wearing this count.
    new(rows: rows, directory_count: tuples.first&.fetch(DIRECTORY_COUNT_INDEX).to_i)
  end

  def initialize(rows:, directory_count:)
    @rows = rows
    @directory_count = directory_count
  end

  # The rollup, most uncovered first. Never longer than the limit it was built with.
  attr_reader :rows

  # How many directories the report touched IN TOTAL — the denominator `rows.size` is not.
  # Counted in the same pass as the sums, so it cannot describe a different row set from the
  # one listed.
  attr_reader :directory_count

  # There are areas this report touched that the list does not show. The state the surface has
  # to SAY rather than leave a reader to infer from a list whose length happens to equal a
  # limit it cannot see.
  def truncated? = directory_count > rows.size

  # One code area's share of one report's counts, as operands: how many of the report's files
  # sit there, their line operands, and their branch pair — `nil` on both when NO file of the
  # area reported branches, the same rule `CoverageReport#totals` states one grain up, with a
  # file that measured branches and found none contributing a real 0 beside files that sent
  # nothing.
  Row = Struct.new(:path, :files, :lines_relevant, :lines_covered,
                   :branches_total, :branches_covered, keyword_init: true)
end
