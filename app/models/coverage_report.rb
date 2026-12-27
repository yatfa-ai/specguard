# frozen_string_literal: true
#
# One CI-produced line/branch coverage report (SPGD-2152) as it was stored: the header naming
# the ALREADY-INGESTED `TestRun` it attaches to, the commit it claims, and when it arrived.
# The per-source-file counts live in {CoverageFileTotal}, one row per file the report counted.
#
# == What this model is NOT
#
# It is not a measurement SpecGuard made. SpecGuard never runs, parses source for, or
# instruments coverage — the row exists because CI measured a run this platform already holds
# and POSTed the result to `POST /api/v1/coverage`. It is also not keyed to anything in
# `spec_observations`: those rows name TEST files, these name SOURCE files, and the two
# populations never match, so nothing here joins them — and nothing downstream does either: the
# per-directory rollup the read side gained (SPGD-2159) reads these rows alone, and any design
# that joins them across the two tables remains a later slice's business.
#
# == One report per run, replaced on redelivery
#
# The unique `test_run_id` index is the contract: a run's coverage report is a state, and
# `CoverageIngest::ReportRecorder` replaces it — delete the old row, insert the new one, one
# transaction — so redelivery converges rather than accumulates. The file rows are swept by the
# database (`on_delete: :cascade` on their FK), which is what lets both the redelivery replace
# and every run/repository deletion stay a bounded number of statements.
#
# `received_at` is the newest delivery's instant (the replace re-writes it), never a
# first-received stamp.
class CoverageReport < ApplicationRecord
  belongs_to :test_run
  belongs_to :repository

  has_many :coverage_file_totals, dependent: :delete_all

  validates :commit_sha, presence: true

  # Per-run aggregate of the file rows, for readers that want one report's totals without
  # walking rows themselves: a SUM over the files, with the branch pair NULL when NO file
  # carried branch data — "no branches reported anywhere in this report" is a different fact
  # from "zero branches covered", and collapsing the two would fabricate a zero. Files that
  # reported branches contribute to the sums even when neighbours did not, and the filter is
  # NIL-ness rather than truthiness: a file that measured branch coverage and found none
  # reports `branches_total: 0`, which is a measured zero and contributes a real 0 — only a
  # NULL (the file sent no `branches` key at all) means not reported.
  #
  # The `202` response of the upload endpoint renders this same aggregation over the rows it
  # just wrote, so a reader cannot catch the response disagreeing with storage.
  #
  # @param file_totals [Enumerable<CoverageFileTotal>] the rows to aggregate — the
  #   association by default, or a preloaded collection a caller hands in.
  def totals(file_totals = coverage_file_totals)
    branch_rows = file_totals.reject { |row| row.branches_total.nil? }

    {
      files: file_totals.size,
      lines_relevant: file_totals.sum(&:lines_relevant),
      lines_covered: file_totals.sum(&:lines_covered),
      branches_total: branch_rows.empty? ? nil : branch_rows.sum(&:branches_total),
      branches_covered: branch_rows.empty? ? nil : branch_rows.sum(&:branches_covered)
    }
  end
end
