# frozen_string_literal: true

module CoverageIngest
  # Stores one coverage report: the header row in `coverage_reports` and one row in
  # `coverage_file_totals` per source file, replacing whatever the run already held.
  #
  # == Replace, in one transaction
  #
  # A run's coverage report is a STATE, not a log — the second delivery for the same run is a
  # re-measurement, and keeping the first beside it would double every count any future
  # reader sums. So the write is delete-then-insert inside ONE transaction, the same doctrine
  # `Ingest::ObservationRecorder` states for the rows it replaces: the delete removes the
  # run's previous report (its file rows follow at the database, `on_delete: :cascade`), the
  # insert writes the new header and every file row together, and a failure anywhere leaves
  # the previous report in place untouched. `received_at` is therefore always the newest
  # delivery's instant — never a first-received stamp.
  #
  # == The race, and who arbitrates it
  #
  # Two deliveries for the same run racing each other (a client retrying a timed-out POST
  # beside the original) both pass the find, and the unique index on
  # `coverage_reports.test_run_id` turns the loser's insert into
  # `ActiveRecord::RecordNotUnique` rather than a second row. The rescue re-runs the whole
  # delete-then-insert — this time seeing the winner's row and replacing it, which is the
  # same last-writer-wins semantic `Ingest::RunRecorder#upsert_shard` chose for a shard
  # reporting twice. Each attempt opens its own transaction, so a failed attempt's rollback
  # leaves the connection clean for the retry — the bounded-retry shape
  # `Ingest::RunRecorder::MAX_ATTEMPTS` states for exactly this situation.
  #
  # == The rows are already validated
  #
  # File rows are written with `insert_all!` — one statement for up to
  # `CoverageIngest::Payload::MAX_FILES` rows — because every count and path in them was validated
  # by `CoverageIngest::Payload` before this class was called, and the model carries no validation
  # that could repeat that work or silently drop a row past it. Uniqueness within the batch
  # is the validator's duplicate-path refusal, backed by the unique
  # `(coverage_report_id, source_path)` index.
  class ReportRecorder
    MAX_ATTEMPTS = Ingest::RunRecorder::MAX_ATTEMPTS

    def self.record(test_run, files, commit_sha:, received_at: Time.current)
      new(test_run, files, commit_sha: commit_sha, received_at: received_at).record
    end

    def initialize(test_run, files, commit_sha:, received_at:)
      @test_run = test_run
      @repository = test_run.repository
      @files = files
      @commit_sha = commit_sha
      @received_at = received_at
    end

    # @return [CoverageReport] the stored report, with its file rows inserted.
    def record
      attempts = 0

      begin
        attempts += 1

        CoverageReport.transaction do
          CoverageReport.find_by(test_run_id: @test_run.id)&.destroy!

          report = CoverageReport.create!(
            test_run: @test_run,
            repository: @repository,
            commit_sha: @commit_sha,
            received_at: @received_at
          )

          insert_file_totals(report)
          report
        end
      rescue ActiveRecord::RecordNotUnique
        raise if attempts >= MAX_ATTEMPTS

        retry
      end
    end

    private

    def insert_file_totals(report)
      return if @files.empty?

      rows = @files.map do |file|
        {
          coverage_report_id: report.id,
          repository_id: @repository.id,
          source_path: file.fetch(:source_path),
          lines_relevant: file.fetch(:lines_relevant),
          lines_covered: file.fetch(:lines_covered),
          branches_total: file.fetch(:branches_total),
          branches_covered: file.fetch(:branches_covered)
        }
      end

      CoverageFileTotal.insert_all!(rows)
    end
  end
end
