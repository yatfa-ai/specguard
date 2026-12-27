Rails.application.routes.draw do
  root "pages#home"

  # The public integration guide (SPGD-705). Deliberately outside every authentication gate, and
  # that is the requirement rather than an oversight: its intended reader is as often an AI coding
  # agent handed nothing but this URL as it is a person, and such an agent has no session and
  # cannot acquire one. It documents the two CI-facing `api/v1` routes declared below — the ones a
  # repository's own `sgk_` key answers — and promises nothing beyond them, so there is nothing on
  # it a signed-out reader must not see.
  #
  # `/docs/…` rather than a bare `/integrate` so the next document has an obvious home; the named
  # helper is `integration_guide_path`, which is what the repository page's agent-prompt block
  # builds its URL from — the prompt is only correct because it points at this page, so the two
  # must not be able to drift apart through a hand-written string.
  get "docs/integrate", to: "pages#integrate", as: :integration_guide

  # The administration guide (SPGD-762) — the document the reservation above anticipated.
  #
  # Same charter and same reason for being ungated as `integrate`, but a different SCOPE: that page
  # documents the CI-facing `sgk_` surface, this one documents the `sgu_` administration surface —
  # `get "repositories"` and `post "repositories"` below, the ones a PERSON's key answers. Splitting
  # them by credential rather than by count is what lets each page state its boundary as something
  # that stays true when a fifth route lands.
  #
  # It exists because registering over the API has a precondition stated nowhere in advance: a
  # `GithubRegistrationGrant` is captured only when a browser lists repositories, and expires after
  # `GithubRegistrationGrant::MAX_AGE`. Until this page, the only surface that ever said so was the
  # 400 that had already refused the request.
  get "docs/administer", to: "pages#administer", as: :administration_guide

  # --- Human auth: GitHub OAuth -------------------------------------------------
  # Identity only. This asks GitHub for a handle, an avatar and an email address, and has never
  # asked for more — repository access is a separate thing entirely, below.
  post  "/auth/github",          to: "sessions#passthru", as: :github_auth
  get   "/auth/github/callback", to: "sessions#create"
  post  "/auth/github/callback", to: "sessions#create"
  get   "/auth/failure",         to: "sessions#failure"
  delete "/sign_out",            to: "sessions#destroy", as: :sign_out

  # --- Repository access: GitHub App installation --------------------------------
  # Connecting repositories is installing the SpecGuard GitHub App on them and picking them in
  # GitHub's own picker. POST going out (CSRF-protected, so nobody else can start the flow for a
  # signed-in user); GET coming back, because GitHub redirects a browser to it.
  #
  # `authorize` is the smaller of the two ways out: it asks GitHub only for a credential that speaks
  # for the signed-in user, which every session needs before it can read anything and which a user
  # who has already authorized the App is granted without seeing a screen. It is what the reconnect
  # button posts to, and it exists so that needing a credential does not walk somebody through the
  # repository picker again.
  #
  # The callback path is configured on the App itself on github.com — as BOTH its callback URL and
  # its setup URL, which is why one action serves both journeys. Renaming it here without changing
  # it there sends every returning user to a 404 with no error anywhere.
  post "/github/installation",           to: "github_installations#create",    as: :github_installation
  post "/github/installation/authorize", to: "github_installations#authorize",
                                         as: :github_installation_authorize
  get  "/github/installation/callback",  to: "github_installations#callback",
                                         as: :github_installation_callback

  # Dropping SpecGuard's record of one connected account, from `/account`. The only one of the four
  # that talks to nobody: `create` and `authorize` send the user to github.com and `callback` reads
  # what GitHub answered, while this deletes a row we wrote and stops there.
  #
  # DELETE on a member path, so the id is a path segment rather than a query parameter and Rails'
  # CSRF check applies — the same shape the account key's own Revoke takes. The id is scoped through
  # `current_user.github_installations` in the action, so one typed into the URL bar reaches nobody
  # else's row.
  delete "/github/installation/:id", to: "github_installations#destroy",
                                     as: :github_installation_disconnect

  # --- Dashboard ----------------------------------------------------------------
  resources :repositories, only: %i[index new create show edit update destroy] do
    # Registering a whole GitHub organization at once (SPGD-355). A COLLECTION route deliberately:
    # `/repositories/bulk` sits in the same path space as `/repositories/:id`, and Rails emits
    # collection routes ahead of member ones, so the literal segment cannot be swallowed as an id.
    # Declaring it as a sibling `resource` outside this block would depend on file ordering to stay
    # correct, which is not a property to rest a route on.
    #
    # Both verbs answer at one path: the GET chooses (an organization, then its repositories, via
    # `?organization=`), the POST performs. One name — `bulk_repositories_path` — for both, because
    # the form posts back to the page it was rendered from.
    collection do
      get "bulk", to: "bulk_registrations#new", as: :bulk
      post "bulk", to: "bulk_registrations#create"
    end

    resources :api_keys, only: %i[create destroy] do
      # A member POST, not a second collection `create`: rotation changes an existing key in place
      # and the route has to name which one. See ApiKeysController#regenerate.
      post :regenerate, on: :member
    end

    # THE AGENT CREDENTIAL'S REPOSITORY-SIDE REVOKER (SPGD-989) — DELETE-only, because a
    # repository page mints no `sga_` key (minting is /account's, where the grant is chosen) and
    # offers no rotation (the model has no `regenerate!`, deliberately). Only `destroy` was
    # missing: retiring an outliving key through the same `keys.manage` gate that already retires
    # `sgk_` keys, from the page that lists it. Controller is named for the repository surface it
    # serves (`repository_agent_keys`), NOT the /account one — that controller authorizes through
    # the owner association, which is the wrong authority for a repository-admin act; see its own
    # header for the fork.
    resources :agent_keys, only: %i[destroy], controller: "repository_agent_keys"
    # `/repositories/:repository_id/members` reads as the thing it lists (people), while the
    # controller is named for the row it actually manipulates (RepositoryMembership). `edit`
    # /`update` change a member's permission set in place: the alternative is Revoke + re-add,
    # which fires a consequence dialog about surviving API keys for an operation that is not a
    # removal, and resets the "Since" column so a narrowed colleague reads as a brand-new one.
    resources :members, only: %i[index new create edit update destroy], controller: "memberships" do
      # Leave (SPGD-838): a member ending their OWN access, beside the "Your access" row on
      # repositories#show. A COLLECTION route, deliberately not a member one — the path carries
      # no id at all, because the row being destroyed is whichever one the SESSION names
      # (`MembershipsController#leave` resolves it from `current_user`), so the request is
      # structurally incapable of naming somebody else's membership. Declaring it on the members
      # resource keeps the verb's subject honest (`DELETE …/members/leave` — leave the set of
      # people), and Rails serves collection routes ahead of member ones, so it cannot be
      # swallowed by `:id`; a membership id is an integer in any case.
      collection do
        delete :leave
      end
    end

    # Deleting one run from the "Recent runs" panel (SPGD-812). A member route with only `destroy`,
    # the same shape `api_keys` above uses: the id is a path segment so Rails' CSRF check applies,
    # and the action scopes the lookup through the repository, so a run id belonging to another
    # repository resolves to nobody's row.
    #
    # Gated at `:repo_delete` in the action, not at a per-run permission: a run is not a
    # separately-shareable object, it is repository history, and the price of removing one is
    # bounded above by the price of removing the repository (RepositoriesController#destroy gates
    # the same capability for the whole cascade).
    resources :runs, only: %i[destroy]
  end

  # --- Account: what belongs to the person rather than to a repository ------------
  # The first top-level surface that is not about one repository. `sgu_` user keys authenticate AS
  # the person across everything they may open (see `UserApiKey`), so there is no repository to hang
  # them off and `/repositories/:id/api_keys` would be the wrong address in a way that quietly
  # misdescribes the credential.
  #
  # Singular `resource`, because there is exactly one account per session and its id is the session
  # — an `/account/:id` would be an invitation to type somebody else's.
  resource :account, only: :show do
    resources :api_keys, only: %i[create destroy], controller: "user_api_keys"

    # THE AGENT CREDENTIAL (SPGD-952) — minting and revoking the `sga_` keys an owner hands to an
    # automated agent. Same nesting, same only-clause, same reveal-once mechanism as the personal
    # keys directly above, because the two are one gesture pair applied to a third credential kind:
    # a POST mints, a DELETE retires (`AgentApiKey#revoke!` — the row stays, the token stops), and
    # the association is the authorization (`current_user.agent_api_keys`), so there is no id by
    # which one signed-in person could reach another's key. The mint body is richer than the
    # personal key's — a name, a set of repositories, a set of permissions — and the validations
    # that bound it to what this person may grant live on the model, where the membership grant
    # bound lives.
    resources :agent_keys, only: %i[create destroy], controller: "agent_api_keys"

    # Closing the account (SPGD-853) — the WRITER for `users.archived_at`, a state that has been
    # enforced in three places since SPGD-358 (sign-in refused at SessionsController#create, a
    # live session killed by ApplicationController#current_user, every `sgu_` token 401'd by
    # UserApiKey.authenticate) while remaining reachable only from a Rails console.
    #
    # A nested POST under the account rather than DELETE on `/account` itself, and the choice is
    # about what the verb says, not about brevity: closure DESTROYS NOTHING — the row survives
    # with every repository, run, key and membership still naming it (see the
    # `:restrict_with_error` and `scope :active` notes on User) — so a `delete` verb would
    # advertise a deletion that never happens. `POST /account/close` names the act instead of
    # the record's fate, and the nested declaration keeps the path inside the account surface it
    # belongs to. POST rather than GET because it mutates, which also puts it behind Rails' CSRF
    # check like every other mutating route here.
    #
    # The action is AccountsController#close, and it reads no parameters: whose account closes
    # is answered by the session alone, on the rule UserApiKeysController already states — the
    # association IS the authorization — so there is deliberately no id by which one signed-in
    # person could close another's.
    post "close", to: "accounts#close", as: :close
  end

  # --- Machine auth: Bearer API key ---------------------------------------------
  namespace :api do
    namespace :v1 do
      # The Phase-1 protected endpoint: a valid key resolves its repository, a bad key gets 401.
      # Phase 3 (/check-intent) mounts alongside these.
      get "repository", to: "repositories#show"
      post "ingest", to: "ingests#create"
      # THE CI-PRODUCED COVERAGE INGEST (SPGD-2152) — the sibling of the route above for the
      # coverage half of what CI measures. Same credential stance (`sgk_` repository key,
      # authentication IS the authorization), same `202`-with-counts contract, one different
      # rule: the report attaches to an ALREADY-INGESTED run named by the body, so a report
      # whose run is missing answers 404 and nothing here fabricates a run.
      post "coverage", to: "coverages#create"
      # THE AGENT CREDENTIAL'S INGEST (SPGD-984) — the same action, at an address that NAMES the
      # repository, because an `sga_` key covers a SET and cannot say which repository a run
      # belongs to. A path segment rather than a body key so a refusal decided above the controller
      # (`Ingest::BoundaryRefusalRecorder`) can still attribute it. `POST /api/v1/ingest` above is
      # untouched and stays the `sgk_` clients' route. Declared ahead of the plural-credential
      # routes below only for reading order; nothing here collides with them (`ingest` is not a
      # `repositories/:repository_id/<segment>` any of them declares).
      # THE SEGMENT IS A HANDLE (SPGD-2165): every `repositories/:repository_id/...` route below —
      # and the three `repositories/:id` member routes further down — carries
      # `constraints: { ...: %r{[^/]+} }` so a repository can be NAMED as well as numbered. Rails'
      # default segment pattern excludes "." and hands a trailing `.ext` to the format, so a dotted
      # full name like `acme/foo.js` would never reach the resolver (`acme%2Ffoo.js` would even
      # arrive split, as `id: "acme/foo"` with `format: "js"`); `[^/]+` reads the whole
      # STILL-ENCODED segment, so `%2F` stays one segment — the router already delivered it that
      # way under the default pattern — and dots stay inside the name. Child-record `:id` segments
      # (a key id, a membership id, a run id) are deliberately NOT constrained: they stay numeric,
      # and their controllers' own `find_by(id: params[:id])` lines are untouched.
      post "repositories/:repository_id/ingest", to: "ingests#create",
                                                 constraints: { repository_id: %r{[^/]+} }

      # THE AGENT CREDENTIAL'S COVERAGE UPLOAD (SPGD-2152) — the same fork the route above
      # carries, for the sibling endpoint: an `sga_` key covers a SET and cannot say which
      # repository a report belongs to, so the repository is a PATH SEGMENT here too, and the
      # gate is the SAME `:runs_ingest` permission the ingest route answers — no new
      # permission minted for a sibling of the same act. Declared in THIS block beside its
      # sibling (before the plural-credential routes) on the same reading-order grounds the
      # ingest note states; `coverage` collides with nothing here.
      post "repositories/:repository_id/coverage", to: "coverages#create",
                                                   constraints: { repository_id: %r{[^/]+} }

      # PLURAL, and a different credential from the singular route above — which is the whole
      # reason it is a separate controller rather than an `index` on that one. `/repository`
      # answers to a `sgk_` repository key and reports on the one repository it names;
      # `/repositories` answers to a `sgu_` user key and lists what that PERSON may open — and,
      # since SPGD-952, to an `sga_` agent key listing the set THE KEY itself was granted. The
      # `sgk_` surface and this one refuse each other's tokens with a 401 (see
      # `Api::BaseController`), so the near-identical paths cannot quietly serve the wrong thing.
      get "repositories", to: "user_repositories#index"
      # WHAT MAY BE REGISTERED, as opposed to what already IS — the reading `get "repositories"`
      # above cannot give, because that one serves `Repository.accessible_by` and a repository the
      # person has not registered yet is by definition not in it.
      #
      # A DEDICATED PATH rather than a `?registrable=1` opt-in on the route above, and the choice
      # was made on evidence rather than taste: `git grep -rn "params\[:" -- app/controllers/api`
      # returns exactly one line in the whole API tree, so there is no opt-in query-param
      # convention here to follow — adding one would be INVENTING the first, on the endpoint whose
      # response shape two shipped clients already read. A literal segment cannot be swallowed as
      # an id (there is no `:id` member route in this namespace), and it is declared ABOVE `post
      # "repositories"` only for reading order; the two do not compete for a path.
      #
      # Same controller as its two neighbours for the reason stated on the `post`: same credential,
      # same noun, and a second controller would carry its own `accepts_user_credential`
      # declaration to forget.
      get "repositories/registrable", to: "user_repositories#registrable"
      # Registering over the API. Same controller as the `get` above because it is the same
      # credential and the same noun; a separate controller would need its own
      # `accepts_user_credential` declaration and would be one omission away from a 401 nobody can
      # explain. The GitHub ownership check is NOT skipped here — see the controller.
      post "repositories", to: "user_repositories#create"
      # DELETING ONE OF THEM — the mutating half of the `sgu_` surface (SPGD-754), on the same
      # controller as its siblings for the same reason they share one: same credential, same noun,
      # and a second controller would carry its own `accepts_user_credential` declaration to forget.
      #
      # The authorization is `RepositoryAuthorization`'s fork at `:repo_delete` — NOT `:owner`,
      # matching the web `RepositoriesController#destroy` exactly, because the two are the same
      # code now and a member granted `repo.delete` may remove a repository in either surface.
      delete "repositories/:id", to: "user_repositories#destroy",
                                 constraints: { id: %r{[^/]+} }
      # LISTING, MINTING, AND REVOKING A REPOSITORY'S OWN `sgk_` KEYS — mirroring the web nesting
      # (`resources :api_keys, only: %i[create destroy]` under `resources :repositories`) for the
      # two writes, WITHOUT the member `regenerate`: in-place rotation is ruled out of the API
      # surface, and its no-grace-window stop is the model's own documented behaviour rather than
      # something to port. The `:repository_id` segment is what
      # `RepositoryAuthorization#current_repository` reads.
      # The GET is the one verb the web nesting has no route for — the browser inventory is the
      # repository page's key table, session- and CSRF-gated, which a token-holder cannot render —
      # and it is what closes rotation over the API alone: a mint reveals its token once, a
      # revoke names a row by id, and only this read serves the id (SPGD-993). It answers to the
      # same `keys.manage` gate its two siblings call, so the listing reaches nobody the writes
      # could not.
      get "repositories/:repository_id/api_keys", to: "user_repository_api_keys#index",
                                                  constraints: { repository_id: %r{[^/]+} }
      post "repositories/:repository_id/api_keys", to: "user_repository_api_keys#create",
                                                   constraints: { repository_id: %r{[^/]+} }
      delete "repositories/:repository_id/api_keys/:id", to: "user_repository_api_keys#destroy",
                                                         constraints: { repository_id: %r{[^/]+} }

      # LISTING AND REVOKING A REPOSITORY'S `sga_` AGENT KEYS (SPGD-1004) — the API half SPGD-989      # scoped out and SPGD-993 fenced to this lane, so a `keys.manage` holder over a token (the
      # `sga_` automation principal, an `sgu_` key in a script) can finally complete the
      # offboarding arc the browser-only pair left open. The named-per-route shape the sgk_ trio
      # above uses, for the reason its comment states; the `:repository_id` segment is what
      # `RepositoryAuthorization#current_repository` reads, and the same `keys.manage` gate
      # answers both verbs — zero new authorization, same noun, one controller.
      get "repositories/:repository_id/agent_keys", to: "user_repository_agent_keys#index",
                                                    constraints: { repository_id: %r{[^/]+} }
      delete "repositories/:repository_id/agent_keys/:id", to: "user_repository_agent_keys#destroy",
                                                           constraints: { repository_id: %r{[^/]+} }
      # THE VERIFY HALF (SPGD-1023) — the still-presented triage the stamp writer already writes
      # evidence for: which RETAINED revoked keys were last seen arriving at the API. Live-only
      # stays the inventory's rule (SPGD-804); this read is a question about retained rows, the
      # same reading the `sgk_` sibling's credential_health performs, behind the same
      # `keys.manage` gate — the revoker is the one role that needs to know whether
      # offboarding actually took. See `Api::V1::UserRepositoryAgentKeysController#presented_revoked`.
      get "repositories/:repository_id/agent_keys/presented_revoked",
          to: "user_repository_agent_keys#presented_revoked",
          constraints: { repository_id: %r{[^/]+} }
      # DELETING ONE RUN (SPGD-2014) — the API half of the web surface's `resources :runs,
      # only: %i[destroy]` (SPGD-812), through the SAME `:repo_delete` gate that verb already
      # carries, so the API cannot be cheaper than the browser. The body that makes the route
      # usable is `RepositoryOverview`'s: `latest_run.id` and every `history[]` row now carry the
      # run's id (SPGD-2014 again), which is the only handle this route accepts — a commit_sha
      # deliberately is not it, because one sha can name several runs of one repository, the
      # reason the console anchors pages on `?run=<id>` too. Named-per-route, like the api_keys /
      # agent_keys / members trios around it: same `sgu_`/`sga_` credential pair, same noun,
      # one controller, and the `:repository_id` segment is what
      # `RepositoryAuthorization#current_repository` reads. Declared in THIS block (after the
      # literal `presented_revoked`, before the greedy `repositories/:id` member route) on the
      # same reading-order grounds that comment states: the literal `runs` sits behind a dynamic
      # `:repository_id`, so no member `:id` route can swallow it — but keeping every
      # `:repository_id`-named route above the two greedy ones is what keeps that property true
      # by construction. Do not sort these routes.
      delete "repositories/:repository_id/runs/:id", to: "user_repository_runs#destroy",
                                                     constraints: { repository_id: %r{[^/]+} }
      # ONE REPOSITORY, BY NAME, FOR THE PERSON HOLDING THE KEY — the reading `get "repositories"`
      # above stops one grain short of. That one lists what a person may open and serves six identity
      # fields per row; this opens one and serves the whole overview.
      #
      # ⚠️ THE MEMBER ROUTE IS DECLARED LAST, AND THAT IS LOAD-BEARING RATHER THAN COSMETIC. Rails
      # matches in declaration order, and `:id` is a greedy dynamic segment that would happily
      # swallow the literal `registrable` above — `/repositories/registrable` would resolve to
      # `#show` with `params[:id] == "registrable"`, answer 404, and take a shipped endpoint off the
      # air. The note on `get "repositories/registrable"` says a literal "cannot be swallowed as an
      # id (there is no `:id` member route in this namespace)"; that parenthesis stops being true on
      # this line, so the ordering is now what keeps it safe. Do not sort these routes.
      #
      # PLURAL, and therefore answering to the `sgu_` person key AND — SPGD-952 — to the `sga_`
      # agent credential, whose own repository set bounds every read it makes: `GET /api/v1/repository`
      # (singular) still answers to a `sgk_` repository key alone and is left exactly as it was. The
      # `sgk_` surface and this one stay disjoint — `Api::BaseController` refuses a token whose
      # prefix matches nothing the endpoint declares, before any table is read — but the person and
      # agent credentials now share THIS surface, each bounded by its own grant: the person by what
      # they may open, the agent by the key's own set. See `AgentApiKey` and `AgentApiKeyPolicy`.
      # The BODY is shared regardless, by `RepositoryOverview` rather than by a shared credential;
      # see that class.
      get "repositories/:id", to: "user_repositories#show",
                              constraints: { id: %r{[^/]+} }
      # RENAMING ONE — the mutating counterpart of `#show` above, over the same `sgu_` credential
      # and through the same grant-backed `RepositoryRegistration` `#create` redeems. Declared in
      # THIS block for the reason the note directly above states: `:id` is greedy and must stay
      # behind the literal `registrable` route. Do not reorder.
      #
      # Renaming is pure metadata — api_keys, test_runs and spec_intents are keyed by
      # repository_id, so none are touched. That is the whole point: the alternative
      # (remove + re-register) destroys every key and all telemetry.
      patch "repositories/:id", to: "user_repositories#update",
                                constraints: { id: %r{[^/]+} }
      # MANAGING A REPOSITORY'S MEMBERS over the `sgu_` surface (SPGD-875) — list, add by handle,
      # edit permissions, revoke — mirroring the web nesting (`resources :memberships` under
      # `resources :repositories`) in the named-per-route shape `user_repository_api_keys` uses
      # directly above, for the reason the `post "repositories"` note states: a second
      # `accepts_user_credential` declaration to forget on a controller nobody routed is one
      # omission away from a 401 nobody can explain, so same noun, same controller.
      #
      # SPGD-952: the LIST also answers to an `sga_` agent key holding `members.manage` on a
      # repository in its own set, and SPGD-973 released the three mutations to it on the same
      # terms — every verb is gated by the same `current_repository(:members_manage)` capability,
      # so the key's own permission set is the boundary either way (see the controller, which
      # additionally bounds what the key may GRANT to the key's own set). Same controller, one
      # more accepted credential; a parallel members controller for the agent read
      # would be the duplicated-endpoint-logic shape this tree has refused twice above.
      #
      # The `:repository_id` segment is what `RepositoryAuthorization#current_repository` reads;
      # the `:id` on the member routes is a MEMBERSHIP id, scoped to the repository by the
      # controller's `find_membership!` — a foreign repository's membership id answers 404 there.
      get "repositories/:repository_id/members", to: "user_repository_members#index",
                                                 constraints: { repository_id: %r{[^/]+} }
      post "repositories/:repository_id/members", to: "user_repository_members#create",
                                                  constraints: { repository_id: %r{[^/]+} }
      patch "repositories/:repository_id/members/:id", to: "user_repository_members#update",
                                                       constraints: { repository_id: %r{[^/]+} }
      delete "repositories/:repository_id/members/:id", to: "user_repository_members#destroy",
                                                        constraints: { repository_id: %r{[^/]+} }
    end
  end

  # --- The protocol contract, downloadable ---------------------------------------
  # A convenience mirror of the OpenTestIntent v1 schema, served unauthenticated so anyone reading
  # the docs can fetch what their annotations are validated against. The canonical copy lives in the
  # vendor-neutral `open-test-intent` repository, which is what the schema's `$id` names; this is a
  # second address for the same bytes, not a second source of truth.
  #
  # `format: false` because the `.v1.json` in the path is part of the schema's FILENAME, not a
  # format request. Left on, Rails' optional `(.:format)` segment would make `/schemas/
  # open-test-intent.v1` answer too, advertising an address whose name no longer says which
  # version it returns.
  get "/schemas/open-test-intent.v1.json", to: "schemas#open_test_intent_v1",
                                           as: :open_test_intent_schema, format: false

  # The server's own identity, askable at last (SPGD-1197). Every client in the family carries an
  # askable version of itself — the validator's `--version`, the CLIs, the bridge's `serverInfo` —
  # and this route gives the server the same property: the build, read from the release bot's
  # VERSION file, plus (SPGD-1316) the OpenTestIntent contract this process ENFORCES — the
  # vendored schema's SHA-256 and its origin, so a client whose annotations lint clean locally and
  # 400 on ingest can see which half of that disagreement moved. Root-level and unauthenticated
  # DELIBERATELY: the credential seam fails closed inside `api/`, and the root is where the
  # platform's no-account reads already live (`/up`, the schema mirror above). See
  # VersionsController for the full consumer story.
  get "version", to: "versions#show"

  get "up", to: "rails/health#show", as: :rails_health_check
end
