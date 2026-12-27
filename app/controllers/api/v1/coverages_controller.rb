# frozen_string_literal: true

# The CI-produced coverage ingest (SPGD-2152): accept one line/branch coverage report for an
# ALREADY-INGESTED run, validate it loudly, store per-source-file derived counts, and answer
# `202 Accepted` with the stored counts. The sibling of `Api::V1::IngestsController` for the
# coverage half of what CI measures — and deliberately nothing more: no dashboard panel, no
# key on `GET /api/v1/repository`, no rollup, and no client forwarding live in this slice.
# SpecGuard never runs, parses source for, or instruments coverage; everything here stores
# what CI measured.
#
# == The contract this endpoint keeps that ingest's does not
#
#   * A coverage report attaches to a run that EXISTS. The body names its run by `commit_sha`
#     (and optionally `ci_run_id`); `CoverageIngest::RunResolver` finds it and NEVER creates one.
#     A body that resolves to no run is a `404` — `error: "not_found"`, with the message
#     naming the ordering fix (ingest the run first) — because the payload is well-formed and
#     the thing it references is missing, which is the same shape every repository-scoped
#     lookup in this API answers 404 to (`Api::V1::UserRepositoryRunsController#destroy` for
#     a run id that names no run of the repository). A malformed payload, by contrast, is the
#     `400` with a `details` list every other ingest-family endpoint renders, from
#     `CoverageIngest::Payload`'s collected errors.
#   * Refusals here are NOT recorded in the rejected-ingests panel, on purpose and out of
#     scope for this slice: `Ingest::RejectionRecorder` exists for a panel that describes
#     ingest deliveries, and a coverage refusal is not one. The boundary refusals above this
#     controller need no decision either — `Ingest::BoundaryRefusalRecorder` is already
#     scoped to the exact ingest paths, so a corrupt gzip or unparseable body POSTed here
#     answers the middleware's own 400 and writes no row.
#   * `spec_observations.spec_file_path` holds TEST files and a coverage report is keyed by
#     SOURCE files; the two never match, so nothing downstream of this controller joins them.
#     Rollups, panels and overview keys over these rows are later slices' business.
#
# == The credentials, and the one choice reused rather than invented
#
# The `sgk_` repository key is the primary client — the same credential every other ingest
# endpoint answers, where authentication IS the authorization. The `sga_` agent credential is
# accepted too, at the route that NAMES the repository (`POST
# /api/v1/repositories/:repository_id/coverage`), gated by the SAME `:runs_ingest` permission
# the ingest route gates with — a coverage upload is telemetry delivered INTO a run, the same
# capability as its sibling, so no new permission is minted for it (the copy of
# `IngestsController#authorize_agent_ingest!` below is exactly that reuse, with the address
# in its one refusal message updated to this route). The rest of the fork is the standard
# one: outside the key's repository set a 404, inside it without the permission a 403.
#
# == Why the services are `CoverageIngest::*` and not `Coverage::*`
#
# The ticket's sketch named the validator `Coverage::Payload`, and the name is unshippable:
# `Coverage` is a BUILT-IN Ruby module (the `coverage` standard library, whose `state`
# predicate bootsnap probes on every compile-cache decision —
# `Bootsnap::CompileCache::ISeq.coverage_on?`), and a top-level `app/services/coverage/`
# namespace shadows it the moment zeitwerk autoloads it, breaking every cached boot with
# `undefined method 'state' for module Coverage`. The directory and the namespace are
# `coverage_ingest` for that reason and no other: everything else in the ticket's contract
# stands unchanged.
class Api::V1::CoveragesController < Api::BaseController
  # See `Api::V1::IngestsController`: opts out of Rails' parameter wrapping so the
  # validators read exactly the body the client sent — no controller-derived second copy to
  # double the logged size or name phantom error locations.
  wrap_parameters false

  # A `sgk_` repository key, or an `sga_` agent key. A `sgu_` user key is refused 401 at the
  # door — see `Api::BaseController`.
  accepts_repository_credential
  accepts_agent_credential

  before_action :authorize_agent_coverage_upload!, if: :agent_credential?

  def create
    payload = CoverageIngest::Payload.new(request.request_parameters)

    # No rejection row on this path — see the class comment: the refused-ingests panel is
    # ingest's surface, and a coverage refusal is not an ingest delivery.
    unless payload.valid?
      return render_bad_request(payload.errors)
    end

    # The run first, and never fabricated. `payload.commit_sha` is what the report CLAIMS; on
    # the `ci_run_id` path it is provenance only — the run the client NAMED is the one that
    # exists, and the header records the claim beside it (`coverage_reports.commit_sha`).
    test_run = CoverageIngest::RunResolver.resolve(current_repository, ci_run_id: payload.ci_run_id,
                                                               commit_sha: payload.commit_sha)
    unless test_run
      return render json: { error: "not_found",
                            message: "No ingested run matches this coverage report — ingest the run " \
                                     "first (POST /api/v1/ingest), then upload its coverage." },
                    status: :not_found
    end

    report = CoverageIngest::ReportRecorder.record(
      test_run, payload.files, commit_sha: payload.commit_sha
    )

    # The STORED counts, read back off the rows just written — `CoverageReport#totals` over
    # the report's own file rows, so the response cannot disagree with storage. The branch
    # pair is null when NO file carried branch data: "no branches reported" is not zero
    # branches covered.
    render json: {
      test_run_id: test_run.id,
      coverage_report_id: report.id
    }.merge(report.totals), status: :accepted
  end

  private

  # THE AGENT CREDENTIAL'S GATE, run before the body is read — a refused agent costs no
  # parse. Reused from `IngestsController#authorize_agent_ingest!` with one change (the
  # route named in the refusal) and zero new permissions: the capability is `:runs_ingest`,
  # the same one the ingest route already answers. See the class comment.
  #
  # The 403 this gate can raise names the missing permission and the next step
  # (`Api::BaseController#render_not_authorized`), the same body the ingest route renders —
  # one raise site, one wording; only an `sga_` key reaches this gate.
  #
  # `request.path_parameters` rather than `params`, for the sibling's reason: `params`
  # merges the JSON body in, so on the segment-less `POST /api/v1/coverage` an agent could
  # otherwise name its repository from the payload — a body-borne spelling of the ask the
  # owner settled as a path segment. With nothing in the path the answer is a legible 400.
  def authorize_agent_coverage_upload!
    if request.path_parameters[:repository_id].blank?
      return render_bad_request(
        ["An agent key must name the repository to upload coverage into: " \
         "POST /api/v1/repositories/:repository_id/coverage."]
      )
    end

    current_repository(:runs_ingest)
  end
end
