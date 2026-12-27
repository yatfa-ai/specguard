# frozen_string_literal: true

# Phase 2's synchronous half: accept one CI run, validate it, record the run's counts, and answer
# `202 Accepted` immediately. Nothing here blocks on embedding — that is asynchronous by design
# (`Ingest::IdentityResolutionJob`), so anything reading the embeddings will trail a run that just
# landed.
#
# One request is one *shard*, not necessarily one run: a sharded suite POSTs once per process, and
# `Ingest::RunRecorder` is what folds those back into the single `TestRun` they came from.
class Api::V1::IngestsController < Api::BaseController
  # The JSON body this action receives is the client's contract, and what the validators read
  # is exactly the body the client sent — nothing the framework adds to it belongs there.
  # Declaring `wrap_parameters false` opts this controller out of Rails' automatic parameter
  # wrapping, which would otherwise nest a second copy of the whole parsed body under a key
  # derived from the controller's name. That copy would (a) be written out a second time by
  # the `filtered_parameters` request log — doubling the logged size of this endpoint's
  # request — and (b) hand every validator that names an offending location a second location
  # the client's JSON does not contain, reporting each refusal twice.
  wrap_parameters false

  # THIS ENDPOINT NEEDS A REPOSITORY, and says so rather than discovering it. `current_repository`
  # is passed straight into the recorders below on the strength of "authentication resolved one" —
  # a `sgu_` user key reaching that line would arrive as `nil` and be recorded as telemetry against
  # nothing, or blow up as a 500. It is refused at the door instead. See `Api::BaseController`.
  accepts_repository_credential

  # THE `sga_` AGENT CREDENTIAL ALSO INGESTS (SPGD-984) — at the route that NAMES the repository.
  #
  # The two credentials arrive at the same action by two different routes, and the difference is
  # the whole design:
  #
  #   * `POST /api/v1/ingest` — a `sgk_` repository key. The key IS one repository, bound by
  #     `Api::BaseController` during authentication, and authentication is the authorization.
  #     Byte-for-byte what it has always been: `specguard-ruby` and `specguard-ts` post here.
  #   * `POST /api/v1/repositories/:repository_id/ingest` — an `sga_` agent key. One key covers N
  #     repositories (`AgentApiKey#repository_ids`), so the CREDENTIAL cannot name the run's
  #     repository and the REQUEST must; the repository is a PATH SEGMENT, never a body key, so a
  #     middleware that refuses the body above the controller still holds it (see
  #     `Ingest::BoundaryRefusalRecorder`). The agent is then measured against its OWN set and
  #     permission (`:runs_ingest`) through the standard fork — outside the set is a 404
  #     indistinguishable from a nonexistent repository, inside it without the permission a 403.
  #
  # A repository named in the path under a `sgk_` key is IGNORED, not checked: a key that is one
  # repository cannot be asked to name a second, and answering 404 or 403 to a segment it never
  # needed would change the `sgk_` contract for a client that sent one by accident.
  accepts_agent_credential

  before_action :authorize_agent_ingest!, if: :agent_credential?

  def create
    payload = Ingest::Payload.new(request.request_parameters)

    # The refusal, and the one record it leaves behind.
    #
    # Recorded BEFORE the render and never after it: `render_bad_request` returns, so anything
    # placed below this line would not run. The row is written for the authenticated family only,
    # which is exactly what reaching this line means — `authenticate_api_key!` has already resolved
    # `current_repository`, and a request that failed to authenticate returned a 401 from the
    # `before_action` without ever arriving here. A 401 therefore writes nothing HERE — no
    # repository to attribute a rejection to (see `IngestRejection`). It is no longer wholly silent
    # either: since SPGD-804 the authentication failure path stamps `last_refused_at` on a row it
    # owns (a retained, revoked `ApiKey`), which is how `credential_health` reports a revoked token
    # still being presented — a credential fact, and none of this panel's business.
    #
    # The response is untouched by this: `render_bad_request` is handed the same `payload.errors`
    # it always was, and the recorder cannot change the status or the body — it reports its own
    # failures to `Rails.error.report` and returns, on the reasoning in
    # `Ingest::RejectionRecorder`. A request that is being refused for its payload must not start
    # 500ing because of bookkeeping the client never asked for.
    unless payload.valid?
      Ingest::RejectionRecorder.record(current_repository, payload.errors,
                                       user_agent: request.user_agent)

      return render_bad_request(payload.errors)
    end

    test_run = Ingest::RunRecorder.record(current_repository, payload.test_run_attributes,
                                          shard_id: payload.shard_id, specs: payload.specs)

    # Scheduled before the response is built rather than from inside the hash literal below: this
    # writes to the queue and can fail, and a side effect with a failure mode does not belong in a
    # value position where it reads as one more field being looked up.
    embedding_status = enqueue_embeddings(test_run, payload.specs)

    # ONE additional aggregate on the ingest path, and it is a deliberate cost rather than one
    # discovered in review. Everything above renders off `test_run.*`, which `Ingest::RunRecorder`
    # returns with the run's derived totals already loaded; per-example identity is not among them,
    # because it is a fact about the ROWS this run wrote and not about the counts its shards
    # reported. Both figures below come out of this single call — never two queries for two
    # numbers that have to agree.
    coverage = SpecObservation.coverage_in(test_run)

    render json: {
      test_run_id: test_run.id,
      # These are the whole CI run's totals, not this shard's own slice — the row *is* the run
      # (see `Ingest::RunRecorder`), and after a re-run they are the run's *current* numbers
      # rather than a running tally, because the run's counts are derived from its shards rather
      # than accumulated. For an unsharded run, which is every run with no `ci_run_id`, the run
      # and the shard are the same thing and so are the numbers.
      total_specs: test_run.total_specs_count,
      annotated_specs: test_run.annotated_specs_count,
      # A 0–1 fraction, per the SpecGuard API Reference. The dashboard renders the same number as a
      # percentage via `TestRun#annotated_ratio`; the API and the UI differ in unit on purpose,
      # so neither side has to guess which one it is holding.
      annotated_ratio: test_run.annotated_fraction,
      # HOW MANY OF THIS RUN'S ROWS CARRY AN `id`, AND THE DENOMINATOR THAT MAKES THAT A FRACTION.
      #
      # `example_id` is the upsert key (`Ingest::ObservationRecorder`, `unique_by: %i[test_run_id
      # example_id]`) and it arrives unvalidated, so a payload omitting every id is accepted and
      # used to return a body byte-identical to one sending them all. For an ANONYMOUS SLICE
      # (`ci_run_id` present, `shard_id` nil) an id-less redelivery has nothing to conflict with
      # and doubles the run's rows — that shape only, per that class's "the three shapes, and the
      # one that has no answer": a named shard is replaced by the delete on `test_run_shard_id`
      # regardless of ids, and without a `ci_run_id` every POST is its own run. So a named shard's
      # replace-on-redelivery comes from that delete, not from the ids. What the ids buy it is
      # INSURANCE: drop the `shard_id` and its slices become anonymous ones, where the key is the
      # only thing standing between a redelivery and a doubled run. They are NOT what carries an
      # example across runs either: `example_id` is run-local by construction (`SpecObservation`,
      # "The key is run-local, and says so" — positional, unique within a run, and
      # `unique_by: %i[test_run_id example_id]` is nothing wider). Cross-run identity is
      # `SpecIdentity`'s, resolved from the row's TEXT via `Ingest::IdentityResolver` — which never
      # reads `example_id` — so an id-less run still gets it, `Ingest::Payload#validate_name`
      # requiring a name or an intent on every spec. The fix is client-side, and these two operands
      # are what let a client see that it needs to apply it.
      #
      # THE TWO ARE ONE GRAIN AND THE PAIR IS THE POINT. Both are counted over the rows this run
      # wrote to `spec_observations`; the shortfall is `recorded_specs - identified_specs` and it
      # is NEVER `total_specs - identified_specs`. `total_specs` is the whole run's suite size,
      # re-derived by SUM over `test_run_shards` from what the client REPORTED, while these count
      # rows — and the two legitimately disagree, because a payload repeating an `id` contributes
      # one row for it. Subtracting across the two grains invents a shortfall for a producer that
      # sent every id it has.
      #
      # Integers, and `0` rather than `null` on a run that recorded nothing: "no row carried an id"
      # is a measured statement, unlike `annotated_ratio`, which is null only because 0/0 is
      # undefined. Operands, not a verdict — the client draws the conclusion.
      recorded_specs: coverage.fetch(:recorded_count),
      identified_specs: coverage.fetch(:identified_count),
      embedding_status: embedding_status
    }, status: :accepted
  end

  private

  # THE AGENT CREDENTIAL'S GATE, run before the body is read — a refused agent costs no parse.
  #
  # The path segment is read from `request.path_parameters`, NOT `params`: `params` merges the JSON
  # body in, so on the segment-less `POST /api/v1/ingest` an agent could otherwise name its
  # repository with a `repository_id` key in the payload — a second, body-borne spelling of the
  # ask the owner settled as a path segment, which the boundary recorder could not see when it is
  # the body that is unreadable. With nothing in the path the answer is a legible 400, not a 404
  # that reads as "that repository does not exist": the request is malformed for this credential,
  # and telemetry must never be recorded against nil.
  #
  # `current_repository(:runs_ingest)` is the shared fork — 404 for a repository outside the key's
  # set (or no such repository), 403 for one inside it without `runs.ingest` — rendered by the
  # base controller's `rescue_from`s. The 403 names the missing permission and the next step
  # (`Api::BaseController#render_not_authorized`); no separate wording is needed here because this
  # gate funnels through the one raise site, and the agent message is the one that applies — an
  # `sgk_` key never reaches this gate (its authentication IS its authorization).
  def authorize_agent_ingest!
    if request.path_parameters[:repository_id].blank?
      return render_bad_request(
        ["An agent key must name the repository to ingest into: " \
         "POST /api/v1/repositories/:repository_id/ingest."]
      )
    end

    current_repository(:runs_ingest)
  end

  # Schedules the work that gives every example a durable identity, and reports whether it actually
  # did. Two values, and the API Reference fixes both: `"queued"` **only** when a job was genuinely
  # enqueued, `"pending"` otherwise. Reporting `"queued"` from a seam that scheduled nothing would be
  # the cheapest possible lie — a success value read for work that never existed — and this method
  # is where that stays true.
  #
  # It is handed the **whole** population rather than `payload.annotated_specs`, because the text
  # that represents a test is not only an intent: `Ingest::SpecSignal` answers for an unannotated
  # example out of its `name`, and passing the annotated slice here would decide — at the caller,
  # silently — that a suite mid-adoption has nothing to embed. That is exactly the cold-start case
  # the platform is for. The filter below is `Ingest::SpecSignal#present?`; the rule itself is not
  # re-derived here.
  #
  # The job is handed the run's id and nothing else. `Ingest::ObservationRecorder` has already
  # written this delivery's examples, intent triple included, so the specs are in the database by the
  # time it runs — and a 20,000-example payload passed as a job argument would be megabytes of JSON
  # in `solid_queue_jobs` on the one path whose design point is exactly that size.
  #
  # `"pending"` here means "nothing to schedule", which is a payload with no spec carrying either an
  # intent or a name. `Ingest::Payload#validate_name` refuses that spec, so in practice this is the
  # empty run — a client POSTing `specs: []`. Saying `"queued"` for it would be the same lie in
  # miniature.
  #
  # THE PENDING BRANCH STILL OWNS A CENSUS REQUEST. The stored near-duplicate census is requested
  # by {Ingest::IdentityResolutionJob} after its resolve — but on THIS branch no such job exists,
  # while the run recorded above still is the repository's newest, i.e. exactly the weighed run a
  # live computation would now name. Letting the branch return without a request would leave the
  # stored census stamped with the PREVIOUS run until some later non-empty ingest healed it — a
  # stored artifact that a live computation over the same frozen inputs would answer differently,
  # which is the one property this endpoint's serve path may never break. The inputs are already
  # settled HERE (nothing asynchronous is pending), so this branch is the same moment the
  # resolution job would have requested from; the marker's debounce and the census job's
  # per-repository limit are what make an interleaving with a concurrent sharded delivery safe —
  # whichever request lands last re-raises the marker and one compute re-weighs over the settled
  # state.
  def enqueue_embeddings(test_run, specs)
    unless specs.any? { |spec| Ingest::SpecSignal.for(spec).present? }
      NearDuplicateCensus.request_refresh!(test_run.repository_id)
      return "pending"
    end

    Ingest::IdentityResolutionJob.perform_later(test_run.id)
    "queued"
  end
end
