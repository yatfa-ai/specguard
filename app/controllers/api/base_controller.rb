# frozen_string_literal: true

# Base class for every machine-facing endpoint.
#
# Auth is a Bearer API key. There are now THREE kinds of them, and the distinction is the whole
# subject of this class:
#
#   * `sgk_…` — an `ApiKey`, which speaks for ONE repository and resolves `current_repository`.
#   * `sgu_…` — a `UserApiKey`, which speaks for ONE PERSON and resolves `current_api_user`.
#   * `sga_…` — an `AgentApiKey`, which speaks for NOBODY: it carries its own repository set and
#     permission set, and answers repository questions through `AgentApiKeyPolicy` rather than
#     through any person's rights.
#
# ## "Resolved a key" and "resolved a repository" are two different facts
#
# They used to be one. `authenticate_api_key!` resolved a key and then read its repository
# unconditionally, which was correct while every credential had one, and both shipped endpoints lean
# on it structurally: `Api::V1::IngestsController` passes `current_repository` straight into
# `Ingest::RunRecorder.record(...)` on the strength of "authentication got this far, so there is
# one". A user key reaching that line does not raise where it is written — it arrives as `nil` and
# surfaces as a 500, or worse as telemetry recorded against nothing.
#
# So the requirement is DECLARED, per controller, and it is declared to this class rather than
# checked downstream:
#
#   class Api::V1::IngestsController < Api::BaseController
#     accepts_repository_credential
#
# ## Failing closed, and what that costs
#
# A controller that declares NOTHING answers 401 to everything, including a perfectly valid key.
# That is deliberate and it is the safe direction: the alternative default — accept whichever
# credential the caller happened to send — hands a new endpoint the union of every credential
# surface there is, on the
# day somebody forgets a line, and nothing in the response would say so. Be honest about the cost:
# at runtime a missing declaration presents as "my key stopped working" rather than as an error
# naming the controller. That is what makes the trade acceptable rather than merely safe:
# `spec/requests/api/v1/credential_seam_spec.rb` walks the route table and fails, by class name, on
# any routed subclass that has declared nothing — so the omission is loud where it is cheap to fix
# and silent only where being silent is also being safe.
#
# ## One indexed read, still
#
# The prefix is checked BEFORE any lookup, against the classes this controller accepts — a scan of
# the declaration, not of any table, and at most one class can match because the prefixes are
# same-length and mutually exclusive. So a repository key sent to a user-key endpoint (or either
# sent to an endpoint accepting neither) is refused with no query at all, and a valid presentation
# costs exactly the single `find_by` on a unique digest index that resolution has always been.
# Probing tables per request would have been the naive shape; it still is.
#
# `bind_principal` is part of that claim, not an exception to it. It runs on every authenticated
# request, and reading the principal is free only because resolution brings it back in the SAME
# statement: `UserApiKey.authenticate` uses `eager_load(:user)` rather than `joins(:user)` for
# exactly this reason, and its comment spells out the difference. `ApiKey`'s branch is not the same
# shape and is not held to the same claim — `current_repository` is the endpoint's PAYLOAD, was
# never joined against, and costs its own read by design.
#
# This paragraph is a measured claim rather than an asserted one, and the measurement is scoped to
# match it: `spec/requests/api/v1/credential_seam_spec.rb` counts a whole valid presentation across
# BOTH credential tables AND `users`, so a second read of the person fails there. A guard filtered
# to the credential tables alone would report "exactly one read" while the request made two, which
# is precisely how this paragraph came to be wrong once already.
class Api::BaseController < ActionController::API
  # The credential classes this endpoint accepts — a subset of {ApiKey, UserApiKey, AgentApiKey},
  # empty for "has not said, therefore nothing". Set through the macros below rather than assigned
  # directly, so the declaration reads as a sentence in the subclass and greps as one.
  #
  # It is an ARRAY now rather than the single class it was, because the plural endpoints answer to
  # a person's `sgu_` key AND to the `sga_` agent credential, and the one-class shape had no way to
  # say that. What did NOT change is the discipline the single class enforced: an endpoint accepts
  # only the credential classes it names, a token whose prefix matches none of them is refused
  # before any table is read, and an endpoint that declares nothing still answers 401 to
  # everything. Every prefix match in the array resolves exactly one table — the prefixes are
  # same-length and mutually exclusive (the discipline `UserApiKey::TOKEN_PREFIX` documents, and
  # the seam spec walks), so "which credential is this?" is answered by the token's first four
  # characters and never by probing.
  #
  # `instance_accessor: false` because a public instance method on a controller is a routable
  # action, and this one is configuration rather than behaviour.
  class_attribute :accepted_credentials, instance_accessor: false, default: [].freeze

  before_action :authenticate_api_key!

  # The resolve-and-authorize seam for a repository named in the URL — the SAME implementation the
  # browser tree authorizes with (`ApplicationController` includes the same module), so a change to
  # who may do what cannot land on one surface and miss the other. See the module's header for the
  # `authorizing_user` seam this class answers below, and for why the 404-vs-403 fork it carries is
  # rendered here as JSON rather than left to Rails' default public-exception page (the two
  # `rescue_from` registrations immediately below).
  include RepositoryAuthorization

  # The web tree answers the middleware mapping in `config/application.rb` for these exceptions;
  # an `ActionController::API` has no equivalent wiring, and an escaped raise would render Rails'
  # default public-exception body instead of this controller's own JSON shape. So the fork's two
  # halves are each caught HERE, at the base every machine endpoint inherits from, and rendered
  # with the renderers below — preserving the property the concern exists to carry: a non-member
  # learns nothing of the repository's existence (404), a member missing the capability is told
  # the truth (403 — which right was missing and what to do about it, via `render_not_authorized`),
  # and both bodies are the API's own rather than HTML.
  rescue_from ActiveRecord::RecordNotFound, with: :render_not_found
  rescue_from SpecGuard::NotAuthorized, with: :render_not_authorized

  # This endpoint needs `current_repository`. A `sgu_` user key gets 401 here.
  def self.accepts_repository_credential
    accept_credential ApiKey
  end

  # This endpoint needs `current_api_user`. A `sgk_` repository key gets 401 here.
  def self.accepts_user_credential
    accept_credential UserApiKey
  end

  # This endpoint also answers to an `sga_` agent credential, whose own repository set and
  # permission set bound every action it reaches (see `AgentApiKeyPolicy`). Declared ALONGSIDE
  # `accepts_user_credential`, never instead of it: the agent credential is the bounded form of
  # what the person credential carries, and the bounds travel with it — a request it reaches is
  # answered against the KEY's set and permissions through `AgentApiKeyPolicy`, never against any
  # person's rights (SPGD-973 opened the mutating verbs to it on exactly those terms; the verbs
  # that must act AS a person still guard themselves with `require_person_credential`).
  def self.accepts_agent_credential
    accept_credential AgentApiKey
  end

  # The one writer behind the three macros. `|` dedupes so a doubled declaration is idempotent
  # rather than a doubled array, and the frozen assignment is what makes each subclass's set its
  # own rather than a shared mutable default.
  def self.accept_credential(klass)
    self.accepted_credentials = (accepted_credentials | [klass]).freeze
  end

  private

  # Private on purpose: a public method on a controller is a routable action.
  #
  # `current_repository` is NOT in this list any more: it is supplied by `RepositoryAuthorization`
  # (included above), which resolves the repository named in the URL and authorizes a capability
  # against it. For a repository-credential endpoint the attribute reader's old behaviour is
  # preserved exactly: `bind_principal` sets `@current_repository` during authentication, and the
  # concern's `current_repository` called with no capability returns that memoized value without
  # consulting `params` at all — the ingest contract, where the credential IS the authorization.
  # For a user-credential endpoint it resolves `params[:repository_id]`/`params[:id]` and
  # authorizes, which is the mutating half this slice ships.
  #
  # `current_api_user` rather than `current_user`: the name `current_user` means "the person holding
  # this browser session" everywhere else in this application
  # (`ApplicationController#current_user`), and this is a different thing arrived at a different way
  # — a person named by a token, with no session anywhere near it.
  attr_reader :current_api_key, :current_api_user

  # How `RepositoryAuthorization` names THIS tree's principal. The API's principal is the person a
  # `sgu_` key speaks for — `current_api_user` — which is a different thing, arrived at a different
  # way, from the web tree's `current_user`, and the two names stay separate on purpose. See the
  # module's header; the web tree answers the same seam with `current_user`.
  def authorizing_user
    current_api_user
  end

  def authenticate_api_key!
    credentials = self.class.accepted_credentials
    # See "Failing closed" above. Not an exception: a misconfiguration must not be distinguishable
    # from a bad key by anyone holding one.
    return render_unauthorized if credentials.empty?

    token = bearer_token
    # "No token" is the one cause a caller can fix blind — send the header — so it is named,
    # rather than folded into a generic body that leaves them guessing which of several things
    # went wrong.
    if token.blank?
      return render_unauthorized(reason: "missing", message: MISSING_TOKEN_MESSAGE)
    end

    # The prefix decides WHICH table before any of them is read — and, on a mismatch, that no
    # table is read at all. With more than one accepted credential this is a scan over the
    # DECLARATION, not over the database: the prefixes are same-length and mutually exclusive
    # (see `accepted_credentials`), so at most one class matches and the scan reads nothing.
    credential = credentials.find { |klass| token.start_with?(klass::TOKEN_PREFIX) }

    unless credential
      # The prefix missed this endpoint's declaration, and the miss has two causes a caller
      # tells apart differently: a token that is not a SpecGuard key at all, and a key of a
      # KIND this endpoint does not take. `token_kind` classifies in memory — a scan over the
      # three minted classes' constants, the same three-member list
      # `attribute_refused_revocation` guards with — so this path reads no table either, and
      # the zero-read claim the seam spec pins on the prefix miss survives the disclosure.
      kind = token_kind(token)
      if kind
        return render_unauthorized(reason: "wrong_kind", message: wrong_kind_message(kind))
      end

      return render_unauthorized(
        reason: "not_a_specguard_key", message: NOT_A_SPECGUARD_KEY_MESSAGE
      )
    end

    @current_api_key = credential.authenticate(token)
    if @current_api_key.nil?
      # The probe's return value is the one bit this 401 is allowed to disclose, and the caller
      # has already paid for it: the digest resolved a REVOKED row, and only someone presenting
      # the exact token can land on that hit (the lookup runs on the digest they carried). So
      # tell the holder what the platform already knows and what to do about it — "revoked"
      # forks to mint-a-replacement, the opposite remedy from the unrecognized sentence the
      # same nil resolves to when the digest misses. `specguard-ruby` renders this `message`
      # into the CI failure line with zero client changes; the MCP bridge and direct consumers
      # read the body raw.
      #
      # The miss — a token that was never a key, or a live key refused for ACCOUNT state (an
      # archived owner) — renders `reason: "unrecognized"`, whose sentence is composed to hold
      # for BOTH: it points at the deployment that issued the key and at the token value, and
      # never at account state, so an unknown token and an archived-owner refusal stay
      # indistinguishable to whoever is presenting. `error:` stays "unauthorized" on both
      # branches (machine consumers branch on it); neither body carries row metadata — no
      # name, no owner, no timestamp.
      if attribute_refused_revocation(token, credential)
        render_unauthorized(reason: "revoked", message: REVOKED_CREDENTIAL_MESSAGE)
      else
        render_unauthorized(reason: "unrecognized", message: UNRECOGNIZED_CREDENTIAL_MESSAGE)
      end
      return
    end

    bind_principal
    @current_api_key.touch_last_used!
  end

  # The kind of credential a token's prefix names, among the three the platform mints — or nil
  # when the prefix matches none of them. An in-memory scan over the three classes' constants,
  # never a table read: it runs only on the prefix-miss path, to tell "a KIND this endpoint does
  # not take" from "not a SpecGuard key at all", and the same-length/mutually-exclusive
  # discipline (see `accepted_credentials`) guarantees at most one match. The three-member list
  # is the same one `attribute_refused_revocation` guards with; a fourth credential kind joins
  # both lists or neither.
  def token_kind(token)
    [ApiKey, UserApiKey, AgentApiKey].find { |klass| token.start_with?(klass::TOKEN_PREFIX) }
  end

  # The wrong-kind sentence, composed from the DECLARATION — `accepted_credentials` through
  # `CREDENTIAL_KIND_LABELS` — so an endpoint that accepts two kinds names exactly those two and
  # an endpoint that accepts one names exactly that one. The kind presented is named by its
  # prefix alone: the sentence says what the token IS, never whether it is valid, and it ends
  # with the guidance the cause is owed — use one of the kinds listed, and if the key works on
  # an endpoint that accepts its kind, it is not the problem here.
  def wrong_kind_message(presented_kind)
    presented = CREDENTIAL_KIND_LABELS.fetch(presented_kind)
    accepted = self.class.accepted_credentials.map { |klass| CREDENTIAL_KIND_LABELS.fetch(klass) }

    "That token is #{presented}, and this endpoint answers to #{accepted.join(' or ')}. " \
      "Send one of those kinds — if the key works on an endpoint that accepts its kind, " \
      "it is not the problem here."
  end

  # THE ONE 401 THE PLATFORM OWNS A ROW FOR — and the only write on the failure path.
  #
  # `authenticate` returning nil resolves no principal, so the 401 itself writes nothing and stays
  # unattributable in general. A REVOKED RETIRED CREDENTIAL is the exception this method closes,
  # for the three classes that have a revocation lifecycle: `ApiKey` (`sgk_`, one repository),
  # `UserApiKey` (`sgu_`, the person) and `AgentApiKey` (`sga_`, the bounded set). For each, the
  # row still exists (`revoke!` retires rather than deletes), the digest still names it, and this
  # platform stamped the instant the token was retired — so the refused presentation is a fact
  # about a row this application owns, the same criterion `credential_health` already states for
  # reporting a 401 it did not observe. Stamping `last_refused_at` is what lets a surface that
  # reads it say "a key you revoked is still being presented" instead of "Not connected yet" —
  # for a revoked `sgk_` key, the credential-health block on the repository overview
  # (`RepositoryOverview#serialized_credential_health`); for a revoked `sga_` key, the owner's
  # /account and the agent-key triage route (`GET
  # repositories/:repository_id/agent_keys/presented_revoked`); for a revoked `sgu_` key, the
  # personal-keys table on the same /account (SPGD-943) — the surface an agent or MCP client
  # holding that token cannot read, but the person who handed it out can.
  #
  # COST, and the shape it is held to: at most ONE indexed read — the same unique digest index
  # resolution uses, with `revoked_at` checked on the row it returns — plus, on a hit, the stamp.
  # No write on a miss: an unknown token (never a key for anything) stays unattributable, and
  # nothing is synthesized for it. A VALID presentation never reaches this method at all, so it
  # still costs exactly the one resolving read the seam spec pins.
  #
  # The per-class lookup (`credential.revoked`, `credential.digest`) rather than an `ApiKey`-only
  # spelling under a widened guard: every class on the list carries the identical contract
  # (`scope :revoked`, SHA-256 `self.digest`, unique `token_digest` index), so ONE line answers
  # for all and a fourth retired-credential class joins by adding itself to the list, not by
  # copying a query.
  #
  # The list is the whole guard, and it is per CLASS, never per table: each credential is probed
  # ONLY for a token already addressed to it — the class the prefix check above already decided —
  # so an `sgu_` failure probes `user_api_keys` and never `api_keys`, and the reverse. This used
  # to be an `ApiKey`-only guard whose comment stated `UserApiKey`'s exclusion as a fact about
  # the schema (`revoked_at` was not its column) and asked that any widening be deliberate rather
  # than accidental; this is that deliberate widening (SPGD-943 — the row is now kept and stamped
  # by `revoke!` rather than destroyed). `credential_seam_spec.rb` holds the non-collapse on
  # every credential, counted over the credential tables together.
  #
  # Returns the row it resolved — the distinguishing datum the 401 fork renders on — and `nil`
  # on a miss, so the caller tells a revoked credential from every other 401 cause WITHOUT a
  # second lookup: the same read that stamps the refusal is the read that decides the body. The
  # cost contract is unchanged: one indexed read plus, on a hit, the stamp.
  def attribute_refused_revocation(token, credential)
    return unless [ApiKey, UserApiKey, AgentApiKey].include?(credential)

    refused = credential.revoked.find_by(token_digest: credential.digest(token))
    refused&.touch_last_refused!
    refused
  end

  # The one place the credentials diverge after resolution. A `case` rather than a polymorphic
  # method on the models: `ApiKey` is deliberately untouched by this change (its guarantees are what
  # the separate-table decision exists to preserve), so the knowledge of what each key binds to
  # lives here, where the distinction is already the subject.
  #
  # `AgentApiKey` binds NOTHING beyond the key already held in `@current_api_key` — that is the
  # credential's whole point. A `sgu_` key binds a person and inherits their rights; an `sga_` key
  # resolves to itself and carries its own boundaries, which is why the principal the authorization
  # concern sees is the key (see `build_repository_policy` below) and there is no person anywhere
  # in the request.
  def bind_principal
    case @current_api_key
    when ApiKey      then @current_repository = @current_api_key.repository
    when UserApiKey  then @current_api_user   = @current_api_key.user
    when AgentApiKey then # the key itself is the principal; there is nobody to bind
    end
  end

  # WHO A WRITE IS ATTRIBUTED TO, under whichever credential presented itself. The person-anchored
  # answer (`current_api_user`) is nil under an agent credential — `bind_principal` binds nothing
  # for one by design — and a write that needs a user in whose name it happened must not fall back
  # to one: `RepositoryMembership#grantor_holds_every_granted_permission` fails OPEN on a nil
  # grantor, so a nil here would not merely mislabel the row, it would switch the grantor bound
  # off (the exact two-step escalation SPGD-103 shipped that validation to close; SPGD-117 rules
  # the decision not backfillable). So the agent credential names the only person the key descends
  # from: its OWNER. Defensible because the mint-time bound (`AgentApiKey#owner_holds_every_
  # granted_permission`) already measured the key against that same person's rights, and
  # `agent_api_keys.user_id` is `NOT NULL`, so the owner is always resolvable. Cost, stated rather
  # than hidden: the row reads as the owner's act, not the key's — an audit-precision trade for a
  # bound that stays live.
  #
  # Only the two person/agent controllers ever call this; a `sgk_` key is turned away by their
  # prefix declaration before any action runs, so the `else` arm is the person credential.
  def attributed_user
    agent_credential? ? @current_api_key.user : current_api_user
  end

  # The one credential question the write seams above need, named once rather than re-asked as an
  # `@current_api_key.is_a?(AgentApiKey)` at each of them. `build_repository_policy` and
  # `authorized_repositories` predate it and keep their inline spelling: their branches ARE the
  # credential dispatch (which policy answers, which read boundary applies), not a yes/no ask.
  def agent_credential?
    @current_api_key.is_a?(AgentApiKey)
  end

  # HOW THE AGENT CREDENTIAL ANSWERS REPOSITORY QUESTIONS. `RepositoryAuthorization`'s default
  # builds the person policy (`RepositoryPolicy.new(authorizing_user, …)`), which is the right
  # answer for the web tree and for a `sgu_` key and the WRONG answer for an `sga_` key: it would
  # measure the request against `current_api_user` — nil here, and a person's membership rights
  # even if one were bound — rather than against the boundaries the key itself carries. So the
  # branch lives HERE, next to `bind_principal`, where the knowledge of what each credential is
  # already lives, and the concern keeps asking its protocol questions (`member?` / `can?`) of
  # whichever policy this hands back. The 404-vs-403 fork is thereby shared, not re-decided: an
  # agent key out of set is a 404, in set without the permission a 403, exactly as for a person.
  def build_repository_policy(repository)
    if @current_api_key.is_a?(AgentApiKey)
      AgentApiKeyPolicy.new(@current_api_key, repository)
    else
      super
    end
  end

  # THE READ BOUNDARY AS A RELATION — the repositories this credential may list and name by id.
  # For a person credential that is `Repository.accessible_by` (owned UNION shared-with-them);
  # for an agent credential it is the key's own set, mint-time fixed — deliberately NOT
  # `accessible_by` of anybody, because the key holds nobody's rights. The plural endpoints
  # scope through this one method, so a repository outside whichever boundary applies never
  # enters a query, let alone a response.
  def authorized_repositories
    if @current_api_key.is_a?(AgentApiKey)
      @current_api_key.repositories
    else
      Repository.accessible_by(current_api_user)
    end
  end

  # THE `sga_` KEY'S REPOSITORY WHEN IT NEEDS NO NAMING — the one repository a key covers, or nil
  # when it covers none or several. Read off the key's own set (`AgentApiKey#repositories`), never
  # off the request: ordered and bounded at two rows because "exactly one" needs no more, so a key
  # over a hundred repositories costs the same read as one over two. Callers only ask under an agent
  # credential.
  def sole_agent_repository
    repositories = @current_api_key.repositories.order(:id).limit(2).to_a
    repositories.first if repositories.one?
  end

  # HOW MANY NAMES THE "NAME THE REPOSITORY" REFUSAL LISTS before it says "and N more".
  AGENT_REPOSITORY_LISTING_CAP = 20

  # THE `reason` OF THAT REFUSAL, the machine-readable cause a client branches on to tell this one
  # 400 (a setup refusal: nothing was read) from every payload verdict. One definition, because
  # `/docs/integrate` prints it and a literal retyped there could drift from what this renders.
  REPOSITORY_REQUIRED_REASON = "repository_required"

  # THE SHARED GATE OF THE TWO RUN-WRITE ROUTES (`POST /api/v1/ingest`, `POST /api/v1/coverage`)
  # under an `sga_` credential, run before the body is read. `route` is the path suffix of the
  # repository-bearing form (`"ingest"`, `"coverage"`), `verb` the sentence's object.
  #
  # The repository is read from `request.path_parameters`, NOT `params`: `params` merges the JSON
  # body in, so a body-borne `repository_id` would otherwise stand in for the path segment the
  # owner settled on (SPGD-984), which the boundary recorder cannot see when it is the body that
  # is unreadable. With the path naming one, the standard fork answers (404 outside the key's set,
  # 403 inside it without `runs.ingest`). With the path naming none:
  #
  #   * a key covering exactly ONE repository has nothing to disambiguate — it is bound here
  #     (`@current_repository`, which `current_repository` memoizes with `||=`, so the body is
  #     never consulted) and runs the SAME `runs_ingest` fork, so a key lacking the right still
  #     gets the named-right 403;
  #   * a key covering several answers a legible 400 that lists them and names both fixes. The
  #     list is the key's own set, so it discloses nothing the key could not already read.
  def authorize_agent_run_write!(route:, verb:)
    if request.path_parameters[:repository_id].blank?
      @current_repository = sole_agent_repository
      if @current_repository.nil?
        return render_bad_request(unnamed_agent_repository_message(route, verb), reason: REPOSITORY_REQUIRED_REASON)
      end
    end

    current_repository(:runs_ingest)
  end

  def unnamed_agent_repository_message(route, verb)
    scope = @current_api_key.repositories.order(:github_full_name)
    names = scope.limit(AGENT_REPOSITORY_LISTING_CAP).pluck(:github_full_name)
    # A key whose every repository has since been deleted covers nothing: answered as the
    # standard out-of-set 404 rather than a 400 listing no names.
    raise ActiveRecord::RecordNotFound, "No repository with that id is available to this key." if names.empty?

    remaining = scope.count - names.size
    listing = names.join(", ")
    listing += " and #{remaining} more" if remaining.positive?

    ["This agent key covers several repositories (#{listing}), so the request must name the one to " \
     "#{verb}: POST /api/v1/repositories/<owner/name>/#{route}, or set SPECGUARD_REPOSITORY_ID."]
  end

  # THE GUARD FOR ACTIONS THAT MUST ACT AS A PERSON. A controller that accepts the agent
  # credential accepts it for everything its own permission set covers — the mutating verbs ride
  # the same `AgentApiKeyPolicy` capability gate the reads do, since SPGD-973. What is still
  # refused here is the PERSON-ANCHORED residue: the actions whose gate is not a permission at
  # all — registering (a `GithubRegistrationGrant` only a browser session produced) and renaming
  # (`:owner`, and `AgentApiKeyPolicy#owner?` is `false` by construction) — declared per action
  # with `before_action … only:`, because the seam is controller-scoped and the narrowing is the
  # endpoint's own sentence.
  #
  # 403, not 401: the token is valid and of a class this endpoint accepts — "a valid Bearer API
  # key is required" would be a lie. What is refused is the ACT: an agent key cannot act as a
  # person, which is the same authenticated-but-not-yours shape every other 403 on this surface
  # carries. On the only two classes a multi-credential endpoint can resolve, this passes
  # `UserApiKey` and refuses `AgentApiKey`; a `sgk_` key can never reach a controller that does
  # not accept it, because the prefix turns it away first.
  def require_person_credential
    return if @current_api_key.is_a?(UserApiKey)

    render_forbidden("This action requires a personal key — an agent key cannot act as a person.")
  end

  def bearer_token
    header = request.headers["Authorization"].to_s
    match = header.match(/\ABearer\s+(?<token>.+)\z/i)

    match && match[:token].strip
  end

  # The revoked branch's sentence — the remedy, not the history. It names the revocation and the
  # one action that fixes it, and deliberately nothing else: no name, no owner, no
  # `revoked_at`/`last_refused_at`, because the holder of a dead token is entitled to the fact of
  # the revocation, not to a read of the row.
  REVOKED_CREDENTIAL_MESSAGE =
    "This API key has been revoked. Mint a replacement key and update whatever presents this one."

  # The three reason-bearing sentences a prefix or digest miss can render, and the prefix → label
  # map `wrong_kind_message` composes from. Each names its cause and ends with the next step,
  # and none of them names a row: the caller is unauthenticated by definition. The kind labels
  # cover the three minted credentials — the same three-member list `token_kind` and
  # `attribute_refused_revocation` walk — so `fetch` fails loudly rather than renders a blank
  # if a fourth kind is ever added without its label.
  MISSING_TOKEN_MESSAGE =
    "No Bearer token was sent. Send the header as Authorization: Bearer <key>; " \
    "SpecGuard keys start with sgk_, sgu_ or sga_."

  NOT_A_SPECGUARD_KEY_MESSAGE =
    "That token is not a SpecGuard key — SpecGuard keys start with sgk_ (repository), " \
    "sgu_ (personal) or sga_ (agent). Check that the whole key value was copied."

  # The miss sentence, and the fence it is composed under: a token that was never a key and a
  # live key refused for ACCOUNT state (an archived owner) resolve to the same nil from
  # `authenticate`, and this sentence must serve both — it points at the deployment and at the
  # token value, never at account state, so whoever is presenting learns nothing about whether
  # their key belongs to someone whose account has moved on.
  UNRECOGNIZED_CREDENTIAL_MESSAGE =
    "This deployment does not recognise that key. Check that SPECGUARD_ENDPOINT points at " \
    "the deployment that issued it, and that the whole key value was copied."

  # The 403's sentences (`render_not_authorized` composes from these), with the stored permission
  # string interpolated in. Each names the missing right and ends in the step that fixes it, and
  # the fork between them is the credential's own: a personal key's rights move with a grant the
  # owner can make now, while an agent key's permission set is mint-time-fixed, so "ask the
  # owner" is not advice an `sga_` caller can act on — minting a new key with the permission
  # ticked is. The owner-only sentence has no permission to interpolate: OWNER_ONLY is a sentinel
  # rather than a storable string, and no grant carries it.
  MISSING_PERMISSION_PERSON_MESSAGE =
    "This key lacks the `%{permission}` permission on this repository. " \
    "Ask the repository owner to grant it."

  MISSING_PERMISSION_AGENT_MESSAGE =
    "This agent key lacks the `%{permission}` permission on this repository. An agent key's " \
    "permissions are fixed when it is minted — mint a new agent key with that permission ticked."

  OWNER_ONLY_MESSAGE =
    "This action is reserved for the repository owner, and no permission grants it."

  CREDENTIAL_KIND_LABELS = {
    ApiKey => "a repository key (sgk_)",
    UserApiKey => "a personal key (sgu_)",
    AgentApiKey => "an agent key (sga_)"
  }.freeze

  # The 401 body's shape: `error`, an optional `reason`, `message`. The generic body — the
  # defaults — is what the fail-closed empty declaration renders, byte-for-byte what a 401 has
  # always rendered, and pinned whole by `spec/controllers/api/base_controller_spec.rb` so a
  # future widening cannot silently narrow that disclosure: a misconfiguration must not be
  # distinguishable from a bad key by anyone holding one. Every OTHER cause this class issues
  # passes both a `reason:` and its own sentence — `missing`, `not_a_specguard_key`,
  # `wrong_kind`, `unrecognized`, `revoked` — each composed to name the cause and end with the
  # next step, and each derived from the declaration or the presented token's prefix rather
  # than from any table the request did not already pay for.
  #
  # `error:` stays `"unauthorized"` on every branch — machine consumers branch on it — and a
  # reason-bearing body carries no row metadata in either shape: the caller is unauthenticated
  # by definition, and the revoked caller has learned all they get to learn — that this digest
  # names a revoked credential (the industry-standard disclosure; RFC 6750's `invalid_token` is
  # the same shape).
  def render_unauthorized(message: "A valid Bearer API key is required.", reason: nil)
    body = { error: "unauthorized" }
    body[:reason] = reason if reason
    body[:message] = message
    render json: body, status: :unauthorized
  end

  # ⭐ THE ANSWER FOR "YOU MAY NOT SEE THIS", AND FOR "THIS DOES NOT EXIST", DELIBERATELY THE SAME
  # ONE. A member route scoped through `Repository.accessible_by(current_api_user)` never has the
  # forbidden row in hand to refuse — it was not in the relation — so there is no 403 to render and
  # no query that would establish one. Answering 403 would require asking a SECOND, unscoped
  # question purely to tell a caller that something they cannot open is nevertheless there, which
  # discloses the existence of every repository on the platform to anyone willing to enumerate ids.
  #
  # So the two states are indistinguishable from outside, and that is the property rather than a
  # limitation of the implementation. See `Api::V1::UserRepositoriesController#show`.
  #
  # No `details`: a 404 has nothing per-field to say, and the id is already in the caller's URL.
  def render_not_found(message = "The requested resource could not be found.")
    render json: { error: "not_found", message: message }, status: :not_found
  end

  # THE 403 THAT NAMES THE MISSING RIGHT. `RepositoryAuthorization#authorize_repository!` raises
  # with the capability whose check refused the request, and this handler renders the body the
  # caller can act on: `reason` forks the two shapes (`missing_permission` for a stored
  # permission, `owner_only` for the owner-only sentinel), `permission` carries the stored string
  # the request required, and `message` ends in the next step — for a personal key, ask the
  # repository owner; for an agent key, mint a new agent key with that permission ticked, because
  # an agent key's permission set is fixed when the key is minted and cannot be granted later.
  #
  # The disclosure, and why it is safe: `permission` names the right the caller's OWN request
  # required — nothing the request did not already assert — and the 403 arm is reachable only by
  # an existing member who can already see the repository (the 404 arm keeps everyone else out).
  # The body never lists what the key DOES hold; a caller that wants its own grant reads the
  # `agent_credential` block `Api::V1::UserRepositoriesController` serves under `sga_`.
  #
  # A raise with no capability (zero-argument construction) falls back to `render_forbidden`
  # byte-for-byte as before, so a raiser with nothing to name stays unchanged.
  def render_not_authorized(exception)
    capability = exception.capability
    return render_forbidden unless capability

    permission = RepositoryPolicy::CAPABILITIES.fetch(capability.to_sym)

    if permission == RepositoryPolicy::OWNER_ONLY
      return render json: { error: "forbidden", reason: "owner_only",
                            message: OWNER_ONLY_MESSAGE },
                    status: :forbidden
    end

    message =
      if agent_credential?
        format(MISSING_PERMISSION_AGENT_MESSAGE, permission: permission)
      else
        format(MISSING_PERMISSION_PERSON_MESSAGE, permission: permission)
      end

    render json: { error: "forbidden", reason: "missing_permission",
                   permission: permission, message: message },
           status: :forbidden
  end

  # The OTHER half of the fork `RepositoryAuthorization` carries — and, since the capability
  # raised with it is named by `render_not_authorized` above, the renderer for the refusals that
  # carry NO capability: the person-anchored guard (`require_person_credential`) composes its own
  # sentence and has no permission to name, and a zero-argument `SpecGuard::NotAuthorized` falls
  # back to the default message here. Unlike the 404 above there is a real row and a real
  # permission in hand, so the caller is owed the truth rather than silence — 404 here would be a
  # lie to someone who can already see the repository.
  def render_forbidden(message = "You do not have permission to do that on this repository.")
    render json: { error: "forbidden", message: message }, status: :forbidden
  end

  # `details` carries every validation failure; `message` repeats the first so a client that reads
  # only the two conventional keys still learns which spec is at fault.
  #
  # `reason` is the machine-readable cause, present ONLY when given — the same slot
  # `render_unauthorized` and the 403 bodies carry — so a client can tell a setup refusal from a
  # payload verdict. Callers that pass none keep a body with no `reason` key at all.
  def render_bad_request(details, reason: nil)
    details = Array(details)

    body = { error: "bad_request",
             message: details.first || "The request could not be understood.",
             details: details }
    body[:reason] = reason if reason

    render json: body, status: :bad_request
  end
end
