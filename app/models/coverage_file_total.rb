# frozen_string_literal: true
#
# One SOURCE file's derived coverage counts, as one `POST /api/v1/coverage` delivery counted it
# (SPGD-2152). The row is four integers beside a path — the payload's per-file `lines` and
# `branches` arrays are collapsed at the door by `CoverageIngest::Payload` and never stored:
#
#   * `lines_relevant`  — entries of the file's `lines` array that are not null
#   * `lines_covered`   — entries greater than zero
#   * `branches_total`  — entries of the file's `branches` array, or NULL when the file carried
#                         no `branches` key at all
#   * `branches_covered`— entries whose `coverage` is greater than zero, or NULL on the same rule
#
# NULL on the branch pair means "this file reported no branch data" — a different fact from
# zero, which is why the columns are nullable and why nothing here defaults them.
#
# The path is REPO-RELATIVE by contract (absolute paths and `..` segments are refused at the
# door) and unique within its report — duplicates after normalisation are refused, which is
# what makes `(coverage_report_id, source_path)` hold without a validation on this model:
# `CoverageIngest::ReportRecorder` writes these rows with `insert_all!` (they are already validated),
# so the uniqueness this table promises is the validator's, backed by the unique index.
#
# Lifetime: no independent one. The FK to `coverage_reports` is `ON DELETE CASCADE`, so every
# removal of the report — a redelivery's replace, a run deleted through the run-removal paths,
# a repository destroy — takes the row without an FK failure, whether the parent's delete was
# issued by Rails' `dependent:` machinery or by a raw statement.
class CoverageFileTotal < ApplicationRecord
  belongs_to :coverage_report
  belongs_to :repository

  # What a DIRECTORY is for SOURCE paths — the immediate parent directory of `source_path`,
  # with a file at the repository root belonging to `"."`. The same greedy-capture/coalesce
  # idiom `SpecObservation::DIRECTORY_EXPRESSION` spells for TEST paths, and deliberately a
  # SECOND DEFINITION rather than a reuse of it: that constant is hardwired to
  # `spec_file_path` — a column of TEST files — and the two populations never match
  # (`CoverageReport`'s class comment carries the argument), so importing it would group this
  # table's SOURCE paths by a column they do not carry. What the two must share is the DEFINITION
  # of a directory, not the column it is cut from, and the idiom is short enough that two
  # spelled-out copies one constant apart are cheaper than a parameterised helper both files
  # would have to name.
  DIRECTORY_EXPRESSION = "COALESCE(substring(source_path from '^(.*)/[^/]*$'), '.')"

  # One report's counts, rolled up by code area — the read behind `CoverageDirectoryTotals.for`,
  # the same division of labour `SpecObservation.directory_durations_in` and its presenter keep:
  # the query on the model that owns the table, the shape on the presenter the panel and the API
  # both consume.
  #
  # ONE STATEMENT, CONSTANT IN THE REPORT'S SIZE — one aggregate `GROUP BY`, capped, no second
  # pass and no per-row reads. `where(coverage_report_id:)` is served by the unique
  # `(coverage_report_id, source_path)` index, which is every access path this read needs: it
  # narrows on a COLUMN and groups on an EXPRESSION, and only the first decides the plan.
  #
  # The ranking quantity is the UNCOVERED lines — `SUM(lines_relevant) - SUM(lines_covered)` —
  # descending, path ascending as the tie-break; both operands are `NOT NULL` columns, so there
  # is no NULLS-first question to argue the way the duration rollups have to.
  #
  # The branch pair rides plain `SUM`, and that IS the null rule rather than an accident of SQL:
  # `SUM` skips NULLs and answers NULL over a group whose every row is NULL, which is exactly
  # `CoverageReport#totals`' rule one grain down — a file that measured branches and found none
  # contributes a real 0 (`branches_total: 0` is a measured zero), a file that sent no `branches`
  # key contributes nothing, and a directory none of whose files reported reads NULL, never a
  # zero that would assert "no branches covered anywhere in this area".
  #
  # `COUNT(*) OVER ()` is evaluated after `GROUP BY` and before `LIMIT`, so the area count comes
  # back on every tuple of the same pass `CoverageDirectoryTotals` cuts from — `directory_count`
  # cannot describe a different row set from the one it is served beside, which is the whole
  # reason the count is a window function here and not a second query.
  #
  # @return [Array<Array>] one tuple per area, in ranking order: the directory path, its file
  #   count, its four summed operands, and the pre-LIMIT area count at
  #   {CoverageDirectoryTotals::DIRECTORY_COUNT_INDEX}.
  def self.directory_totals_in(coverage_report, limit:)
    where(coverage_report_id: coverage_report.id)
      .group(Arel.sql(DIRECTORY_EXPRESSION))
      .order(Arel.sql("(SUM(lines_relevant) - SUM(lines_covered)) DESC"),
             Arel.sql("#{DIRECTORY_EXPRESSION} ASC"))
      .limit(limit)
      .pluck(Arel.sql(DIRECTORY_EXPRESSION), Arel.sql("COUNT(*)"),
             Arel.sql("SUM(lines_relevant)"), Arel.sql("SUM(lines_covered)"),
             Arel.sql("SUM(branches_total)"), Arel.sql("SUM(branches_covered)"),
             Arel.sql("COUNT(*) OVER ()"))
  end

  # One report's SOURCE files, least covered first — the read behind `CoverageFileTotals.for`,
  # the per-file grain of `directory_totals_in` and under the same division of labour: the query
  # here, the shape on the presenter.
  #
  # ONE STATEMENT, CONSTANT IN THE REPORT'S SIZE — no grouping, capped, no second pass and no
  # per-row reads. `where(coverage_report_id:)` is served by the unique
  # `(coverage_report_id, source_path)` index. The ranking quantity is the file's UNCOVERED
  # lines, `lines_relevant - lines_covered`, descending, path ascending as the tie-break; both
  # operands are `NOT NULL`, so there is no NULLS-first question.
  #
  # The branch pair is plucked as stored: NULL when the file sent no `branches` key, a real 0
  # when it measured branches and found none. Nothing here coalesces it.
  #
  # `COUNT(*) OVER ()` is evaluated before `LIMIT`, so the file count rides every tuple of the
  # same pass the rows are cut from and cannot describe a different row set from the one listed.
  #
  # @return [Array<Array>] one tuple per file, in ranking order: the path, its four operands,
  #   and the pre-LIMIT file count at {CoverageFileTotals::FILE_COUNT_INDEX}.
  def self.file_totals_in(coverage_report, limit:)
    where(coverage_report_id: coverage_report.id)
      .order(Arel.sql("(lines_relevant - lines_covered) DESC"), :source_path)
      .limit(limit)
      .pluck(:source_path, :lines_relevant, :lines_covered, :branches_total, :branches_covered,
             Arel.sql("COUNT(*) OVER ()"))
  end
end
