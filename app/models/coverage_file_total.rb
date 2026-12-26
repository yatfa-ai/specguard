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
end
