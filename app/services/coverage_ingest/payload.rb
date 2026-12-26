# frozen_string_literal: true

module CoverageIngest
  # One `POST /api/v1/coverage` request body, validated in one layer: everything the endpoint
  # needs to store the report is checked here, and every failure is collected rather than
  # raised on the first one, with each message naming the offending location
  # (`commit_sha`, `coverage["app/models/user.rb"].lines[3]`), so a client fixing a malformed
  # report sees the whole list at once. Modelled on `Ingest::Payload` and following its
  # discipline deliberately — the NUL walk, the collected-errors contract, the indexed-string
  # byte cap — while validating a different contract: per-SOURCE-file coverage of an
  # already-ingested run, not per-test observations.
  #
  # == The shape this accepts, and the one it does not
  #
  # Verified against SimpleCov's own sources (SPGD-2152), which produce MORE THAN ONE JSON
  # shape for "coverage":
  #
  #   * `coverage.json` as written by the JSON formatters — SimpleCov's built-in
  #     `coverage-v1.4` output and the codeclimate-community
  #     `simplecov_json_formatter` — keys a `coverage` map by source path, and each file is
  #     `{lines: [null|<int hit count>…], branches: [{type:, start_line:, end_line:, coverage:
  #     <int hit count>…}]}`. THIS is the accepted form: per-file `lines` is an array of
  #     null-or-non-negative integers, and `branches` is an ARRAY of objects each carrying an
  #     integer `coverage` (the other keys — `type`, `start_line`, `end_line`, `inline`,
  #     `report_line` — are the formatter's own description of the branch and are ignored
  #     here, because the platform stores derived counts, not per-branch detail).
  #   * `.resultset.json` — SimpleCov's internal result store — carries the RAW merge
  #     structure instead: per file `{lines: [...], branches: {<stringified condition tuple> =>
  #     {<stringified arm tuple> => <int>}}}`. The `branches` value is an OBJECT keyed by
  #     merge-internal strings, not an array of hashes, and this validator refuses it by name
  #     (`branches must be an array when present`), which is the intended answer: the two
  #     forms differ, the formatter form is the one accepted, and a client that pipes its
  #     `.resultset.json` here is told so rather than half-understood.
  #
  # One consequence of the accepted form that a verbatim pipe WILL meet, stated rather than
  # glossed: SimpleCov's formatters write the STRING `"ignored"` for a line excluded by
  # `# simplecov:disable`-style markers. `"ignored"` is not in this contract (`lines` entries
  # are null or an integer) and such a line is refused at its index, with the offending value
  # quoted. The client-side remedy is to map skipped lines to `null` before POSTing — they
  # are not relevant lines in this platform's model (`lines_relevant` counts non-null entries),
  # so the mapping is lossless. Widening the contract to accept `"ignored"` is a deliberate
  # change for a deliberate slice, not something this validator grows quietly.
  #
  # What the accepted form can never carry, stated as the finding it is: a NULL `branches`
  # value. Both formatters named above omit the key entirely for a file with no branch data
  # (`SimpleCov::Formatter::JSONFormatter#call` merges the branch section only under
  # `SimpleCov.branch_coverage?`; `SimpleCovJSONFormatter::SourceFileFormatter#format` branches
  # on the same predicate), so `"branches": null` on the wire is a hand-rolled serialisation
  # bug and is REFUSED with a named message — not read as the absence that a bare `null` in
  # Ruby or JavaScript is so easy to serialise by accident. Key-absent stays the one way to
  # say "no branch data", and it stores NULL columns (never 0).
  #
  # A report with zero files (`coverage: {}`) is valid: an honest empty report stores the
  # header and no file rows.
  class Payload
    # The most files one report may carry. A bound rather than a guess: the per-file loop, the
    # collected error list and the insert are all linear in it, and a CI that filters nothing
    # can still hand over a very large application's whole source tree. 10,000 files is larger
    # than any real Rails application's measured tree and far below anything that could
    # threaten the 64 MiB request cap (`lib/middleware/gzip_request_body.rb`) or a single
    # request's work budget. A report above the cap is refused once, naming the cap.
    MAX_FILES = 10_000

    # The character Postgres refuses to store, and the six-character text a refusal renders it
    # as — `Ingest::Payload`'s constants referenced rather than copied, so the two validators
    # cannot drift on what a NUL refusal says or looks like.
    NUL = Ingest::Payload::NUL
    NUL_AS_TEXT = Ingest::Payload::NUL_AS_TEXT

    # The longest a btree-indexed client string may be, in BYTES — the same cap
    # `Ingest::Payload` applies to its indexed envelope and per-spec strings, referenced from
    # there for the same reason the NUL constants are. Both strings this endpoint stores are
    # capped by it: `commit_sha` (the report header's claim, already capped at its true
    # destination — the run lookup runs against `test_runs`, whose `commit_sha` ingest capped),
    # and `source_path`, which sits in the unique `(coverage_report_id, source_path)` index
    # the migration creates for the first rollup reader.
    MAX_INDEXED_STRING_BYTES = Ingest::Payload::MAX_INDEXED_STRING_BYTES

    attr_reader :errors

    def initialize(body)
      @body = body
      @files = []
      @errors = []
      validate
    end

    def valid? = @errors.empty?

    # The commit the report claims, stripped exactly as `Ingest::Payload` strips the run's —
    # the same normalization its destination (`test_runs.commit_sha`) was stored with, so the
    # run lookup matches what ingest stored.
    def commit_sha = @body["commit_sha"].to_s.strip

    # The client's CI-provider id for the build, when it named one. Present means the report
    # attaches to that `[repository, ci_run_id]` run specifically; absent means the newest run
    # of this repository at the claimed commit. `CoverageIngest::RunResolver` owns the lookup and
    # the never-fabricate rule; this class only carries the field.
    def ci_run_id = @body["ci_run_id"].presence

    # Every file the client reported, as derived counts — one entry per source path, in the
    # order the client sent them, each `{source_path:, lines_relevant:, lines_covered:,
    # branches_total:, branches_covered:}`. Only meaningful once `valid?`, which guarantees
    # every integer here is a real count and every `branches_*` nil is the
    # no-branches-reported case rather than a parse failure.
    def files = @files

    private

    def validate
      return @errors << "the request body must be a JSON object" unless object_body?

      validate_no_nul_characters
      return if @errors.any?

      validate_commit_sha
      validate_ci_run_id
      validate_coverage
    end

    # Rails parses a non-object JSON body (an array, a bare string) into `{"_json" => …}`
    # rather than failing — `Ingest::Payload`'s guard, for the same reason.
    def object_body? = @body.is_a?(Hash) && !@body.key?("_json")

    # A NUL anywhere in the body is refused, because Postgres cannot hold one — in `text`
    # columns at the adapter and inside `jsonb` at the server. The machinery is
    # `Ingest::Payload`'s, carried over rather than reinvented: one walk over the whole parsed
    # body instead of a rule per field, errors collected one per offending location, hash keys
    # treated as client text, and every NUL inside a message rendered as the literal six
    # characters `NUL_AS_TEXT` so the message itself stays storable and sendable.
    #
    # The remaining validators are skipped once this one fires, for the same reason the
    # ingest validator gives: every later message quotes client text (paths, offending
    # values), and quoting beside a NUL cannot be trusted to survive.
    def validate_no_nul_characters
      refuse_nuls(@body)
    end

    def refuse_nuls(node, path = nil)
      case node
      when Hash
        node.each do |key, value|
          child_path = path_segment(path, key)
          flag_nul_in(key, child_path) if key.is_a?(String)
          refuse_nuls(value, child_path)
        end
      when Array
        node.each_with_index { |value, index| refuse_nuls(value, "#{path}[#{index}]") }
      when String
        flag_nul_in(node, path)
      end
    end

    def flag_nul_in(text, path)
      return unless text.include?(NUL)

      @errors << "#{path}: must not contain a NUL character (#{NUL_AS_TEXT}), " \
                 "which Postgres text and jsonb columns cannot store"
    end

    def path_segment(parent, key)
      return "#{parent}[#{key}]" if key.is_a?(Integer)

      key = nul_safe(key.to_s)
      parent ? "#{parent}.#{key}" : key
    end

    def nul_safe(text)
      text.gsub(NUL, NUL_AS_TEXT)
    end

    # Required, non-empty after stripping, and within the indexed-string byte cap — presence
    # and wording are the ingest envelope's (`test_runs.commit_sha` sits in a btree index the
    # cap exists for, and a longer sha can never match an ingested run, so refusing it at the
    # field names the real problem where a run-not-found would only point at it), and the cap
    # is `MAX_INDEXED_STRING_BYTES`, the same bound every other indexed client string in the
    # family answers to.
    def validate_commit_sha
      value = @body["commit_sha"]
      unless value.is_a?(String) && value.strip.present?
        return @errors << "commit_sha is required and must be a non-empty string"
      end

      return if value.bytesize <= MAX_INDEXED_STRING_BYTES

      @errors << "commit_sha must be at most #{MAX_INDEXED_STRING_BYTES} bytes (got #{value.bytesize})"
    end

    # Optional, and must be a String when present — the same rule the ingest envelope states
    # for the same field, including the refusal of a JSON number: a client keying builds on
    # `12345` while another keyed the same build on `"12345"` is precisely the split this
    # field exists to prevent, so one type is stated up front.
    def validate_ci_run_id
      value = @body["ci_run_id"]
      return if value.nil? || value.is_a?(String)

      @errors << "ci_run_id must be a string when present"
    end

    # The report body proper: `{ "<repo-relative path>": {lines, branches?} }`. Validated
    # entry by entry, everything collected, and each ENTRY contributes to {#files} only when
    # that entry itself validated — a malformed file is refused without contributing
    # unverified counts, while the rest of the report is still accepted if the client fixes
    # only what is broken.
    def validate_coverage
      coverage = @body["coverage"]
      unless coverage.is_a?(Hash)
        return @errors << "coverage is required and must be an object mapping repo-relative " \
                          "source file paths to per-file coverage"
      end

      if coverage.size > MAX_FILES
        @errors << "coverage names #{coverage.size} files, above the maximum of #{MAX_FILES}"
      end

      seen = {}

      coverage.each do |raw_path, content|
        path = validate_source_path(raw_path)
        next if path.nil?

        first = seen[path]
        if first
          @errors << "coverage[#{nul_safe(raw_path)}] and coverage[#{nul_safe(first)}] " \
                     "normalise to the same source path (#{nul_safe(path)}): send each file once"
          next
        end

        counts = validate_file(raw_path, content, path)
        unless counts.nil?
          seen[path] = raw_path
          @files << counts
        end
      end
    end

    # Records one refusal message and returns nil — THE ONLY way a validator helper in this
    # class may express "malformed". A bare nil from a helper is reserved for ABSENT data,
    # and the two meanings once shared a return path: a `"branches": null` entry returned
    # nil without recording anything, its whole file vanished from the report, and the
    # endpoint still answered 202 (SPGD-2152 audit). Routing every refusal through this
    # helper keeps the meanings mechanically apart — a nil that names no recorded error
    # cannot be written, because every nil a helper hands back flows through here first.
    def refuse(message)
      @errors << message
      nil
    end

    # One source path, validated and normalised. The normalisation is deliberately shallow —
    # collapse empty segments (`//`), drop `.` segments, drop a trailing slash — because the
    # ONLY thing it is for is making duplicates recognisable: two raw spellings of one path
    # (`"app/models/user.rb"` and `"./app/models/user.rb"`) would otherwise store two rows for
    # one file, and every rollup that counts by path would count it twice. The path is stored
    # NORMALISED, so a normalising client and a verbatim client converge on one row.
    # `..` segments are refused outright rather than resolved: a path that escapes upward is
    # not a repo-relative path under any reading, and silently resolving `a/../b` to `b` would
    # accept something the client did not mean.
    #
    # @return [String, nil] the normalised path, or nil when the entry is unusable (the error
    #   has already been recorded — every nil from a validator flows through {#refuse}).
    def validate_source_path(raw_path)
      return flag_at(raw_path, "must be a non-empty string path") unless raw_path.is_a?(String) && raw_path.present?

      safe_path = nul_safe(raw_path)
      if raw_path.start_with?("/")
        return refuse("coverage[#{safe_path}]: must be a repo-relative path, not an absolute one")
      end

      if raw_path.split("/").include?("..")
        return refuse("coverage[#{safe_path}]: must not contain a `..` segment")
      end

      path = raw_path.split("/").reject { |segment| segment.empty? || segment == "." }.join("/")
      if path.empty?
        return refuse("coverage[#{safe_path}]: must name a source file")
      end

      if path.bytesize > MAX_INDEXED_STRING_BYTES
        return refuse("coverage[#{safe_path}]: path must be at most #{MAX_INDEXED_STRING_BYTES} bytes " \
                      "(got #{path.bytesize})")
      end

      path
    end

    # One file's counts, or nil when the file is malformed. A nil from here ALWAYS has an
    # error recorded behind it (every nil the helpers return flows through {#refuse}), so
    # the caller can skip an entry on nil without a second check. The `branches` key's
    # ABSENCE is decided HERE, before the branch validator runs, so "no branches key" and
    # "branches value refused" stay two different answers: absence reaches the branch
    # validator never, and null is refused, not read as absence.
    # @return [Hash, nil]
    def validate_file(raw_path, content, path)
      return flag_at(raw_path, "must be an object with a `lines` array") unless content.is_a?(Hash)

      lines = validate_lines(content["lines"], raw_path)
      return nil if lines.nil?

      branch_coverages = nil
      if content.key?("branches")
        branch_coverages = validate_branches(content["branches"], raw_path)
        return nil if branch_coverages.nil?
      end

      {
        source_path: path,
        lines_relevant: lines.count { |entry| !entry.nil? },
        lines_covered: lines.count { |entry| entry.is_a?(Integer) && entry.positive? },
        branches_total: branch_coverages&.size,
        branches_covered: branch_coverages&.count { |coverage| coverage.positive? }
      }
    end

    # @return [Array, nil] the entries themselves (nil entries included — the caller counts
    #   them), or nil when `lines` is missing or malformed.
    #
    # One error per FILE rather than one per offending ENTRY: a `lines` array runs to
    # thousands of entries and a wrong shape there is systemic (the formatter emitted one
    # type, the client's mapping mangled one kind of value), so the first offender names the
    # index and the exact value and the client fixes the class of problem, not N instances of
    # it. Everything ACROSS files is still collected — each malformed file contributes its own
    # named error, and the rest of the report validates on.
    #
    # One munging caveat stated rather than discovered: a JSON body's arrays pass through
    # Rails' `deep_munge`, which strips null entries before the validator sees them
    # (`[null, null, 1, "x"]` arrives as `[1, "x"]`), so an index in these messages names
    # the COMPACTED position, not the one the client sent. The counts are unaffected — a
    # null entry was never a counted line — and the same munging is why a `branches` array
    # whose only entries were nulls arrives as an empty array and stores measured zeros.
    def validate_lines(lines, raw_path)
      unless lines.is_a?(Array)
        return refuse("coverage[#{nul_safe(raw_path)}]: lines is required and must be an array " \
                      "of null or non-negative integer hit counts")
      end

      lines.each_with_index do |entry, i|
        next if entry.nil? || (entry.is_a?(Integer) && entry >= 0)

        return refuse("coverage[#{nul_safe(raw_path)}].lines[#{i}]: must be null or a non-negative " \
                      "integer hit count (got #{entry.inspect})")
      end

      lines
    end

    # `branches` is optional — absent means the file reported no branch data, and the stored
    # branch columns stay NULL (never 0); the caller decides absence via `content.key?` and
    # only calls this when the key is present. Present, it must be the formatter form: an
    # array of objects each carrying a non-negative integer `coverage`. An OBJECT here is the
    # .resultset.json shape rather than a stray typo, and the refusal says which form is
    # accepted, so a client piping the wrong SimpleCov artefact learns the rule and not just
    # the error.
    #
    # `"branches": null` is REFUSED rather than read as absent, deliberately: neither
    # SimpleCov formatter that emits the accepted form ever writes a null there — both omit
    # the key entirely when branch coverage is disabled (verified against SimpleCov 1.4's
    # built-in `SimpleCov::Formatter::JSONFormatter` and `simplecov_json_formatter` 0.1.4,
    # SPGD-2152) — so a null is a hand-rolled serialisation bug, not a form the wire can
    # legitimately carry, and the honest answers are a named refusal here and key-absence
    # meaning NULL columns. Reading null as absent would let a client whose serialiser
    # dropped real branch data lose it silently behind a 202 — the defect class
    # {#refuse} exists to make unwritable.
    #
    # @return [Array<Integer>, nil] each branch's `coverage` hit count, or nil when malformed
    #   (with the error recorded — see {#refuse}).
    def validate_branches(branches, raw_path)
      unless branches.is_a?(Array)
        message =
          if branches.nil?
            "coverage[#{nul_safe(raw_path)}]: branches must be an array when present " \
            "(got null) — omit the key entirely to report a file with no branch data"
          else
            "coverage[#{nul_safe(raw_path)}]: branches must be an array of objects each " \
            "carrying a `coverage` integer when present (got a " \
            "#{branches.class.name.downcase} — this endpoint accepts the coverage " \
            "formatter's form, not SimpleCov's raw .resultset.json form)"
          end
        return refuse(message)
      end

      coverages = branches.map.with_index do |branch, i|
        unless branch.is_a?(Hash)
          return refuse("coverage[#{nul_safe(raw_path)}].branches[#{i}]: must be an object")
        end

        coverage = branch["coverage"]
        next coverage if coverage.is_a?(Integer) && coverage >= 0

        return refuse("coverage[#{nul_safe(raw_path)}].branches[#{i}]: coverage is required and must be " \
                      "a non-negative integer hit count (got #{coverage.inspect})")
      end

      coverages
    end

    # Names the offending entry when the path itself is unusable — there is no path to quote,
    # so the entry's position stands in. Kept beside the path-bearing labels so every error
    # on one file shares a prefix a client can group by. Returns nil like every refusal
    # ({#refuse}), never the errors array — a truthy return here would flow onward as a
    # "validated path".
    def flag_at(raw_path, message)
      label = raw_path.is_a?(String) ? "coverage[#{nul_safe(raw_path)}]" : "coverage"
      refuse("#{label}: #{message}")
    end
  end
end
