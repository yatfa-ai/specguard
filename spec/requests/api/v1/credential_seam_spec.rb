# frozen_string_literal: true

require "rails_helper"

# SPGD-752 success criterion 3, which is the criterion that decides the ticket: the seam between the
# two credentials holds IN BOTH DIRECTIONS, asserted rather than assumed.
#
# The asymmetry is why both directions need their own examples. A `sgk_` key sent to the user
# endpoint resolves no person, and a list built from `nil` is an obvious failure. A `sgu_` key sent
# to `POST /api/v1/ingest` resolves no repository, and that one is NOT obvious: the ingest path
# passes `current_repository` straight into its recorders on the strength of authentication having
# got that far, so a leaked `nil` surfaces as a 500 or as telemetry attributed to nothing.
RSpec.describe "API v1 — the credential seam", type: :request do
  let(:person) { create_user(github_uid: "1001", github_handle: "octocat") }
  let(:repository) { create_repository(user: person) }

  let(:repository_key) { repository.api_keys.create! }
  let(:user_key) { create_user_api_key(user: person) }

  # SPGD-1056: the bodies the failure path can render, stated once so every example below
  # asserts against the SAME strings. The whole-body `eq` each pin uses doubles as the
  # no-extra-keys assertion — a body that grew a name, an owner, or a timestamp fails these
  # exactly as a body that lost its message does. The generic body is what the fail-closed
  # empty declaration renders (pinned whole by
  # `spec/controllers/api/base_controller_spec.rb`); every routed endpoint declares a
  # credential, so the causes the seam exercises below each carry a `reason:` naming them —
  # the generic body has no routed door any more, which is why this file pins the
  # reason-bearing ones.
  def missing_unauthorized_body
    {
      "error" => "unauthorized",
      "reason" => "missing",
      "message" =>
        "No Bearer token was sent. Send the header as Authorization: Bearer <key>; " \
        "SpecGuard keys start with sgk_, sgu_ or sga_."
    }
  end

  def not_a_specguard_key_unauthorized_body
    {
      "error" => "unauthorized",
      "reason" => "not_a_specguard_key",
      "message" =>
        "That token is not a SpecGuard key — SpecGuard keys start with sgk_ (repository), " \
        "sgu_ (personal) or sga_ (agent). Check that the whole key value was copied."
    }
  end

  def unrecognized_unauthorized_body
    {
      "error" => "unauthorized",
      "reason" => "unrecognized",
      "message" =>
        "This deployment does not recognise that key. Check that SPECGUARD_ENDPOINT points " \
        "at the deployment that issued it, and that the whole key value was copied."
    }
  end

  # The wrong-kind body is endpoint-dependent by design — the sentence is composed from the
  # endpoint's declaration — so the two phrases that vary are passed in and the sentence shape
  # is stated here once. `presented` names the kind by its prefix alone (the body never says
  # whether the key is valid); `accepted` is the endpoint's declared kinds, in declaration
  # order.
  def wrong_kind_unauthorized_body(presented:, accepted:)
    {
      "error" => "unauthorized",
      "reason" => "wrong_kind",
      "message" =>
        "That token is #{presented}, and this endpoint answers to #{accepted}. " \
        "Send one of those kinds — if the key works on an endpoint that accepts its kind, " \
        "it is not the problem here."
    }
  end

  def revoked_unauthorized_body
    {
      "error" => "unauthorized",
      "reason" => "revoked",
      "message" =>
        "This API key has been revoked. Mint a replacement key and update whatever presents this one."
    }
  end

  # `"api_keys"` is a substring of `"user_api_keys"`, so this one filter counts statements against
  # BOTH tables — which is exactly the population every block below measures.
  def credential_reads(&)
    queries_against("api_keys", &)
  end

  # The SECOND decision the ticket makes, and the one the 401s above cannot see: the seam is held by
  # discriminating on the PREFIX, so a cross-presented token is refused without reading anything.
  #
  # `queries_against` comes from spec/support/query_capture.rb. Counting reads of BOTH credential
  # tables — not one — is what makes this a guard rather than a restatement: the failure mode it
  # exists to catch is an implementation that probes `api_keys`, misses, then probes
  # `user_api_keys`. That implementation passes every example above, since it produces exactly the
  # same 401, and doubles the cost of every request in the process. Cached repeats and
  # transactions are deliberately in the count here; a refusal that reads nothing has none of
  # either.
  describe "the prefix, which decides before anything is read" do
    # A WIDER population than `credential_reads`, and the difference is the whole point of it.
    #
    # `Api::BaseController` claims authentication costs one indexed read. Two different regressions
    # would falsify that, and they land on DIFFERENT TABLES: probing the second credential table
    # (caught by `credential_reads`), and reading the resolved person a second time to bind the
    # principal (invisible to it — that read is against `users`). A filter naming only the
    # credential tables reports "exactly one read" while the request makes two, so the cost claim
    # has to be measured over both tables or it is not measured at all.
    #
    # This is not hypothetical: `UserApiKey.authenticate` spelled with `joins(:user)` instead of
    # `eager_load(:user)` filters through the `users` row without populating the association, and
    # `bind_principal`'s `.user` then re-reads it by primary key on EVERY authenticated request.
    # `"users"` is quoted so the filter matches the table and not the substring in `user_api_keys`.
    def authentication_reads(&)
      queries_against(/api_keys|"users"/, &)
    end

    # @intent: { entity: "credential seam", action: "decide on the prefix", behavior: "a cross-presented token is refused 401 without a single statement touching either credential table", layer: "request" }
    it "reads no credential table at all when the prefix does not match the endpoint" do
      # Resolved OUTSIDE the measured block: minting a key is itself two statements against a
      # credential table, and a lazily-evaluated `let` inside would count them as the request's.
      token = repository_key.raw_token

      statements = credential_reads { get "/api/v1/repositories", headers: bearer(token) }

      expect(response).to have_http_status(:unauthorized)
      expect(statements).to be_empty
    end

    # The other direction of the same refusal. The mechanism is shared, so this is not a hole
    # today — but the header of this file argues that the two directions are asymmetric and each
    # needs its own examples, and that argument does not stop applying to the zero-read half. This
    # is the direction where a leaked `nil` repository would be recorded rather than raised, so it
    # is the one worth pinning twice.
    # @intent: { entity: "credential seam", action: "refuse a user key at ingest", behavior: "a user key sent to the ingest endpoint is refused before any read, the direction where a leaked nil would be recorded rather than raised", layer: "request" }
    it "reads no credential table when a user key is presented to the ingest endpoint" do
      token = user_key.raw_token

      statements = credential_reads do
        post "/api/v1/ingest", params: ingest_payload, as: :json, headers: bearer(token)
      end

      expect(response).to have_http_status(:unauthorized)
      expect(statements).to be_empty
    end

    # @intent: { entity: "credential seam", action: "refuse an unprefixed token", behavior: "a token with no recognized prefix is refused 401 with the not-a-SpecGuard-key body and zero credential reads on either table", layer: "request" }
    it "reads no credential table for a token carrying neither prefix" do
      statements = credential_reads do
        get "/api/v1/repositories", headers: bearer("nonsense-with-no-prefix")
      end

      expect(response).to have_http_status(:unauthorized)
      # The token matches none of the three minted prefixes, so the body can say safely that
      # it is not a SpecGuard key at all — a fact about the presented value, nothing about any
      # row.
      expect(response.parsed_body).to eq(not_a_specguard_key_unauthorized_body)
      expect(statements).to be_empty
    end

    # SPGD-1056's pin on the cause with no token at all: the same zero reads the prefix miss
    # costs, and a body that names the cause — `reason: "missing"` — because "no token" is the
    # one failure a caller can fix blind, and neither account state nor a revoked row.
    # @intent: { entity: "credential seam", action: "refuse a headerless request", behavior: "a request with no Authorization header is refused 401 with the missing-token body and zero credential reads", layer: "request" }
    it "answers a missing Authorization header with the missing-token body and no credential read" do
      statements = credential_reads { get "/api/v1/repositories" }

      expect(response).to have_http_status(:unauthorized)
      expect(response.parsed_body).to eq(missing_unauthorized_body)
      expect(statements).to be_empty
    end

    # The positive control for the zeroes above: without it they would also pass against an
    # endpoint that had stopped authenticating anything. Measured over `authentication_reads`, so
    # the SAME example is also the guard on the cost claim — it sees every table a valid
    # presentation touches to get its principal, not just the one it was resolved from.
    #
    # Two statements, and the second is not a read: the `SELECT` that resolves the key, and the
    # `last_used_at` stamp. Asserted three ways, because each catches a different regression.
    # @intent: { entity: "credential seam", action: "resolve in one read", behavior: "a valid presentation resolves with exactly one credential select plus the last_used_at stamp, the person never re-read on their own", layer: "request" }
    it "resolves a valid presentation in one read, and reads the person no second time" do
      token = user_key.raw_token

      statements = authentication_reads { get "/api/v1/repositories", headers: bearer(token) }

      expect(response).to have_http_status(:ok)

      # (1) One credential read, against the ONE table the endpoint declared for — the original
      # control, unchanged in what it claims.
      expect(statements.grep(/FROM "user_api_keys"/).size).to eq(1)
      expect(statements.grep(/FROM "api_keys"/)).to be_empty

      # (2) The person is never SELECTed on their own. The resolving statement reads `users`
      # through a JOIN and carries its columns back, so `bind_principal` has nothing left to
      # fetch; a statement whose own `FROM` is `users` means it went and got them again.
      expect(statements.grep(/FROM "users"/)).to be_empty

      # (3) The total, so a THIRD read appearing against any of these tables fails here even if it
      # is spelled in a way (1) and (2) do not recognise.
      expect(statements.size).to eq(2)
    end
  end

  describe "a repository key (`sgk_`) at a user-key endpoint" do
    # @intent: { entity: "credential seam", action: "refuse a repository key", behavior: "a repository key at the user endpoint answers 401 with the wrong-kind body naming the personal and agent kinds the endpoint accepts", layer: "request" }
    it "is refused by GET /api/v1/repositories with 401" do
      get "/api/v1/repositories", headers: bearer(repository_key.raw_token)

      expect(response).to have_http_status(:unauthorized)
      # The door knows the key only by its prefix, so the body says exactly what the prefix
      # licenses — which KIND the token is, and which kinds THIS endpoint accepts, composed
      # from `/api/v1/repositories`'s own declaration (`accepts_user_credential` AND
      # `accepts_agent_credential`) — and never whether the key is valid. The whole-body pin
      # subsumes the old `error` check.
      expect(response.parsed_body).to eq(
        wrong_kind_unauthorized_body(
          presented: "a repository key (sgk_)",
          accepted: "a personal key (sgu_) or an agent key (sga_)"
        )
      )
    end

    # The refusal is at the door, before any lookup — so it must not look like a use of the key on
    # the repository page's "Last used" column either.
    # @intent: { entity: "credential seam", action: "leave the key unstamped", behavior: "the door-refusal leaves the repository key last_used_at nil so the rejection never masquerades as a use", layer: "request" }
    it "does not stamp the refused key as used" do
      get "/api/v1/repositories", headers: bearer(repository_key.raw_token)

      expect(repository_key.reload.last_used_at).to be_nil
    end
  end

  # SPGD-804: the ONE 401 the platform can attribute. A revoked repository key is retired, not
  # deleted — the row remains, the digest still names it, and the platform stamped the instant the
  # token was retired. So when the dead token arrives and is refused, the failure path stamps the
  # presentation on the row it belongs to (`last_refused_at`), and the repository page and
  # `credential_health` can report "a key you revoked is still being presented". Every other 401
  # stays unattributable: a token that was never a key resolves to no row, and nothing is written.
  describe "a revoked repository key arriving at a repository-key endpoint" do
    # The positive case, and its exact shape: the 401 costs TWO reads of the table — resolution's
    # `authenticate` (which the revoked filter empties) and the failure path's one lookup on the
    # same unique digest index — plus the stamp, which is the point of the path. Asserted as
    # separate SELECT and UPDATE counts so a second lookup could not hide inside a total that also
    # contains the write.
    # @intent: { entity: "credential seam", action: "attribute a revoked presentation", behavior: "a revoked token is refused 401 and stamps last_refused_at on the retained row, costing resolution plus exactly one failure-path lookup plus the write", layer: "request" }
    it "refuses the revoked token and stamps the refused presentation on its row" do
      revoked_token = repository_key.raw_token
      repository_key.revoke!

      statements = credential_reads do
        get "/api/v1/repository", headers: bearer(revoked_token)
      end

      expect(response).to have_http_status(:unauthorized)
      # SPGD-1056: the 401 says what the probe just resolved — this was a real key, and it is
      # revoked. Asserted as the whole body, so an extra key fails exactly as a lost message.
      expect(response.parsed_body).to eq(revoked_unauthorized_body)
      # Two: the resolution SELECT, then the failure path's revoked-row lookup. A THIRD would be
      # the failure path wandering.
      expect(statements.grep(/FROM "api_keys"/).size).to eq(2)
      expect(statements.grep(/UPDATE "api_keys"/).size).to eq(1)
      expect(repository_key.reload.revoked_at).to be_present
      expect(repository_key.reload.last_refused_at).to be_present
    end

    # A LIVE key that fails for another reason cannot exist on this path — `authenticate` returns
    # nil only for an unknown digest or a revoked row — so the miss IS the unknown token: the same
    # two reads (resolution, then the lookup that finds nothing) and NO write. The unattributable
    # 401 stays unattributable.
    # @intent: { entity: "credential seam", action: "leave an unknown token unattributable", behavior: "a token that was never a key is refused with resolution plus one empty lookup and no write anywhere", layer: "request" }
    it "writes nothing for a token that was never a key" do
      statements = credential_reads do
        get "/api/v1/repository", headers: bearer("sgk_not-a-key-anywhere")
      end

      expect(response).to have_http_status(:unauthorized)
      # The miss renders `reason: "unrecognized"` — a sentence about the deployment and the
      # token value, never about account state, which is what keeps a token that was never a
      # key reading like any other miss.
      expect(response.parsed_body).to eq(unrecognized_unauthorized_body)
      expect(statements.grep(/FROM "api_keys"/).size).to eq(2)
      expect(statements.grep(/UPDATE "api_keys"/)).to be_empty
      expect(ApiKey.where.not(last_refused_at: nil)).to be_empty
    end

    # The dispatch guard stated in `attribute_refused_revocation`, asserted: a `sgu_` token failing
    # for a reason of its own (here: no such user key at all) is resolved against ITS OWN table —
    # which this filter sees, because `"api_keys"` is a substring of `"user_api_keys"` — and the
    # failure path must probe no `api_keys` row for it. Since SPGD-943 the failure path dispatches
    # on the credential class (`UserApiKey` has a revocation lifecycle of its own), so what this
    # proves is that the dispatch does not COLLAPSE: the `sgu_` branch reaches exactly one table,
    # stated on the quoted `FROM "api_keys"` spelling, which cannot match the user-key table.
    # @intent: { entity: "credential seam", action: "guard the credential class", behavior: "a failing user-key presentation resolves its own table and reads no api_keys row at all", layer: "request" }
    it "never probes the repository-key table for a user-key failure" do
      statements = credential_reads do
        get "/api/v1/repositories", headers: bearer("sgu_not-a-key-anywhere")
      end

      expect(response).to have_http_status(:unauthorized)
      # The resolution itself ran (against `user_api_keys` — its own table), and since SPGD-943 the
      # failure path's revoked-row lookup ran with it, so the population is not empty; what must be
      # empty is the `api_keys` half.
      expect(statements).to be_present
      expect(statements.grep(/FROM "api_keys"/)).to be_empty
      expect(statements.grep(/UPDATE/)).to be_empty
    end

    # The cost claim, held on the OTHER path: a valid presentation never reaches the failure-path
    # lookup at all — the stamping is gated on `authenticate` returning nil. This is the control
    # the two examples above need: without it, an implementation that ran the revoked-row lookup
    # before the nil check would still pass them (a revoked token finds its row either way) while
    # quietly adding a read to every valid request.
    #
    # TWO reads here, and both are owed: the resolution, and the keys SELECT
    # `credential_health` has always loaded to build this body — neither is new. The one UPDATE is
    # the `last_used_at` stamp every authenticated request has always paid.
    # @intent: { entity: "credential seam", action: "keep the valid path flat", behavior: "a valid presentation costs resolution plus the credential_health keys load plus the last_used_at stamp, and never runs the failure-path lookup or a refusal write", layer: "request" }
    it "adds no lookup to a valid presentation" do
      token = repository_key.raw_token

      statements = credential_reads do
        get "/api/v1/repository", headers: bearer(token)
      end

      expect(response).to have_http_status(:ok)
      expect(statements.grep(/FROM "api_keys"/).size).to eq(2)
      expect(statements.grep(/UPDATE "api_keys"/).size).to eq(1)
      expect(statements.grep(/last_refused_at/)).to be_empty
    end
  end

  # SPGD-943: the OTHER credential now carries the same lifecycle, and the same cost guard. A
  # revoked `sgu_` token is retired, not deleted — the row remains, the digest still names it, and
  # the failure path stamps `last_refused_at` on the row it belongs to, which is what lets /account
  # say "a key you revoked is still being presented" to the person who handed that token to an
  # agent. The class dispatch in `attribute_refused_revocation` is what keeps the two halves from
  # collapsing into each other: an `sgu_` failure probes exactly its own table, as an `sgk_`
  # failure probes exactly its.
  describe "a revoked user key arriving at a user-key endpoint" do
    # The `sgu_` twin of the positive case above, and the same exact shape: the 401 costs TWO reads
    # of the table — resolution's `authenticate` (which the `live` filter empties) and the failure
    # path's one lookup on the same unique digest index — plus the stamp, which is the point of the
    # path. Asserted as separate SELECT and UPDATE counts so a second lookup could not hide inside
    # a total that also contains the write.
    # @intent: { entity: "credential seam", action: "attribute a revoked user-key presentation", behavior: "a revoked sgu_ token is refused 401 and stamps last_refused_at on its retained row, costing resolution plus exactly one failure-path lookup plus the write, and no api_keys row", layer: "request" }
    it "refuses the revoked token and stamps the refused presentation on its row" do
      revoked_token = user_key.raw_token
      user_key.revoke!

      statements = credential_reads do
        get "/api/v1/repositories", headers: bearer(revoked_token)
      end

      expect(response).to have_http_status(:unauthorized)
      # The sgu_ twin of the fork above: the probe resolved a revoked row, and the body says so.
      expect(response.parsed_body).to eq(revoked_unauthorized_body)
      # Two: the resolution SELECT, then the failure path's revoked-row lookup. A THIRD would be
      # the failure path wandering.
      expect(statements.grep(/FROM "user_api_keys"/).size).to eq(2)
      expect(statements.grep(/UPDATE "user_api_keys"/).size).to eq(1)
      expect(statements.grep(/FROM "api_keys"/)).to be_empty
      expect(user_key.reload.revoked_at).to be_present
      expect(user_key.reload.last_refused_at).to be_present
    end

    # The miss, on this credential: a LIVE `sgu_` key that fails for another reason cannot exist on
    # this path — `authenticate` returns nil only for an unknown digest, a revoked row, or an
    # archived owner — so the plain miss IS the unknown token: the same two reads (resolution, then
    # the lookup that finds nothing) and NO write. The unattributable 401 stays unattributable.
    # @intent: { entity: "credential seam", action: "leave an unknown user token unattributable", behavior: "an unknown sgu_ token is refused with resolution plus one empty lookup and no write anywhere on either credential table", layer: "request" }
    it "writes nothing for a token that was never a user key" do
      statements = credential_reads do
        get "/api/v1/repositories", headers: bearer("sgu_not-a-key-anywhere")
      end

      expect(response).to have_http_status(:unauthorized)
      # The miss renders the unrecognized body — same fence as its sgk_ twin above: account
      # state stays invisible, the sentence points only at the deployment and the token value.
      expect(response.parsed_body).to eq(unrecognized_unauthorized_body)
      expect(statements.grep(/FROM "user_api_keys"/).size).to eq(2)
      expect(statements.grep(/UPDATE/)).to be_empty
      expect(UserApiKey.where.not(last_refused_at: nil)).to be_empty
    end

    # The cost claim, held on the valid `sgu_` path: a valid presentation never reaches the
    # failure-path lookup at all — the stamping is gated on `authenticate` returning nil. Without
    # this control, an implementation that ran the revoked-row lookup BEFORE the nil check would
    # pass the two examples above (a revoked token finds its row either way) while quietly adding
    # a read to every valid request.
    #
    # ONE read and ONE write here, both owed and neither new: the resolution, and the
    # `last_used_at` stamp every authenticated request has always paid. `/api/v1/repositories`
    # builds its list from `repositories`, not from a second pass over the credential table.
    #
    # The write is asserted to carry no `last_refused_at` rather than the statement population
    # carrying no MENTION of it — unlike the `sgk_` twin above, whose `authenticate` resolves with
    # `SELECT "api_keys".*`, this resolution `eager_load`s the person and so spells every column
    # name into its SELECT list. The column's name rides every valid presentation; what must ride
    # none is the WRITE.
    # @intent: { entity: "credential seam", action: "keep the valid user path flat", behavior: "a valid sgu_ presentation costs resolution plus the last_used_at stamp and never runs the failure-path lookup or a refusal write", layer: "request" }
    it "adds no lookup to a valid presentation" do
      token = user_key.raw_token

      statements = credential_reads do
        get "/api/v1/repositories", headers: bearer(token)
      end

      expect(response).to have_http_status(:ok)
      expect(statements.grep(/FROM "user_api_keys"/).size).to eq(1)
      expect(statements.grep(/UPDATE "user_api_keys"/).size).to eq(1)
      expect(statements.grep(/UPDATE.*last_refused_at/)).to be_empty
    end
  end
  describe "a revoked agent key arriving at an endpoint that accepts the agent credential" do
    # The sga_ member of the fork, at an endpoint that accepts the agent credential
    # (`GET /api/v1/repositories` declares `accepts_user_credential` AND
    # `accepts_agent_credential`). Same body, same cost shape, and the same non-collapse: an
    # `sga_` failure resolves `agent_api_keys` and probes no sibling table.
    # @intent: { entity: "credential seam", action: "attribute a revoked agent-key presentation", behavior: "a revoked sga_ token is refused 401 with the revoked body and stamps last_refused_at on its retained row, costing resolution plus one failure-path lookup plus the write, and no sibling table", layer: "request" }
    it "answers the revoked body and stamps the refused presentation on its row" do
      # Built OUTSIDE the measured block, and on its OWN repository — the file's `repository` let
      # is lazily evaluated, and a mint that lands inside the block counts as the request's
      # statement (the trap the SPGD-952 example at the foot of this file documents).
      agent_key = create_agent_api_key(user: person, repositories: [repository], permissions: [])
      revoked_token = agent_key.raw_token
      agent_key.revoke!

      statements = credential_reads do
        get "/api/v1/repositories", headers: bearer(revoked_token)
      end

      expect(response).to have_http_status(:unauthorized)
      # The same self-identifying body its sgk_ and sgu_ siblings get — the fork is per credential
      # CLASS, not per table.
      expect(response.parsed_body).to eq(revoked_unauthorized_body)
      # The sga_ twin of the cost shape above: the resolution SELECT (the `live` filter empties
      # it), the failure path's one revoked-row lookup, and the stamp. `FROM "api_keys"` is
      # quoted, so it cannot match `agent_api_keys` or `user_api_keys` — the sibling tables must
      # show nothing at all.
      expect(statements.grep(/FROM "agent_api_keys"/).size).to eq(2)
      expect(statements.grep(/UPDATE "agent_api_keys"/).size).to eq(1)
      expect(statements.grep(/FROM "api_keys"/)).to be_empty
      expect(statements.grep(/FROM "user_api_keys"/)).to be_empty
      expect(agent_key.reload.revoked_at).to be_present
      expect(agent_key.reload.last_refused_at).to be_present
    end
  end
  describe "a user key (`sgu_`) at a repository-key endpoint" do
    # @intent: { entity: "credential seam", action: "refuse a user key at show", behavior: "a user key at the repository endpoint answers 401 with the wrong-kind body naming the repository kind the endpoint accepts", layer: "request" }
    it "is refused by GET /api/v1/repository with 401" do
      get "/api/v1/repository", headers: bearer(user_key.raw_token)

      expect(response).to have_http_status(:unauthorized)
      # The other direction of the same door, pinned for the same reason (SPGD-1056): the body
      # names the kind presented and the ONE kind this endpoint accepts —
      # `/api/v1/repository` is `accepts_repository_credential` alone.
      expect(response.parsed_body).to eq(
        wrong_kind_unauthorized_body(
          presented: "a personal key (sgu_)",
          accepted: "a repository key (sgk_)"
        )
      )
    end

    # @intent: { entity: "credential seam", action: "refuse a user key at ingest", behavior: "a user key at the ingest endpoint answers 401 before the payload is read", layer: "request" }
    it "is refused by POST /api/v1/ingest with 401" do
      post "/api/v1/ingest", params: ingest_payload, as: :json,
                             headers: bearer(user_key.raw_token)

      expect(response).to have_http_status(:unauthorized)
    end

    # The specific harm the 401 above prevents, asserted directly: a leaked `nil` repository would
    # not raise where it is written, it would record a run against nothing.
    # @intent: { entity: "credential seam", action: "record nothing", behavior: "the refused ingest writes neither a test run nor an ingest rejection, so a leaked nil repository records nothing against nothing", layer: "request" }
    it "records no run and no rejection from the refused ingest" do
      post "/api/v1/ingest", params: ingest_payload, as: :json,
                             headers: bearer(user_key.raw_token)

      expect(TestRun.count).to eq(0)
      expect(IngestRejection.count).to eq(0)
    end

    # @intent: { entity: "credential seam", action: "leave the key unstamped", behavior: "the refusal leaves the user key last_used_at nil", layer: "request" }
    it "does not stamp the refused key as used" do
      get "/api/v1/repository", headers: bearer(user_key.raw_token)

      expect(user_key.reload.last_used_at).to be_nil
    end
  end

  # SPGD-752 success criterion 4, over HTTP. The model spec proves the resolution site refuses an
  # archived owner; this proves nothing downstream un-refuses it.
  describe "a key belonging to an archived person" do
    # @intent: { entity: "credential seam", action: "retire an archived person", behavior: "archiving the person un-authenticates a token that answered 200 moments earlier", layer: "request" }
    it "stops authenticating the request that worked a moment earlier" do
      get "/api/v1/repositories", headers: bearer(user_key.raw_token)
      expect(response).to have_http_status(:ok)

      person.update!(archived_at: Time.current)

      get "/api/v1/repositories", headers: bearer(user_key.raw_token)
      expect(response).to have_http_status(:unauthorized)
      # SPGD-1056's fence on the miss branch, held on the new body: the row is NOT revoked, so
      # the probe misses and the body is the unrecognized one — asserted equal to the SAME
      # body the unknown-`sgu_` example above pins, which is the byte-identity the fence asks
      # for: a live key refused for account state must read exactly like a token that was
      # never a key, and account state stays undisclosed to whoever is presenting.
      expect(response.parsed_body).to eq(unrecognized_unauthorized_body)
    end
  end

  # `Api::BaseController` fails CLOSED: a controller that has declared no credential answers 401 to
  # everything, valid keys included. That is the safe direction and it is deliberate — but on its
  # own it is silent, and a forgotten declaration would present to whoever holds a key as "my key
  # stopped working" with nothing naming the controller.
  #
  # This is the guard that makes it loud instead, and it is why the trade is acceptable: the
  # omission fails HERE, at the name of the offending class, rather than in production.
  describe "the declaration every endpoint must make" do
    # @intent: { entity: "credential declaration", action: "fail closed", behavior: "the base controller declares no accepted credential, so an undeclared endpoint answers 401 to everything", layer: "request" }
    it "is absent by default, so an endpoint that says nothing accepts nothing" do
      expect(Api::BaseController.accepted_credentials).to be_empty
    end

    # @intent: { entity: "credential declaration", action: "cover every route", behavior: "every routed controller under the api namespace declares its accepted credential, naming any that forgot in the failure message", layer: "request" }
    it "is made by every routed endpoint" do
      undeclared = Rails.application.routes.routes.filter_map { |route|
        controller = route.defaults[:controller]
        next unless controller&.start_with?("api/")

        klass = "#{controller.camelize}Controller".safe_constantize
        klass&.name if klass && klass <= Api::BaseController && klass.accepted_credentials.empty?
      }.uniq

      expect(undeclared).to be_empty,
                            "these endpoints declare no credential and will 401 every request: " \
                            "#{undeclared.join(", ")}"
    end
  end

  # SPGD-952: there are THREE credential classes now, and the dispatch that decides among them
  # still costs nothing because the prefixes are same-length and mutually exclusive — no one of
  # them is a prefix of another, so `authenticate_api_key!`'s scan over the declaration can match
  # at most one class and never has to probe a second table. This is the invariant the base
  # controller's comment rests on; if a fourth credential ships with a prefix that breaks it, it
  # fails HERE, at the invariant, rather than as a doubled read count in production.
  describe "the prefix discipline across every credential class" do
    # @intent: { entity: "credential prefix", action: "keep the dispatch unambiguous", behavior: "every credential prefix is the same length and a prefix of no sibling, so prefix dispatch always names exactly one table", layer: "request" }
    it "keeps every prefix the same length and disjoint from its siblings" do
      prefixes = [ApiKey, UserApiKey, AgentApiKey].map { |klass| klass::TOKEN_PREFIX }

      expect(prefixes.uniq.size).to eq(prefixes.size), "two credential classes share a prefix"
      expect(prefixes.map(&:length).uniq.size).to eq(1), "credential prefixes drifted apart in length"
      prefixes.permutation(2).each do |first, second|
        expect(second).not_to start_with(first),
                              "the #{first.inspect} prefix is a prefix of #{second.inspect}"
      end
    end

    # The third direction of the zero-read refusal, for the credential this slice adds: an `sga_`
    # token at an endpoint that accepts neither the agent nor the person credential is turned
    # away before any table is read.
    #
    # RE-TARGETED (SPGD-984). This example's premise was `POST /api/v1/ingest` — "declares
    # `accepts_repository_credential` ALONE" — and that stopped being true the moment ingest began
    # accepting the agent credential (`Api::V1::IngestsController` now declares both, the agent
    # reaching it at `POST /api/v1/repositories/:repository_id/ingest`). Re-running the old example
    # unchanged would have gone red for the right reason and been "fixed" by loosening it; instead
    # the premise is re-stated. `GET /api/v1/repository` is the honest target now: it is
    # `accepts_repository_credential` alone (`Api::V1::RepositoriesController`), and answers every
    # other credential 401 before a table is read. The ingest endpoint's own agent behaviour —
    # authenticated, so it DOES read `agent_api_keys` — is pinned in `agent_ingest_spec.rb`.
    # @intent: { entity: "credential prefix", action: "refuse an agent key at an undeclaring endpoint", behavior: "an sga_ token at the repository-key-only repository endpoint answers 401 with zero credential reads", layer: "request" }
    it "reads no credential table when an agent key is presented to a repository-key-only endpoint" do
      # Built from its OWN repository rather than the file's `repository` let: that let is
      # evaluated lazily, and referencing it inside the measured block would count the mint as
      # one of the request's statements — the same trap the first example in this file documents.
      repo = create_repository(user: person, github_full_name: "acme/not-reachable")
      token = create_agent_api_key(user: person, repositories: [repo], permissions: []).raw_token

      statements = credential_reads do
        get "/api/v1/repository", headers: bearer(token)
      end

      expect(response).to have_http_status(:unauthorized)
      expect(statements).to be_empty
    end
  end
end
