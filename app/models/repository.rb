# frozen_string_literal: true

# A registered GitHub repository — the tenant boundary for everything SpecGuard stores.
# API keys, test runs and spec intents all hang off it.
class Repository < ApplicationRecord
  FULL_NAME_FORMAT = %r{\A[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?/[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?\z}

  # One condition, one error, named once. The read-then-write `uniqueness` validation below and the
  # database-conflict translation in `#save` are two detections of the SAME fact, and they must be
  # indistinguishable downstream.
  #
  # The SYMBOL, not the sentence it renders. Both carry the same words — `:taken` is Rails' default
  # and there is no override in `config/locales/en.yml`, so both produce "Github full name has
  # already been taken", the sentence pinned by
  # `spec/requests/repository_registration_web_path_spec.rb`. But `errors.add` stores whatever it is
  # given as the error's TYPE, and a raw string would make the translated error `type ==
  # "has already been taken"` where the validation's is `:taken`. `BulkRegistration#taken?` asks
  # `errors.of_kind?(:github_full_name, :taken)` — a type test, not a message test — so a string
  # here reads as false there and demotes a raced row from `:already_registered` to `:invalid`,
  # under a sentence that still looks right. Matching the sentence is not enough; the kind has to
  # match too.
  DUPLICATE_ERROR = :taken

  # The index that enforces the rule the error above reports, named so `#save` can tell this
  # conflict apart from any other unique violation the row might hit.
  DUPLICATE_INDEX = "index_repositories_on_github_full_name"

  # The owner: the account that registered this repository, and the only one that holds every
  # permission implicitly (see RepositoryPolicy#owner?). Anything naming the owner reads through
  # here — never off `github_full_name`. The slug's org segment is a *GitHub* org, not a SpecGuard
  # account, and nothing constrains the two to match: an org repository is registered by whoever
  # administers it on GitHub, whose handle is not the org's name.
  #
  # What this model validates about `github_full_name` is presence, shape and global uniqueness,
  # and that is deliberately all — ownership is not a property of the string and cannot be checked
  # from it. It is established at the point of writing, by asking GitHub whether the writer
  # administers the repository: `RepositoriesController#save_with_verified_ownership` is the one
  # gate every write of this column passes through, and `InstallationRepositories` is the question
  # it asks.
  # A record created around this model rather than through that controller — a builder in the
  # suite, a console session — is unverified by construction, which is why the gate lives with the
  # request that carries a user's GitHub token rather than in a callback here.
  belongs_to :user
  has_many :api_keys, dependent: :destroy
  # Deleted before the runs that own them: `spec_observations.repository_id` is denormalised, so
  # the rows hang off both, and clearing them here is one statement per repository rather than one
  # per run. `delete_all` for the same reason it is `delete_all` on `TestRun` — the volume is a
  # row per example per run.
  has_many :spec_observations, dependent: :delete_all
  # Deleted before `test_runs` for the same reason `spec_observations` is: these hang off the
  # repository directly, so one statement clears them all. `delete_all` rather than `destroy_all`
  # because the volume is a row per test in the repository — 20,000 at the design point — and there
  # is no callback on the model that a destroy would run.
  has_many :spec_identities, dependent: :delete_all
  # The source-file coverage totals of this repository's coverage reports (SPGD-2152).
  # `coverage_file_totals.repository_id` is denormalised, so the rows hang off both the
  # repository and their report — declared BEFORE `coverage_reports` for the same reason
  # `spec_observations` is declared before `test_runs`: a repository destroy then clears them
  # in one statement per repository instead of one per report. `delete_all` for the volume
  # rule every cascade on this model carries, and there is no callback on the model a destroy
  # would run.
  has_many :coverage_file_totals, dependent: :delete_all
  # The coverage reports themselves — at most one per run, replaced rather than accumulated.
  # Declared beside the leg above and ahead of `test_runs`, so the same one-statement rule
  # holds for the headers too; the file rows follow their report at the database
  # (`on_delete: :cascade`).
  has_many :coverage_reports, dependent: :delete_all
  has_many :test_runs, dependent: :destroy
  has_many :spec_intents, dependent: :destroy
  # The refused half of the same delivery stream `test_runs` holds the accepted half of. Bounded by
  # `IngestRejection::REPOSITORY_RETENTION_ROWS` at the write path, so this is at most fifty rows —
  # `delete_all` is one statement and the model carries no callback a destroy would run.
  has_many :ingest_rejections, dependent: :delete_all
  # The stored near-duplicate census — ONE row (the unique `(repository_id)` index is the
  # one-row-per-repository statement), so `has_one`. `dependent: :destroy` rather than
  # `:delete_all` because there is exactly one row and no callback to skip; a repository that goes
  # away takes its stored census with it, and the census job scheduled for it finds nothing.
  has_one :near_duplicate_census, dependent: :destroy
  has_many :repository_memberships, dependent: :destroy
  # Everyone granted access who is *not* the owner. The owner is `user` and holds every permission
  # implicitly, so they never appear here.
  has_many :members, through: :repository_memberships, source: :user

  before_validation :normalize_full_name
  before_validation :derive_name

  # The character Postgres refuses to store. A `github_full_name` carrying one can never collide
  # with an existing row, but the uniqueness validator below runs BEFORE `format` (validators run
  # in declaration order) and its SELECT raises `ArgumentError: string contains null byte` out of
  # the adapter — turning `valid?` into a raise and every register, rename and bulk write that
  # decides through it into an HTML 500. The `unless:` skips that query for a NUL-bearing name so
  # `format` — which cannot match a NUL — answers with the ordinary refusal. The value is refused,
  # not stripped: `normalize_full_name` deliberately leaves it in place. Refuse, don't coerce, the
  # same rule `Ingest::Payload` states.
  NUL = "\u0000"

  validates :github_full_name, presence: true,
                               uniqueness: { case_sensitive: false,
                                             unless: -> { github_full_name.to_s.include?(NUL) } },
                               format: { with: FULL_NAME_FORMAT, message: "must look like org/repo" }
  validates :name, presence: true

  # Everything `user` may open: what they own, UNION what has been shared with them through a
  # membership. That union is this application's read-side authorization boundary for a repository,
  # and it lives here — on the set — so that every surface asking "which repositories may this
  # person see" asks the same question of the same place. Written out at a call site it is an
  # agreement between files with nothing enforcing it, and the two ways it can drift are a link to a
  # 403 and a repository the owner cannot find.
  #
  # ONE relation, never `owned + shared`. Concatenating the two sides produces an Array, at which
  # point a caller's `.order` no longer applies and its list silently becomes owned-then-shared
  # (pinned by spec/requests/repository_sharing_spec.rb). Returning a relation is also what lets
  # each caller keep chaining its own concerns — an index page's `includes(:user)`, a batch lookup's
  # `LOWER(...) IN (...)` — without any of them landing here.
  #
  # No `.distinct`: RepositoryMembership rejects a row for the owner outright
  # (`user_is_not_the_owner`), so the two sides cannot overlap. A defensive uniq here would mask
  # that invariant breaking rather than let it fail loudly.
  #
  # Bare `where(...)` on both sides rather than `Repository.where(...)`: inside a scope body the
  # implicit receiver is the current relation, and `.or` requires both of its operands to be
  # structurally compatible — building the right-hand side off the model instead would discard
  # whatever the caller had already chained on.
  scope :accessible_by, ->(user) {
    where(user_id: user.id).or(where(id: user.repository_memberships.select(:repository_id)))
  }

  # WHICH of these names SpecGuard already holds, as a Set of downcased names. The one definition of
  # "taken" that the pickers (single, bulk) and the API's `registered` flags all read, so that what a
  # picker greys out and what the write refuses cannot disagree.
  #
  # Case-insensitive because the uniqueness rule on `github_full_name` is (a repository registered
  # as `Acme/API` is what refuses `acme/api`), and GLOBAL rather than scoped to a user because the
  # rule is global: a repository somebody else registered still refuses this person's write. Empty-
  # safe — an empty input costs no query. A display concession, never a gate: the validation and
  # the unique index remain the gate.
  def self.registered_names_among(names)
    downcased = Array(names).map { |name| name.to_s.downcase }.uniq
    return Set.new if downcased.empty?

    where("LOWER(repositories.github_full_name) IN (?)", downcased)
      .pluck(:github_full_name).map(&:downcase).to_set
  end

  # ONE REPOSITORY BY HANDLE — the numeric id or the `owner/name` a route segment carried
  # (SPGD-2165). The resolver behind every route segment that names a repository, so a client
  # holding the `github_full_name` can address the row without a `list_repositories` round trip
  # first, while a numeric id keeps answering exactly as it always has.
  #
  # `scope` is the caller's read boundary as a relation — `Repository.accessible_by(user)` for a
  # person, an agent key's own set for its key — and the lookup runs INSIDE it, so a name outside
  # the boundary is nil exactly as an id outside it is, and the authorization step downstream
  # answers both with the identical 404. Callers that resolve first and authorize after
  # (`RepositoryAuthorization#current_repository`) pass `Repository.all`.
  #
  # A handle containing `/` is a NAME, matched the way `registered_names_among` above matches —
  # `LOWER(...) = ?`, because the uniqueness rule on `github_full_name` is case-insensitive and a
  # lookup that was not would hide `acme/api` behind `Acme/API`. The router hands this method the
  # segment already unescaped, so `acme%2Fbilling` arrives as `acme/billing` and the slash test is
  # the dispatch. Anything else is an ID: today's `find_by(id:)`, unchanged — including a malformed
  # string, which casts to no integer and answers nil like any other miss.
  #
  # The NUL guard is this model's own rule (see `NUL` below): a stored `github_full_name` can never
  # carry one, and the adapter raises `ArgumentError` out of a comparison that is handed one — so a
  # hostile segment must not reach the query. nil ("no such repository") is the answer the segment
  # deserves, and it is the same 404 any other miss becomes at the call site.
  def self.find_by_handle(scope, handle)
    handle = handle.to_s
    return nil if handle.include?(NUL)
    return scope.find_by(id: handle) unless handle.include?("/")

    scope.find_by("LOWER(repositories.github_full_name) = ?", handle.downcase)
  end

  # The uniqueness validation above is a read-then-write check: its SELECT runs before the INSERT,
  # so it cannot see a competing registration that has not committed yet. Two concurrent writes for
  # the same slug — a double-submitted registration form, a re-post on a slow connection, a second
  # batch running alongside this one — leave the loser to be refused by the unique index instead, as
  # `ActiveRecord::RecordNotUnique`, several layers below anyone who is listening. There is no
  # `rescue_from` anywhere in this app, so that reaches the 500 handler: a crash for the exact
  # condition the sequential path answers with a sentence. `RepositoryMembership` carries this same
  # translation for its own column, and the reasoning below is that model's, applied here.
  #
  # Translated HERE rather than in a controller because `RepositoryRegistration#save` is the one
  # gate every write of this column passes through, and it calls a plain `save`. Every writer
  # inherits the fix with no change of its own: the web `#create`/`#update` re-render the form with
  # the model's reasons, and the API's `#create` takes its `next false` branch and answers
  # `render_bad_request(repository.errors.full_messages)` — a 400 with a body, which is what that
  # block's own comment says a refused registration deserves.
  #
  # `:github_full_name`, not `:base`, and the `:taken` KIND rather than a look-alike sentence — see
  # DUPLICATE_ERROR. The two detections have to be indistinguishable downstream, and one reader
  # (`BulkRegistration#taken?`) tests the kind rather than the words.
  #
  # A SAVEPOINT, and here it is load-bearing rather than defensive. Without `requires_new` the
  # INSERT merely *joins* whatever transaction the caller is already inside, and Postgres aborts
  # that entire transaction on a constraint violation — so rescuing would hand the caller back a
  # tidy `false` with a readable sentence on it while leaving the connection refusing every
  # subsequent statement with `PG::InFailedSqlTransaction`, which is worse than the 500 this exists
  # to remove because it reports success at refusing. `RepositoryMembership` notes that nothing
  # wraps a membership save in a transaction today; `Api::V1::UserRepositoriesController#create`
  # wraps a repository save in one TODAY, so the savepoint is the reason the rescue works at all.
  # The rescue sits OUTSIDE the block deliberately: the `ROLLBACK TO SAVEPOINT` has to happen
  # before anything else touches the connection.
  #
  # Only THIS conflict is translated; any other unique violation is a different fault and is
  # re-raised, because answering it with "already been taken" would send the reader to fix
  # something that is not broken while the real fault stays hidden.
  #
  # `save!` is deliberately untouched — it does not route through here, and a caller who chose the
  # bang asked for the exception.
  def save(**)
    self.class.transaction(requires_new: true) { super }
  rescue ActiveRecord::RecordNotUnique => e
    raise unless e.message.include?(DUPLICATE_INDEX)

    errors.add(:github_full_name, DUPLICATE_ERROR)
    false
  end

  def github_url = "https://github.com/#{github_full_name}"

  # ONE LINE of ONE FILE at ONE REF, on GitHub — the sibling of `#github_url` above, which names the
  # repository and nothing inside it. A surface that has printed a `file_path:line_number` coordinate
  # has told the reader where to go; this is what lets them go there.
  #
  # `ref` IS REQUIRED AND HAS NO DEFAULT, and that is the whole design of this method. A coordinate
  # belongs to the tree the run that recorded it was taken from: `file_path`/`line_number` are the
  # LAST KNOWN PATH of a test rather than its identity (SPGD-114), so a test that moved is the same
  # test and its old line number is only true against the sha it was read at. Defaulting to `main` —
  # or to the repository's default branch, or to anything this object could supply on its own —
  # would silently hand every caller a link to whatever has since drifted onto that line. A caller
  # that cannot name a ref does not have a coordinate worth linking, and should say so rather than
  # be given a plausible wrong answer.
  #
  # NO EXISTENCE CLAIM. This composes a URL and asks GitHub nothing: an unpushed sha, a path deleted
  # since, a line past the end of the file each answer 404 or land short, and that is GitHub telling
  # the truth about a commit rather than something to guard against here. A probe would be a network
  # call per row on a hundred-row worklist, and a conditional would leave the reader unable to tell
  # "we could not check" from "it is not there".
  #
  # Escaped SEGMENT-WISE on both the path and the ref, because `/` is the one character in either
  # that must survive as structure: `url_encode` on the whole string would turn `spec/models/x.rb`
  # into a single escaped filename GitHub cannot resolve. Applied to the ref for the same reason it
  # is applied to the path — a sha needs no escaping at all, but a ref is a caller's string and a
  # branch name legitimately carries slashes.
  #
  # @param path [String] repository-relative file path — the DEFINITION site (`file_path`), never
  #   `spec_file_path`, which for a shared example group is a different file from the one the line
  #   number describes.
  # @param line [Integer] 1-based line number within `path`
  # @param ref [String] the commit sha (or ref) to pin the link to
  def github_blob_url(path, line, ref)
    "#{github_url}/blob/#{escape_path_segments(ref)}/#{escape_path_segments(path)}#L#{line}"
  end

  # ONE COMMIT on GitHub — the third peer of `#github_url` and `#github_blob_url` above, and the
  # one a surface reaches for when the reader's next question is WHICH CHANGE rather than which
  # line. A panel that prints a sha has named the thing to look at; this is what lets them look.
  #
  # A COMMIT, NEVER A RANGE. `/commit/<ref>` describes exactly the ref it is handed and nothing
  # about what came before it. A `/compare/<a>...<b>` link would need two refs, and the second one
  # would have to come from row adjacency on whatever list is rendering — which is not the same as
  # commit adjacency in the repository (see `UnstableTestRuns`' note on naming a culprit). Naming
  # the wrong range is worse than naming none, so this method cannot be asked to; the one surface
  # that ranges at all does it through `#github_compare_url` below, whose two refs are two runs
  # the platform observed and whose copy carries the caveats that range deserves.
  #
  # NO EXISTENCE CLAIM, for the reasons `#github_blob_url` gives in full: this composes a URL and
  # asks GitHub nothing. An unpushed sha 404s, and that is GitHub telling the truth about a commit
  # rather than something to probe for once per row.
  #
  # Escaped SEGMENT-WISE for the same reason as the ref above: a sha needs no escaping at all, but
  # a ref is a caller's string and a branch name legitimately carries slashes, so `/` must survive
  # as structure instead of being flattened into one unresolvable segment by a whole-string
  # `url_encode`.
  #
  # @param ref [String] the commit sha (or ref) to link — a caller with a per-row sha must pass
  #   THAT row's, not a page-level one, on the same rule the `ref` argument above states.
  def github_commit_url(ref)
    "#{github_url}/commit/#{escape_path_segments(ref)}"
  end

  # THE COMMITS BETWEEN TWO REFS on GitHub — the peer `#github_commit_url` refused to be, offered
  # now that a caller exists whose two refs are two things the platform OBSERVED rather than two
  # adjacent rows of a list. `/compare/<base>...<head>` answers "what landed between these two
  # points", which is exactly the question the regression-onset line on the unstable-test drill-in
  # (`UnstableTestRunOnset`) has when it has it: its two endpoints are the last run that passed and
  # the first that failed, two runs this window saw.
  #
  # A RANGE, AND ONLY FROM TWO OBSERVED RUNS. The reason `#github_commit_url` refuses ranges stands
  # unchanged: row adjacency is not commit adjacency, and a range composed from whatever list
  # happens to be rendering names the wrong candidate set — which is worse than naming none. What
  # makes this method answerable at all is that its callers do not reach for it from row adjacency
  # alone: the onset line ranges between two runs whose OUTCOMES it has read, and its copy states
  # the claim narrowly — a candidate set between two observed runs, never "this commit broke it" —
  # with the linear-history caveat beside it, because on a rebased or force-pushed branch the range
  # is not a linear history at all. A new caller here inherits that discipline or does not call.
  #
  # NO EXISTENCE CLAIM, for the reasons `#github_blob_url` gives in full: this composes a URL and
  # asks GitHub nothing. An unpushed sha 404s, and that is GitHub telling the truth about a commit
  # rather than something to probe for.
  #
  # Escaped SEGMENT-WISE for the same reason as every ref above, and the `...` separator stays
  # OUTSIDE the escaping — it is URL structure, the one part of the path that must survive
  # unescaped for GitHub to read the range as a range.
  #
  # @param base [String] the OLDER endpoint — the run that passed, for the onset line
  # @param head [String] the NEWER endpoint — the run that failed, for the onset line
  def github_compare_url(base, head)
    "#{github_url}/compare/#{escape_path_segments(base)}...#{escape_path_segments(head)}"
  end

  # Ties broken by id so two runs ingested in the same instant still order deterministically.
  def latest_test_run
    test_runs.order(created_at: :desc, id: :desc).first
  end

  # The run `latest_test_run` becomes once `test_run` is gone — the same ordering, one LIMIT 1.
  def latest_test_run_excluding(test_run)
    test_runs.where.not(id: test_run.id).order(created_at: :desc, id: :desc).first
  end

  # The newest run on ONE named branch — the anchor for a history the reader asked for by name,
  # where `latest_test_run` is the anchor for the one the repository happens to have pushed last.
  #
  # Same ordering as `latest_test_run`, tie-break included, so "the newest run on main" means the
  # same row here as it does everywhere else on the page.
  #
  # `nil` — and no query at all — for a blank branch, for the reason `previous_test_run_on_branch`
  # gives at length: `WHERE branch IS NULL` would pool every anonymous run from every branch and
  # every machine into one fictional history. A caller handed `nil` here falls back; it must never
  # be handed a row assembled from runs that have nothing in common.
  #
  # `nil` too for a branch that simply has no runs — an unrecognised `?branch=` value is an ordinary
  # thing for a reader to arrive with (a deleted branch, a typo, a stale bookmark), and it is the
  # caller's job to fall back to what it would have shown anyway rather than render an empty chart.
  def latest_test_run_on_branch(branch)
    return nil if branch.blank?

    test_runs.where(branch: branch).order(created_at: :desc, id: :desc).first
  end

  # The newest run ON ONE NAMED COMMIT — the anchor for a run the reader asked for by sha, where
  # `latest_test_run` is the anchor for the one the repository happens to have pushed last and
  # `latest_test_run_on_branch` for the one a named branch pushed last.
  #
  # NEWEST rather than THE run, and the distinction is a fact about the table rather than caution.
  # `test_runs` has no uniqueness constraint on `commit_sha` — the only unique index is
  # `(repository_id, ci_run_id) WHERE ci_run_id IS NOT NULL` — so a CI re-run of the same commit is
  # a second row, and a sharded suite reporting under one sha is several. "The run for this sha" is
  # therefore a question with more than one answer, and this picks the same one every other
  # newest-run reader on this model picks.
  #
  # Same ordering as `latest_test_run` and `latest_test_run_on_branch`, tie-break included, so "the
  # newest run" means the same row here as it does everywhere else. Two runs ingested in the same
  # instant on one sha resolve by id, which is the ingest sequence.
  #
  # `nil` — and no query at all — for a blank sha, so a caller holding an empty parameter falls back
  # rather than issuing `WHERE commit_sha = ''`: the column is NOT NULL and `TestRun` validates its
  # presence, so a blank matches nothing and the query is a guaranteed-empty read.
  #
  # `nil` too for a sha that simply has no runs, on the reasoning `latest_test_run_on_branch` gives
  # for an unrecognised branch: a stale bookmark, a pruned run and a commit whose CI never reported
  # are ordinary ways for a reader to arrive, and it is the caller's job to fall back to what it
  # would have shown anyway — and to disclose that it did.
  def latest_test_run_for_commit(sha)
    return nil if sha.blank?

    test_runs.where(commit_sha: sha).order(created_at: :desc, id: :desc).first
  end

  # The run `run`'s suite figures can honestly be compared against: the newest run on the **same
  # branch**, strictly older than `run` itself. `nil` — never a fallback row — when there is no
  # honest comparison to make.
  #
  # Branch-scoped, and that is the point rather than a refinement. `test_runs` is one interleaved
  # history across every branch CI reports from (the "Recent runs" panel lists it exactly that way,
  # deliberately), so the row immediately before the latest one is routinely a different branch
  # entirely — and a difference taken against it would report a suite-size change no commit ever
  # made. A feature branch that deleted a directory would read as the trunk suite shrinking.
  #
  # A nil `branch` returns nil rather than matching `branch IS NULL`. `Ingest::Payload` writes
  # `.presence` and validates a missing branch as acceptable, so anonymous runs are an ordinary
  # live state — and `WHERE branch IS NULL` would pool every one of them, from every branch and
  # every machine, into a single fictional history. "SpecGuard does not know where this run came
  # from" is not a branch.
  #
  # "Older than `run`" is a row-value comparison over exactly the ordering key `latest_test_run`
  # and `recent_test_runs` sort by, tie-break included — a strict position in that ordering, not a
  # set exclusion. Both halves matter and they break differently. A bare `created_at <` skips the
  # same-instant predecessor entirely and compares against a run two rows further back, which the
  # Overview shows today. A bare `id != run.id` is asked nothing it can get wrong *by this page*
  # (the controller only ever passes the latest run), but for any earlier run it answers with the
  # NEWER half of a same-instant pair and reports the suite's growth backwards — so the ordering,
  # not the exclusion, is what this says.
  #
  # Takes the run rather than reading `latest_test_run` itself, so a page that has already loaded
  # the latest run pays one query for this and not two.
  def previous_test_run_on_branch(run)
    return nil if run.nil? || run.branch.blank?

    test_runs.where(branch: run.branch)
             .where("(test_runs.created_at, test_runs.id) < (?, ?)", run.created_at, run.id)
             .order(created_at: :desc, id: :desc)
             .first
  end

  # The run an EXPLICIT cross-branch comparison measures against (SPGD-1981): the newest run on
  # the NAMED branch at or before `run` itself. `nil` — never a fallback row — when there is none.
  #
  # This is the explicit half of the rule `previous_test_run_on_branch` holds for the implicit
  # one. That method is branch-scoped because an UNASKED-FOR comparison must never silently pair
  # two branches — a difference against a neighbouring row of an interleaved history reports a
  # suite-size change no commit made. This method exists because a reader CAN ask: a PR branch
  # whose CI has reported once has no same-branch predecessor, so every "since the previous run"
  # figure dead-ends, and the one thing that un-dead-ends it is naming the branch to measure
  # against. When the ask is explicit, the branch boundary is a labelled choice and not a lie —
  # the caller (`RepositoryDashboard`) names the asked branch on the page wherever the same-branch
  # sentence would otherwise stand.
  #
  # "At or before `run`" is `created_at <= run.created_at`, and that is deliberate where
  # `previous_test_run_on_branch` is a strict row-value `<`: that one excludes the RUN ITSELF,
  # which a row-value pair makes precise because the predecessor is on the run's own branch. Here
  # the anchored run cannot match at all — the `branch == run.branch` guard below makes its row
  # unreachable — so the strictness would exclude nothing but a legitimate answer: a run on the
  # baseline branch ingested in the same instant is exactly the state of that branch "as of this
  # run", and it is a baseline. The tie-break is this ordering's own (`created_at desc, id desc`,
  # the one `latest_test_run_on_branch` and `previous_test_run_on_branch` share), so "the newest
  # run on main" means the same row here as it does everywhere else.
  #
  # `nil` for a same-branch ask, and no query at all: asking to compare the run against its own
  # branch is the comparison the page already makes by default, so the ask is a no-op and the
  # caller renders exactly what an absent parameter renders. A nil `branch` is nil for the reason
  # `latest_test_run_on_branch` gives — NULL is not a branch anyone can ask for — and a nil `run`
  # has nothing to be at-or-before.
  #
  # `nil` too when the named branch has no run at or before `run`: a branch whose only runs are
  # NEWER than the run being read has no state to measure against, and substituting a newer run
  # would answer "did my PR change the suite versus main [now]" for a question asked about [then].
  # The caller states the miss rather than falling back — the whole point of the explicit ask is
  # that the page says what it measured against.
  def baseline_test_run_on_branch(run, branch)
    return nil if run.nil? || branch.blank? || branch == run.branch

    test_runs.where(branch: branch)
             .where("test_runs.created_at <= ?", run.created_at)
             .order(created_at: :desc, id: :desc)
             .first
  end

  # How many runs back the suite-size trajectory reaches.
  #
  # Bounded by ROWS rather than by a date window, the same choice `recent_test_runs` makes and for
  # the same reason: this is a history of *runs*, so thirty rows is thirty rows whether CI reports
  # hourly or twice a month. A date window would silently render an empty chart for a repository
  # whose CI went quiet, which is the one state a chart of growth must not report as "no growth".
  # Thirty rather than ten because ten runs of a busy repository is an afternoon, and the question
  # this answers is what the suite has done over a month.
  TRAJECTORY_LIMIT = 30

  # The hard bound on the branch walk — a SAFETY bound, not a display one.
  #
  # How many branches a reader is *shown* is `RepositoriesHelper::TRAJECTORY_BRANCH_CHOICES`, and
  # the two must not be confused: the walk is name-ordered by construction (it asks the index for
  # the next branch alphabetically), so any bound on it is an ALPHABETICAL bound. Cutting the walk
  # near the display size therefore hands the sort an arbitrary alphabetical prefix — on a
  # repository with sixty `feature/*` branches, the fifty walked are `feature/000`…`feature/049`
  # and `main` is not among them, which is exactly the "list with the trunk missing" that ordering
  # by history exists to prevent, reintroduced one layer lower.
  #
  # So the walk is bounded where a repository's BRANCH cardinality stops being human-scale rather
  # than where a row of links stops fitting, and inside that bound the walk is COMPLETE — which is
  # what makes "most history first" a property of every branch and not of a prefix. The cost is
  # O(branches) and pays nothing for history: measured on a 46,000-run repository holding 2,001
  # branches, walking a full five hundred of them costs 5.3ms against 8.2ms for the
  # `SELECT DISTINCT branch` over the same rows — and that DISTINCT returns no counts and no
  # ordering, while its cost follows the run history, which grows without bound, where this one
  # follows the branch count, which does not. The same repository walked over 101 branches costs
  # 1.5ms and over 51 costs 1.4ms, and every scan in the plan is an index-only scan of
  # `index_test_runs_on_repository_id_and_branch_and_created_at`; the bound only bites a repository
  # that genuinely has this many branches.
  #
  # `branch_histories` returning at least this many rows is how it says the walk stopped rather than
  # finished — see `RepositoriesHelper#trajectory_hidden_branches_sentence`, which stops claiming
  # the ordering spans every branch once it did.
  BRANCH_HISTORY_LIMIT = 500

  # One branch that has runs, and how much history it holds — a choice the "Suite growth" panel
  # offers.
  #
  # `run_count` is deliberately CAPPED at `TRAJECTORY_LIMIT` (see `branch_histories`), so `capped?`
  # is load-bearing rather than a detail: a capped count must be worded "30+ runs" and never as an
  # exact figure, because the query stopped counting rather than reaching the end of the history.
  BranchHistory = Data.define(:name, :run_count, :capped, :last_run_at) do
    def capped? = capped
  end

  # The suite-size series for `run`'s branch: the last `limit` runs on it, oldest first, each one
  # already primed with the shard count that says how it was assembled.
  #
  # == Why this is not `recent_test_runs`
  #
  # `recent_test_runs` is one interleaved history across every branch CI reports from, and the
  # panel that renders it disclaims being a series in those words ("They are not a series, and the
  # difference between two of these test counts is not a change in the suite"). A trajectory drawn
  # on it would connect a trunk run to a feature branch's run with a line, which is the disclaimer's
  # own counter-example rendered as a fact. So this is branch-scoped, exactly as
  # `previous_test_run_on_branch` is, and a nil branch returns an empty series rather than pooling
  # every anonymous run from every machine into one fictional history.
  #
  # == Why the ordering is spelled this way
  #
  # `(created_at, id) <= (run.created_at, run.id)` is the same row-value comparison
  # `previous_test_run_on_branch` uses, with the same `created_at desc, id desc` tie-break — `<=`
  # rather than `<` only because the anchor run is itself the newest point of its own trajectory.
  # Re-inventing this as a bare `created_at <=` would order a same-instant pair arbitrarily, and a
  # series is where that does the most damage: the Overview shows one subtraction and a reversed
  # pair reads as growth measured backwards, while a chart draws the whole suite jumping up and
  # back down between two runs that were ingested in the same second.
  #
  # DESC + LIMIT then reversed, so the bound keeps the *newest* thirty runs and the caller receives
  # them oldest-first, which is the order a trajectory is read in.
  #
  # == Why the shard counts ride along
  #
  # Every point has to answer `TestRun#assembled_like?` before it may be plotted — a run's
  # `total_specs_count` is the SUM over the shards recorded so far, so an in-flight or cancelled
  # sharded row plotted beside a complete one draws a cliff no commit made. That question routes
  # through `TestRun#shard_count`, which is a memoized per-INSTANCE `pick`: asked of thirty points
  # in a loop it is thirty queries, the same N+1 `RepositoriesController#preload_shard_counts` was
  # written to kill one panel over.
  #
  # So the count is taken in THIS query and each row is primed from it. The whole series costs one
  # query, and it stays one as the history grows and as its runs become sharded.
  #
  # `COUNT(duration_seconds)` rides in the same statement for the same reason, and it is a SECOND
  # question rather than a restatement of the first. `SuiteTrajectory`'s runtime line plots
  # `test_runs.duration_seconds`, which `Ingest::RunRecorder` maintains as the MAX over the shards
  # that REPORTED — so its denominator is `timed_shard_count` and never `shard_count`, and two runs
  # of four shards whose two slowest were cancelled on one side are not a speed-up. That predicate
  # routes through the SAME per-instance `pick`, so a runtime guard added without this column would
  # trade a wrong chart for thirty queries.
  #
  # Primed through `TestRun#preload_timed_shard_count` — a separate call from `preload_shard_count`
  # rather than one taking both, which is the narrowness that seam documents deliberately: a caller
  # must not be able to prime a timing number out of a count that measured no timing.
  #
  # A correlated scalar subquery rather than the `LEFT JOIN … GROUP BY` that first suggests itself,
  # and the difference is not stylistic — it is the difference between O(window) and O(history).
  # Grouping forces Postgres to aggregate EVERY row on the branch before the LIMIT can pick thirty,
  # so it cannot walk the ordering index and stop; measured on a 40,000-run branch it plans a full
  # scan and top-N sort at ~12ms and does not improve when the index below is added. The subquery
  # leaves the ORDER BY/LIMIT alone, so the index walk stops after thirty rows and the count is
  # evaluated for those thirty only (`loops=30` in the plan) — ~0.05ms, and flat as the history
  # grows. `COUNT(*)` on `index_test_run_shards_on_test_run_id` is an index-only scan per point, and
  # the timing count is a second scan of the same index over the same thirty rows in the same
  # statement — a wider SELECT list, never a second round trip.
  #
  # Returns an Array rather than a relation, and that is the point: the rows have been primed, and
  # a relation would invite a caller to chain onto it and quietly re-issue the query without the
  # counts — handing back runs whose `shard_count` costs one query each.
  # `duration_seconds` is qualified and `COUNT(*)` is not, and the asymmetry is deliberate: the
  # column name exists on BOTH `test_runs` and `test_run_shards`, so an unqualified spelling inside
  # this correlated subquery is bound to the inner table by scope precedence rather than by what is
  # written. That binding is correct, and `Repository`'s trajectory spec fails loudly if it ever
  # stops being — but a rule that holds by precedence holds silently, and this one is the
  # denominator of every wall clock the chart draws.
  def suite_size_trajectory(run, limit: TRAJECTORY_LIMIT)
    return [] if run.nil? || run.branch.blank?

    test_runs.where(branch: run.branch)
             .where("(test_runs.created_at, test_runs.id) <= (?, ?)", run.created_at, run.id)
             .order(created_at: :desc, id: :desc)
             .limit(limit)
             .select("test_runs.*, (SELECT COUNT(*) FROM test_run_shards " \
                     "WHERE test_run_shards.test_run_id = test_runs.id) AS shards_recorded, " \
                     "(SELECT COUNT(test_run_shards.duration_seconds) FROM test_run_shards " \
                     "WHERE test_run_shards.test_run_id = test_runs.id) AS shards_timed")
             .to_a
             .reverse
             .each do |point|
               point.preload_shard_count(point["shards_recorded"])
                    .preload_timed_shard_count(point["shards_timed"])
             end
  end

  # A loose index scan ("skip scan") over `index_test_runs_on_repository_id_and_branch_and_created_at`
  # — see `branch_histories` for why the obvious `SELECT DISTINCT branch` is not what this is.
  #
  # The recursive term is the canonical Postgres skip-scan shape: each step asks the index for the
  # single smallest branch strictly greater than the one before it, so the walk costs one index
  # descent PER BRANCH and touches no other row of the history. `branch > walked.branch` also drops
  # `NULL` for free, which is the behaviour this panel wants — an anonymous run names no branch and
  # is not selectable (see `previous_test_run_on_branch`).
  #
  # The LATERAL counts each branch's runs over a window that is bounded the same way the trajectory
  # itself is: `LIMIT :run_probe` rows, walked newest-first off the same index. A bare `COUNT(*)`
  # here would be an index scan of the whole branch — 40,000 entries for a trunk with 40,000 runs,
  # which is precisely the O(history) work the panel's one-query contract exists to refuse. The
  # probe is one row wider than the window so the caller can tell "exactly thirty" from "more than
  # thirty" without ever counting past it, and `MAX(created_at)` over those same rows is the
  # branch's newest run, free, because they are the newest rows.
  #
  # `pinned` is the second arm of the candidate set, and it exists because the walk's bound is
  # alphabetical (see `BRANCH_HISTORY_LIMIT`). A caller may name branches that MUST be offered
  # whatever the walk did — in practice the one the panel is drawing — so that a selector can never
  # be rendered without the branch it is a selector for. `WHERE tail.run_count > 0` is what keeps
  # that from becoming a way to invent a branch: a pinned name with no runs behind it drops out
  # here, the same answer an unrecognised `?branch=` gets everywhere else.
  #
  # `UNION` rather than `UNION ALL` so a pinned branch the walk already found is one row, not two.
  BRANCH_HISTORY_SQL = <<~SQL.squish.freeze
    WITH RECURSIVE walked AS (
      SELECT (SELECT anchor.branch
              FROM test_runs anchor
              WHERE anchor.repository_id = :repository_id AND anchor.branch IS NOT NULL
              ORDER BY anchor.branch
              LIMIT 1) AS branch
      UNION ALL
      SELECT (SELECT next_branch.branch
              FROM test_runs next_branch
              WHERE next_branch.repository_id = :repository_id
                AND next_branch.branch > walked.branch
              ORDER BY next_branch.branch
              LIMIT 1)
      FROM walked
      WHERE walked.branch IS NOT NULL
    ), candidate AS (
      SELECT walk.branch
      FROM (SELECT walked.branch FROM walked WHERE walked.branch IS NOT NULL LIMIT :branch_limit) walk
      UNION
      SELECT pin FROM unnest(ARRAY[:pinned_branches]::text[]) AS pin WHERE pin IS NOT NULL
    )
    SELECT candidate.branch AS branch, tail.run_count, tail.last_run_at
    FROM candidate
    CROSS JOIN LATERAL (
      SELECT COUNT(*) AS run_count, MAX(recent.created_at) AS last_run_at
      FROM (SELECT run.created_at
            FROM test_runs run
            WHERE run.repository_id = :repository_id AND run.branch = candidate.branch
            ORDER BY run.created_at DESC, run.id DESC
            LIMIT :run_probe) recent
    ) tail
    WHERE tail.run_count > 0
  SQL

  private_constant :BRANCH_HISTORY_SQL

  # The branches this repository has runs on, most history first — the choices the "Suite growth"
  # panel offers a reader whose trunk history has been pushed off the page by a feature branch.
  #
  # == Why this is not `SELECT DISTINCT branch`
  #
  # `DISTINCT` over the repository's whole history is O(history): Postgres has no way to answer it
  # without visiting all 40,000 rows of a busy repository, and it gets no help from the branch index
  # because it wants every row's branch, not a position in the ordering. That is the same scan
  # `suite_size_trajectory` documents at length for refusing, reintroduced one line lower down the
  # page. This walks the index instead — one descent per BRANCH, none per run — and both bounds are
  # explicit: at most `branches` branches, and at most `runs + 1` rows counted for each.
  #
  # == Why the counts are capped
  #
  # A count is what the reader needs to see that a dark panel is not the whole story ("main has
  # thirty runs, you are looking at a feature branch's first"), and beyond the trajectory window it
  # answers no question this panel asks — the chart never reaches past `TRAJECTORY_LIMIT` runs. So
  # the count stops there, and `BranchHistory#capped?` carries the fact that it stopped, so a
  # caller can say "30+ runs" rather than inventing an exact figure it did not count to.
  #
  # Ordered by history rather than alphabetically, so the branch a reader is most likely looking
  # for is first and stays first when a caller shows only the head of the list — `main` sorts after
  # a dozen `feature/*` branches, and an alphabetical list truncated for display is a list with the
  # trunk missing. Ties go to the branch pushed to most recently, then to its name so the order is
  # stable between two identically-idle branches.
  #
  # That ordering is a property of the branches the WALK REACHED, and the walk is name-ordered — so
  # its bound has to sit where branch cardinality stops being human-scale rather than where a
  # display list stops fitting, or the sort is handed an alphabetical prefix and the trunk is
  # missing from it after all. `BRANCH_HISTORY_LIMIT` says where that bound is and what it costs;
  # a result at or above it is how a caller learns the walk stopped rather than finished.
  #
  # == Why a caller may pin branches
  #
  # `pinned` names branches that must be offered whatever the walk did — the panel pins the branch
  # it is DRAWING, so the selector can never be rendered without the option it is currently on. A
  # pinned branch with no runs is not invented: it drops out with every other empty one, which is
  # the same answer an unrecognised `?branch=` gets. Pinning the branch drawn covers the branch
  # *asked for* too, and that is not a coincidence — a requested branch that has runs IS the branch
  # drawn (`latest_test_run_on_branch` found it), and one that has none must not appear in a list of
  # branches that have runs.
  def branch_histories(branches: BRANCH_HISTORY_LIMIT, runs: TRAJECTORY_LIMIT, pinned: [])
    rows = self.class.connection.select_all(
      self.class.sanitize_sql_array(
        [BRANCH_HISTORY_SQL,
         { repository_id: id, branch_limit: branches, run_probe: runs + 1,
           pinned_branches: Array(pinned).compact.map(&:to_s).uniq }]
      )
    )

    rows.map { |row|
      counted = row["run_count"].to_i
      last_run_at = row["last_run_at"]
      last_run_at = Time.zone.parse(last_run_at.to_s) unless last_run_at.nil? || last_run_at.is_a?(Time)

      BranchHistory.new(name: row["branch"], run_count: [counted, runs].min,
                        capped: counted > runs, last_run_at: last_run_at)
    }.sort_by { |history| [-history.run_count, -(history.last_run_at&.to_f || 0), history.name] }
  end

  # The tail of the append-only run history, newest first — what the "Recent runs" panel lists.
  #
  # Deliberately the *same* ordering as `latest_test_run` above, tie-break included. The two are
  # read side by side on the repository page (Overview names the latest run, this panel's top row
  # names it again), so an ordering that disagreed by even the id tie-break would print two
  # different commits for the same run on the same screen.
  #
  # Bounded by `limit` rather than paginated: this is a history of *runs*, so ten rows is ten rows
  # whether the suite holds three tests or twenty thousand.
  #
  # == `branch:` — the filter has to be IN this query, not applied to its result
  #
  # Unfiltered, this is the interleaved history across every branch CI reports from, and the panel
  # that renders it disclaims being a series in those words. A caller that wants a series has to
  # narrow it — and narrowing it *afterwards* cannot work, because the bound is already spent. On a
  # repository whose CI reports on every PR, the last ten runs repository-wide are routinely all
  # feature branches, so `recent_test_runs.select { it.branch == "main" }` returns `[]` while `main`
  # holds thirty runs in this same table. The `WHERE` therefore rides along with the `LIMIT`, and
  # `index_test_runs_on_repository_id_and_branch_and_created_at` (db/schema.rb) is the index that
  # makes the narrowed walk stop at `limit` rows rather than scan.
  #
  # `.present?` and not `.nil?`, deliberately, and it is the same guard `suite_size_trajectory` and
  # `previous_test_run_on_branch` make above: a blank branch means "no filter", and must never reach
  # `WHERE branch = ''` or — far worse — `WHERE branch IS NULL`. `branch` is nullable and
  # `Ingest::Payload` writes `.presence`, so anonymous runs are an ordinary live state, and matching
  # NULL would pool every one of them, from every branch and every machine, into a single fictional
  # history. "SpecGuard does not know where this run came from" is not a branch, so it is not
  # selectable here.
  #
  # A branch that never ran returns zero rows rather than falling back to the unfiltered window.
  # That is the honest answer and the only safe one for a caller that asked for a named series:
  # substituting another branch's rows would hand back a growth curve for the wrong branch, with
  # nothing in the result to say so.
  #
  # == `before:` — the keyset cursor (SPGD-1984)
  #
  # `?runs_before=` names a run whose POSITION in this ordering the window starts strictly after,
  # so the panel can page past `RequestedRunsParam::MAX_RUNS` — the widening's cap, where the
  # widen link is suppressed and the reader would otherwise dead-end. The comparison is a
  # ROW-VALUE comparison over exactly the key the window sorts by,
  # `(created_at, id) < (before.created_at, before.id)` — the same discipline
  # `previous_test_run_on_branch` argues for, and both halves matter here for the reason paging
  # makes acute: a bare `created_at <` would SKIP every run sharing the cursor's instant (the
  # page boundary is exactly where ties land — two runs ingested in the same second, one ending
  # page one and one beginning page two), and a bare `id <` would ignore `created_at` entirely
  # and walk ingestion order rather than display order. The pair neither repeats the cursor row
  # nor skips its same-instant neighbour, so consecutive pages have zero overlap and zero gap
  # whatever the ties.
  #
  # `before` is the cursor RUN, not a bare id, so the predicate needs no second read — the
  # caller already resolved the id through `@repository.test_runs` (a miss is NO ASK: the caller
  # passes nil and this method issues exactly the query it always issued). The cursor row itself
  # is excluded by the strict `<`, so it never re-appears at the top of the next page. `before`
  # composes with `branch:` freely — the branch filter rides WITH the keyset, so
  # `?runs_branch=&runs_before=` pages one branch's series past its own cap.
  def recent_test_runs(limit: 10, branch: nil, before: nil)
    scope = test_runs
    scope = scope.where(branch: branch) if branch.present?
    if before
      scope = scope.where("(test_runs.created_at, test_runs.id) < (?, ?)", before.created_at, before.id)
    end
    scope.order(created_at: :desc, id: :desc).limit(limit)
  end

  # The canonical form of an `owner/repo` slug, as a value rather than as a callback's side effect.
  #
  # Exposed as a class method because it is a RULE a caller must be able to apply *before* a record
  # exists. `BulkRegistration` de-duplicates a submitted batch, and de-duplicating raw strings would
  # let `acme/api` and `https://github.com/acme/api` through as two candidates for one repository.
  # Returns `nil` for anything that normalises to blank, so a caller can `filter_map` over it.
  def self.normalize_full_name(value)
    value.to_s.strip.delete_prefix("https://github.com/")
         .delete_suffix(".git").delete_suffix("/").presence
  end

  private

  # Percent-escape a slash-separated string one segment at a time, so the separators survive as URL
  # structure and everything else in a segment is escaped. `ERB::Util.url_encode` is the strict one
  # — it leaves only unreserved characters alone, so a `#` or a space in a filename cannot terminate
  # the path or split the URL. `CGI.escape` would encode a space as `+`, which is a query-string
  # rule and wrong in a path.
  def escape_path_segments(value)
    value.to_s.split("/").map { |segment| ERB::Util.url_encode(segment) }.join("/")
  end

  def normalize_full_name
    self.github_full_name = self.class.normalize_full_name(github_full_name)
  end

  def derive_name
    self.name = github_full_name.to_s.split("/").last.presence || name
  end
end
