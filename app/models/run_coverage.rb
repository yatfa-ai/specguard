# frozen_string_literal: true

# ONE RUN'S STORED COVERAGE, as both surfaces that read it back receive it: the API's
# `latest_run.coverage` block (`LatestRunSerializer#serialized_coverage`) and the repository
# page's "What is exercised" section (`RepositoryDashboard`). The three reads a reader of that
# block makes — the report by its unique `test_run_id` index, `CoverageReport#totals` over the
# report's own file rows, `CoverageDirectoryTotals.for`'s single grouped statement and, for the
# API, `CoverageFileTotals.for`'s single ranked statement — live
# here rather than beside each consumer, so the page and the JSON cannot disagree about what a
# run's coverage is: one lookup, one aggregation, one rollup, and each surface renders them in
# its own shape.
#
# `nil` — the whole answer, never a zeroed snapshot — when the run has no report. That nil is
# the newest-run rule the `coverage` key's own comment argues in full: the anchored run is the
# run being served, and a newer run that CI has not (yet) reported coverage for reads as no
# coverage even when an older run of the repository has a report. There is no fallback to the
# last report that exists, because attaching CI's measurement of commit A to commit B would
# fabricate provenance neither surface owns.
#
# `limit` is the caller's ask, forwarded to the rollup untouched: the serializer serves its
# clamped `?limit=` and publishes the applied figure, while the page serves the default — the
# same fixed-limit shape `UnannotatedDirectories` keeps between its own two surfaces.
class RunCoverage
  # The report itself: `received_at` (the newest delivery's instant), `commit_sha` (what the
  # report CLAIMED it measured — the run's own sha can legitimately differ on the `ci_run_id`
  # path), and the totals' source.
  attr_reader :report

  # The area rollup behind the table both surfaces render — `rows`, `directory_count`,
  # `truncated?` — a `CoverageDirectoryTotals`.
  attr_reader :directory_totals

  def self.for(test_run, limit: CoverageDirectoryTotals::DEFAULT_LIMIT)
    report = test_run.coverage_reports.first
    return nil unless report

    new(report: report, directory_totals: CoverageDirectoryTotals.for(report, limit: limit),
        limit: limit)
  end

  def initialize(report:, directory_totals:, limit: CoverageDirectoryTotals::DEFAULT_LIMIT)
    @report = report
    @directory_totals = directory_totals
    @limit = limit
  end

  # The report's least-covered SOURCE files — a `CoverageFileTotals`, cut at the same `limit`
  # the area rollup was. Read on first ask and not at construction: a run with no report never
  # builds one, and building it eagerly would charge every `RunCoverage` consumer a statement it
  # may never use. The repository page's "Least-covered files" panel and the API's
  # `coverage.files` both read it here, so the two cannot rank differently.
  def file_totals
    @file_totals ||= CoverageFileTotals.for(report, limit: @limit)
  end

  # THE ONE AGGREGATION: `CoverageReport#totals` over the report's own file rows — the same
  # method the upload's `202` response renders — served from it and never re-derived here, so
  # no consumer can disagree with storage about what a report's totals are.
  def totals = report.totals
end
