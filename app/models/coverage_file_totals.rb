# frozen_string_literal: true

# Where ONE coverage report's uncovered code sits, file by file — the report's SOURCE files,
# least covered first, together with the figure the surface listing them has to state: how many
# files the report holds in total, beside the capped list it serves.
#
# The per-file grain of `CoverageDirectoryTotals`, and its sibling in every rule that object
# states: operands only (`lines_relevant` beside `lines_covered`, the branch pair beside them),
# no rate, no percentage and no verdict, because SpecGuard never measures coverage — CI does,
# and this object stores and ranks what it sent. The ranking key is the subtraction the query
# makes.
#
# The branch pair is `nil` for a file that sent no `branches` key and a real 0 for a file that
# measured branches and found none; nothing here coerces one into the other.
#
# The file count is counted in the same pass as the rows (the query's `COUNT(*) OVER ()`), so a
# truncated list never wears the shape of a complete one.
class CoverageFileTotals
  # The cap the unasked surface applies — its own constant rather than a reuse of
  # `CoverageDirectoryTotals::DEFAULT_LIMIT`: how many files a list shows and how many areas a
  # rollup shows are separate decisions that happen to agree. A client widens the ask through
  # `?limit=` (clamped by `RequestedLimitParam`), and the APPLIED figure is what the API
  # publishes beside the rows.
  DEFAULT_LIMIT = 10

  # Where `COUNT(*) OVER ()` sits in one tuple of `CoverageFileTotal.file_totals_in`, named
  # beside the only read of it so the tuple shape is a stated contract between the two objects.
  FILE_COUNT_INDEX = 5

  def self.for(coverage_report, limit: DEFAULT_LIMIT)
    tuples = CoverageFileTotal.file_totals_in(coverage_report, limit: limit)
    rows = tuples.map do |path, lines_relevant, lines_covered, branches_total, branches_covered, _|
      Row.new(path: path, lines_relevant: lines_relevant, lines_covered: lines_covered,
              branches_total: branches_total, branches_covered: branches_covered)
    end

    # Off any row, because the window carries the same count on all of them; `to_i` on the nil
    # of an empty read, where "no files" is the honest count. BY INDEX, so the next column added
    # to the read fails here loudly instead of silently wearing this count.
    new(rows: rows, file_count: tuples.first&.fetch(FILE_COUNT_INDEX).to_i)
  end

  def initialize(rows:, file_count:)
    @rows = rows
    @file_count = file_count
  end

  # The files, most uncovered first. Never longer than the limit it was built with.
  attr_reader :rows

  # How many files the report holds IN TOTAL — the denominator `rows.size` is not.
  attr_reader :file_count

  # There are files in this report that the list does not show.
  def truncated? = file_count > rows.size

  # One source file's stored operands. The branch pair is `nil` on both when the file reported
  # no branch data.
  Row = Struct.new(:path, :lines_relevant, :lines_covered, :branches_total, :branches_covered,
                   keyword_init: true)
end
