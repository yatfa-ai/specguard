# frozen_string_literal: true

# THE REPOSITORIES DASHBOARD'S PANEL ASSEMBLY — every instance variable the
# `repositories/show` view reads, assigned in the order the panels depend on one another, by one
# object instead of one order-sensitive controller action.
#
# == Why this is not (still) the controller
#
# It was, and the action paid for it in collisions: the panels are assembled in one
# order-sensitive region — `show` spanned L179-L892 of `repositories_controller.rb` at the
# extraction point — so every panel feature edited the same contiguous lines of the same file,
# and the file took ~20% of the main-line commits in 45 days with a 63% co-change couple rate
# against `show.html.erb`. The house has answered this shape twice already: `RepositoryOverview`
# (the API's assembly, whose header argues that the controllers differ in resolution and
# authorization alone) and `ApiKeyPartition` (split out of THIS action's keys block by #956).
# This class completes the move for the one layer still monolithic: the assembly itself. No
# `Dashboard`-named object existed in `app/models/` before it.
#
# == What stays in the action
#
# Exactly the three things `RepositoryOverview`'s rule leaves a controller: RESOLUTION
# (`current_repository(:view)`), AUTHORIZATION (the policy's `keys_manage` decision, handed in as
# the plain `can_manage_keys:` boolean — never the policy object), and the flash reads the token
# reveal needs (handed in as plain values). Everything else — every query, every guard, every
# ivar — is assembled here.
#
# == The ivar contract
#
# Every instance variable the view reads keeps its name and its conditional. {#assemble} hands
# the assembled ivars back under the same names and the action sets them on itself, so the 22+
# partials, the helpers and the request-spec suite all read exactly what the action used to set
# directly — the view takes ZERO changes. A guard that skips an assignment still skips the name
# (see {#publish}): unset stays unset, never silently nil.
#
# == The query contract
#
# Identical shapes, frozen at the extraction: no new preloads, none removed, no N+1 introduced,
# and every budget-pinned load stays a single statement visible at the site that pays it — the
# keys SELECT and the `ApiKeyPartition.for(keys.to_a)` split it feeds are the pinned example.
# The comments' load-bearing orderings travel with the code: the anchor chain evaluates in the
# order it always did (`newest_test_run` is evaluated at the position its local held), and the
# trajectory window is fetched once and handed to every panel that reads it, never re-fetched.
#
# The rule-carrying comments travel with the code they govern — the anchors, the load-bearing
# nils, the pinned page budgets, the collapse warning ("a bug this page would ship green"), the
# retirement split. They are the product's memory; read them before simplifying any line below.
class RepositoryDashboard
  # The modules the assembled panels read through — the same includes the action made, moved
  # with the code that used them, their comments travelling intact.
  #
  # How each Recent-runs row was assembled, in one aggregate for the whole panel. Shared with
  # `Api::V1::RepositoriesController`, which asks the same question of the same ten rows for the
  # `history` block on `GET /api/v1/repository`.
  include ShardCountPreloading

  # `?branch=` read as a branch name for the suite-trajectory panel. Shared with
  # `Api::V1::RepositoriesController`, which reads the same parameter under the same guard to narrow
  # the `history` block on `GET /api/v1/repository`.
  include RequestedBranchParam

  # `?spec_file=` read as a spec file path, for the drill-down under the "Heaviest spec files"
  # panel. Read through a concern rather than inline for the reason `RequestedBranchParam` carries
  # in full: the shapes a query string can legally parse into are not all Strings, and an unguarded
  # `.presence` on one of them is a 500 on a URL anyone can type.
  include RequestedSpecFileParam

  # `?layer=` read as one declared-layer key. Which panels it narrows is listed in the
  # `RequestedLayerParam` header — add new panels there, not here. `RepositoryOverview` reads the
  # same ask for the API.
  include RequestedLayerParam

  # `?spec_directory=` read as a spec directory path, for the drill-down under the "Heaviest spec
  # directories" panel. Its own concern rather than a widening of the one above, for the reason both
  # of theirs carry in full: one guard answering two parameters makes "which shapes does each
  # tolerate" a single question nobody asked, and this value reaches a SQL equality comparison
  # directly, where a non-String does not raise but answers a different question.
  include RequestedSpecDirectoryParam

  # `?repeated_description=` read as a test description, for the drill-down under the "Descriptions
  # this run recorded more than once" panel. Its own concern rather than a widening of either above,
  # for the reason all three carry in full — and at this grain the `.presence` half of the guard
  # earns its place twice over: `spec_observations.name` is nullable, so an empty ask would become
  # `WHERE name = ''`, a query for a description no row can carry.
  include RequestedRepeatedDescriptionParam

  # `?commit_sha=` read as a commit sha, naming WHICH RUN this page is anchored on. The fifth ask
  # this page reads and the only one that RE-ANCHORS rather than narrows: the four above take the
  # anchor as given — `?branch=` picks a series for one panel, and the three drill-in parameters
  # open one area, one file or one description OF the run `show` had already chosen. This one
  # chooses that run, which is why it is read in exactly one place (the `@latest_test_run`
  # assignment in the assembly below) and every panel hanging off that ivar re-anchors without
  # reading the parameter at all.
  #
  # The module is INCLUDED and not re-derived, which is what the comment beside
  # `Api::V1::RepositoriesController`'s own include promised would happen: it said this page "offers
  # no run selector, so there is no second reader to share a guard with yet. When one arrives it
  # includes this module rather than re-deriving the guard." This is that reader. The hazard is the
  # same at both surfaces and is argued in full in `RequestedCommitShaParam` — the value reaches a
  # `where(commit_sha: …)` on a plain string column, where an Array does not raise but silently
  # becomes an `IN` list at the position that CHOOSES THE RUN, so every panel on this page would
  # describe whichever of several unrelated commits sorted newest.
  include RequestedCommitShaParam

  # `?unstable_test=` read as a test description, for the drill-in under the "Tests whose outcome
  # changed" panel. Shared with `Api::V1::RepositoriesController`, which reads the same parameter
  # under the same guard to open the same window's sequence on `GET /api/v1/repository`.
  #
  # A NARROWING ask like the drill-in parameters above and not a second re-anchoring one, so it is
  # read under whichever run `?commit_sha=` chose rather than choosing one itself: it opens one row
  # of one panel, and which run the page is anchored on is settled before it is read.
  #
  # Its own concern rather than a widening of `RequestedRepeatedDescriptionParam` even though both
  # are read as a `spec_observations.name`, for the reason the concern itself carries in full: they
  # select different POPULATIONS — that one opens ONE RUN's rows carrying a description, this one
  # opens a WINDOW's — and one module answering both would make a divergence either is free to make
  # a breaking change to the parameter nobody was editing.
  include RequestedUnstableTestParam

  # WHICH PANEL the test above was opened from, read for the "Close test" control and for nothing
  # else. A QUALIFIER of the ask above rather than an ask of its own: it opens no panel and narrows
  # no population, so it is deliberately absent from `RepositoriesHelper#drill_down_path`'s carry
  # set — see the note there. Its own concern for the same reason every sibling has one, and the
  # allow-list that keeps a URL fragment from naming a panel nobody renders is argued in full there.
  include RequestedUnstableTestOriginParam

  # `?near_duplicate_cluster=<rank>` read as the RAW ask for one cluster of the stored census
  # (SPGD-1888). Shared with `RepositoryOverview`, which answers the same ask on the API; here it
  # opens ONE reduced drawer for a cross-layer leader the stored page does not hold, so the
  # caption phrase that names it is a link and not inert text.
  include RequestedNearDuplicateClusterParam

  # `?limit=` read as an Integer ask for how many rows the two run-grain duration rollups below
  # should list — the first MAGNITUDE ask this page reads, and the only one whose value is bounded
  # by nothing in the data, which is why its guard carries a ceiling no sibling needs. Shared with
  # `RepositoryOverview`, which reads the same parameter under the same guard to widen the same
  # two rollups' blocks on `GET /api/v1/repository`. See `RequestedLimitParam` for the guard's
  # reasoning in full.
  include RequestedLimitParam

  # `?runs=` read as an Integer ask for how many rows the "Recent runs" panel lists (SPGD-1911).
  # Its own parameter, not an overload of `?limit=` above, which also widens the duration rollups.
  include RequestedRunsParam

  # `?runs_branch=` read as a branch name the "Recent runs" panel narrows to (SPGD-1922). Its own
  # parameter, not an overload of `?branch=` above, which selects the Suite-growth trajectory's
  # series and is carried by every existing link; the two asks compose rather than compete. See
  # `RequestedRunsBranchParam` for the guard and the naming argument in full.
  include RequestedRunsBranchParam

  # `?run=` read as a TestRun id, naming one run of a commit the repository holds more than one run
  # of (SPGD-1928). A second RE-ANCHORING ask beside `?commit_sha=` above, and it takes precedence
  # over that one at the resolution below: a sha can only ever name the NEWEST of several same-sha
  # rows (`latest_test_run_for_commit`), so the row the reader actually asked for has to be named
  # by id. `RequestedRunIdParam` carries the guard and the naming argument in full.
  include RequestedRunIdParam

  # `?compare_to=` read as a branch name the page's run-pair figures are explicitly measured
  # against (SPGD-1981). Its own parameter and its own guard, on the reasoning every sibling
  # carries: it COMPOSES with `?branch=` (which picks the Suite-growth series) rather than
  # widening it, and its malformed shapes are answered by `RequestedCompareToParam` in full.
  include RequestedCompareToParam

  # `?runs_before=` read as a TestRun id naming the keyset cursor the "Recent runs" panel pages
  # from (SPGD-1984). Its own parameter and not an overload of `?run=` above, even though both
  # are row ids under the same shape guard: `?run=` re-anchors the page, `?runs_before=` positions
  # one panel's window. See `RequestedRunsBeforeParam` for the guard and the naming argument in
  # full.
  include RequestedRunsBeforeParam

  # Never published back to the action by {#publish}: the constructor's inputs — `@repository`,
  # which the action set itself, `@params`, and the `keys_manage` decision — the memoized
  # `requested_*` reads the included `Requested*Param` concerns keep on this object, and the two
  # anchor/window memos (`newest_test_run`, `trajectory_runs`), which the view knew as LOCALS and
  # must not gain ivar visibility it never had. Everything ELSE this object assigns is published:
  # that is the ivar contract. A new assignment in {#assemble} is visible to the view with no
  # second step, exactly as an assignment in the old action was.
  INTERNAL_IVARS = %i[
    @repository @params @can_manage_keys @newest_test_run @trajectory_runs
    @requested_branch @requested_spec_file @requested_spec_directory @requested_commit_sha
    @requested_unstable_test @requested_unstable_test_origin @requested_limit
    @requested_repeated_description @requested_layer @requested_near_duplicate_cluster
    @requested_runs @requested_runs_branch @requested_run_id @requested_compare_to
    @requested_runs_before
  ].freeze

  attr_reader :repository, :params, :can_manage_keys

  # The three things the action keeps (see the class comment) arrive as plain values — the
  # repository resolved, the authorization decision made, and `params` for the `Requested*Param`
  # concerns above. Nothing here touches the policy, the flash or the session.
  def initialize(repository:, params:, can_manage_keys:)
    @repository = repository
    @params = params
    @can_manage_keys = can_manage_keys
  end

  # The assembly, in the order the panels depend on one another. The keyword arguments are the
  # flash-derived values the action reads; the return value is the ivar hand-off — a hash keyed
  # by FULL instance-variable name, ready for `instance_variable_set` at the call site.
  def assemble(revealed_token:, revealed_token_name:, revealed_token_regenerated:)
    # Loaded with `to_a` because the three figures below are read off it: they are claims about the
    # same set of rows, and deriving them from one loaded collection is what stops them being
    # separate answers to "when did this repository last reach the API" that can disagree.
    #
    # The `created_by_user` preload is bought only by a viewer who will actually render the keys
    # table. That table is the only thing that names the creator of a row
    # (`_api_keys.html.erb:23`), and it is a `keys.manage` surface end to end — for a view-only
    # member it does not render at all, so preloading unconditionally would issue a join and
    # discard it, on the very page whose stated rule (the API keys panel comment in `show.html.erb`)
    # is that credential metadata is gated. Inside the gate the preload is still required: without
    # it, listing keys is one user query per key. Asking costs nothing — the decision is resolved
    # once in the action, off the same memoized `repository_policy` `current_repository` populated,
    # and handed in here as the plain `can_manage_keys` this gate reads — and the view asks that
    # same memoized question for `manage_keys`, so the query shape here and the render that
    # consumes it cannot disagree about which viewer this is.
    #
    # PRICED, on one fixture (two keys, two distinct creators), because this load replaces two
    # round trips rather than adding one, and the two viewer classes are owed separate figures:
    #
    #   keys.manage viewer  14 -> 12   drops `maximum(:last_used_at)` AND the `SELECT 1` that
    #                                  `has_api_keys` used to cost on an unloaded relation; the
    #                                  table's own SELECT and its preload are what remain.
    #   view-only member    12 -> 11   drops the same two and adds only the keys SELECT, which it
    #                                  now needs for the connection indicator. The preload is the one
    #                                  it does NOT buy, and skipping it is the whole difference
    #                                  between this and 12 -> 12, i.e. a join fetched and thrown
    #                                  away.
    #
    # Both are pinned: the owner by the absolute page budget in `repositories_spec.rb`, the member
    # by the paired preload guard beside it. Separate guards because from here the paths differ.
    keys = @repository.api_keys.order(created_at: :desc)
    if can_manage_keys
      keys = keys.includes(:created_by_user)
      # THE AGENT CREDENTIAL'S REPOSITORY-SIDE LISTING (SPGD-989) — behind the SAME gate the
      # `sgk_` table renders behind, because it is the same class of information: names, hints,
      # who holds the credential and what it may do are credential metadata, and the member
      # without `keys.manage` gets none of it. `live` first (SPGD-804's rule, applied here on its
      # own table: a revoked row is retained but must not present as a live credential),
      # `covering` for the boundary, `eager_load(:user)` for the owner cell — the same join
      # `authenticate` pays, so the whole listing is ONE statement against `agent_api_keys` and
      # the page's pinned one-SELECT budget for this table holds even when rows exist.
      #
      # ARCHIVED-OWNER rows stay in this listing, marked: `authenticate`'s `merge(User.active)`
      # refuses their tokens, so they are records rather than live hazards — but they are still
      # `revoked_at: nil` rows nobody but this page's viewer can retire (an archived owner cannot
      # sign in to /account to do it), and filtering them here would hide an unrevokable grant
      # from the only people who can revoke it. The badge beside the owner's name says what the
      # listing itself must never say silently: this one does NOT authenticate.
      @agent_api_keys = AgentApiKey.live.covering(@repository)
                                        .eager_load(:user)
                                        .order(created_at: :desc).to_a
      # The name map the revoke confirmation reads — the dialog must name the key's FULL stored
      # set (count + names), and building that copy from one preloaded map keeps it a single
      # SELECT against `repositories` for the whole table, bought only when there is a row to
      # confirm. Names missing from the map are repositories deleted since mint (nothing
      # cascades into the stored array); the confirmation sentence discloses them as such rather
      # than letting the count quietly disagree with the list.
      @agent_key_repositories =
        if @agent_api_keys.any?
          Repository.where(id: @agent_api_keys.flat_map(&:repository_ids).uniq).index_by(&:id)
        end
      # THE VERIFY HALF OF THE OFFBOARDING ARC, ON THE PAGE THAT HOLDS THE REVOKE LEVER
      # (SPGD-1054) — the still-presented triage `Api::V1::UserRepositoryAgentKeysController#
      # presented_revoked` (SPGD-1023) serves over the API, carried to the web panel that hosts
      # the Revoke button for these very keys. Until now a revoked agent key whose dead token
      # kept arriving was visible only to its MINTER (/account is self-scoped,
      # `AccountsController`'s `current_user.agent_api_keys`) and to a `keys.manage` TOKEN
      # holder — the web revoker who is not the minter, the common case, had to curl for the
      # fact this page already declares the worst state a repository can be in (the indicator's
      # state 1 ranks it above everything, and the `sgk_` half of it renders beside this panel
      # off the whole-table partition above).
      #
      # THE CONSTRUCTION IS THE API'S, verbatim, for the reason that controller's comment
      # states in full: a revoked-only load (`revoked.covering`) keeps this panel to the ONE
      # agent SELECT its budget pins and hands the partition only the side it renders — the
      # presented side reads through the partition, the one place the collection split is
      # spelled (`spec/models/api_key_partition_spec.rb` holds that repo-wide property), so
      # this page and the API cannot disagree about a key. Filtering these rows by hand here
      # would be a second spelling of the split. (The partition itself is safe on agent rows
      # either way since SPGD-1934 — its stranded side is a rotation question, asked only of
      # rows carrying it, and `AgentApiKey` has no rotation — so the revoked-only shape here
      # is a budget choice, not a crash guard.)
      #
      # ONE further SELECT against `agent_api_keys`, beside the listing's — the page's pinned
      # agent-SELECT count and the owner's absolute budget both move by it, deliberately and
      # with their why commented at the pins. Widening the listing to the whole table and
      # partitioning it like the `sgk_` side would keep the SELECT count too, but it would
      # change what the listing renders and what the panel asks the partition for, and the
      # platform has twice chosen revoked-only scoping at this fork (SPGD-1023's review lane
      # among them); the section code stays as chosen.
      #
      # A key revoked and never presented again produces no row — nothing is synthesized, on
      # the honest-bound rule the indicator's state 1 and the API endpoint share — so the
      # section's emptiness is the honest answer, not an absence of the read.
      @presented_revoked_agent_keys =
        ApiKeyPartition.for(AgentApiKey.revoked.covering(@repository)
                                          .eager_load(:user).order(:id))
                       .presented_revoked_rows
    end
    # THE RETIREMENT SPLIT, one object off the ONE SELECT above. `ApiKeyPartition` owns the
    # live / revoked / stranded / presented-revoked split and every figure derived from it — the
    # same object the agent-facing credential-health block and the repositories grid read, so all
    # three surfaces answer one key the same way by construction instead of by three hand-typed
    # copies agreeing (two of those copies drifted in lockstep twice in this seam's first six
    # days; see the class comment). The load stays here, in Ruby off the single SELECT the pinned
    # absolute page budget prices — a second SELECT for the revoked rows would fail it even where
    # it cost no fresh round trip (query-cache hits are counted) — and the object is handed the
    # loaded rows rather than the relation, so the budget stays visible at the site that pays it.
    #
    # `@api_keys` stays the name every existing reader (the keys table, `has_api_keys`,
    # `former_member?`'s rows) already asks, and every one of those readers is a LIVE-keys
    # question: a revoked row's `last_used_at` describes a credential that no longer exists, its
    # creator no longer holds a live credential, and the wire-up panel must not point CI at a
    # repository with nothing that authenticates. SPGD-804 states each of these sites; none of
    # them may silently change meaning because a row stopped being deleted. The revocation-outranks-
    # rotation rule behind `@rotated_unused_api_keys` — a key rotated and THEN revoked is revoked,
    # never stranded — lives in the partition's `stranded_rows`, which reads off its live side.
    partition = ApiKeyPartition.for(keys.to_a)
    @api_keys = partition.live_rows
    @revoked_api_keys = partition.revoked_rows
    # The keys whose `last_used_at` was stamped by a token that no longer exists — read by the key
    # list, which must not print an inherited "last used" age, and by the connection indicator's
    # rotated branch in the page header.
    @rotated_unused_api_keys = partition.stranded_rows
    # The two figures the connection indicator branches on, derived from the partition because they
    # are computed FROM it — `@connection.last_request_at` is the newest use across the LIVE rows
    # (restricted to live since the retirement split: letting a revoked row answer would render the
    # rotated branch over a repository whose every key was revoked and nothing was ever rotated
    # into disuse), and `@connection.last_live_request_at` the same figure restricted to keys whose
    # `last_used_at` still describes the token they carry now. Their nils are load-bearing —
    # "nothing has ever connected" versus "something did, with a token that is gone" — and the
    # partition's own methods carry those readings in full.
    #
    # THE AGENT CREDENTIAL IS A THIRD SOURCE OF THAT SAME FACT (SPGD-984). One `sga_` key used
    # across CI and agents is the expected mainline, so a repository whose runs arrive ONLY under
    # one must not read "Not connected yet" while ingesting perfectly — the vacuous-green shape
    # SPGD-560/563 closed for the `sgk_` side, one credential over. The indicator's connectedness
    # now counts agent-key coverage: the newest `last_used_at` across the live keys that COVER
    # this repository and hold `runs.ingest` (`AgentApiKey.carrying_ingest_for` names every limb of
    # that and why). It joins BOTH figures, because an agent key cannot be rotated: its stamp
    # always describes the token it carries now, so it is never the "stranded" half the live
    # figure exists to exclude. ONE aggregate SELECT, issued for every viewer — the indicator is
    # ungated, so this read is too (it returns a timestamp, no key name, hint or count).
    # The derivation itself lives in `RepositoryConnection`, which the overview API's
    # `credential_health.connection` reads too, so the page and the API share one answer.
    @connection = RepositoryConnection.for(@repository, partition: partition)
    # THE RETIRED KEYS THE PLATFORM HAS SEEN BEING PRESENTED — a revoked token arriving and being
    # refused stamps `last_refused_at` on the row it names (`Api::BaseController`'s failure path),
    # and this is the set the connection indicator's revoked state is derived from. Restricted to
    # rows that carry the stamp: a key revoked and never presented again is not a finding, and
    # synthesizing one for it is exactly what the honest-bound rule forbids. The recency of the
    # stamp travels with the row (`last_refused_at`), so the rendered state can date the last
    # observed presentation rather than claim a present tense the data does not carry.
    @presented_revoked_api_keys = partition.presented_revoked_rows
    # Every suite figure on the Overview panel is read off this one row — suite size, annotated
    # count, and the difference between them. `nil` is load-bearing and means *never ingested*,
    # which the panel renders as an empty state rather than as `0%`; a repository whose CI has
    # never reported must not look identical to one that reported and genuinely found no
    # annotations. Deliberately the run row itself and not a repository-wide ratio floored at 0.0,
    # which cannot express that difference — a floored figure reads the same either way.
    #
    # WHICH run that is has been a question this page could not be asked until now. It is
    # `?commit_sha=`, the same ask the JSON endpoint (SPGD-544) and the MCP bridge (SPGD-552) have
    # taken since they shipped, and the reason it is worth having here is the one the bridge states
    # about itself: without a run ask, the anchor names the repository's NEWEST run, which may be
    # another branch's, with no error and no signal that you were answered about someone else's
    # commit. On the web there was no ask AND no signal.
    #
    # FOUR named carriers rather than one, because four different questions are asked of them
    # below and
    # collapsing any two of them is a bug this page would ship green.
    #
    # `newest_test_run` — the repository's newest accepted run, unconditionally, whatever was asked.
    # It is what "when did CI last succeed" and "which series is the trajectory drawn on" mean, and
    # neither is a question about the reader's anchor. Read once here rather than re-read at each of
    # those two sites, so the page costs exactly the one indexed `LIMIT 1` it always cost on a
    # default call; it is a zero-argument memoized method (SPGD-1010's conversion of the local)
    # and is never reassigned, so it cannot acquire a re-anchoring parameter without this rule
    # being edited in plain sight (see `@rejected_ingests`, which is where the API hit this and
    # wrote the rule out).
    #
    # `@run_anchor_request` — the RAW sha ask, kept whatever it names, on the idiom
    # `@trajectory_branch_request` below already sets for the same shape of ask on this page: a
    # panel can only SAY the fallback happened if the ask survives it, and a stale bookmark, a
    # pruned run and a commit whose CI never reported are all ordinary ways to arrive here.
    #
    # `@run_request` — the RAW run-id ask (`?run=`, SPGD-1928), kept on the same idiom. It takes
    # PRECEDENCE over the sha ask at the resolution below and nowhere else, and it is deliberately
    # a separate ivar from `@run_anchor_request` rather than a second value stuffed into it: the
    # helper's `commit_sha:` carry reads `@run_anchor_request` verbatim, and a link carrying a sha
    # beside a run id would name the sha of a page that describes the id's row — two asks on one
    # link where the read side honours one. When the run ask wins, `drill_down_path` drops the sha
    # carry instead (repositories_helper.rb), so a link never carries both.
    #
    # `@run_anchor_run` — the run the ask RESOLVED to, or nil. The disclosure is computed off this
    # rather than by comparing two shas, for the reason `serialized_run_anchor` gives: the choice
    # and the statement about the choice must not be able to come apart. Resolved from `?run=`
    # first, then `?commit_sha=`: an id names its row exactly, where a sha can only ever name the
    # NEWEST of several same-sha rows — which is precisely the row `?run=` exists to get past. The
    # run-id resolution reaches `find_by` through `@repository.test_runs`, so a foreign
    # repository's id finds no row and falls back like any other miss; it can never serve another
    # repository's run. At most ONE indexed primary-key read either way, and only when an ask was
    # made — the default page issues neither.
    #
    # NO 404 and no validation branch, at any of the three. An unknown, blank or malformed sha, a
    # deleted run and a run id this repository has never held are all not malformed requests —
    # they fall back to the newest run and the page says so, naming the ask (the run ask as
    # `run #<id>`).
    # Evaluated HERE, at the position the local it replaced held, so the anchor's two reads keep
    # issuing in the order they have always issued in. The method's memo lives below.
    newest_test_run
    # Published for the Recent runs panel's per-row Delete confirm (SPGD-1958): the memo above is
    # internal, so the id is handed over as its own ivar and the view compares ids without a
    # per-row query. It is the repository's newest run whatever the page was asked to anchor on.
    @newest_test_run_id = newest_test_run&.id
    @run_anchor_request = requested_commit_sha
    @run_request = requested_run_id
    @run_anchor_run =
      if @run_request
        @repository.test_runs.find_by(id: @run_request)
      elsif @run_anchor_request
        @repository.latest_test_run_for_commit(@run_anchor_request)
      end
    @branch_run = @repository.latest_test_run_on_branch(requested_branch) if requested_branch.present?
    @latest_test_run = @run_anchor_run || @branch_run || newest_test_run
    # The `?limit=` ask in its raw form, read once for both duration rollups below and carried by
    # every `drill_down_path` link on the page — the same rule `@trajectory_branch_request` and
    # friends follow: a link reproduces what the reader asked for, so widening one panel closes no
    # open drill-in and drops no widening already in the URL. `nil` — no ask — is the common
    # answer, and `rollup_limit` is what turns it into each panel's default constant.
    @limit_request = requested_limit
    # The refused half of the same delivery stream the run above is the accepted half of, and the
    # verdict the page header's connection indicator needs in order to stop being wrong.
    #
    # `@connection.last_request_at` above is stamped by `Api::BaseController#authenticate_api_key!` on the
    # way IN, so it moves for a delivery that is then refused for its payload — which is how a
    # repository whose every run was being thrown away rendered `Connected` in success tone with a
    # hint saying the last request was two minutes ago. That column answers "did anything
    # authenticate", and it is the only question it can answer; whether what authenticated was then
    # ACCEPTED is this object's, and the panel now asks both.
    #
    # Handed the latest run's `created_at` rather than looking one up: that run is already loaded
    # directly above for the Overview, and a second read here would be a second answer to "when did
    # CI last succeed" sitting one line from the first. `RejectedIngests` carries the comparison
    # rule and both of its bounds.
    #
    # ⭐ ANCHORED ON `newest_test_run` AND NEVER ON `@latest_test_run`. This is the one non-obvious
    # thing about this block and a later reader must not "simplify" it — the API states the same
    # rule over the same comparison at `RepositoryOverview#rejected_ingests`.
    #
    # That ivar is RE-ANCHORED BY `?commit_sha=`, deliberately, so every run-grain panel describes
    # the named run coherently. Handing it here would compare the newest REFUSAL against an
    # arbitrary pinned OLDER run, so any reader bookmarking an old commit on a perfectly healthy
    # repository would be told their deliveries are being refused. That is the same class of
    # falsehood this block exists to remove, reintroduced by the feature above it.
    #
    # Delivery health is a fact about the repository's DELIVERY STREAM, not about whichever run the
    # reader anchored to, so the accepted side is the true newest accepted run on every request.
    #
    # Loaded unconditionally and NOT gated on `@latest_test_run`, unlike the per-example panels
    # below: a repository that has never had a run accepted is not the empty case here, it is the
    # worst case — every delivery it ever made was refused, and that is precisely when the reader
    # needs the list. One bounded query HERE (`IngestRejection::PANEL_LIMIT`); the retained-window
    # summary the panel states above its rows is a SECOND read that loads lazily off this object
    # (`RejectedIngests#retained_window`), so a zero-refusal page — the overwhelmingly common case —
    # never issues it, and a refusing page pays exactly one grouped query however full the window
    # is. The grid's cards (`rejection_verdict` below) still pay neither, and the JSON API never
    # asks for a window, so both callers are unchanged.
    @rejected_ingests = RejectedIngests.for(@repository, last_accepted_run_at: newest_test_run&.created_at)
    # The one figure on that panel read off *two* rows: the run the suite size is compared against,
    # so a size can be reported as a change and not only as a level. Passed the already-loaded
    # latest run rather than looking it up again, so this costs exactly one query — and none at all
    # when there is nothing to compare (no run, or a run that named no branch: the model returns
    # early, see Repository#previous_test_run_on_branch).
    #
    # `nil` is load-bearing here too, and in three different ways the panel has to keep apart: no
    # run at all, a run that reported no branch, and a run that is the first on its branch. Every
    # one of them is "no delta" and only the first is the never-ingested empty state — so the view
    # decides between them on `@latest_test_run` and `@latest_test_run.branch`, never by treating a
    # nil here as one undifferentiated absence.
    #
    # A row here is a *candidate*, not a comparison. Finding one is necessary and not sufficient:
    # the view still asks whether each side measured a suite at all and whether the two were
    # assembled from the same number of shards, because a run's count is the SUM over the shards
    # recorded so far and differencing an in-flight sharded run against a complete one reports a
    # deletion no commit made. See `TestRun#suite_size_measured?` / `#assembled_like?`.
    @previous_test_run = @repository.previous_test_run_on_branch(@latest_test_run)
    # The EXPLICIT baseline (SPGD-1981): a `?compare_to=<branch>` ask swaps that row for the
    # newest run on the NAMED branch at or before the anchored run, so a branch whose CI has
    # reported once — no same-branch predecessor, every "since the previous run" figure dead —
    # can be read against main by asking. Three states, and the page must keep them apart:
    #
    # * no ask, or an ask naming the run's OWN branch (that is the comparison the default already
    #   makes, so the ask is a no-op by definition — `baseline_test_run_on_branch` refuses it) —
    #   the render above stands byte for byte;
    # * an ask that RESOLVES — the row is swapped and `@comparison_baseline_branch` names the
    #   branch, which every sentence that would have said "the previous run on this branch" reads
    #   (`RunPairBasis`), so the page cannot claim a same-branch delta it is not making;
    # * an ask that finds NOTHING at or before this run on that branch — recorded in
    #   `@comparison_baseline_missed`, stated by the basis note, and never fallen back from:
    #   silently measuring against a different branch than the URL names is the one falsehood
    #   this ask must never produce. The way `@trajectory_branch_request` keeps its own raw ask
    #   so the panel can say the fallback happened. The raw ask also rides every
    #   `drill_down_path` link as `@comparison_baseline_request`, so a missed ask survives a
    #   click elsewhere exactly as an honoured one does.
    #
    # The swap is the ONLY place the baseline changes. Every run-pair panel below reads
    # `@previous_test_run` already, so an honoured ask re-points all of them at once and an
    # unasked page touches none of them — the same one-choke-point property the ticket verified
    # before promising the default path would stay identical.
    #
    # A same-branch ask is absorbed COMPLETELY — `@comparison_baseline_request` stays nil, so no
    # link on the page carries the parameter either. The ask names the comparison the default
    # already makes, and a URL whose every link echoed a parameter that changed nothing would
    # ride those bytes forward forever; dropping them is what "no-op" means here, and it is what
    # makes the same-branch render byte-for-byte the default render rather than merely
    # content-equal to it.
    @comparison_baseline_request = requested_compare_to
    @comparison_baseline_request = nil if @comparison_baseline_request && @latest_test_run &&
                                          @comparison_baseline_request == @latest_test_run.branch
    @comparison_baseline_branch = nil
    @comparison_baseline_missed = nil
    if @comparison_baseline_request && @latest_test_run
      baseline = @repository.baseline_test_run_on_branch(@latest_test_run, @comparison_baseline_request)
      if baseline
        @previous_test_run = baseline
        @comparison_baseline_branch = @comparison_baseline_request
      else
        @comparison_baseline_missed = @comparison_baseline_request
      end
    end
    # The tail of that same append-only history for the "Recent runs" panel. Bounded at ten rows by
    # the model, so this stays O(1) no matter how long CI has been reporting.
    #
    # NOT RE-ANCHORED BY `?commit_sha=`, and that is the contract rather than an omission: history
    # is a SERIES and the anchor is a ROW. It shares `latest_test_run`'s ordering by construction,
    # so on a default call the run named on the Overview panel above is always the top row here and
    # the two panels cannot name different commits on the same page. ⭐ THAT IDENTITY IS NOT
    # EXPECTED TO HOLD UNDER AN EXPLICIT ASK: naming an older run makes the Overview's run a row
    # from the middle of this list, or from behind its bound entirely. The API says the same of its
    # own `history` at `serialized_run_anchor`, and on this page the anchor disclosure in the
    # Overview panel plus the `aria-current` row here are what make the difference legible instead
    # of reading as a rendering bug.
    #
    # Materialised with `.to_a` rather than left as a relation, because each row is then primed
    # with its own shard count — see `ShardCountPreloading`. Every reader in the view is `any?` /
    # `each`, so an Array answers them identically.
    #
    # The panel names every row's composition, so without that priming this is ten queries for one
    # column, and it is the kind of N+1 that ships green here: this page's own query-budget example
    # (spec/requests/repositories_spec.rb) is the API-keys one and its fixture holds no runs at all.
    # `spec/requests/repository_runs_spec.rb` is what pins that the count does not move when the
    # rows become sharded.
    #
    # The window is `?runs=` (SPGD-1911) or `RequestedRunsParam::DEFAULT_RUNS`. `@runs_request` is the
    # raw ask, carried by every `drill_down_path` link like `@limit_request`; `@test_runs_total` is
    # the repository's whole run count, counted ONCE here and read by both the facts block and this
    # panel's "newest N of M" caption, so disclosing the window costs the page no extra query.
    @runs_request = requested_runs
    @test_runs_total = @repository.test_runs.count
    # The branch the panel is narrowed to (`?runs_branch=`, SPGD-1922), and — only when one is
    # asked — how many runs that branch holds. `Repository#recent_test_runs` already treats a
    # blank branch as no filter (the guard and the NULL-never-matches argument it documents), so
    # the un-narrowed call below is the same query it always issued and the default page buys no
    # second count: the branch total is priced by the reader who asked for the narrowing alone.
    @runs_branch_request = requested_runs_branch
    @runs_branch_total = @repository.test_runs.where(branch: @runs_branch_request).count if @runs_branch_request
    # The keyset cursor (`?runs_before=`, SPGD-1984): the raw ask is resolved through
    # `@repository.test_runs`, and a well-formed id matching no row here is NO ASK — the guard's
    # documented posture (`RequestedRunIdParam`'s, one shape over). The page then renders the
    # default newest window and says nothing, which is why what gets published under
    # `@runs_before_request` is the RESOLVED cursor's id and not the raw ask: every downstream
    # reader — the `drill_down_path` carry, the Delete form, the caption — reads this ivar, so a
    # dead cursor (deleted run, foreign id) leaves no cursor bytes anywhere on the page. The
    # resolution costs its one query only when an ask was made, the same pricing rule
    # `@runs_branch_total` above follows; the default page buys nothing.
    runs_before_cursor = @repository.test_runs.find_by(id: requested_runs_before) if requested_runs_before
    @runs_before_request = runs_before_cursor&.id
    # The window is fetched ONE ROW PAST the ask, and the extra row is the has-next answer:
    # `@older_runs_available` says whether a page follows this one, and the probe row is dropped
    # BEFORE the shard counts are primed and before the view sees it, so the tbody renders exactly
    # the asked number of rows and every downstream reader (shard preload, sha-link set, row walk)
    # is handed the same window it always was. The fetch is one statement either way, so the
    # default page and the widened page keep their pinned query budgets unchanged — the "Older
    # runs" answer costs no count query, which is the whole point of the probe.
    page_size = @runs_request || RequestedRunsParam::DEFAULT_RUNS
    window_rows = @repository.recent_test_runs(limit: page_size + 1, branch: @runs_branch_request,
                                               before: runs_before_cursor).to_a
    @older_runs_available = window_rows.size > page_size
    window_rows.pop if @older_runs_available
    # Each row's stored coverage totals are primed here beside its shard count (SPGD-2193): ONE
    # grouped `coverage_reports` read for the whole window, a no-op on an empty one. Without it the
    # panel's "Lines covered" cell would fall back to one lookup per row. A run with no report is
    # primed NIL, so it reads "no report" and never inherits an older run's.
    @recent_test_runs = preload_coverage_totals(preload_shard_counts(window_rows))
    # Only on a window that is not the repository's newest-N (SPGD-1940, extended to paged windows
    # by SPGD-1984): the ids that a sha link would open — the NEWEST run per sha in the whole
    # repository, which is what `Repository#latest_test_run_for_commit` resolves. Neither kind of
    # window is the repository's newest-N: on a narrowed window a row's sha can be unique inside it
    # while a newer run on another branch holds the same sha, and on a paged window while a newer
    # run ABOVE THE CURSOR holds it — a page-2 row whose sha's newest holder sits on page 1, where
    # the view's own newest-first walk cannot see it. The view addresses every row outside this set
    # by run id. One statement over the window's shas. Left nil on an un-paged, un-narrowed page,
    # where the window-local walk is exact.
    @sha_link_run_ids = if (@runs_branch_request || @runs_before_request) && @recent_test_runs.any?
      @repository.test_runs
                 .where(commit_sha: @recent_test_runs.map(&:commit_sha).uniq)
                 .reorder(:commit_sha, created_at: :desc, id: :desc)
                 .pluck(Arel.sql("DISTINCT ON (commit_sha) id")).to_set
    end
    # Which branch the "Suite growth" panel below is drawn on, and what else the reader may pick.
    #
    # This page has no branch of record: `latest_test_run` is scoped to the repository and names
    # whichever branch pushed most recently. So on a repository whose CI reports on every PR, the
    # panel re-anchors to a feature branch's FIRST run — one point, nothing to draw — and goes dark
    # for every visitor while the trunk holds a month of comparable history in the same table.
    # `?branch=` is how a reader asks for that history back.
    #
    # Deliberately a SEPARATE anchor from `@latest_test_run`, which `?branch=` leaves exactly as it
    # found it: the Overview's suite size, its delta and every drill-in go on naming the run that
    # ivar holds whatever this parameter says. Only the trajectory moves — so a reader who selects a
    # branch cannot end up reading a headline figure about one run under a chart about another. That
    # separation is what lets the two asks compose: `?branch=` picks the series, `?commit_sha=` picks
    # the row, and neither redefines the other.
    #
    # An absent, blank or unrecognised branch falls back to the repository's newest run and renders
    # exactly what this page rendered before the parameter existed. A deleted branch, a typo and a
    # stale bookmark are all ordinary ways to arrive here. `@trajectory_branch_request` keeps the raw
    # ask so the panel can SAY the fallback happened, rather than quietly drawing a different branch
    # from the one the URL names.
    #
    # The fallback is `newest_test_run` and specifically NOT `@latest_test_run`, for the reason
    # "Recent runs" above is not re-anchored either: this panel draws a SERIES, and `?commit_sha=`
    # names a row. On a default call the two are the same object and this is byte-identical to what
    # it always was; under an explicit ask, re-anchoring here would silently move a thirty-run
    # window onto the pinned run's branch on the strength of a parameter that says nothing about
    # which series to draw. A reader who wants that series asks for it with `?branch=`, which is the
    # ask this panel is built around.
    @trajectory_branch_request = requested_branch
    @trajectory_run = @repository.latest_test_run_on_branch(@trajectory_branch_request) || newest_test_run
    # The choices, each with how much history it holds — ONE bounded query, and specifically not a
    # `SELECT DISTINCT branch` over the whole run history, which is the O(history) scan
    # `Repository#branch_histories` documents at length for refusing.
    #
    # Loaded whether or not a branch was asked for, because the reader who needs it most is the one
    # looking at a dark panel: nothing else on the page would tell them that `main` has thirty runs
    # behind it, and a selector that only appears once you have already selected something is no
    # help to the reader who does not know there is anything to select.
    #
    # The branch being DRAWN is pinned into that list rather than left to the walk to find. The walk
    # is bounded, and its bound is alphabetical (see `Repository::BRANCH_HISTORY_LIMIT`), so past it
    # a selector could render without the option it is currently on — a list of branches the reader
    # is not looking at, with nothing marked current, on a page that is drawing one of them. Pinning
    # the drawn branch covers the branch ASKED for as well: a requested branch that has runs is the
    # branch drawn, and one that has none is not a choice this list may offer.
    @trajectory_branches = @repository.branch_histories(pinned: [@trajectory_run&.branch])
    # The dead-end offer (SPGD-1981): ONE other branch with a run the explicit comparison could
    # actually measure against, so the "no earlier run on this branch" state ends in the gesture
    # that answers it instead of in prose alone. Loaded, not rendered, here; the basis note's
    # dead-end arm is the one place the link is drawn.
    #
    # WHICH branch: the other branch whose newest run is the most recent, read off the history
    # this page already loaded above — SPGD-1979's `last_run_at`, so the offer names the branch a
    # reader would pick from the menu and costs no second read of it. The repository holds no
    # default-branch fact of its own (that is GitHub metadata SpecGuard does not ingest), so
    # "most recently pushed other branch" is the honest pick the ticket's
    # "<default-or-most-recent-other-branch>" resolves to here.
    #
    # WHETHER it is offered at all: only when `baseline_test_run_on_branch` finds a run at or
    # before the anchored run on it. A branch whose only runs are newer has no state to measure
    # against, and a link to a refused comparison is a dead end offering a second dead end.
    # Gated on the dead end itself — `@previous_test_run` nil — so a page with a same-branch
    # predecessor to compare against offers nothing, and a page whose ask RESOLVED offers nothing
    # either: the comparison the offer exists to reach is already on it. One extra query, and
    # only on the dead-end page; every other render buys nothing.
    @comparison_offer = nil
    if @latest_test_run&.branch.present? && @previous_test_run.nil? && @trajectory_branches
      other = @trajectory_branches.reject { |history| history.name == @latest_test_run.branch }
                                  .max_by(&:last_run_at)
      if other
        offer_run = @repository.baseline_test_run_on_branch(@latest_test_run, other.name)
        @comparison_offer = { branch: other.name, run: offer_run } if offer_run
      end
    end
    # The same branch history the delta above reads one row of, read as a series — what the suite
    # has done over the last thirty runs rather than since the last one. ONE query, and it stays
    # one: the shard count each point needs to answer `TestRun#assembled_like?` is folded into that
    # query and primed onto the rows, so the panel costs the same whether the branch has three runs
    # or thirty and whether they are sharded or not (pinned in
    # spec/requests/repository_suite_trajectory_spec.rb, and as an absolute count around the model
    # call itself in spec/models/repository_spec.rb).
    #
    # Empty — never a query — when there is no run at all or the latest named no branch, which are
    # two of the states the Overview's basis line already distinguishes and which the panel
    # distinguishes again rather than collapsing into one blank chart.
    #
    # Which of these rows may be *plotted* is a separate question from which were loaded, and it is
    # asked by `SuiteTrajectory` rather than here: a run's count is the SUM over the shards recorded
    # so far, so an in-flight or cancelled sharded row drawn beside a complete one is a cliff to a
    # quarter of the suite and back. The view renders the object's own counts, so the caption's
    # plotted/withheld figures cannot drift from the line.
    #
    @suite_trajectory = SuiteTrajectory.new(runs: trajectory_runs, branch: @trajectory_run&.branch)
    # The "Declared layers by run" strip under the line draws one bar per PLOTTED run, each from
    # `TestRun#layer_counts`, and the "Machine time by declared layer" strip beside it from
    # `TestRun#layer_durations`. Primed for exactly that cohort with ONE grouped `spec_observations`
    # read serving both (`ShardCountPreloading#preload_layer_mix`) — otherwise it is one aggregate per run.
    # Only when the line is plottable: a page whose Suite growth panel draws no line draws no strip,
    # so it pays nothing (spec/requests/repository_suite_layers_strip_spec.rb pins both). The runs
    # withheld from the line are never primed, because they are never drawn.
    preload_layer_mix(@suite_trajectory.plotted) if @suite_trajectory.plottable?
    # The slowest examples of the run every panel above names, with the coverage the panel states
    # them to. The first read this application has ever made of `spec_observations` — until those
    # rows landed, "which tests are slow" was a question the schema could not answer, and this page
    # said so in as many words.
    #
    # Guarded on there being a run at all, and on nothing else: with no run there is nothing to
    # rank, and the Overview's "No CI run has reported yet" is this page's one statement of that.
    # Whether the run recorded any examples, and whether any of them were timed, are questions the
    # object answers — the panel branches on them rather than the controller, so the figures it
    # prints and the rows it lists come from one read of one run.
    #
    # Two bounded queries, neither growing with the size of the suite: see `SlowestExamples`.
    #
    # `?layer=` narrows to a declared layer; which readers take it is listed in the
    # `RequestedLayerParam` header — add new ones there, not here. The RAW ask is kept in
    # `@layer_request` for the page's links, on the idiom of `@spec_file_request`.
    @layer_request = requested_layer
    @slowest_examples = SlowestExamples.for(@latest_test_run, layer: @layer_request) if @latest_test_run
    # The other half of the same question, off the same rows of the same run: not which individual
    # examples were slow but which FILES the wall clock went into. Neither panel derives the other
    # — a ten-row ranking by individual cost cannot surface a file that is heavy because it holds
    # four hundred cheap examples — so they are two reads, side by side, each stating its own basis.
    #
    # Guarded identically, and on nothing else: with no run there is nothing to roll up. Whether
    # the run recorded examples, and whether any of them were timed, are questions the object
    # answers so the panel branches on one read rather than the controller taking a second.
    #
    # ONE query, not growing with the size of the suite: see `SpecFileDurations`.
    # `layer: @layer_request` (assigned above) ranks the rollup by that declared layer's time, in
    # the query itself, so the panel and `latest_run.spec_files` agree row for row.
    @spec_file_durations = SpecFileDurations.for(@latest_test_run, limit: rollup_limit(SpecObservation::HEAVIEST_FILES_LIMIT), layer: @layer_request) if @latest_test_run
    # One file out of that rollup, opened: not which files the wall clock went into but WHICH
    # EXAMPLES are in the one the reader picked. The rollup is a capped ten and every panel on this
    # page is, so a reader who has found the heavy file has so far found the end of the road — this
    # is the first read in the application that narrows to a single file rather than grouping by
    # one, and the panel above is where its links come from.
    #
    # Guarded on a file having been ASKED for as well as on there being a run, so a page nobody
    # asked a file of issues no query at all — the whole drill-down is off the default page's
    # budget. The ask is the raw parameter and is kept whatever it names: a run that recorded
    # nothing for that path is an ordinary answer (a stale bookmark, a deleted file, a typo) and
    # `SpecFileExamples` names it in an empty state rather than the page erroring or silently
    # rendering nothing.
    #
    # Anchored on `@latest_test_run` — the run every panel above names, and specifically not
    # `@trajectory_run`, which follows `?branch=` and belongs to the "Suite growth" panel alone.
    # The file was picked out of a rollup of the latest run, so its examples must come from that
    # same run or the panel would be answering about rows the reader did not click.
    #
    # ONE query, bounded by the size of the FILE and not of the suite, and none at all without an
    # ask: see `SpecFileExamples`.
    @spec_file_request = requested_spec_file
    if @latest_test_run && @spec_file_request
      @spec_file_examples = SpecFileExamples.for(@latest_test_run, @spec_file_request, layer: @layer_request)
    end
    # The rung above that one, off the same rows of the same run: not which FILES the wall clock
    # went into but which AREAS. Not derivable from the panel above either — a by-file top ten
    # shows ten files, and a directory holding forty files at two seconds each is eighty seconds of
    # the run with none of its rows in that list. Concentration re-concentrates at every rung, so
    # each rung is summed rather than read off the one below it.
    #
    # And specifically not `TestRun#shard_durations`, which rolls the same run up by CI partition:
    # its own comment is explicit that a shard is not a code area.
    #
    # Guarded identically, and on nothing else. ONE query, not growing with the size of the suite:
    # see `SpecDirectoryDurations`.
    # `layer: @layer_request` (assigned above) ranks the rollup by that declared layer's time, in the
    # query itself, so the panel and `latest_run.spec_directories` agree row for row.
    @spec_directory_durations = SpecDirectoryDurations.for(@latest_test_run, limit: rollup_limit(SpecObservation::HEAVIEST_DIRECTORIES_LIMIT), layer: @layer_request) if @latest_test_run
    # The SAME grain as the line above and a different AXIS, which is why it is a second read rather
    # than a column on that one. That rollup ranks areas by WALL CLOCK and its coverage figure is
    # TIMING coverage; this one ranks them by how many of their examples carry no `@intent`. An
    # area of four hundred fast unannotated examples heads this list and appears nowhere near the
    # head of that one, so neither is derivable from the other.
    #
    # The Overview panel at the top of this page already prints the run's annotation debt — a
    # subtraction, `total_specs_count - annotated_specs_count` — and a subtraction is the whole
    # answer it can give: a five-figure count of tests the reader is handed no route to any of. That
    # is a count of tests nobody has annotated, which is not the same as a count of tests SpecGuard
    # holds nothing about: where the run recorded per-example rows, every one of them arrived
    # located by both paths, and named as well whenever its producer sent a description — `name` is
    # nullable and `SpecObservation.description_presence_in` is what counts the rows lacking one.
    # The rows are not implied by the figure, either: that subtraction is re-derived over
    # `test_run_shards`, so a client reporting only totals carries it with no per-example rows at
    # all, and the panel below is what discloses that rather than letting it read as an absence of
    # debt (`#recorded?`). The API has served the ranked, scoped worklist behind that figure since
    # SPGD-591/608/623; this is the same rows on the page the owner actually opens.
    #
    # Guarded identically, and on nothing else — with no run there is nothing to rank, and the
    # Overview's "No CI run has reported yet" is this page's one statement of that. Whether the run
    # recorded per-example rows at all is a question the object answers (`#recorded?`), so the panel
    # branches on one read rather than the controller taking a second.
    #
    # ONE query, not growing with the size of the suite: one grouped aggregate carrying its own
    # `COUNT(*) OVER ()`, capped at `SpecObservation::UNANNOTATED_DIRECTORIES_LIMIT`. Shared verbatim
    # with the API's `unannotated_directories` block, so the two consumers cannot disagree about a
    # directory — see `UnannotatedDirectories`.
    @unannotated_directories = UnannotatedDirectories.for(@latest_test_run) if @latest_test_run
    # The same run's rows at a grain none of the panels above reach: not which FILES or AREAS the
    # wall clock went into, but which DESCRIPTIONS more than one example of the run recorded, and
    # what those examples cost between them. Reachable from nowhere until now — no read in this
    # application groups examples by description outside failures — the flakiness panel groups on
    # `spec_identity_id`, and identity is not a description — so on a green suite
    # nothing grouped examples by description at all (see `SpecObservation.repeated_descriptions_in`).
    #
    # Presented for review and never as a verdict: a shared description is equally a table-driven
    # loop, a shared example group, or the same test written twice, and nothing in these rows
    # decides which. `RepeatedDescriptions` holds that boundary and the honesty figures — the rows
    # excluded for carrying no description, and what share of the summed time was measured — beside
    # the list they describe.
    #
    # Anchored on `@latest_test_run` — the run every panel above names, and specifically not
    # `@trajectory_run`, which follows `?branch=` and belongs to the "Suite growth" panel alone.
    #
    # Guarded identically, and on nothing else. TWO queries, neither growing with the size of the
    # suite: the grouped ranking, and the description-presence counts it must exclude before it can
    # group (see `SpecObservation.description_presence_in` for why those cannot ride the same read).
    #
    # `layer: @layer_request` (assigned above) finds the descriptions repeated WITHIN that declared
    # layer, in the query before the grouping, so the panel and `latest_run.repeated_descriptions`
    # agree row for row. The same two statements, plus (only when a layer is asked) the memoized
    # run-level `intent_readings` read that decides whether the run recorded anything at all.
    @repeated_descriptions = RepeatedDescriptions.for(@latest_test_run, layer: @layer_request) if @latest_test_run
    # The suite-wide near-duplicate census, read from its STORED row — ONE indexed statement
    # against `near_duplicate_censuses` for the whole page, however many clusters it holds, and
    # `nil` when nothing was ever stored. Never `NearDuplicateClusters.for`: that is the live,
    # minutes-scale computation the census exists to take off the request path, so an absent row is
    # stated as absent by the panel and never computed here.
    #
    # Deliberately NOT behind `@latest_test_run`: the census is repository-wide and carries its own
    # `weighed_run_id` / `computed_at` stamps, so the read happens whether or not the repository has
    # ever ingested (one unconditional +1 on the page's query budget).
    @near_duplicate_census = NearDuplicateCensus.stored_block_for(@repository)
    # `?near_duplicate_cluster=<rank>` (SPGD-1888): the ONE reduced drawer the ask earns, answered
    # from the stored block in hand by the same view the API drill-in uses, so it adds no query. Kept only when the answer is a stored LEADER row past the
    # page (`member_listing` is the reduced one): an on-page rank already renders its own drawer
    # row, and an unusable ask (non-numeric, zero, past the count and no leader's rank, a census
    # stored before leader ranks) answers nothing and renders nothing — never an error.
    @near_duplicate_cluster_request = nil
    @near_duplicate_offpage_leader = nil
    if (ask = requested_near_duplicate_cluster) && @near_duplicate_census
      answer = NearDuplicateCensusView.new(@near_duplicate_census).cluster(ask)
      if answer["member_listing"] == NearDuplicateCensusView::LEADER_LISTING && answer["cluster"].present?
        @near_duplicate_offpage_leader = answer["cluster"]
        # Carried by the page's links only while it OPENS a drawer (`drill_down_path`), so a page whose
        # ask answered nothing — or an on-page rank — stays byte-identical to the no-ask page.
        @near_duplicate_cluster_request = ask
      end
    end
    # The commit the census's members' definition-site links pin to: the WEIGHED run's, never
    # `@latest_test_run`'s (the census can be older than the run beside it, and a member's line
    # number describes the file as it was when that run read it). `weighed_run_id` is a bare bigint
    # with no foreign key, so the run may be gone: the read is tenant-scoped, runs only when there
    # IS a census with a weighed run (no census -> no extra statement, the page budget is
    # unchanged), is one statement however many clusters render, and answers `nil` for a missing
    # run — which the partial renders as plain text, never a link to a guessed ref.
    weighed_run_id = @near_duplicate_census&.dig("weighed_run_id")
    # The same statement also reads the run's branch (SPGD-1642), so the panel's stamp can name the
    # weighed run by commit and branch instead of a bare bigint: still one statement, no new query.
    @near_duplicate_weighed_sha, @near_duplicate_weighed_branch =
      (TestRun.where(repository_id: @repository.id, id: weighed_run_id).pick(:commit_sha, :branch) if weighed_run_id)
    # THE STORED COVERAGE REPORT OF THE ANCHORED RUN (SPGD-2163), for the page's "What is
    # exercised" section — the first page surface to read a report, through the same reader
    # (`RunCoverage`) the API's `latest_run.coverage` block reads, so the page and the JSON
    # cannot disagree about a run's coverage: one lookup, `CoverageReport#totals` as the one
    # aggregation, `CoverageDirectoryTotals.for` as the one rollup.
    #
    # NOT the run-over-time slice and never a series: this is THIS run's measurement, at the
    # grain every run-grain panel above holds. The `nil` is the whole answer when the run has
    # no report — the section does not render, the index does not link it, and there is NO
    # fallback to an older run's report, because attaching CI's measurement of commit A to
    # commit B would fabricate provenance this page does not own. That nil is the rule the
    # `coverage` block on the API serves, stated on `RunCoverage` and inherited whole here.
    #
    # Guarded identically to the per-example panels above and on nothing else: no run, no
    # report read at all — a page for a repository CI has never reached issues no
    # `coverage_reports` query. The page serves the DEFAULT limit (ten areas), not the `?limit=`
    # ask: `@limit_request` above documents itself as the duration rollups' ask, and this panel
    # keeps the fixed-limit shape `UnannotatedDirectories` keeps between the page and the API.
    # THREE queries when there is a run with a report — the report by its unique `test_run_id`
    # index, the area rollup's one grouped statement and the least-covered-files ranking's one
    # capped statement (`RunCoverage#file_totals`, read lazily by the files panel and so issued
    # only when a report exists) — and one (the indexed miss) when there is a run without one;
    # none grows with the report's size.
    @coverage = RunCoverage.for(@latest_test_run) if @latest_test_run
    # ONE of those descriptions, opened: not that eight examples of this run say the same sentence
    # and cost ninety seconds between them, but WHICH eight — what each cost, where each sits, how
    # each ended. The rung the panel above had none of: that ranking's rows dead-ended.
    #
    # And specifically not reachable through `?spec_file=`. The ranking names the group's files and
    # those paths link into the file panel, but that panel lists EVERY example of a file capped at
    # fifty and ranked by duration — a reader following a two-file group through it gets two lists of
    # unrelated rows that need not contain the group's members at all. The narrowing is by
    # DESCRIPTION and exists nowhere else; see `SpecObservation.with_description`.
    #
    # Presented for review and never as a verdict, the boundary the panel above holds and this one
    # inherits: a shared description is equally a table-driven loop, a shared example group, or the
    # same test written twice. These rows are what a reader decides that FROM — three consecutive
    # line numbers in one file read differently from the same sentence at three unrelated sites — and
    # nothing here decides it for them.
    #
    # Guarded on a description having been ASKED for as well as on there being a run, so a page
    # nobody asked a description of issues no query at all. The ask is the guarded parameter and is
    # kept whatever it names: a run that recorded nothing under it is an ordinary answer (a test
    # renamed since, a description edited, a stale bookmark) and `RepeatedDescriptionExamples` names
    # it in an empty state rather than a 404.
    #
    # Anchored on `@latest_test_run` for the reason both drill-downs above are: the description was
    # picked out of a ranking of that run, so its examples must come from that same run or the panel
    # would be answering about rows the reader did not click.
    #
    # ONE query, bounded by the size of one RUN and not of the suite, and none at all without an ask.
    @repeated_description_request = requested_repeated_description
    if @latest_test_run && @repeated_description_request
      @repeated_description_examples =
        RepeatedDescriptionExamples.for(@latest_test_run, @repeated_description_request, layer: @layer_request)
    end
    # One area out of THAT rollup, opened: not which areas the wall clock went into but WHICH SPEC
    # FILES are in the one the reader picked. The middle rung of the drill-in, and the rung that was
    # missing — the by-file rollup above is a capped ten, so the heaviest area on this page is
    # precisely the one whose files are structurally absent from it (see `SpecDirectoryDurations`),
    # and its files could be reached from nowhere. Each file listed here is itself a link into the
    # `?spec_file=` panel above, which closes area → file → example.
    #
    # An EQUALITY narrow at one depth and not a subtree: `spec/models/orders` is its own area here
    # exactly as it is its own row in the rollup. `SpecObservation.files_in_directory` holds the
    # argument, including why a prefix `LIKE` would be a different feature and would want a
    # migration this one does not.
    #
    # Guarded on an area having been ASKED for as well as on there being a run, so a page nobody
    # asked an area of issues no query at all. The ask is the raw parameter and is kept whatever it
    # names: a run that recorded nothing for that path is an ordinary answer (a stale bookmark, a
    # deleted directory, a typo) and `SpecDirectoryFiles` names it in an empty state.
    #
    # Anchored on `@latest_test_run` for the reason the file drill-down above is: the area was
    # picked out of a rollup of that run, so its files must come from that same run or the panel
    # would be answering about rows the reader did not click.
    #
    # ONE query, bounded by the size of the AREA and not of the suite, and none at all without an
    # ask: see `SpecDirectoryFiles`.
    @spec_directory_request = requested_spec_directory
    if @latest_test_run && @spec_directory_request
      @spec_directory_files = SpecDirectoryFiles.for(@latest_test_run, @spec_directory_request, layer: @layer_request)
    end
    # THE LAST RUNG OF THE ANNOTATION LADDER, and the one this page never had: not WHICH AREAS carry
    # the run's annotation debt but WHICH TESTS. The Overview panel prints that debt at run grain as
    # `total_specs_count - annotated_specs_count`; `@unannotated_directories` above ranks the areas
    # it is concentrated in. Neither names a test — which is the gap this closes. Neither is a count
    # of tests SpecGuard holds nothing about, either: an unannotated example this run RECORDED is
    # stored exactly as an annotated one is — located by both paths, carrying whatever its producer
    # reported of description, duration and outcome — and what it lacks is an authored `@intent`.
    # What the subtraction does not promise is that those rows exist at all — a client reporting only
    # totals carries the figure with none of them — which the `@unannotated_directories` block above
    # states in full. Until this, acting on the panel this page had just handed the owner meant
    # leaving the product for `GET /api/v1/repository?unannotated_examples=1&spec_directory=…` with
    # an API key.
    #
    # NO NEW PARAMETER. It rides `?spec_directory=` and `?spec_file=`, the same asks the duration
    # drill-downs above read. One ask opens EVERY panel that reads it, each answering in its own
    # grain over the same area — that is how `drill_down_path` composes asks, and `show.html.erb`
    # states the rule at "Areas that grew or shrank": it is not a collision to be fixed by minting
    # another parameter. Assigned HERE rather than beside `@unannotated_directories`, which is the
    # panel it belongs to topically, because it reads BOTH asks and `@spec_directory_request` is
    # resolved directly above.
    #
    # Guarded on a narrowing having been ASKED for as well as on there being a run, so a page nobody
    # asked an area or a file of issues no query at all — the same guard `SpecFileExamples` carries
    # one axis over. `UnannotatedExamples.for`'s narrowings are OPTIONAL and whole-run is a complete
    # ask on the JSON endpoint; this surface deliberately does not take it. A hundred rows of a
    # twelve-thousand-example run's debt, unasked, on every dashboard load is the Overview's
    # subtraction again at length rather than a worklist, and it would put a per-example read on the
    # budget of every reader who never opened anything.
    #
    # Both narrowings are handed over together and are AND-ed by the read, never ranked: see
    # `SpecObservation.unannotated_in`, where the absence of a precedence rule is argued. Note the
    # signature — `test_run` is positional and the narrowings are keywords.
    #
    # Anchored on `@latest_test_run` for the reason every drill-down above is: the area was picked
    # out of a ranking of that run, so its examples must come from that same run or the panel would
    # be answering about rows the reader did not click.
    #
    # ONE query, bounded by the size of the narrowed slice and capped at
    # `SpecObservation::UNANNOTATED_EXAMPLES_LIMIT`, with the population count riding the same rows
    # as a window — and none at all without an ask: see `UnannotatedExamples`.
    if @latest_test_run && (@spec_file_request || @spec_directory_request)
      @unannotated_examples = UnannotatedExamples.for(@latest_test_run, spec_file: @spec_file_request,
                                                                       spec_directory: @spec_directory_request)
    end
    # THE MISSING RUNG OF THAT LADDER: not which AREAS carry the debt but which FILES of the one
    # area the reader picked hold it. The worklist above is a capped hundred ordered
    # file-navigably, so an area carrying more debt than the cap holds was named nowhere — its
    # past-the-cap files were reachable only by a reader who already knew the path, which is the
    # same dead end SPGD-622 closed one rung up for areas. Each row here is a `?spec_file=` away
    # from a worklist that starts at that file's own rows, so a file whose tests fall past the cap
    # is still named and still one link away.
    #
    # Guarded on an AREA being asked and NO FILE being asked, and on nothing else. The gate is the
    # panel's, not the read's: a file-asked page is already narrowed to exactly the rows this
    # list would name, so the worklist IS its answer and a second list of one file would restate
    # it; a no-ask page takes no per-example read at all, the budget rule
    # `@unannotated_examples` carries one paragraph up. Both halves are read off the raw REQUEST
    # ivars resolved above — `@spec_directory_request` and `@spec_file_request` — because the ask
    # is what was made, not the rows it returned: an area this run recorded nothing for is an
    # ordinary empty read (a stale bookmark, a typo), not a reason to skip the drill-in.
    #
    # Rendered only when the worklist it sits above has rows, which is also why it needs no
    # empty state of its own: if the narrowed worklist holds a row, at least one file of the area
    # carries debt, so this read cannot have come back empty.
    #
    # ONE query, over the area's rows only, capped at `SpecObservation::UNANNOTATED_FILES_LIMIT`
    # with the file count riding back as a window — and none at all without a directory ask: see
    # `UnannotatedFiles`. Anchored on `@latest_test_run` for the reason every drill-down above is:
    # the area was picked out of a ranking of that run, so its files must come from that same run.
    if @latest_test_run && @spec_directory_request && !@spec_file_request
      @unannotated_files = UnannotatedFiles.for(@latest_test_run, @spec_directory_request)
    end
    # The same areas, asked of TWO runs instead of one: not which area carries the time but which
    # area got bigger or smaller since the previous run ON THIS BRANCH. `@previous_test_run` above
    # is that run and is already in memory, so riding it costs nothing and keeps this panel on the
    # one comparison the page is allowed to make — `@recent_test_runs` is one interleaved history
    # across every branch, where two consecutive rows are routinely two different branches.
    #
    # Guarded on both sides existing and on nothing else. Every further condition — did each side
    # measure a suite, were they assembled the same way, did each actually write per-example rows —
    # belongs to `SpecDirectoryGrowth`, which names WHICH of them failed so the panel can say so.
    # Those first three are decided before any query is issued, so a page with nothing to compare
    # asks `spec_observations` nothing at all.
    #
    # ONE query when there is a comparison to make, none when there is not, and neither grows with
    # the size of the suite: see `SpecDirectoryGrowth`.
    if @latest_test_run && @previous_test_run
      @spec_directory_growth = SpecDirectoryGrowth.for(@latest_test_run, @previous_test_run, layer: @layer_request,
                                                       basis_branch: @comparison_baseline_branch)
      # The declared-layer MIX against the same previous run — the "Declared layers" row's delta
      # line. The gate is `LayerRunGrowth`'s own and runs before any read of the previous run's mix.
      @layer_run_growth = LayerRunGrowth.for(@latest_test_run, @previous_test_run)
      # How the STORED COVERAGE moved against the same previous run — the "Coverage of this run"
      # panel's "Since" line. Gated on `@coverage` as well: a latest run with no report renders no
      # coverage section at all, so the growth read (two report lookups) is never issued for it.
      @coverage_run_growth = CoverageRunGrowth.for(@latest_test_run, @previous_test_run) if @coverage
      # And the TIME each layer accounts for against the same previous run — the "Time by declared
      # layer" row's delta line. Same gate, same two runs already in memory; the figures are the
      # `layer_durations` that ride the aggregate `LayerRunGrowth` has just read, so no further query.
      @layer_runtime_growth = LayerRuntimeGrowth.for(@latest_test_run, @previous_test_run)

      # ONE grain down, for the ONE area the reader asked about: not which areas moved but which
      # FILES of the picked area moved. The panel above discloses that it cannot tell a relocation
      # from a real gain and a real loss — this puts the per-file operands in front of the reader so
      # they can tell, without the application ever pairing an example with another example.
      #
      # Guarded on the same two runs AND on an area having been asked for, so a page nobody asked an
      # area of issues no query at all. The ask is `?spec_directory=` — the SAME parameter the
      # durations drill-down above reads, deliberately not a second one. One ask opens EVERY panel
      # that reads it, each answering in its own grain over the same area. That is how
      # `drill_down_path` composes asks and it is intended — a later reader should not "fix" it by
      # splitting the parameter in two.
      #
      # `@spec_directory_growth` is passed rather than the runs alone: this drill-in inherits that
      # panel's comparability verdict instead of re-deriving it, so it cannot assert a comparison
      # the panel above refuses, and two of that verdict's six states are not derivable at this
      # grain at all. See `SpecDirectoryFileGrowth`.
      #
      # ONE query when there is a comparison to make and an area to make it in, none otherwise, and
      # it is bounded by the size of the AREA rather than of the suite.
      if @spec_directory_request
        @spec_directory_file_growth = SpecDirectoryFileGrowth.for(
          @latest_test_run, @previous_test_run, @spec_directory_request,
          growth: @spec_directory_growth, layer: @layer_request, basis_branch: @comparison_baseline_branch
        )
      end
      # The same two runs and the same areas, ranked by an INDEPENDENT quantity: not which area
      # changed size but which area changed TIME. Neither panel derives the other — an area where
      # somebody made an existing spec slow adds zero examples, so it sorts last on the panel above
      # and falls off its cap entirely, and splitting one slow spec into four fast ones is a gain of
      # three examples and a loss of time. A ranking by one quantity cannot also be a ranking by the
      # other, which is why this is a second read beside that one rather than a column added to it.
      #
      # And specifically not the Overview panel's runtime delta, which is one number for the whole
      # run: `test_runs.duration_seconds` has no area grain at all, so "the run got 90 seconds
      # slower" cannot be asked where. The per-area grain only exists in `spec_observations`.
      #
      # Guarded identically, and on nothing else. Every further condition — did each side measure a
      # suite, were they assembled the same way, did each write per-example rows, did each report
      # any timings — belongs to `SpecDirectoryRuntimeGrowth`, which names WHICH of them failed so
      # the panel can say so. The first three are decided before any query is issued.
      #
      # ONE query when there is a comparison to make, none when there is not, and neither grows
      # with the size of the suite: see `SpecDirectoryRuntimeGrowth`.
      @spec_directory_runtime_growth =
        SpecDirectoryRuntimeGrowth.for(@latest_test_run, @previous_test_run, layer: @layer_request,
                                       basis_branch: @comparison_baseline_branch)
    end
    # The first question this page asks that MATCHES A TEST TO ITSELF across runs: which tests
    # changed their outcome over the window the "Suite growth" panel above is already drawn on.
    #
    # Not the first cross-run read — `SpecDirectoryGrowth` directly above compares two runs. But
    # that panel's own comment is explicit that it compares POPULATIONS and matches no tests: it
    # counts rows per area in each run and subtracts two integers, and nothing in it asserts that a
    # given test is the same test. This one does exactly that, by `name` and by nothing else, and
    # everything below follows from it — which is why the panel states the rule in its own caption
    # rather than leaving the reader to infer it.
    #
    # Anchored to `trajectory_runs` and not to `@latest_test_run`, and the difference is the whole
    # point. The panels above answer questions ONE run's rows answer, or questions two runs answer
    # without pairing anything; an outcome that CHANGED is a statement about one test across at
    # least two runs. The window is the trajectory's window, branch and all, because outcomes
    # compared across branches are outcomes of different code, and this page already has a branch
    # of record and a `?branch=` selector rather than needing a second one.
    #
    # The loaded runs are handed over rather than re-fetched, so this panel adds no query for its
    # own window and cannot end up captioning a different one from the chart above it.
    #
    # Guarded on the window having runs at all, and on nothing else. Whether those runs recorded
    # examples, whether two of them reported outcomes, and whether anything in them was unstable
    # are questions the object answers — the panel branches on its predicates, so every figure it
    # prints comes off one set of reads of one window.
    #
    # The ask for ONE of that panel's rows is read here rather than inside the guard, because it is
    # also what every OTHER link on this page carries through (`RepositoriesHelper#drill_down_path`),
    # and a page whose window happens to be empty still has to reproduce the reader's URL rather than
    # silently dropping an ask out of every href on it.
    @unstable_test_request = requested_unstable_test
    # WHICH PANEL that test was opened from, read outside the guard for the same reason the ask
    # above is: the "Close test" control has to reproduce the reader's origin whatever the window
    # turned out to hold. Not in the carry set and not an ask — it qualifies the one above.
    @unstable_test_origin_request = requested_unstable_test_origin
    if trajectory_runs.any?
      @unstable_tests = UnstableTests.for(@repository, trajectory_runs, branch: @trajectory_run&.branch,
                                                       layer: @layer_request)
      # ONE ROW of that ranking, opened: not which tests changed their outcome but WHAT THIS ONE
      # ACTUALLY DID, run by run and in the window's own order. The rung the flakiness ladder never
      # had, and the end of it — `UnstableTests` is `COUNT`s and `ARRAY_AGG(DISTINCT …)`
      # under `GROUP BY spec_identity_id`, which is what keeps it constant in the size of the suite and is
      # exactly what discards the run axis. A row saying `30 runs, 4 failed, [failed, passed]`
      # describes two windows calling for opposite work: four failures at runs 27–30 is a
      # REGRESSION with a culprit commit to find, and four failures at runs 3, 11, 19 and 26 is
      # FLAKINESS with none. Deciding between those is the panel's whole purpose and the one
      # question it could not answer.
      #
      # THE SAME `trajectory_runs` window (the memoized method below), handed in rather than
      # re-queried, and the model's own "window is HANDED IN" invariant (`UnstableTestRuns`) is
      # sharper here than anywhere else on the page: these rows are read for their POSITION against
      # commits the panels above serialized from the first fetch, so a second fetch would put an
      # off-by-one between the sequence and the commits it is read against — and naming the wrong
      # culprit commit is worse than naming none.
      #
      # `name` is POSITIONAL and there is no `branch:` kwarg, unlike the `UnstableTests.for` call
      # directly above it. The window is already branch-scoped by construction, and the shape of the
      # neighbouring call is not a reason to give this one the same one.
      #
      # Guarded on the ASK and on nothing else — not on `@unstable_tests.comparable?`, deliberately.
      # A window the ranking has nothing to say about is precisely the one where the raw per-run
      # grain is worth having: "no candidates" and "here is what this test actually did" answer
      # different questions, and gating the second on the first would withhold the grain exactly
      # when the aggregate above it went silent. `Api::V1::RepositoriesController` makes this same
      # choice for the same reason.
      #
      # The ask is kept whatever it names: a window that recorded nothing under it is an ordinary
      # answer — the project's identity rule is semantic, so a RENAMED test starts a new history and
      # every bookmark to the old description goes stale by design — and `UnstableTestRuns` names it
      # in an empty state rather than a 404.
      #
      # EXACTLY ONE query when asked and none when not, bounded by ONE DESCRIPTION'S rows over at
      # most `Repository::TRAJECTORY_LIMIT` runs — constant in the size of the suite, not merely
      # sublinear in it: see `SpecObservation.outcome_sequence_in`.
      if @unstable_test_request
        @unstable_test_runs = UnstableTestRuns.for(@repository, trajectory_runs, @unstable_test_request)
      end
      # The area grain of the panels above, asked of the WINDOW the two panels around it are already
      # drawn on: not which area moved since the last push but which area moved across the branch's
      # last thirty runs. The page had "growth over time" (the chart, one number per run, no area
      # grain at all) and "growth by area" (the panel above, exactly one push) and never their
      # intersection — an area gaining four examples a run is nobody's biggest mover on that panel
      # and sorts below its cap thirty times running.
      #
      # Another reader of this same window, for the reason stated where it is taken: every panel that
      # fetched "the last thirty runs on this branch" for itself would be its own window, with no
      # structural reason to keep agreeing, on a page where each captions the others' branch. So the
      # window costs nothing here — it is handed over, not re-fetched.
      #
      # Guarded on the window having runs at all, and on nothing else. WHICH run in it can serve as
      # a baseline, whether the two ends measured a suite, whether they were assembled the same way
      # and whether each wrote per-example rows all belong to `SpecDirectoryWindowGrowth`, which
      # names which condition failed so the panel can say so. Everything but the last is decided
      # from rows already in memory, so a window with nothing to compare asks `spec_observations`
      # nothing at all.
      #
      # ONE query when there is a comparison to make, none when there is not, and neither grows with
      # the size of the suite or with the length of the window: see `SpecDirectoryWindowGrowth`.
      @spec_directory_window_growth =
        SpecDirectoryWindowGrowth.for(trajectory_runs, branch: @trajectory_run&.branch, layer: @layer_request)
      # ONE grain down, for the ONE area the reader asked about: not which areas moved across the
      # window but which FILES of the picked area did — the two ends compared, not a trend. Inherits
      # the window parent's comparability verdict (zero reads when it refuses) and issues one grouped
      # read when comparable; guarded on the ask (`?spec_directory=`) and on the parent existing.
      if @spec_directory_request && @spec_directory_window_growth
        @spec_directory_window_file_growth =
          SpecDirectoryWindowFileGrowth.for(@spec_directory_request, window_growth: @spec_directory_window_growth,
                                                                     layer: @layer_request)
      end
      # The declared-layer MIX across the SAME window (no new window query) — the one line under the
      # panel it sits beside. The same shared baseline walk, so it lands on the same run.
      @layer_window_growth = LayerWindowGrowth.for(trajectory_runs, branch: @trajectory_run&.branch)
      # Its TIME sibling over the same two ends — durations ride the aggregate the line above reads.
      @layer_window_runtime_growth = LayerWindowRuntimeGrowth.for(trajectory_runs, branch: @trajectory_run&.branch)
      # The AREA grain of that time movement over the same two ends — "Areas that got slower or faster
      # over the window". The same shared baseline walk and the same `@layer_request`; ONE grouped read
      # when comparable, none when the walk or the run-grain states decide it.
      @spec_directory_window_runtime_growth =
        SpecDirectoryWindowRuntimeGrowth.for(trajectory_runs, branch: @trajectory_run&.branch,
                                                              layer: @layer_request)
      # ONE grain down, for the ONE area the reader asked about: which FILES of it got slower or faster
      # across the window — the TIME twin of `@spec_directory_window_file_growth` above, the two ends
      # compared, not a trend. Inherits the time parent's eleven-state verdict (zero reads when it
      # refuses); one grouped read when comparable. Guarded on the ask and on the parent existing.
      if @spec_directory_request && @spec_directory_window_runtime_growth
        @spec_directory_window_file_runtime_growth =
          SpecDirectoryWindowFileRuntimeGrowth.for(@spec_directory_request,
                                                   window_growth: @spec_directory_window_runtime_growth,
                                                   layer: @layer_request)
      end
      # The WALL CLOCK at the grain the two panels above already speak at, and the one grain this
      # page has never had. "Slowest tests" above is ONE run, and its own comment says why it stays
      # there: `example_id` is positional and not stable across refactors, so a ranking that spanned
      # runs on that key would be pairing rows not known to be the same test. That is a statement
      # about the KEY, and `spec_identity_id` is a different key — semantic, resolved by
      # `Ingest::IdentityResolver`, and stable across a move, a reorder and a reword alike. So this
      # panel asks the question the per-run one declines: is this test chronically slow, or was that
      # one bad run.
      #
      # Another reader of this same window, for the reason stated where it is taken: every panel that
      # fetched "the last thirty runs on this branch" for itself would be its own window, with no
      # structural reason to keep agreeing, on a page where each captions the others' branch. So the
      # window costs nothing here — it is handed over, not re-fetched.
      #
      # Guarded on the window having runs at all, and on nothing else — the same guard its two
      # siblings above take, and for the same reason. Whether the newest run wrote per-example rows,
      # whether any of them have been matched to a durable test yet, and how much of what it wrote
      # carried a timing are all questions `SlowestTests` answers, and it answers them as four named
      # states rather than as one empty list: the panel branches on `#state`, so every figure it
      # prints comes off one set of reads of one window.
      #
      # THREE bounded queries at most and ONE where the newest run has nothing to rank — a gate, a
      # capped candidate step over a single run, and a composition over those candidates only. None
      # of them grows with the size of the suite or with the length of the window: see
      # `SlowestTests`.
      #
      # `?layer=` (SPGD-1726) narrows this ranking's CANDIDATE step to a declared layer, as it narrows
      # "Slowest tests" above; `@layer_request` is assigned earlier in this method.
      @slowest_tests = SlowestTests.for(@repository, trajectory_runs, branch: @trajectory_run&.branch,
                                                                      layer: @layer_request)
    end
    # HANDED IN by the action, which owns the flash reads — see the class comment: flash handling
    # is one of the three things that stay with the controller. The names are the ones the token
    # panel has always read.
    #
    # Set by ApiKeysController#create and #regenerate, and readable exactly once — see
    # ApiKeysController.
    @window_size = window_size
    @window_request = requested_window
    @window_choices = WINDOW_CHOICES
    @unstable_strips = unstable_strips
    @revealed_token = revealed_token
    @revealed_token_name = revealed_token_name
    # Whether the reveal is a rotation rather than a first minting: same token panel either way,
    # plus the one fact only a rotation carries — an old token just stopped working. The action
    # applies the `.present?` this reads, and hands the boolean in.
    @revealed_token_regenerated = revealed_token_regenerated

    # THE HAND-OFF. Every instance variable assigned above travels back to the action under the
    # name the view has always read — see {#publish} and the ivar contract in the class comment.
    publish
  end

  private

  # The first of the three anchor carriers: the repository's newest accepted run,
  # unconditionally, whatever was asked. A named memoized method rather than a positional local
  # (SPGD-1010) so the DAG is written down instead of implied by line order — its full rule (what
  # it means, why it is never re-anchored) is stated where it is evaluated, at the anchor block
  # in {#assemble}.
  #
  # Memoized with `defined?` rather than `||=` because `nil` is a real answer — a repository
  # whose CI has never reported — and `||=` would re-issue the query on every read of it.
  # Per-test pass/fail strips for the "Tests whose outcome changed" rows: one outcome per run of
  # the window, oldest first. Read through `UnstableTestRuns`, the same reader the drill-in uses,
  # so a strip can never disagree with the run-by-run list it opens.
  def unstable_strips
    return {} unless @unstable_tests&.comparable?

    ids = @unstable_tests.rows.map(&:spec_identity_id)
    return {} if ids.empty?

    # ONE grouped read for every row's strip: (identity, run) -> outcome, a failure winning when a
    # run carries the test more than once, so a strip never shows green over a red row.
    by_identity = Hash.new { |hash, key| hash[key] = {} }
    SpecObservation.where(repository_id: @repository.id, test_run_id: trajectory_runs.oldest_first.map(&:id),
                          spec_identity_id: ids)
                   .pluck(:spec_identity_id, :test_run_id, :outcome).each do |identity, run_id, outcome|
      held = by_identity[identity][run_id]
      by_identity[identity][run_id] = (held == "failed" ? held : (outcome || held))
    end
    by_identity
  end

  def newest_test_run
    return @newest_test_run if defined?(@newest_test_run)

    @newest_test_run = @repository.latest_test_run
  end

  # The trajectory window: the SAME rows every panel below reads, held in one named memoized
  # method rather than a positional local (SPGD-1010). Each panel that fetched "the last thirty
  # runs on this branch" for itself would be its own window, with no structural reason to keep
  # agreeing, on a page where they caption each other's branch — and each would be another copy
  # of a query that is already the page's most carefully bounded read. Wrapped as a {RunWindow}
  # built `oldest_first` rather than left a bare array, so the ORDER the `.to_a.reverse` inside
  # `Repository#suite_size_trajectory` produced is carried IN the object: every panel below asks
  # the window for the end it needs (the two anchor sites ask `oldest_first`; the
  # order-indifferent and order-propagating ones read it as handed) instead of each remembering
  # what order this window happens to be in.
  #
  # Memoized with `defined?` rather than `||=` — an empty window is a real answer, not an
  # uninitialized memo (the "Empty — never a query" states at the `@suite_trajectory` assignment
  # in {#assemble}).
  def trajectory_runs
    return @trajectory_runs if defined?(@trajectory_runs)

    @trajectory_runs = RunWindow.oldest_first(
      @repository.suite_size_trajectory(@trajectory_run, limit: window_size)
    )
  end

  WINDOW_CHOICES = [10, 20, 30].freeze

  # `?window=` — how many runs back the page's history panels reach. A whole-page ask, like
  # `?branch=`; anything outside the offered sizes falls back to the full window.
  def requested_window
    asked = @params[:window].to_s
    asked = asked.to_i if asked.match?(/\A\d+\z/)
    WINDOW_CHOICES.include?(asked) ? asked : nil
  end

  def window_size = requested_window || Repository::TRAJECTORY_LIMIT

  # The limit the two run-grain duration rollups were asked for, resolved against each panel's own
  # default. The `?limit=` ask names a magnitude and no panel, so the DEFAULT is per-call-site —
  # the shipped constants stay the defaults and are not re-tuned, and a nil ask (the common one)
  # must not become `limit: nil`, which ActiveRecord reads as NO limit at all: the opposite of the
  # widening the reader declined. Read through `RequestedLimitParam` like both surfaces of the API,
  # never re-derived here. (Moved verbatim from the controller with {#assemble}, whose two
  # `rollup_limit` calls were its only readers.)
  def rollup_limit(default) = @limit_request || default

  # The ivar hand-off: everything this object assigned, keyed by full instance-variable name for
  # `instance_variable_set` at the call site. `instance_variables` lists only what was actually
  # set, so a guard that skipped an assignment skips the name — `@slowest_examples` on a run-less
  # repository is unset on the controller exactly as the action left it, not silently nil. The
  # constructor's inputs, the concerns' `requested_*` memos and the two anchor/window memos stay
  # home (INTERNAL_IVARS above).
  def publish
    (instance_variables - INTERNAL_IVARS).to_h do |ivar|
      [ivar, instance_variable_get(ivar)]
    end
  end
end
