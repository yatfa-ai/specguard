# frozen_string_literal: true

require "rails_helper"

RSpec.describe Repository do
  # `count_queries` comes from spec/support/query_capture.rb, included into every example group.
  # Counting queries is how three separate criteria on this model are stated —
  # `previous_test_run_on_branch` costs one, `suite_size_trajectory` costs one for a whole series.

  # @intent: { entity: "Repository", action: "validate a full name", behavior: "a full name that is not org/repo shaped leaves the record invalid with the must look like org/repo error on github_full_name", layer: "unit" }
  it "requires an org/repo shaped full name" do
    repository = create_user.repositories.new(github_full_name: "not-a-full-name")

    expect(repository).not_to be_valid
    expect(repository.errors[:github_full_name]).to include("must look like org/repo")
  end

  # The NUL case, which is about ORDER as much as about content: validators run in declaration
  # order, so the uniqueness SELECT runs before `format` — and a NUL makes that SELECT raise
  # `ArgumentError: string contains null byte` out of the adapter, turning `valid?` into a raise
  # and every register, rename and bulk write that decides through it into a 500. The validation
  # skips that query for a NUL-bearing name (Postgres cannot store one, so it can never collide),
  # and this example holds both halves of the contract: no raise, and the ordinary `format`
  # refusal `format` would have given had it been reached first.
  # @intent: { entity: "Repository", action: "validate a full name", behavior: "a full name containing a NUL leaves the record invalid with the must look like org/repo error instead of raising out of the uniqueness query", layer: "unit" }
  it "refuses a full name containing a NUL instead of raising" do
    repository = create_user.repositories.new(github_full_name: "acme/x\u0000y")

    expect(repository.valid?).to be(false)
    expect(repository.errors[:github_full_name]).to include("must look like org/repo")
  end

  # @intent: { entity: "Repository", action: "derive a short name", behavior: "the short name is taken as the segment after the slash of the stored full name", layer: "unit" }
  it "derives the short name from the full name" do
    expect(create_repository(github_full_name: "acme/billing-service").name).to eq("billing-service")
  end

  # The route-segment resolver (SPGD-2165). The dispatch is the whole contract: a handle carrying
  # `/` is a NAME (case-insensitive — the uniqueness rule on `github_full_name` is, and a lookup
  # that was not would hide `acme/api` behind `Acme/API`), anything else is the numeric id the
  # segment has always been, malformed strings included, and the NUL guard answers nil before the
  # adapter can raise out of a comparison handed one. The examples pass the model itself as the
  # scope — the unscoped spelling `RepositoryAuthorization#current_repository` uses; the scoped
  # spellings (`accessible_by`, an agent key's set) are pinned at request level.
  describe ".find_by_handle" do
    let!(:repository) { create_repository(user: create_user(github_uid: "1001"), github_full_name: "acme/billing-service") }

    # @intent: { entity: "Repository", action: "resolve by handle", behavior: "a slash-bearing handle finds the row by case-insensitive full name, including a mixed-case spelling", layer: "unit" }
    it "resolves a slash-bearing handle by case-insensitive full name" do
      expect(Repository.find_by_handle(Repository, "acme/billing-service")).to eq(repository)
      expect(Repository.find_by_handle(Repository, "ACME/Billing-Service")).to eq(repository)
    end

    # @intent: { entity: "Repository", action: "resolve by handle", behavior: "a handle without a slash keeps the numeric find_by(id:) lookup, a string id included, and a miss is nil", layer: "unit" }
    it "keeps the numeric id lookup for a handle without a slash" do
      expect(Repository.find_by_handle(Repository, repository.id.to_s)).to eq(repository)
      expect(Repository.find_by_handle(Repository, "not-an-id")).to be_nil
    end

    # @intent: { entity: "Repository", action: "resolve by handle", behavior: "a NUL-bearing handle answers nil without reaching the adapter's comparison, which would raise", layer: "unit" }
    it "answers nil for a NUL-bearing handle instead of raising" do
      expect(Repository.find_by_handle(Repository, "acme\u0000/billing-service")).to be_nil
    end

    # @intent: { entity: "Repository", action: "resolve by handle", behavior: "the lookup runs inside the scope it is handed, so a name outside the scope is nil and a member of the scope resolves", layer: "unit" }
    it "resolves inside the scope it is handed" do
      stranger = create_user(github_uid: "2002")
      stranger_scope = stranger.repositories
      theirs = create_repository(user: stranger, github_full_name: "acme/ledger")

      expect(Repository.find_by_handle(stranger_scope, "acme/billing-service")).to be_nil
      expect(Repository.find_by_handle(stranger_scope, theirs.id.to_s)).to eq(theirs)
    end
  end

  # @intent: { entity: "Repository", action: "normalize a pasted URL", behavior: "a pasted GitHub URL with scheme and .git suffix is stored as the bare org/repo string", layer: "unit" }
  it "normalizes a pasted GitHub URL down to org/repo" do
    repository = create_repository(github_full_name: "https://github.com/acme/billing-service.git")

    expect(repository.github_full_name).to eq("acme/billing-service")
  end

  # @intent: { entity: "Repository", action: "register uniquely", behavior: "a second registration of the same full name by a different user fails validation so one GitHub repository yields one row", layer: "unit" }
  it "registers a given GitHub repository at most once" do
    create_repository(github_full_name: "acme/billing-service")
    duplicate = create_user(github_uid: "2002", github_handle: "hubot")
                .repositories.new(github_full_name: "acme/billing-service")

    expect(duplicate).not_to be_valid
  end

  # The counterweight to the NUL skip above. The `unless:` on the uniqueness validation must stay
  # scoped to NUL-bearing names — a blanket skip (or a deleted validation) would silence the
  # duplicate refusal entirely, and the "losing the uniqueness race" examples below cannot catch
  # that: they STUB `validate_each` and exercise the save-time `RecordNotUnique` translation, so
  # they stay green with the uniqueness validation gone. Only a `valid?`-level duplicate proves
  # the query still runs and refuses. The duplicate is a CASE variant, which is the behaviour
  # `case_sensitive: false` exists for and what an inline `WHERE github_full_name = ?` would miss.
  # @intent: { entity: "Repository", action: "register uniquely", behavior: "a case-variant duplicate of an existing full name fails valid? with the :taken kind so the uniqueness query still runs and refuses for NUL-free names", layer: "unit" }
  it "rejects a case-variant duplicate at validation time with the :taken kind" do
    create_repository(github_full_name: "acme/api")
    duplicate = create_user(github_uid: "2002", github_handle: "hubot")
                .repositories.new(github_full_name: "ACME/api")

    expect(duplicate.valid?).to be(false)
    expect(duplicate.errors.of_kind?(:github_full_name, :taken)).to be(true)
  end

  # The uniqueness validation above RACES — its SELECT runs before the INSERT, so a competing
  # registration that has not committed yet is invisible to it. These four are about what happens
  # when it loses that race, and none of them can be written as "write the same row twice in
  # sequence": the validation catches that unaided, so such an example passes with or without any
  # database-conflict handling.
  describe "losing the uniqueness race to a concurrent registration" do
    let(:other_person) { create_user(github_uid: "2002", github_handle: "hubot") }

    # What actually holds the line once the validation has been beaten.
    #
    # `name` is passed explicitly because `validate: false` skips the `before_validation
    # :derive_name` callback that normally fills it, and a NULL there fails on the NOT NULL
    # constraint FIRST — a green example about the wrong column. Supplying it leaves
    # `github_full_name` as the only thing left to refuse the row.
    # @intent: { entity: "Repository", action: "enforce a database-level uniqueness", behavior: "saving with validation skipped still raises RecordNotUnique because the unique index on github_full_name refuses the row", layer: "unit" }
    it "enforces one row per github_full_name in the database" do
      create_repository(github_full_name: "acme/billing-service")

      expect {
        other_person.repositories.new(github_full_name: "acme/billing-service", name: "billing-service")
                    .save!(validate: false)
      }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    # ...and this is what turns that into a refusal a form or an API response can render. The race
    # is simulated by silencing the uniqueness validation, which is exactly what it does on its own
    # when it cannot see the winning row yet (see spec/support/uniqueness_race.rb).
    #
    # Asserted on the KIND as well as the words. `BulkRegistration#taken?` asks
    # `errors.of_kind?(:github_full_name, :taken)` rather than matching the sentence, so a
    # translation that added a look-alike string instead of the `:taken` symbol would render
    # correctly here and still demote a raced row to `:invalid` over there.
    # @intent: { entity: "Repository", action: "translate a lost race", behavior: "when the validation misses a concurrent commit the rescue maps the conflict to the :taken kind and sentence on github_full_name and returns false", layer: "unit" }
    it "translates the lost race into the same :taken refusal on :github_full_name" do
      create_repository(github_full_name: "acme/billing-service")
      duplicate = other_person.repositories.new(github_full_name: "acme/billing-service")
      allow(uniqueness_validator(described_class)).to receive(:validate_each)

      expect(duplicate.save).to be(false)
      expect(duplicate.errors.of_kind?(:github_full_name, :taken)).to be(true)
      expect(duplicate.errors.full_messages).to include("Github full name has already been taken")
      expect(duplicate).not_to be_persisted
      expect(described_class.count).to eq(1)
    end

    # The refusal has to leave the CONNECTION usable, not merely report itself politely.
    #
    # Postgres aborts the whole transaction on a constraint violation, so a rescue with no savepoint
    # returns a clean `false` with a readable sentence on it while every subsequent statement on
    # that connection dies with `PG::InFailedSqlTransaction` — strictly worse than the 500 this
    # translation removes, because it reports success at refusing.
    #
    # The explicit `transaction` is what makes this load-bearing, and it is NOT redundant with the
    # suite's transactional fixtures: those open NON-JOINABLE, which forces a savepoint whether the
    # model asks for one or not, so every other example in this file stays green against a model
    # that opens none. This one opens a JOINABLE transaction — the kind `Api::V1::UserRepositories
    # Controller#create` actually writes — which is the only shape that can be poisoned. The query
    # after the failed save is the assertion: it either answers, or the connection is already dead.
    # @intent: { entity: "Repository", action: "keep a transaction usable", behavior: "refusing a duplicate inside a joinable transaction leaves the connection alive so a later count on the same transaction succeeds", layer: "unit" }
    it "leaves an enclosing joinable transaction usable after refusing" do
      create_repository(github_full_name: "acme/billing-service")
      duplicate = other_person.repositories.new(github_full_name: "acme/billing-service")
      allow(uniqueness_validator(described_class)).to receive(:validate_each)

      ActiveRecord::Base.transaction do
        expect(duplicate.save).to be(false)
        expect(described_class.count).to eq(1)
      end
    end

    # A conflict on some OTHER constraint is not this one's to explain away. Swallowing every
    # `RecordNotUnique` would turn an unrelated violation into "has already been taken" — a wrong
    # sentence is worse than the raise, because it sends the reader to fix something that is fine
    # and reports `save` as a clean refusal while the real fault stays hidden. Provoked with a
    # genuine second violation on this same table: a primary-key collision, on a row whose slug is
    # NOT a duplicate.
    # @intent: { entity: "Repository", action: "re-raise foreign violations", behavior: "a primary-key collision on an unrelated column still raises RecordNotUnique instead of being mistranslated as a duplicate slug", layer: "unit" }
    it "re-raises a unique violation that is not the duplicate-slug index" do
      existing = create_repository(github_full_name: "acme/billing-service")
      clashing = other_person.repositories.new(id: existing.id, github_full_name: "acme/unrelated")

      expect { clashing.save }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    # The bang is a different contract: a caller who chose it asked for the exception, and nothing
    # routes it through the translation above.
    # @intent: { entity: "Repository", action: "raise from save!", behavior: "the bang variant skips the translation and surfaces the RecordNotUnique exception to the caller who asked for it", layer: "unit" }
    it "still raises from save!" do
      create_repository(github_full_name: "acme/billing-service")
      duplicate = other_person.repositories.new(github_full_name: "acme/billing-service")
      allow(uniqueness_validator(described_class)).to receive(:validate_each)

      expect { duplicate.save! }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end

  describe "#github_blob_url" do
    # The one seam every "go and look" link on the dashboard composes through. `#github_url` names
    # the repository; this names a LINE, which is the grain every per-example surface prints and
    # until now could not open.
    # @intent: { entity: "Repository", action: "compose a blob URL", behavior: "github_blob_url builds the github.com blob link for the given path pinned at the given ref with the line anchor appended", layer: "unit" }
    it "composes a line-anchored blob URL at the ref it was given" do
      repository = create_repository(github_full_name: "acme/billing-service")

      expect(repository.github_blob_url("spec/models/order_spec.rb", 30, "feedfacecafe0001"))
        .to eq("https://github.com/acme/billing-service/blob/feedfacecafe0001/spec/models/order_spec.rb#L30")
    end

    # The ref is the CALLER's, and there is no default — a coordinate is only true against the tree
    # it was recorded from (`file_path`/`line_number` are a last known path, not an identity), so
    # pinning to a sha and pinning to `main` are different links and the caller has to say which.
    # @intent: { entity: "Repository", action: "pin to the caller ref", behavior: "the ref segment of the blob URL is exactly whichever sha or branch the caller passed with no default of its own", layer: "unit" }
    it "pins to whatever ref the caller names rather than to a branch of its own" do
      repository = create_repository(github_full_name: "acme/billing-service")

      expect(repository.github_blob_url("spec/models/order_spec.rb", 30, "0ff10e"))
        .to include("/blob/0ff10e/")
      expect(repository.github_blob_url("spec/models/order_spec.rb", 30, "main"))
        .to include("/blob/main/")
    end

    # Escaped SEGMENT-WISE: the separators are structure and everything else in a segment is not.
    # A whole-string `url_encode` would collapse the path into one escaped filename GitHub cannot
    # resolve, and no escaping at all would let a `#` in a filename terminate the path and swallow
    # the line anchor.
    # @intent: { entity: "Repository", action: "escape path segments", behavior: "spaces and hashes inside one path segment are percent-encoded while the slash separators stay unescaped so GitHub can resolve the path", layer: "unit" }
    it "escapes each path segment without escaping the separators" do
      repository = create_repository(github_full_name: "acme/billing-service")

      url = repository.github_blob_url("spec/models/order #2_spec.rb", 7, "abc123")

      expect(url).to eq("https://github.com/acme/billing-service/blob/abc123/spec/models/order%20%232_spec.rb#L7")
    end

    # The same rule on the ref, for the same reason: a sha needs no escaping, but a ref is a
    # caller's string and a branch name legitimately carries slashes that must stay separators.
    # @intent: { entity: "Repository", action: "keep branch slashes", behavior: "a branch-shaped ref keeps its slash as a separator and escapes only the other characters in each segment", layer: "unit" }
    it "keeps the slashes in a branch-shaped ref" do
      repository = create_repository(github_full_name: "acme/billing-service")

      expect(repository.github_blob_url("spec/models/order_spec.rb", 3, "feature/deep links"))
        .to include("/blob/feature/deep%20links/spec/models/order_spec.rb#L3")
    end

    # It COMPOSES and asks GitHub nothing — no probe, no existence check, and so no query and no
    # network call on a hundred-row worklist. An unpushed sha or a path deleted since answers 404,
    # which is GitHub telling the truth rather than something to guard here.
    # @intent: { entity: "Repository", action: "compose without querying", behavior: "building a blob URL for a persisted repository issues zero database queries", layer: "unit" }
    it "issues no query" do
      repository = create_repository(github_full_name: "acme/billing-service")

      expect(count_queries { repository.github_blob_url("spec/models/order_spec.rb", 1, "abc") }).to eq(0)
    end
  end

  describe "#github_commit_url" do
    # The third peer beside `#github_url` and `#github_blob_url`. Those answer "which repository"
    # and "which line"; this answers WHICH CHANGE — the question a panel that prints a sha leaves
    # the reader holding, and the one the product could not open at all before this method.
    # @intent: { entity: "Repository", action: "compose a commit URL", behavior: "github_commit_url builds the github.com commit link for the ref it is handed", layer: "unit" }
    it "composes a commit URL at the ref it was given" do
      repository = create_repository(github_full_name: "acme/billing-service")

      expect(repository.github_commit_url("feedfacecafe0001"))
        .to eq("https://github.com/acme/billing-service/commit/feedfacecafe0001")
    end

    # A COMMIT, never a range: it describes the ref it is handed and says nothing about what came
    # before it. A `/compare/` link would need a second ref that only row adjacency could supply,
    # and row adjacency is not commit adjacency — naming the wrong range is worse than naming none.
    # @intent: { entity: "Repository", action: "link a single commit", behavior: "the URL names /commit/<ref> and never a compare range", layer: "unit" }
    it "links one commit rather than a range" do
      repository = create_repository(github_full_name: "acme/billing-service")

      url = repository.github_commit_url("abc123")

      expect(url).to include("/commit/abc123")
      expect(url).not_to include("compare")
      expect(url).not_to include("...")
    end

    # The ref is the CALLER's and there is no default, on the same rule `#github_blob_url` states:
    # a per-row caller must be able to pin each row to its own sha, so two refs must give two URLs.
    # @intent: { entity: "Repository", action: "pin to the caller ref", behavior: "two different refs handed to github_commit_url produce two different commit URLs with no default ref", layer: "unit" }
    it "pins to whatever ref the caller names" do
      repository = create_repository(github_full_name: "acme/billing-service")

      expect(repository.github_commit_url("0ff10e")).to end_with("/commit/0ff10e")
      expect(repository.github_commit_url("main")).to end_with("/commit/main")
    end

    # The same segment-wise rule as the ref above, for the same reason: a sha needs no escaping at
    # all, but a ref is a caller's string and a branch name legitimately carries slashes that must
    # survive as structure rather than be flattened into one unresolvable segment.
    # @intent: { entity: "Repository", action: "keep branch slashes", behavior: "a branch-shaped ref keeps its slashes as separators while the space is escaped", layer: "unit" }
    it "keeps the slashes in a branch-shaped ref while escaping the rest" do
      repository = create_repository(github_full_name: "acme/billing-service")

      expect(repository.github_commit_url("feature/deep links"))
        .to eq("https://github.com/acme/billing-service/commit/feature/deep%20links")
    end

    # It COMPOSES and asks GitHub nothing — no probe, no existence check, so no query even when a
    # panel calls it once per row. An unpushed sha answers 404, which is GitHub telling the truth.
    # @intent: { entity: "Repository", action: "compose without querying", behavior: "building a commit URL issues zero database queries", layer: "unit" }
    it "issues no query" do
      repository = create_repository(github_full_name: "acme/billing-service")

      expect(count_queries { repository.github_commit_url("abc") }).to eq(0)
    end
  end

  describe "#github_compare_url" do
    # The fourth peer of `#github_url`, `#github_blob_url` and `#github_commit_url`, and the one
    # the regression-onset line and the duration-step line on the unstable-test drill-in reach
    # for: those panels print a RANGE, and this is what opens it on GitHub. Its two refs are two
    # runs the platform observed, never row adjacency — see the method's own note.
    # @intent: { entity: "Repository", action: "compose a compare URL", behavior: "github_compare_url builds the github.com three-dot range link for the two refs it is handed", layer: "unit" }
    it "composes a three-dot range URL at the refs it was given" do
      repository = create_repository(github_full_name: "acme/billing-service")

      expect(repository.github_compare_url("25c0ffee0000", "26c0ffee0000"))
        .to eq("https://github.com/acme/billing-service/compare/25c0ffee0000...26c0ffee0000")
    end

    # The endpoints are the CALLER's and there is no default: `base` is the OLDER endpoint and
    # `head` the NEWER, so the first argument is pinned to the URL's first slot and the second to
    # the second — a swapped interpolation would name a range GitHub reads backwards.
    # @intent: { entity: "Repository", action: "order the endpoints", behavior: "the base argument lands in the compare URL's first slot and the head argument in its second, with no default of its own", layer: "unit" }
    it "puts the base in the first slot and the head in the second" do
      repository = create_repository(github_full_name: "acme/billing-service")

      expect(repository.github_compare_url("aaa111", "bbb222"))
        .to end_with("/compare/aaa111...bbb222")
      expect(repository.github_compare_url("bbb222", "aaa111"))
        .to end_with("/compare/bbb222...aaa111")
    end

    # Escaped SEGMENT-WISE on BOTH refs, and the `...` separator stays OUTSIDE the escaping — it
    # is URL structure, the one part of the path that must survive unescaped for GitHub to read
    # the range as a range. A whole-string `url_encode` would collapse a branch-shaped ref into
    # one unresolvable segment, and a query-string escape would turn a space into `+`.
    # @intent: { entity: "Repository", action: "escape ref segments", behavior: "slashes inside a branch-shaped ref survive as separators while a space is percent-encoded as %20, and the three-dot separator stays literal between the two refs", layer: "unit" }
    it "escapes each ref segment without escaping the separators or the three dots" do
      repository = create_repository(github_full_name: "acme/billing-service")

      expect(repository.github_compare_url("release/v1 beta", "feature/deep links"))
        .to eq("https://github.com/acme/billing-service/compare/release/v1%20beta...feature/deep%20links")
    end

    # `#` and `?` would terminate the path or open a query if left raw, on either side of the
    # range; the segment-wise escape handles them like any other non-structural character.
    # @intent: { entity: "Repository", action: "escape path-terminating characters", behavior: "a hash and a question mark inside a ref are percent-encoded so neither terminates the compare path", layer: "unit" }
    it "escapes path-terminating characters in a ref" do
      repository = create_repository(github_full_name: "acme/billing-service")

      expect(repository.github_compare_url("a#b", "c?d"))
        .to eq("https://github.com/acme/billing-service/compare/a%23b...c%3Fd")
    end

    # It COMPOSES and asks GitHub nothing — no probe, no existence check, so no query even when a
    # panel calls it once per row. An unpushed sha answers 404, which is GitHub telling the truth.
    # @intent: { entity: "Repository", action: "compose without querying", behavior: "building a compare URL issues zero database queries", layer: "unit" }
    it "issues no query" do
      repository = create_repository(github_full_name: "acme/billing-service")

      expect(count_queries { repository.github_compare_url("abc", "def") }).to eq(0)
    end
  end

  describe "#latest_test_run" do
    # The anchor every suite figure on the Overview panel and the API's `latest_run` block is read
    # off, so what "latest" means is pinned here directly rather than inferred through a figure
    # derived from it. `nil` — no run at all — is load-bearing and means *never ingested*; the
    # callers draw the "never reported" vs "reported and found nothing" distinction on it.
    # @intent: { entity: "Repository", action: "return the newest run", behavior: "latest_test_run answers the most recently created run rather than an earlier one", layer: "unit" }
    it "returns the newest run rather than an earlier one" do
      repository = create_repository
      repository.test_runs.create!(commit_sha: "old", total_specs_count: 10,
                                   annotated_specs_count: 1, created_at: 1.day.ago)
      newest = repository.test_runs.create!(commit_sha: "new", total_specs_count: 4,
                                            annotated_specs_count: 3)

      expect(repository.latest_test_run).to eq(newest)
    end

    # @intent: { entity: "Repository", action: "break a tie on id", behavior: "two runs created at the same instant resolve to the higher-id row so the reading is deterministic", layer: "unit" }
    it "breaks a same-instant tie on id so the reading is deterministic" do
      repository = create_repository
      at = 1.hour.ago
      repository.test_runs.create!(commit_sha: "first", total_specs_count: 4,
                                   annotated_specs_count: 1, created_at: at)
      second = repository.test_runs.create!(commit_sha: "second", total_specs_count: 4,
                                            annotated_specs_count: 3, created_at: at)

      expect(repository.latest_test_run).to eq(second)
    end

    # @intent: { entity: "Repository", action: "ignore foreign runs", behavior: "another repository's runs never satisfy latest_test_run, which stays nil for never ingested", layer: "unit" }
    it "ignores another repository's runs" do
      repository = create_repository
      other = create_repository(user: create_user(github_uid: "2002", github_handle: "hubot"),
                                github_full_name: "acme/ledger")
      other.test_runs.create!(commit_sha: "abc123", total_specs_count: 4, annotated_specs_count: 4)

      expect(repository.latest_test_run).to be_nil
    end

    # The sharded case, read from this end. A sharded run used to land as one row per shard, so
    # `latest_test_run` picked whichever shard finished last — and shard completion order is not
    # stable, which made the headline move without the suite changing. Accumulation leaves one row
    # per run, so there is nothing left to pick between.
    # @intent: { entity: "Repository", action: "read an accumulated shard row", behavior: "counter updates accumulated onto one row are what latest_test_run sees, with the summed totals rather than one shard's slice", layer: "unit" }
    it "reads a sharded run's accumulated row rather than one shard's slice of it" do
      repository = create_repository
      run = repository.test_runs.create!(commit_sha: "deadbee", ci_run_id: "gha-42",
                                         total_specs_count: 4900, annotated_specs_count: 500)
      TestRun.update_counters(run.id, total_specs_count: 15_100, annotated_specs_count: 4500)

      expect(repository.latest_test_run).to eq(run)
      expect(repository.latest_test_run.total_specs_count).to eq(20_000)
      expect(repository.latest_test_run.annotated_specs_count).to eq(5000)
    end
  end

  describe "#recent_test_runs" do
    # @intent: { entity: "Repository", action: "order runs newest first", behavior: "recent_test_runs hands back the runs ordered newest to oldest by creation", layer: "unit" }
    it "returns the newest runs first" do
      repository = create_repository
      repository.test_runs.create!(commit_sha: "oldest", created_at: 2.days.ago)
      repository.test_runs.create!(commit_sha: "middle", created_at: 1.day.ago)
      repository.test_runs.create!(commit_sha: "newest", created_at: 1.hour.ago)

      expect(repository.recent_test_runs.map(&:commit_sha)).to eq(%w[newest middle oldest])
    end

    # @intent: { entity: "Repository", action: "break a tie on id", behavior: "two same-instant runs order by id so the top row equals latest_test_run and the panel prints one commit", layer: "unit" }
    it "breaks a same-instant tie on id, matching #latest_test_run" do
      # The Overview panel names `latest_test_run` and this panel's top row names the same run.
      # If the two orderings disagreed — and the id tie-break is the only thing that decides a
      # same-instant pair — the page would print two different commits for one run.
      repository = create_repository
      at = 1.hour.ago
      repository.test_runs.create!(commit_sha: "first", created_at: at)
      repository.test_runs.create!(commit_sha: "second", created_at: at)

      expect(repository.recent_test_runs.first).to eq(repository.latest_test_run)
      expect(repository.recent_test_runs.map(&:commit_sha)).to eq(%w[second first])
    end

    # @intent: { entity: "Repository", action: "honour a limit", behavior: "the default bound is ten runs and an explicit limit truncates to that many newest rows", layer: "unit" }
    it "honours the limit, defaulting to ten" do
      repository = create_repository
      12.times { |i| repository.test_runs.create!(commit_sha: "sha#{i}", created_at: i.hours.ago) }

      expect(repository.recent_test_runs.count).to eq(10)
      expect(repository.recent_test_runs(limit: 3).map(&:commit_sha)).to eq(%w[sha0 sha1 sha2])
    end

    # @intent: { entity: "Repository", action: "ignore foreign runs", behavior: "another repository's runs never appear in this repository's recent list", layer: "unit" }
    it "ignores another repository's runs" do
      repository = create_repository
      other = create_repository(user: create_user(github_uid: "2002", github_handle: "hubot"),
                                github_full_name: "acme/ledger")
      other.test_runs.create!(commit_sha: "not-mine")

      expect(repository.recent_test_runs).to be_empty
    end

    # `branch:` — the predicate that has to live INSIDE this query rather than be applied to its
    # result. Bounding first and filtering afterwards is what makes a branch's history unreachable:
    # the limit is spent on whatever CI happened to run.
    describe "branch:" do
      # Six `main` runs, then six `feature/x` runs, read at `limit: 3`. The three newest runs
      # repository-wide are all `feature/x`, so filtering the unfiltered result at this limit
      # returns nothing at all — and the correct answer is three `main` rows. A fixture whose
      # branches interleaved would pass under either implementation.
      def starved_repository
        repository = create_repository
        6.times { |i| repository.test_runs.create!(commit_sha: "main#{i}", branch: "main", created_at: (20 - i).hours.ago) }
        6.times { |i| repository.test_runs.create!(commit_sha: "feat#{i}", branch: "feature/x", created_at: (6 - i).hours.ago) }
        repository
      end

      # @intent: { entity: "Repository", action: "bound inside the branch", behavior: "a branch filter narrows the query before the limit so a starved main branch still returns its own newest three rows", layer: "unit" }
      it "applies the bound to the branch's own rows, not to a window filtered afterwards" do
        repository = starved_repository

        # The starvation, stated: the unfiltered window at this bound holds no `main` row.
        expect(repository.recent_test_runs(limit: 3).map(&:branch)).to eq(%w[feature/x feature/x feature/x])
        expect(repository.recent_test_runs(limit: 3, branch: "main").map(&:commit_sha))
          .to eq(%w[main5 main4 main3])
      end

      # @intent: { entity: "Repository", action: "tie-break inside the window", behavior: "same-instant ordering by id holds within the branch-filtered window rather than only repository-wide", layer: "unit" }
      it "keeps the created_at/id tie-break inside the narrowed window" do
        repository = create_repository
        at = 1.hour.ago
        repository.test_runs.create!(commit_sha: "first", branch: "main", created_at: at)
        repository.test_runs.create!(commit_sha: "second", branch: "main", created_at: at)
        repository.test_runs.create!(commit_sha: "other", branch: "feature/x", created_at: at)

        expect(repository.recent_test_runs(branch: "main").map(&:commit_sha)).to eq(%w[second first])
      end

      # @intent: { entity: "Repository", action: "return nothing for an unknown branch", behavior: "a branch with no runs yields an empty list rather than falling back to the unfiltered history", layer: "unit" }
      it "returns nothing for a branch that never ran, rather than falling back to the whole history" do
        repository = starved_repository

        expect(repository.recent_test_runs(branch: "release/nope")).to be_empty
      end

      # The guard the API's own `.presence` makes unreachable from that direction, asserted here
      # because this is a public model method and `RepositoriesController` calls it too. `nil` and
      # `""` both mean "no filter" — never `WHERE branch = ''`, which matches nothing and would
      # turn an empty string into an unknown-branch answer.
      # @intent: { entity: "Repository", action: "treat blank as no filter", behavior: "nil, empty and whitespace branch arguments all behave as no filter and return the full bounded history", layer: "unit" }
      it "treats nil and a blank string alike as no filter" do
        repository = starved_repository

        expect(repository.recent_test_runs(limit: 12, branch: nil).length).to eq(12)
        expect(repository.recent_test_runs(limit: 12, branch: "").length).to eq(12)
        expect(repository.recent_test_runs(limit: 12, branch: "   ").length).to eq(12)
      end

      # The trap `#previous_test_run_on_branch` and `#suite_size_trajectory` already guard, reached
      # through a new door. `branch` is nullable and `Ingest::Payload` writes `.presence`, so
      # anonymous runs are an ordinary live state — and `WHERE branch IS NULL` would pool every one
      # of them, from every branch and every machine, into a single fictional history. A blank
      # argument must return the anonymous rows AS PART OF the unfiltered history and never as a
      # scoped series of their own.
      # @intent: { entity: "Repository", action: "exclude anonymous pooling", behavior: "a blank filter returns the anonymous runs mixed into the unfiltered history and never a NULL-matched series of their own", layer: "unit" }
      it "never selects the anonymous runs as a branch of their own" do
        repository = create_repository
        3.times { |i| repository.test_runs.create!(commit_sha: "anon#{i}", branch: nil) }
        repository.test_runs.create!(commit_sha: "named", branch: "main")

        # Blank means "no filter": every row, anonymous ones included.
        expect(repository.recent_test_runs(branch: "").length).to eq(4)
        expect(repository.recent_test_runs(branch: nil).map(&:branch)).to include(nil)
        # And no argument reaches a NULL match: the named branch returns its own row alone.
        expect(repository.recent_test_runs(branch: "main").map(&:commit_sha)).to eq(%w[named])
      end
    end
  end

  describe "#previous_test_run_on_branch" do
    # @intent: { entity: "Repository", action: "return the previous branch run", behavior: "previous_test_run_on_branch answers the newest earlier run on the same branch as the run it was asked about", layer: "unit" }
    it "returns the newest earlier run on the same branch" do
      repository = create_repository
      repository.test_runs.create!(commit_sha: "oldest", branch: "main", created_at: 3.days.ago)
      repository.test_runs.create!(commit_sha: "middle", branch: "main", created_at: 2.days.ago)
      latest = repository.test_runs.create!(commit_sha: "latest", branch: "main", created_at: 1.day.ago)

      expect(repository.previous_test_run_on_branch(latest).commit_sha).to eq("middle")
    end

    # @intent: { entity: "Repository", action: "exclude the anchor run", behavior: "the run passed in is never returned as its own previous run", layer: "unit" }
    it "excludes the run it was asked about" do
      repository = create_repository
      only = repository.test_runs.create!(commit_sha: "only", branch: "main")

      expect(repository.previous_test_run_on_branch(only)).to be_nil
    end

    # The whole reason this method exists. `test_runs` is one interleaved history across every
    # branch — the "Recent runs" panel lists it that way — so the row immediately before the latest
    # is routinely a different branch, and a delta taken against it reports a change no commit made.
    # @intent: { entity: "Repository", action: "stay on one branch", behavior: "a different branch's newer run is not returned as the previous run of the asked-about branch", layer: "unit" }
    it "does not reach across to a run on another branch" do
      repository = create_repository
      repository.test_runs.create!(commit_sha: "trunk", branch: "main", total_specs_count: 1000,
                                   created_at: 2.days.ago)
      feature = repository.test_runs.create!(commit_sha: "featur", branch: "feature/x",
                                             total_specs_count: 20, created_at: 1.day.ago)

      expect(repository.previous_test_run_on_branch(feature)).to be_nil
    end

    # `Ingest::Payload` writes `branch` through `.presence` and accepts a body without one, so this
    # is a live state. Matching `branch IS NULL` would pool every anonymous run from every branch
    # and every machine into one fictional history — "SpecGuard does not know where this came from"
    # is not a branch two runs can share.
    # @intent: { entity: "Repository", action: "decline anonymous comparisons", behavior: "runs that named no branch have no previous run instead of pooling under a NULL match", layer: "unit" }
    it "declines to compare runs that named no branch" do
      repository = create_repository
      repository.test_runs.create!(commit_sha: "anon01", branch: nil, created_at: 2.days.ago)
      anonymous = repository.test_runs.create!(commit_sha: "anon02", branch: nil, created_at: 1.day.ago)

      expect(repository.previous_test_run_on_branch(anonymous)).to be_nil
    end

    # @intent: { entity: "Repository", action: "return nil when never ingested", behavior: "a repository with no runs and a nil argument both answer nil", layer: "unit" }
    it "is nil for a repository that has never ingested a run" do
      expect(create_repository.previous_test_run_on_branch(nil)).to be_nil
    end

    # The same tie-break `latest_test_run` and `recent_test_runs` share. Both halves of it are
    # pinned, and they fail to different mutations — verified, because the obvious single example
    # pins neither on its own. Asked about the LATEST run, a bare `id != run.id` happens to return
    # the right row, so only the `created_at` half is under test here; the example below asks about
    # a run that is not the latest, which is where a set-exclusion and a strict ordering diverge.
    # @intent: { entity: "Repository", action: "break a tie on id", behavior: "a same-instant pair orders by id so the previous run is the twin rather than an older row being skipped", layer: "unit" }
    it "breaks a same-instant tie on id, matching #latest_test_run" do
      repository = create_repository
      at = 1.hour.ago
      repository.test_runs.create!(commit_sha: "older0", branch: "main", created_at: 2.hours.ago)
      repository.test_runs.create!(commit_sha: "first0", branch: "main", created_at: at)
      second = repository.test_runs.create!(commit_sha: "second", branch: "main", created_at: at)

      expect(repository.latest_test_run).to eq(second)
      # `created_at <` alone would skip the twin entirely and answer "older0".
      expect(repository.previous_test_run_on_branch(second).commit_sha).to eq("first0")
    end

    # "Previous" is strictly EARLIER in the ordering, not merely "some other run". Asked about the
    # older twin, a `WHERE id != run.id` would answer with `second` — a run ingested *after* it —
    # and report the suite's growth backwards. Nothing on the page asks this today (the controller
    # only ever passes the latest run), so this is the example that holds the contract while that
    # remains true.
    # @intent: { entity: "Repository", action: "return strictly earlier runs", behavior: "the previous run is always older than the asked-about run, never the newer half of a same-instant pair", layer: "unit" }
    it "returns a strictly earlier run, never the newer half of a same-instant pair" do
      repository = create_repository
      at = 1.hour.ago
      repository.test_runs.create!(commit_sha: "older0", branch: "main", created_at: 2.hours.ago)
      first = repository.test_runs.create!(commit_sha: "first0", branch: "main", created_at: at)
      repository.test_runs.create!(commit_sha: "second", branch: "main", created_at: at)

      expect(repository.previous_test_run_on_branch(first).commit_sha).to eq("older0")
    end

    # The ORDER BY's half of the same tie-break, which the two examples above cannot reach: they
    # leave only one candidate at the tied instant, so the sort never has to choose. With three
    # runs at one instant the sort does choose, and `created_at: :desc` alone leaves that choice
    # UNSPECIFIED — Postgres returns the lowest id here, which is the oldest of the three and two
    # rows away from the one the Recent-runs table prints directly beneath the latest.
    # @intent: { entity: "Repository", action: "order tied candidates by id", behavior: "with three runs at one instant the sort itself picks by id so the previous run is the direct predecessor of the newest", layer: "unit" }
    it "orders the tied candidates by id too, not only the boundary" do
      repository = create_repository
      at = 1.hour.ago
      repository.test_runs.create!(commit_sha: "tie_a", branch: "main", created_at: at)
      repository.test_runs.create!(commit_sha: "tie_b", branch: "main", created_at: at)
      newest = repository.test_runs.create!(commit_sha: "tie_c", branch: "main", created_at: at)

      expect(repository.latest_test_run).to eq(newest)
      expect(repository.previous_test_run_on_branch(newest).commit_sha).to eq("tie_b")
      expect(repository.recent_test_runs.second.commit_sha).to eq("tie_b")
    end

    # @intent: { entity: "Repository", action: "ignore foreign runs", behavior: "another repository's run on a branch of the same name is never returned as this repository's previous run", layer: "unit" }
    it "ignores another repository's runs on the same branch" do
      repository = create_repository
      other = create_repository(user: create_user(github_uid: "2002", github_handle: "hubot"),
                                github_full_name: "acme/ledger")
      other.test_runs.create!(commit_sha: "foreig", branch: "main", created_at: 2.days.ago)
      mine = repository.test_runs.create!(commit_sha: "mine00", branch: "main", created_at: 1.day.ago)

      expect(repository.previous_test_run_on_branch(mine)).to be_nil
    end

    # Criterion 6, measured HERE rather than only through the page. The request-level version of
    # this measures a whole render against another whole render, and a control that walks the same
    # code path is contaminated by any mutation that inflates both sides equally — verified: an
    # implementation that ignores its argument and re-reads `latest_test_run` costs one extra query
    # in *both* the with-comparison and the no-comparison renders, so their difference is still 1
    # and a page-level assertion stays green. This counts the method itself, where there is nothing
    # else in the block to hide behind.
    describe "what it costs to ask" do
      # @intent: { entity: "Repository", action: "cost one query on a hit", behavior: "resolving a previous run on a branch costs exactly one query with no re-read of the handed-over run", layer: "unit" }
      it "is one query when there is a branch to look along" do
        repository = create_repository
        repository.test_runs.create!(commit_sha: "before", branch: "main", created_at: 2.days.ago)
        latest = repository.test_runs.create!(commit_sha: "latest", branch: "main", created_at: 1.day.ago)

        # One. Not one plus a re-read of the run the caller already handed over.
        expect(count_queries { repository.previous_test_run_on_branch(latest) }).to eq(1)
      end

      # @intent: { entity: "Repository", action: "cost nothing on the guard", behavior: "an anonymous or nil run returns before any query so the comparison costs zero reads", layer: "unit" }
      it "is no query at all when there is nothing to compare" do
        repository = create_repository
        anonymous = repository.test_runs.create!(commit_sha: "anon00", branch: nil)

        # The guard returns before touching the database, so a repository whose CI sends no branch
        # pays nothing for a comparison it will never be shown.
        expect(count_queries { repository.previous_test_run_on_branch(anonymous) }).to eq(0)
        expect(count_queries { repository.previous_test_run_on_branch(nil) }).to eq(0)
      end
    end
  end

  describe "#baseline_test_run_on_branch" do
    # The explicit cross-branch baseline behind `?compare_to=` (SPGD-1981): the newest run on the
    # NAMED branch at or before the run being read, and nil wherever that is not a comparison the
    # page could honestly draw.

    # @intent: { entity: "Repository", action: "return the cross-branch baseline", behavior: "baseline_test_run_on_branch answers the newest run on the named branch at or before the handed run", layer: "unit" }
    it "returns the newest run on the named branch at or before the handed run" do
      repository = create_repository
      repository.test_runs.create!(commit_sha: "oldmain", branch: "main", created_at: 3.days.ago)
      repository.test_runs.create!(commit_sha: "newmain", branch: "main", created_at: 1.hour.ago)
      feature = repository.test_runs.create!(commit_sha: "feat00", branch: "feat", created_at: 30.minutes.ago)

      expect(repository.baseline_test_run_on_branch(feature, "main").commit_sha).to eq("newmain")
    end

    # The `<=` half of the rule, on its own: `previous_test_run_on_branch` is a strict row-value
    # `<` because it must exclude the RUN ITSELF. This one cannot meet its own run — the
    # same-branch guard refuses the ask first — so strictness would exclude nothing but a
    # legitimate answer: a run on the baseline branch ingested in the same instant is exactly the
    # state of that branch as of this run.
    # @intent: { entity: "Repository", action: "include a same-instant baseline", behavior: "a run on the baseline branch ingested in the same instant as the handed run is a valid baseline", layer: "unit" }
    it "answers with a run ingested in the same instant on the other branch" do
      repository = create_repository
      at = 1.hour.ago
      repository.test_runs.create!(commit_sha: "mainnow", branch: "main", created_at: at)
      feature = repository.test_runs.create!(commit_sha: "feat00", branch: "feat", created_at: at)

      expect(repository.baseline_test_run_on_branch(feature, "main").commit_sha).to eq("mainnow")
    end

    # @intent: { entity: "Repository", action: "exclude newer baseline runs", behavior: "a branch whose only runs are newer than the handed run answers nil, never a newer run substituted as a baseline", layer: "unit" }
    it "returns nil when the named branch has no run at or before the handed run" do
      repository = create_repository
      feature = repository.test_runs.create!(commit_sha: "feat00", branch: "feat", created_at: 1.hour.ago)
      repository.test_runs.create!(commit_sha: "newmain", branch: "main", created_at: 1.minute.ago)

      expect(repository.baseline_test_run_on_branch(feature, "main")).to be_nil
    end

    # The no-op arm: comparing a run against its own branch is the comparison the default page
    # already makes, so the ask is refused before any query and the caller renders the default.
    # @intent: { entity: "Repository", action: "refuse a same-branch ask", behavior: "naming the handed run's own branch answers nil without a query, leaving the default same-branch comparison standing", layer: "unit" }
    it "returns nil for a same-branch ask without issuing a query" do
      repository = create_repository
      repository.test_runs.create!(commit_sha: "before", branch: "main", created_at: 2.days.ago)
      latest = repository.test_runs.create!(commit_sha: "latest", branch: "main", created_at: 1.day.ago)

      expect(count_queries { repository.baseline_test_run_on_branch(latest, "main") }).to eq(0)
      expect(repository.baseline_test_run_on_branch(latest, "main")).to be_nil
    end

    # NULL is not a branch anyone can ask for, on the reasoning `latest_test_run_on_branch` gives:
    # anonymous runs are an ordinary live state, and matching `branch IS NULL` would pool them
    # into one fictional history.
    # @intent: { entity: "Repository", action: "refuse a blank branch ask", behavior: "a blank branch name answers nil before any query instead of matching the anonymous runs", layer: "unit" }
    it "returns nil for a blank branch ask without issuing a query" do
      repository = create_repository
      repository.test_runs.create!(commit_sha: "mainrun", branch: "main", created_at: 2.days.ago)
      feature = repository.test_runs.create!(commit_sha: "feat00", branch: "feat", created_at: 1.hour.ago)

      expect(count_queries { repository.baseline_test_run_on_branch(feature, "") }).to eq(0)
      expect(repository.baseline_test_run_on_branch(feature, "")).to be_nil
      expect(repository.baseline_test_run_on_branch(feature, nil)).to be_nil
      expect(repository.baseline_test_run_on_branch(nil, "main")).to be_nil
    end

    # Same ordering, tie-break included: two runs of the baseline branch ingested in one instant
    # resolve by id, which is the ingest sequence — the same answer "the newest run on main"
    # means everywhere else.
    # @intent: { entity: "Repository", action: "tie-break by ingest order", behavior: "two same-instant runs on the baseline branch resolve by id desc, the newest-ingested one winning", layer: "unit" }
    it "tie-breaks same-instant baseline runs by ingest order" do
      repository = create_repository
      at = 1.hour.ago
      repository.test_runs.create!(commit_sha: "main_a", branch: "main", created_at: at)
      baseline_second = repository.test_runs.create!(commit_sha: "main_b", branch: "main", created_at: at)
      feature = repository.test_runs.create!(commit_sha: "feat00", branch: "feat", created_at: at + 1.second)

      expect(repository.baseline_test_run_on_branch(feature, "main")).to eq(baseline_second)
    end

    # @intent: { entity: "Repository", action: "ignore foreign runs", behavior: "another repository's run on the named branch is never returned as this repository's baseline", layer: "unit" }
    it "ignores another repository's runs on the named branch" do
      repository = create_repository
      other = create_repository(user: create_user(github_uid: "2002", github_handle: "hubot"),
                                github_full_name: "acme/ledger")
      other.test_runs.create!(commit_sha: "foreig", branch: "main", created_at: 2.days.ago)
      feature = repository.test_runs.create!(commit_sha: "feat00", branch: "feat", created_at: 1.hour.ago)

      expect(repository.baseline_test_run_on_branch(feature, "main")).to be_nil
    end

    # @intent: { entity: "Repository", action: "cost one query on a hit", behavior: "resolving a cross-branch baseline costs exactly one query with no re-read of the handed-over run", layer: "unit" }
    it "is one query when there is a baseline to find" do
      repository = create_repository
      repository.test_runs.create!(commit_sha: "oldmain", branch: "main", created_at: 3.days.ago)
      feature = repository.test_runs.create!(commit_sha: "feat00", branch: "feat", created_at: 1.hour.ago)

      expect(count_queries { repository.baseline_test_run_on_branch(feature, "main") }).to eq(1)
    end
  end

  # One finished test run — the shared fixture of the four sibling describes below, defined once
  # at file level instead of a block-local copy per describe.
  def run(repository, commit, branch: "main", total: 100, at: 1.hour.ago)
    repository.test_runs.create!(commit_sha: commit, branch: branch, total_specs_count: total,
                                 created_at: at)
  end

  describe "#suite_size_trajectory" do
    # @intent: { entity: "Repository", action: "order the series oldest first", behavior: "the trajectory hands back the branch's runs oldest first so the series reads left to right", layer: "unit" }
    it "returns the branch's runs oldest first, so the series reads left to right" do
      repository = create_repository
      run(repository, "oldest", at: 3.days.ago)
      run(repository, "middle", at: 2.days.ago)
      latest = run(repository, "newest", at: 1.day.ago)

      expect(repository.suite_size_trajectory(latest).map(&:commit_sha)).to eq(%w[oldest middle newest])
    end

    # The anchor is the newest point of its own trajectory, which is the only reason this is `<=`
    # where `previous_test_run_on_branch` is `<`. Everything else about the comparison is identical.
    # @intent: { entity: "Repository", action: "include the anchor run", behavior: "the anchored run is itself the newest point of its own trajectory", layer: "unit" }
    it "includes the run it is anchored on" do
      repository = create_repository
      latest = run(repository, "anchor")

      expect(repository.suite_size_trajectory(latest).map(&:commit_sha)).to eq(%w[anchor])
    end

    # @intent: { entity: "Repository", action: "never reach forward", behavior: "runs ingested after the anchor are excluded from the series", layer: "unit" }
    it "never reaches forward past the run it was anchored on" do
      repository = create_repository
      anchor = run(repository, "anchor", at: 2.days.ago)
      run(repository, "later0", at: 1.day.ago)

      expect(repository.suite_size_trajectory(anchor).map(&:commit_sha)).to eq(%w[anchor])
    end

    # The whole reason it is branch-scoped, and the reason the "Recent runs" panel disclaims being
    # a series: `test_runs` is one interleaved history, so a line drawn across it would join a trunk
    # run to a feature branch's and call the gap growth.
    # @intent: { entity: "Repository", action: "ignore other branches", behavior: "only the anchor's own branch contributes points to the series", layer: "unit" }
    it "ignores other branches" do
      repository = create_repository
      run(repository, "trunk0", branch: "main", at: 2.days.ago)
      run(repository, "featur", branch: "feature/x", at: 1.day.ago)
      latest = run(repository, "trunk1", branch: "main", at: 1.hour.ago)

      expect(repository.suite_size_trajectory(latest).map(&:commit_sha)).to eq(%w[trunk0 trunk1])
    end

    # @intent: { entity: "Repository", action: "ignore foreign repositories", behavior: "another repository's runs on a same-named branch never enter this series", layer: "unit" }
    it "ignores another repository's runs on a branch of the same name" do
      repository = create_repository
      other = create_repository(user: create_user(github_uid: "2002", github_handle: "hubot"),
                                github_full_name: "acme/ledger")
      run(other, "notmine", at: 2.days.ago)
      latest = run(repository, "mine00", at: 1.day.ago)

      expect(repository.suite_size_trajectory(latest).map(&:commit_sha)).to eq(%w[mine00])
    end

    # `Ingest::Payload` writes `branch` through `.presence`, so an anonymous run is an ordinary live
    # state. Pooling every one of them under `branch IS NULL` would draw one line through runs from
    # every branch and every machine.
    # @intent: { entity: "Repository", action: "return no series anonymously", behavior: "an anonymous or nil anchor yields an empty series without touching the database", layer: "unit" }
    it "has no series for a run that named no branch, and asks nothing of the database" do
      repository = create_repository
      anonymous = run(repository, "anon00", branch: nil)

      expect(count_queries { expect(repository.suite_size_trajectory(anonymous)).to eq([]) }).to eq(0)
      expect(count_queries { expect(repository.suite_size_trajectory(nil)).to eq([]) }).to eq(0)
    end

    # DESC + LIMIT then reversed: the bound has to keep the NEWEST thirty and hand them back
    # oldest-first. An implementation that ordered ascending and limited would return the oldest
    # thirty — a chart of ancient history that stops before the run the page is about.
    # @intent: { entity: "Repository", action: "keep the newest points", behavior: "a history longer than the bound keeps the newest runs within the limit and returns them oldest first", layer: "unit" }
    it "keeps the newest runs when the history is longer than the bound" do
      repository = create_repository
      40.times { |i| run(repository, "sha#{i.to_s.rjust(2, "0")}", at: (40 - i).days.ago) }
      latest = repository.latest_test_run

      series = repository.suite_size_trajectory(latest)

      expect(series.size).to eq(Repository::TRAJECTORY_LIMIT)
      expect(series.first.commit_sha).to eq("sha10")
      expect(series.last.commit_sha).to eq("sha39")
    end

    # @intent: { entity: "Repository", action: "honour a caller bound", behavior: "an explicit limit truncates the series to the newest that many runs", layer: "unit" }
    it "honours a caller's own bound" do
      repository = create_repository
      5.times { |i| run(repository, "sha#{i}", at: (5 - i).days.ago) }

      series = repository.suite_size_trajectory(repository.latest_test_run, limit: 2)

      expect(series.map(&:commit_sha)).to eq(%w[sha3 sha4])
    end

    # The tie-break, which is the half of the ordering a bare `created_at` comparison loses. A
    # series is where it does the most damage: a reversed same-instant pair draws the suite jumping
    # up and back down between two runs ingested in the same second.
    # @intent: { entity: "Repository", action: "tie-break by id", behavior: "a same-instant pair orders by id so the chart does not jump between two runs ingested in one second", layer: "unit" }
    it "orders a same-instant pair by id, the same way every other reader of this history does" do
      repository = create_repository
      at = 1.hour.ago
      run(repository, "tied_a", total: 10, at: at)
      run(repository, "tied_b", total: 12, at: at)
      latest = repository.latest_test_run

      expect(latest.commit_sha).to eq("tied_b")
      expect(repository.suite_size_trajectory(latest).map(&:commit_sha)).to eq(%w[tied_a tied_b])
    end

    describe "the shard count each point carries" do
      # Every point has to answer `assembled_like?` before it may be plotted, and that routes
      # through a memoized per-INSTANCE `pick`. Primed from the same query, it costs nothing.
      # @intent: { entity: "Repository", action: "prime shard counts", behavior: "every point's shard_count including zero for unsharded runs is primed by the loading query and costs nothing to read", layer: "unit" }
      it "primes every row, including the unsharded corpus" do
        repository = create_repository
        run(repository, "plain0", at: 2.days.ago)
        sharded = run(repository, "sharded", at: 1.day.ago)
        3.times { |i| sharded.test_run_shards.create!(shard_id: i.to_s, total_specs_count: 10) }

        series = repository.suite_size_trajectory(repository.latest_test_run)

        expect(count_queries { expect(series.map(&:shard_count)).to eq([0, 3]) }).to eq(0)
      end

      # @intent: { entity: "Repository", action: "isolate shard counts", behavior: "each point's shard_count counts only its own run's shard rows", layer: "unit" }
      it "does not let one run's shards inflate another's count" do
        repository = create_repository
        first = run(repository, "first0", at: 2.days.ago)
        second = run(repository, "second", at: 1.day.ago)
        4.times { |i| first.test_run_shards.create!(shard_id: i.to_s, total_specs_count: 10) }
        second.test_run_shards.create!(shard_id: "0", total_specs_count: 10)

        expect(repository.suite_size_trajectory(repository.latest_test_run).map(&:shard_count))
          .to eq([4, 1])
      end

      # The SECOND count, and a genuinely different question from the first. `SuiteTrajectory`'s
      # runtime line plots `duration_seconds`, which is the MAX over the shards that REPORTED — so
      # its denominator is this number and never `shard_count`, and a run whose two slowest shards
      # were cancelled is not a faster build. `test_run_shards.duration_seconds` is nullable and
      # `Ingest::Payload` accepts nil explicitly, so the gap below is an ordinary live state.
      #
      # `COUNT(duration_seconds)` and not `COUNT(*)`: the whole point is that the two disagree on
      # exactly the rows this guard exists for, and a subquery that counted rows would prime `4`
      # here and leave the chart drawing the speed-up it draws today.
      # @intent: { entity: "Repository", action: "prime timed shard counts", behavior: "points expose how many shards reported a duration separately from how many shards exist", layer: "unit" }
      it "primes how many of each run's shards reported a duration, which is not how many it has" do
        repository = create_repository
        full = run(repository, "fulltmd", at: 2.days.ago)
        partial = run(repository, "partial", at: 1.day.ago)
        4.times { |i| full.test_run_shards.create!(shard_id: i.to_s, total_specs_count: 10, duration_seconds: 60.0) }
        4.times do |i|
          partial.test_run_shards.create!(shard_id: i.to_s, total_specs_count: 10,
                                          duration_seconds: (i < 2 ? 30.0 : nil))
        end

        series = repository.suite_size_trajectory(repository.latest_test_run)

        # Same shard count on both — which is every question `assembled_like?` is able to ask.
        expect(count_queries { expect(series.map(&:shard_count)).to eq([4, 4]) }).to eq(0)
        # And a different timing denominator, which is the one it cannot.
        expect(count_queries { expect(series.map(&:timed_shard_count)).to eq([4, 2]) }).to eq(0)
      end

      # The unsharded corpus reaches the timing seam too, and its answer there is a really-counted
      # `0` rather than a nil — `TestRun#preload_timed_shard_count` documents the `.to_i` for
      # exactly this. `SuiteTrajectory`'s guard is `0 == 0` on those rows, so a nil leaking through
      # would turn a no-op into a comparison against nothing.
      # @intent: { entity: "Repository", action: "prime a counted zero", behavior: "an unsharded run's timed_shard_count is a counted 0 rather than a nil so guards compare against a number", layer: "unit" }
      it "primes a really-counted zero for a run that recorded no shards" do
        repository = create_repository
        run(repository, "plain0")

        series = repository.suite_size_trajectory(repository.latest_test_run)

        expect(count_queries { expect(series.map(&:timed_shard_count)).to eq([0]) }).to eq(0)
      end

      # The shard count rides along as a correlated scalar subquery, which returns 0 for a run that
      # recorded no shard rows — so the entire unsharded corpus stays in its own history. The
      # `LEFT JOIN … GROUP BY` this was NOT written as would preserve them too; an INNER join would
      # silently delete every one of them from the chart. Named precisely because the construct is
      # the thing under test: `Repository#suite_size_trajectory` explains at length why the join was
      # rejected (it aggregates the whole branch before the LIMIT, so it cannot walk the ordering
      # index — ~12ms on a 40,000-run branch versus ~0.05ms), and a "simplification" toward it would
      # leave this example green while restoring the plan.
      # @intent: { entity: "Repository", action: "keep unsharded runs", behavior: "runs with no shard rows stay in the series rather than being dropped by the shard-count subquery", layer: "unit" }
      it "does not drop a run that recorded no shards at all" do
        repository = create_repository
        run(repository, "plain0", at: 2.days.ago)
        sharded = run(repository, "sharded", at: 1.day.ago)
        sharded.test_run_shards.create!(shard_id: "0", total_specs_count: 10)

        expect(repository.suite_size_trajectory(repository.latest_test_run).map(&:commit_sha))
          .to eq(%w[plain0 sharded])
      end
    end

    # Criterion: the panel adds ONE query. Asserted HERE rather than only through the page, for the
    # reason spec/requests/repository_suite_growth_spec.rb states about its own budget examples: a
    # render-versus-render difference has a control that walks the same code path, so an
    # implementation which inflated both sides equally would leave the difference intact. This
    # counts the method itself, where there is nothing else in the block to hide behind.
    describe "what it costs to ask" do
      # @intent: { entity: "Repository", action: "cost one query for the series", behavior: "loading the whole trajectory with shard counts costs exactly one query", layer: "unit" }
      it "is one query for the whole series, shard counts included" do
        repository = create_repository
        3.times { |i| run(repository, "sha#{i}", at: (3 - i).days.ago) }
        latest = repository.latest_test_run

        expect(count_queries { repository.suite_size_trajectory(latest) }).to eq(1)
      end

      # The N+1 that would otherwise ship green: `shard_count` is one `pick` per instance, so the
      # cost would be invisible until a repository's history became sharded — which is exactly the
      # history this panel exists to be careful about.
      # @intent: { entity: "Repository", action: "stay one query when sharded", behavior: "growing the history with sharded runs adds no queries and both primed counts read for free", layer: "unit" }
      it "stays one query as the history grows and its runs become sharded" do
        repository = create_repository
        3.times { |i| run(repository, "sha#{i}", at: (20 - i).days.ago) }
        early = repository.latest_test_run
        expect(count_queries { repository.suite_size_trajectory(early) }).to eq(1)

        10.times do |i|
          sharded = run(repository, "shard#{i}", at: (10 - i).days.ago)
          4.times { |s| sharded.test_run_shards.create!(shard_id: s.to_s, total_specs_count: 25) }
        end
        latest = repository.latest_test_run

        series = nil
        expect(count_queries { series = repository.suite_size_trajectory(latest) }).to eq(1)
        # ...and reading the primed counts afterwards asks nothing either, which is the half a bare
        # query count around the loader would miss.
        expect(count_queries { series.each(&:shard_count) }).to eq(0)
        # BOTH counts, and this is the assertion that pins "zero ADDED queries" for the timing
        # denominator specifically. `timed_shard_count` routes through the same per-instance `pick`
        # `shard_count` does, so a runtime guard that added the predicate without the second column
        # in the SELECT would leave the number above at 1 and turn this one into 10 — the N+1 that
        # ships green, since a fixture of one run cannot see it.
        expect(count_queries { series.each(&:timed_shard_count) }).to eq(0)
      end
    end
  end

  describe "#latest_test_run_on_branch" do
    # @intent: { entity: "Repository", action: "answer per branch", behavior: "latest_test_run_on_branch returns the newest run of that branch even when a newer run exists on another branch", layer: "unit" }
    it "answers with the newest run on that branch, not the newest run in the repository" do
      repository = create_repository
      run(repository, "trunk0", at: 2.days.ago)
      run(repository, "trunk1", at: 1.day.ago)
      run(repository, "featur", branch: "feature/x", at: 1.minute.ago)

      expect(repository.latest_test_run_on_branch("main").commit_sha).to eq("trunk1")
      expect(repository.latest_test_run.commit_sha).to eq("featur")
    end

    # The same ordering key every other reader of this history sorts by, tie-break included — so
    # "the newest run on main" names the same row here as it does on the Overview.
    # @intent: { entity: "Repository", action: "break a tie by id", behavior: "two same-instant runs on one branch resolve to the higher-id row", layer: "unit" }
    it "breaks a same-instant tie by id, the way the rest of this history is ordered" do
      repository = create_repository
      at = 1.hour.ago
      run(repository, "tied_a", at: at)
      run(repository, "tied_b", at: at)

      expect(repository.latest_test_run_on_branch("main").commit_sha).to eq("tied_b")
    end

    # @intent: { entity: "Repository", action: "ignore foreign branches", behavior: "another repository's branch of the same name never answers this query", layer: "unit" }
    it "ignores another repository's branch of the same name" do
      repository = create_repository
      other = create_repository(user: create_user(github_uid: "2002", github_handle: "hubot"),
                                github_full_name: "acme/ledger")
      run(other, "notmin")

      expect(repository.latest_test_run_on_branch("main")).to be_nil
    end

    # @intent: { entity: "Repository", action: "return nil for an unseen branch", behavior: "a branch with no runs yields nil rather than a fallback to any run", layer: "unit" }
    it "has no run for a branch it has never seen" do
      repository = create_repository
      run(repository, "trunk0")

      expect(repository.latest_test_run_on_branch("feature/deleted")).to be_nil
    end

    # A blank branch is not a branch, for the reason `previous_test_run_on_branch` states at length:
    # `WHERE branch IS NULL` would pool every anonymous run from every branch and every machine.
    # Answered without a query, so a caller that falls back pays nothing for the fallback.
    # @intent: { entity: "Repository", action: "refuse a blank branch", behavior: "nil and empty branch arguments return nil without issuing a query", layer: "unit" }
    it "refuses a blank branch outright, and asks the database nothing" do
      repository = create_repository
      repository.test_runs.create!(commit_sha: "anon00", branch: nil, total_specs_count: 100)

      expect(count_queries { expect(repository.latest_test_run_on_branch(nil)).to be_nil }).to eq(0)
      expect(count_queries { expect(repository.latest_test_run_on_branch("")).to be_nil }).to eq(0)
    end
  end

  describe "#latest_test_run_for_commit" do
    # @intent: { entity: "Repository", action: "answer per commit", behavior: "latest_test_run_for_commit returns the run on the asked-for sha rather than the repository's newest run", layer: "unit" }
    it "answers with the run on that sha, not the newest run in the repository" do
      repository = create_repository
      run(repository, "older0", at: 2.days.ago)
      run(repository, "middle", at: 1.day.ago)
      run(repository, "newest", at: 1.minute.ago)

      expect(repository.latest_test_run_for_commit("older0").commit_sha).to eq("older0")
      expect(repository.latest_test_run.commit_sha).to eq("newest")
    end

    # A sha is NOT unique in `test_runs` — the only unique index is
    # `(repository_id, ci_run_id) WHERE ci_run_id IS NOT NULL` — so a CI re-run of one commit is a
    # second row and "the run for this sha" has more than one answer. The NEWEST is the answer, on
    # the ordering every other reader of this history sorts by.
    # @intent: { entity: "Repository", action: "answer the newest rerun", behavior: "several runs on one sha resolve to the newest one", layer: "unit" }
    it "answers with the newest of several runs on one sha" do
      repository = create_repository
      run(repository, "rerun0", at: 2.days.ago, total: 10)
      run(repository, "rerun0", at: 1.minute.ago, total: 20)

      expect(repository.latest_test_run_for_commit("rerun0").total_specs_count).to eq(20)
    end

    # The same tie-break the two siblings use, and the half a `created_at`-only ordering would leave
    # to the database's discretion: two runs of one sha ingested in the same instant are exactly what
    # a re-run under a parallel CI matrix produces.
    # @intent: { entity: "Repository", action: "break a tie by id", behavior: "two same-instant runs of one sha resolve to the higher-id row", layer: "unit" }
    it "breaks a same-instant tie by id, the way the rest of this history is ordered" do
      repository = create_repository
      at = 1.hour.ago
      first = run(repository, "tied00", at: at, total: 10)
      second = run(repository, "tied00", at: at, total: 20)

      expect(second.id).to be > first.id
      expect(repository.latest_test_run_for_commit("tied00").total_specs_count).to eq(20)
    end

    # @intent: { entity: "Repository", action: "ignore foreign runs", behavior: "another repository's run on the same sha never answers this query", layer: "unit" }
    it "ignores another repository's run on the same sha" do
      repository = create_repository
      other = create_repository(user: create_user(github_uid: "2003", github_handle: "octo"),
                                github_full_name: "acme/ledger")
      run(other, "shared")

      expect(repository.latest_test_run_for_commit("shared")).to be_nil
    end

    # An unrecognised sha is an ordinary thing for a reader to arrive with — a stale bookmark, a
    # pruned run, a commit whose CI never reported — and it is the caller's job to fall back, which
    # `RepositoryOverview#latest_test_run` does while disclosing it on `run_anchor`.
    # @intent: { entity: "Repository", action: "return nil for an unseen sha", behavior: "an unrecognised sha yields nil so the caller can fall back", layer: "unit" }
    it "has no run for a sha it has never seen" do
      repository = create_repository
      run(repository, "trunk0")

      expect(repository.latest_test_run_for_commit("deadbe")).to be_nil
    end

    # A blank sha is not a sha. `commit_sha` is NOT NULL and `TestRun` validates its presence, so
    # `WHERE commit_sha = ''` is a guaranteed-empty read — answered without a query at all, so a
    # caller holding an empty `?commit_sha=` pays nothing for the fallback.
    # @intent: { entity: "Repository", action: "refuse a blank sha", behavior: "nil and empty sha arguments return nil without issuing a query", layer: "unit" }
    it "refuses a blank sha outright, and asks the database nothing" do
      repository = create_repository
      run(repository, "trunk0")

      expect(count_queries { expect(repository.latest_test_run_for_commit(nil)).to be_nil }).to eq(0)
      expect(count_queries { expect(repository.latest_test_run_for_commit("")).to be_nil }).to eq(0)
    end
  end

  describe "#branch_histories" do
    # @intent: { entity: "Repository", action: "list branches with counts", behavior: "branch_histories names every branch that has runs with how many runs each holds", layer: "unit" }
    it "names every branch that has runs, with how many each has" do
      repository = create_repository
      run(repository, "trunk0", at: 3.days.ago)
      run(repository, "trunk1", at: 2.days.ago)
      run(repository, "featur", branch: "feature/x", at: 1.day.ago)

      expect(repository.branch_histories.map { |branch| [branch.name, branch.run_count] })
        .to eq([["main", 2], ["feature/x", 1]])
    end

    # Most history first, so a caller showing only the head of the list shows the branch a reader is
    # most likely looking for. Alphabetical would put `main` behind a dozen `feature/*` branches and
    # a truncated list would be a list with the trunk missing.
    # @intent: { entity: "Repository", action: "order by history size", behavior: "branches are listed most history first rather than alphabetically so a truncated list keeps the trunk", layer: "unit" }
    it "orders by how much history each branch holds" do
      repository = create_repository
      run(repository, "sideaa", branch: "aaa-first-alphabetically", at: 1.minute.ago)
      3.times { |i| run(repository, "trunk#{i}", at: (5 - i).days.ago) }
      2.times { |i| run(repository, "relea#{i}", branch: "release", at: (3 - i).days.ago) }

      expect(repository.branch_histories.map(&:name)).to eq(%w[main release aaa-first-alphabetically])
    end

    # Ties go to the branch pushed to most recently — two idle branches with one run each are not
    # equally interesting, and the order has to be stable either way.
    # @intent: { entity: "Repository", action: "break a tie on recency", behavior: "branches with equal run counts order by most recently pushed to", layer: "unit" }
    it "breaks a tie on how recently the branch was pushed to" do
      repository = create_repository
      run(repository, "stale0", branch: "feature/stale", at: 10.days.ago)
      run(repository, "fresh0", branch: "feature/fresh", at: 1.minute.ago)

      expect(repository.branch_histories.map(&:name)).to eq(["feature/fresh", "feature/stale"])
    end

    # An anonymous run names no branch, so there is no branch here to offer. Pooling them under
    # `branch IS NULL` is the failure the panel's "No branch to plot a history on" state exists to
    # refuse — and a selector offering that pool would be a way to ask for it.
    # @intent: { entity: "Repository", action: "offer nothing for anonymous runs", behavior: "runs that named no branch never appear as a selectable branch", layer: "unit" }
    it "offers nothing for the runs that named no branch" do
      repository = create_repository
      repository.test_runs.create!(commit_sha: "anon00", branch: nil, total_specs_count: 100)
      repository.test_runs.create!(commit_sha: "anon01", branch: nil, total_specs_count: 100)

      expect(repository.branch_histories).to eq([])
    end

    # @intent: { entity: "Repository", action: "ignore foreign branches", behavior: "another repository's branches never enter this repository's list", layer: "unit" }
    it "ignores another repository's branches" do
      repository = create_repository
      other = create_repository(user: create_user(github_uid: "2002", github_handle: "hubot"),
                                github_full_name: "acme/ledger")
      run(other, "notmin", branch: "not-mine")
      run(repository, "mine00")

      expect(repository.branch_histories.map(&:name)).to eq(["main"])
    end

    # The count STOPS at the trajectory window rather than reaching the end of the history: past
    # that point it answers no question this panel asks, and counting it is the O(history) scan the
    # whole method exists to avoid. `capped?` carries the fact that it stopped, so a caller words it
    # "30+" instead of publishing the figure the query happened to stop at.
    # @intent: { entity: "Repository", action: "cap the count with disclosure", behavior: "a branch longer than the trajectory window reports the window size and is marked capped while a short branch is not", layer: "unit" }
    it "caps the count at the trajectory window and says that it did" do
      repository = create_repository
      (Repository::TRAJECTORY_LIMIT + 5).times { |i| run(repository, "sha#{i}", at: (60 - i).days.ago) }
      run(repository, "featur", branch: "feature/x", at: 1.minute.ago)

      histories = repository.branch_histories.index_by(&:name)

      expect(histories["main"].run_count).to eq(Repository::TRAJECTORY_LIMIT)
      expect(histories["main"]).to be_capped
      expect(histories["feature/x"].run_count).to eq(1)
      expect(histories["feature/x"]).not_to be_capped
    end

    # Exactly at the window is a count that finished, not one that stopped — the off-by-one that
    # would have every trunk on the platform wearing a "30+" it never earned.
    # @intent: { entity: "Repository", action: "spare an exact-window history", behavior: "a history that ends exactly at the window reports the full count without the capped flag", layer: "unit" }
    it "does not call a history that ends exactly at the window capped" do
      repository = create_repository
      Repository::TRAJECTORY_LIMIT.times { |i| run(repository, "sha#{i}", at: (60 - i).days.ago) }

      expect(repository.branch_histories.first.run_count).to eq(Repository::TRAJECTORY_LIMIT)
      expect(repository.branch_histories.first).not_to be_capped
    end

    # @intent: { entity: "Repository", action: "honour caller bounds", behavior: "an explicit runs bound caps each count and a branches bound keeps the alphabetical survivors the walk names", layer: "unit" }
    it "honours a caller's own bounds" do
      repository = create_repository
      5.times { |i| run(repository, "trunk#{i}", at: (10 - i).days.ago) }
      run(repository, "featur", branch: "feature/x", at: 1.minute.ago)

      expect(repository.branch_histories(runs: 2).first.run_count).to eq(2)
      # WHICH branch survives the bound, not merely how many do. The walk is ALPHABETICAL, so the
      # survivor here is `feature/x` and not the trunk with five times its history — and a size-only
      # assertion cannot tell those apart, which is the whole difference the ordering is about.
      expect(repository.branch_histories(branches: 1).map(&:name)).to eq(["feature/x"])
    end

    # The reason the walk's bound sits two orders of magnitude above what any list displays. The
    # walk asks the index for the next branch BY NAME, so a bound near the display size hands the
    # history sort an alphabetical prefix — and on this shape, which is the one the whole feature
    # was written for, `main` sorts behind every `feature/*` and is not in it. The panel would then
    # offer eight unrelated one-run branches on the page whose entire reason for existing is that
    # `main` holds the history.
    # @intent: { entity: "Repository", action: "reach alphabetically late branches", behavior: "a branch sorting behind dozens of feature branches still heads the list because the walk is bounded far above any display size", layer: "unit" }
    it "reaches a branch that sorts alphabetically behind far more branches than a list would show" do
      repository = create_repository
      60.times { |i| run(repository, "side#{i}", branch: "feature/#{i.to_s.rjust(3, "0")}", at: (40 - i).days.ago) }
      5.times { |i| run(repository, "trunk#{i}", at: (10 - i).days.ago) }

      histories = repository.branch_histories

      expect(histories.size).to eq(61)
      expect(histories.first).to have_attributes(name: "main", run_count: 5)
    end

    # Past that bound the cut IS alphabetical, so the one branch a caller cannot afford to lose is
    # named rather than hoped for. The page pins the branch it is DRAWING: a selector rendered
    # without the option it is currently on has lost the reader it was rendered for.
    # @intent: { entity: "Repository", action: "offer a pinned branch", behavior: "a pinned branch the walk stopped before is included in the list with its run count", layer: "unit" }
    it "offers a pinned branch the walk stopped before reaching" do
      repository = create_repository
      3.times { |i| run(repository, "side#{i}", branch: "feature/#{i}", at: (9 - i).days.ago) }
      run(repository, "trunk0", at: 1.day.ago)

      expect(repository.branch_histories(branches: 2).map(&:name)).not_to include("main")
      expect(repository.branch_histories(branches: 2, pinned: ["main"]))
        .to include(have_attributes(name: "main", run_count: 1))
    end

    # A pin keeps a branch in the list; it is never a way to put one there. An unrecognised
    # `?branch=` reaches this as a pin, and a list of the branches that HAVE runs must not answer it
    # with one that has none — that would be a selectable choice leading to an empty chart.
    # @intent: { entity: "Repository", action: "refuse invented pins", behavior: "a pinned name with no runs never appears as a selectable branch", layer: "unit" }
    it "does not invent a pinned branch that has no runs" do
      repository = create_repository
      run(repository, "trunk0")

      expect(repository.branch_histories(pinned: ["feature/gone", nil]).map(&:name)).to eq(["main"])
    end

    # @intent: { entity: "Repository", action: "suppress pin duplicates", behavior: "a branch the walk found anyway is not offered a second time when also pinned", layer: "unit" }
    it "does not offer a pinned branch the walk found anyway twice" do
      repository = create_repository
      run(repository, "trunk0", at: 2.days.ago)
      run(repository, "trunk1", at: 1.day.ago)

      expect(repository.branch_histories(pinned: %w[main main]).map { |b| [b.name, b.run_count] })
        .to eq([["main", 2]])
    end

    # @intent: { entity: "Repository", action: "answer nothing when never ingested", behavior: "a repository with no runs yields an empty branch list", layer: "unit" }
    it "has nothing to offer a repository CI has never reported to" do
      expect(create_repository.branch_histories).to eq([])
    end

    # == The whole point of the query's shape
    #
    # One query, and one that walks the branch index rather than reading the history: a
    # `SELECT DISTINCT branch` visits every row of a 40,000-run repository, which is the same
    # O(history) scan `#suite_size_trajectory` documents for refusing one panel higher up. Counted
    # here rather than only through the page, for the reason the trajectory's own budget block
    # gives: a render-versus-render difference has a control walking the same code path.
    #
    # The cost is asserted as UNCHANGED across two axes that pull in different directions — more
    # runs per branch (which the capped count must not follow) and more branches (which the walk
    # must not turn into a query each).
    describe "what it costs to ask" do
      # @intent: { entity: "Repository", action: "cost one query", behavior: "building the branch list costs one query regardless of run count or branch count and pins are answered inside the same query", layer: "unit" }
      it "is one query, whatever the history behind it" do
        repository = create_repository
        3.times { |i| run(repository, "sha#{i}", at: (5 - i).days.ago) }

        expect(count_queries { repository.branch_histories }).to eq(1)

        60.times { |i| run(repository, "more#{i}", at: (100 - i).days.ago) }
        10.times { |i| run(repository, "side#{i}", branch: "feature/#{i}", at: 1.day.ago) }

        histories = nil
        expect(count_queries { histories = repository.branch_histories }).to eq(1)
        expect(histories.size).to eq(11)
        expect(histories.first.run_count).to eq(Repository::TRAJECTORY_LIMIT)

        # A pinned branch is a second arm of the SAME query, never a lookup of its own — the page
        # pins on every render, so a pin that cost a query would be a query added to every render.
        expect(count_queries { repository.branch_histories(pinned: ["main", "feature/3"]) }).to eq(1)
      end
    end
  end

  # @intent: { entity: "Repository", action: "destroy dependents", behavior: "destroying a repository removes its api keys, test runs and spec intents with it", layer: "unit" }
  it "takes its api keys, runs and intents with it when destroyed" do
    repository = create_repository
    repository.api_keys.create!
    create_spec_intent(repository: repository)

    expect { repository.destroy! }.to change(ApiKey, :count).by(-1).and change(SpecIntent, :count).by(-1)
  end
end
