# frozen_string_literal: true

# THE STORED COVERAGE REPORT (SPGD-2152) — what a `POST /api/v1/coverage` delivery lands in,
# split into the two grains the payload itself has: one header row per report (the run it
# attaches to, and when it arrived) and one row per SOURCE file it counted.
#
# ## The grain is the SOURCE file, and that is the whole premise
#
# `spec_observations.spec_file_path` holds TEST files (`spec/models/user_spec.rb`); a coverage
# report is keyed by SOURCE files (`app/models/user.rb`). The two never match, so nothing here
# joins them and nothing here may pretend otherwise — these rows are stored keyed by
# repo-relative source path only, and every rollup, panel and API key that reads them later is a
# separate slice's business. SpecGuard never runs, parses source for, or instruments coverage;
# it stores what CI measured.
#
# ## Derived counts, not per-line arrays
#
# `lines_relevant` / `lines_covered` / `branches_total` / `branches_covered` are computed by
# `CoverageIngest::Payload` at the door (`lines_relevant` = non-null entries, `lines_covered` = entries
# > 0; branch columns are NULL when the file carried no `branches` key — NULL, never 0, because
# "this file reported no branch data" is a different fact from "it reported zero branches").
# Storing the counts rather than the `lines`/`branches` arrays keeps a row flat and small: a
# 2,000-line file is four integers, not a 2,000-element array per run.
#
# ## Replace-on-redelivery, and the index that carries it
#
# A run's coverage report is a STATE, not a log: re-delivering the report for the same run
# replaces the previous one, idempotently, in one transaction (`CoverageIngest::ReportRecorder`). The
# unique index on `test_run_id` is what makes that a conflict target rather than an
# accumulation, and it is one-per-run by construction — a report attaches to an ALREADY-INGESTED
# `TestRun` and nothing creates a run from a coverage upload.
#
# ## No timestamps, deliberately
#
# `received_at` on the header is the report's freshness, and the file rows share it through
# their report. There is no per-row lifecycle to record beyond that — these rows are written
# once on delivery, replaced whole on redelivery (delete + insert, so `received_at` is always
# the newest delivery's), and deleted with what they belong to. `ingest_rejections` is the
# same-shaped precedent.
#
# ## Retention, and what this migration deliberately does NOT add
#
# The floor is the cascade: `coverage_file_totals.coverage_report_id` carries
# `on_delete: :cascade` at the database, so ANY removal of a report — the redelivery replace,
# a run deleted through `remove_repository_run` (`TestRun#destroy!`), or a repository destroy —
# takes its file rows with it without an FK failure, whether the delete was issued by Rails'
# `dependent:` machinery or not. On top of that, `TestRun` and `Repository` declare
# `has_many :coverage_reports, dependent: :delete_all` so the parent's own delete is one
# statement per run (one per repository), not one per report.
#
# The `Ingest::ObservationPruner`-style per-branch window is NOT wired here, on purpose:
# coverage rows are one-per-run and replaced (never accumulated), so their growth tracks
# `test_runs` — which are themselves never pruned for age in this codebase — plus one row per
# source file per run. A branch-window prune for coverage is a decision about WHICH windows the
# coverage readers will want, and the first reader is a later (surfaces) slice; deferring it
# there keeps this slice free of a retention policy nobody can yet state. The cascade above is
# what bounds correctness (no orphans, no FK failures) rather than size.
class CreateCoverageReports < ActiveRecord::Migration[8.1]
  def change
    create_table :coverage_reports do |t|
      # The run this report belongs to. Unique — the replace-on-redelivery key, and the
      # one-report-per-run invariant in one index. The run is looked up, never fabricated: the
      # endpoint refuses a report whose run has not been ingested yet.
      t.references :test_run, null: false, foreign_key: true, index: { unique: true }

      # Denormalised from the run, exactly as `spec_observations.repository_id` is: every
      # repository-scoped statement (the cascade on repository destroy, any future retention
      # reader) answers from this column without joining through `test_runs`.
      t.references :repository, null: false, foreign_key: true

      # The commit the report CLAIMS — the same `commit_sha` the payload carried. When the run
      # was resolved by `ci_run_id` this is provenance rather than identity (the run's own
      # `commit_sha` governs); it is recorded because a report whose sha disagrees with its run
      # is a fact a reader may want to see, not one to paper over.
      t.string :commit_sha, null: false

      # When this delivery arrived. Replaced on every redelivery, so it is always the newest
      # delivery's instant — never a first-received stamp.
      t.datetime :received_at, null: false
    end

    create_table :coverage_file_totals do |t|
      # The report this row belongs to. `on_delete: :cascade` at the database — see the header:
      # the file rows have no life beyond their report's, and every delete path that removes a
      # report (Rails `dependent:` or not) must take them along without an FK failure.
      t.references :coverage_report, null: false, foreign_key: { on_delete: :cascade }

      # Same denormalisation as the header's, for the same reason.
      t.references :repository, null: false, foreign_key: true

      # The repo-relative SOURCE path, exactly as the payload normalised it — never absolute,
      # never containing a `..` segment, unique within one report (duplicates after
      # normalisation are refused at the door, which is what makes `(coverage_report_id,
      # source_path)` unique by construction; the index below holds that construction open for
      # when the first rollup reader arrives, and is the reason `source_path` sits under the
      # validator's indexed-string byte cap).
      t.string :source_path, null: false
      t.index [:coverage_report_id, :source_path], unique: true, name: "index_coverage_file_totals_on_report_and_source_path"

      # Derived counts — see the header. The branch pair is NULL when the file carried no
      # `branches` key; NULL is "no branch data reported", never 0.
      t.integer :lines_relevant, null: false
      t.integer :lines_covered, null: false
      t.integer :branches_total
      t.integer :branches_covered
    end
  end
end
