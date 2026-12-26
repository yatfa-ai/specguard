# frozen_string_literal: true

module CoverageIngest
  # Finds the ALREADY-INGESTED `TestRun` a coverage report attaches to, and refuses to
  # invent one. This is the endpoint's never-fabricate rule in one place: a coverage report
  # describes a run this platform already holds, so a report whose run cannot be found is a
  # client-ordering error (upload the run first), never a reason to create a row that would
  # claim CI ran when nothing was ingested.
  #
  # == The two resolutions, and why there is no third
  #
  #   * `ci_run_id` present — the run named by `[repository, ci_run_id]`, exactly. A MISSING
  #     one is a refusal, not a fall-through to the commit lookup: falling back would attach
  #     the report to a DIFFERENT run than the client named (the commit's newest run may be a
  #     re-run under a new provider id), which silently misfiles telemetry. The id is the
  #     identity the client chose; either it resolves or the report is refused.
  #   * `ci_run_id` absent — the NEWEST run of this repository at the claimed commit,
  #     `created_at` desc with `id` breaking the tie (the same total order
  #     `Ingest::ObservationPruner` and `Repository#suite_size_trajectory` use — a bare
  #     `created_at` orders a same-instant pair arbitrarily, and "newest" must not depend on
  #     the planner). A commit can name several runs (re-runs); newest is the one the client
  #     means.
  #
  # @return [TestRun, nil] the run, or nil when nothing resolves — the caller owns the
  #   refusal, because the response it owes (which ask failed, and what to do first) is a
  #   contract about the client, not about this lookup.
  class RunResolver
    def self.resolve(repository, ci_run_id:, commit_sha:)
      if ci_run_id.present?
        repository.test_runs.find_by(ci_run_id: ci_run_id)
      else
        repository.test_runs.where(commit_sha: commit_sha)
                  .order(created_at: :desc, id: :desc).first
      end
    end
  end
end
