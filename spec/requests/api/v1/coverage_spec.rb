# frozen_string_literal: true

require "rails_helper"

# SPGD-2152 — the CI-produced coverage ingest, slice 1: `POST /api/v1/coverage` (and its
# `sga_` sibling at `POST /api/v1/repositories/:repository_id/coverage`).
#
# The endpoint accepts a line/branch coverage report for an ALREADY-INGESTED run, validates it
# loudly (`CoverageIngest::Payload`), stores per-SOURCE-file derived counts (`coverage_reports`
# / `coverage_file_totals`), and replaces a run's previous report on redelivery. What it never
# does is fabricate: a report whose run cannot be found is refused, and no `TestRun` is ever
# created from a coverage upload.
#
# A note on the fixture shape, because it is the point of the contract: the per-file body is
# the coverage FORMATTER form (verified against SimpleCov's own sources for this ticket) —
# `lines` is an array of null-or-integer hit counts and `branches` an array of objects each
# carrying an integer `coverage`. SimpleCov's raw `.resultset.json` carries a different shape
# (per-file `branches` is an object keyed by merge-internal strings) and is refused by name.
RSpec.describe "POST /api/v1/coverage", type: :request do
  let(:repository) { create_repository }
  let(:api_key) { repository.api_keys.create! }

  # A run the report can attach to — ingested the ordinary way, through the ingest endpoint's
  # model path. `ci_run_id` is present so the ci_run_id resolution has its own examples.
  let!(:test_run) do
    create_test_run(repository: repository, commit_sha: "feedfacecafebabe", ci_run_id: "ci-build-77",
                    total_specs_count: 12, annotated_specs_count: 4)
  end

  def upload_coverage(body, key: api_key, headers: {}, path: "/api/v1/coverage")
    post path,
         params: body.is_a?(String) ? body : body.to_json,
         headers: { "Content-Type" => "application/json" }
           .merge(key ? bearer(key.raw_token) : {})
           .merge(headers)
  end

  # The wire shape this endpoint accepts, one file per argument, modelled on what a SimpleCov
  # JSON formatter emits (paths already repo-relative, as a CI pipeline strips them).
  def coverage_report(commit_sha: "feedfacecafebabe", ci_run_id: nil, files: {}, **_)
    { commit_sha: commit_sha, coverage: files }.tap do |body|
      body[:ci_run_id] = ci_run_id unless ci_run_id.nil?
    end
  end

  def file(lines:, branches: nil)
    { "lines" => lines, "branches" => branches }.compact
  end

  # The fixture the acceptance criteria name: a null line (not relevant), a zero-hit line
  # (relevant, not covered), a covered line, and one branch entry covered once of twice.
  def fixture_files
    {
      "app/models/user.rb" => file(lines: [nil, 1, 0, 3, nil],
                                   branches: [{ "type" => "if", "start_line" => 4, "end_line" => 6,
                                                "coverage" => 1 },
                                              { "type" => "else", "start_line" => 5, "end_line" => 7,
                                                "coverage" => 0 }])
    }
  end

  describe "a well-formed report" do
    # @intent: { entity: "POST /api/v1/coverage", action: "accept a well-formed report", behavior: "a structurally valid coverage report from a repository key is acknowledged with 202 Accepted and the stored counts", layer: "request" }
    it "accepts it with 202 and the stored counts" do
      upload_coverage(coverage_report(files: fixture_files))

      expect(response).to have_http_status(:accepted)
      expect(response.parsed_body).to eq(
        "test_run_id" => test_run.id,
        "coverage_report_id" => CoverageReport.last.id,
        "repository" => repository.github_full_name,
        "files" => 1,
        "lines_relevant" => 3,
        "lines_covered" => 2,
        "branches_total" => 2,
        "branches_covered" => 1
      )
    end

    # @intent: { entity: "CoverageReport", action: "store derived counts", behavior: "one report stores a header row naming the ingested run plus one file row whose counts are derived from the lines array (non-null entries are relevant, positive entries are covered)", layer: "request" }
    it "stores the header naming the run and one row per source file with derived counts" do
      expect { upload_coverage(coverage_report(files: fixture_files)) }
        .to change(CoverageReport, :count).by(1)
        .and change(CoverageFileTotal, :count).by(1)

      report = CoverageReport.last
      expect(report.test_run).to eq(test_run)
      expect(report.repository).to eq(repository)
      expect(report.commit_sha).to eq("feedfacecafebabe")
      expect(report.received_at).to be_present

      row = report.coverage_file_totals.sole
      expect(row.source_path).to eq("app/models/user.rb")
      # The three derived rules on one fixture: null entries are not relevant, the zero-hit
      # line is relevant but not covered, the positive ones are.
      expect(row.lines_relevant).to eq(3)
      expect(row.lines_covered).to eq(2)
      expect(row.branches_total).to eq(2)
      expect(row.branches_covered).to eq(1)
    end

    # The run resolution's first arm: a `ci_run_id` names THE run.
    # @intent: { entity: "POST /api/v1/coverage", action: "resolve the run by ci_run_id", behavior: "a report naming ci_run_id attaches to the run that ci_run_id identifies, even when several runs share the commit", layer: "request" }
    it "attaches to the run named by ci_run_id when several runs share the commit" do
      # A re-run of the same commit under a NEW provider id — newer, so the commit lookup
      # would pick it and the test would catch the fallback.
      create_test_run(repository: repository, commit_sha: "feedfacecafebabe", ci_run_id: "ci-build-78",
                      created_at: Time.current + 1.minute)

      upload_coverage(coverage_report(ci_run_id: "ci-build-77", files: fixture_files))

      expect(response).to have_http_status(:accepted)
      expect(CoverageReport.last.test_run).to eq(test_run)
    end

    # The second arm: no `ci_run_id`, so the newest run at the commit — the same
    # `(created_at desc, id desc)` total order every other newest-run lookup here uses.
    # @intent: { entity: "POST /api/v1/coverage", action: "resolve the run by commit", behavior: "a report without ci_run_id attaches to the newest run of the repository at the claimed commit", layer: "request" }
    it "attaches to the newest run at the commit when ci_run_id is absent" do
      older = create_test_run(repository: repository, commit_sha: "feedfacecafebabe",
                              created_at: Time.current - 1.minute)

      upload_coverage(coverage_report(files: fixture_files))

      expect(response).to have_http_status(:accepted)
      expect(CoverageReport.last.test_run).to eq(test_run)
      expect(CoverageReport.last.test_run).not_to eq(older)
    end

    # @intent: { entity: "CoverageFileTotal", action: "normalise the stored path", behavior: "a path sent with . and empty segments is stored collapsed, so a normalising client and a verbatim client converge on one row", layer: "request" }
    it "stores the normalised path" do
      upload_coverage(coverage_report(files: { "./app//models/user.rb" => file(lines: [1]) }))

      expect(response).to have_http_status(:accepted)
      expect(CoverageFileTotal.last.source_path).to eq("app/models/user.rb")
    end

    # An honest empty report: the header lands, no file rows exist, and the aggregate reads
    # zeros with a null branch pair.
    # @intent: { entity: "POST /api/v1/coverage", action: "accept an empty report", behavior: "a report naming no files stores the header alone and answers zeros with a null branch pair", layer: "request" }
    it "accepts a report with no files and stores the header alone" do
      upload_coverage(coverage_report(files: {}))

      expect(response).to have_http_status(:accepted)
      expect(response.parsed_body).to eq(
        "test_run_id" => test_run.id,
        "coverage_report_id" => CoverageReport.last.id,
        "repository" => repository.github_full_name,
        "files" => 0,
        "lines_relevant" => 0,
        "lines_covered" => 0,
        "branches_total" => nil,
        "branches_covered" => nil
      )
      expect(CoverageReport.last.coverage_file_totals).to be_empty
    end

    # The nullability rule the acceptance criteria name exactly: no `branches` key stores
    # NULL columns — asserting nil, never 0, because "no branch data reported" is a different
    # fact from zero. A file with an EMPTY branches array is the measured-zero case beside
    # it: measured, and stored as 0.
    # @intent: { entity: "CoverageFileTotal", action: "keep branch columns null", behavior: "a file without a branches key stores NULL branch columns while a file with an empty branches array stores measured zeros", layer: "request" }
    it "stores NULL branch columns for a file without branches and zeros for an empty array" do
      upload_coverage(coverage_report(files: {
                                        "app/models/user.rb" => file(lines: [1]),
                                        "app/models/invoice.rb" => file(lines: [0], branches: [])
                                      }))

      expect(response).to have_http_status(:accepted)
      rows = CoverageFileTotal.order(:source_path).to_a
      expect(rows.find { |row| row.source_path == "app/models/user.rb" }.branches_total).to be_nil
      expect(rows.find { |row| row.source_path == "app/models/user.rb" }.branches_covered).to be_nil
      expect(rows.find { |row| row.source_path == "app/models/invoice.rb" }.branches_total).to eq(0)
      expect(rows.find { |row| row.source_path == "app/models/invoice.rb" }.branches_covered).to eq(0)
      # The aggregate mixes the two honestly: the sum covers the reporting file only.
      expect(response.parsed_body["branches_total"]).to eq(0)
    end

    # The formatter's own keys are the formatter's business, and the reverse half matters too:
    # an entry carrying ONLY `coverage` (no type, no line span) is equally accepted — the
    # contract needs the hit count and nothing else.
    # @intent: { entity: "POST /api/v1/coverage", action: "ignore formatter-only branch keys", behavior: "a branch entry carrying only the coverage hit count is accepted and counted", layer: "request" }
    it "accepts a branch entry carrying only the coverage hit count" do
      upload_coverage(coverage_report(files: {
                                        "app/models/user.rb" => file(lines: [1],
                                                                     branches: [{ "coverage" => 2 }])
                                      }))

      expect(response).to have_http_status(:accepted)
      row = CoverageFileTotal.sole
      expect(row.branches_total).to eq(1)
      expect(row.branches_covered).to eq(1)
      expect(response.parsed_body.slice("branches_total", "branches_covered"))
        .to eq("branches_total" => 1, "branches_covered" => 1)
    end
  end

  describe "redelivery" do
    # The acceptance criterion's literal case: the SAME report sent twice holds one report
    # with the first delivery's counts — nothing doubled, nothing lost.
    # @intent: { entity: "POST /api/v1/coverage", action: "accept an identical redelivery", behavior: "re-sending the same report keeps one report whose counts are unchanged", layer: "request" }
    it "stores one report with the same counts when the identical report is re-sent" do
      upload_coverage(coverage_report(files: fixture_files))
      first = response.parsed_body

      expect { upload_coverage(coverage_report(files: fixture_files)) }
        .not_to change(CoverageReport, :count)

      expect(response).to have_http_status(:accepted)
      # The replace is delete-and-insert, so the report's id moves — every COUNT is the first
      # delivery's, and that is what the criterion names.
      expect(response.parsed_body.except("coverage_report_id")).to eq(first.except("coverage_report_id"))
      expect(CoverageReport.last.coverage_file_totals.sole.lines_relevant).to eq(3)
      expect(CoverageReport.last.coverage_file_totals.sole.branches_covered).to eq(1)
    end

    # The idempotency rule: one report per run, the second delivery replacing the first.
    # @intent: { entity: "POST /api/v1/coverage", action: "replace on redelivery", behavior: "the same run receiving the report twice holds one report whose rows are the second delivery's", layer: "request" }
    it "replaces the previous report instead of accumulating" do
      upload_coverage(coverage_report(files: fixture_files))

      second = coverage_report(files: {
                                 "app/models/user.rb" => file(lines: [1, 1, 1, 0]),
                                 "app/services/billing.rb" => file(lines: [nil, 5],
                                                                   branches: [{ "coverage" => 1 }])
                               })
      expect { upload_coverage(second) }.not_to change(CoverageReport, :count)

      expect(response).to have_http_status(:accepted)
      report = CoverageReport.last
      expect(report.coverage_file_totals.order(:source_path).map(&:source_path))
        .to eq(%w[app/models/user.rb app/services/billing.rb])
      expect(report.coverage_file_totals.count).to eq(2)
      # `received_at` is the newest delivery's instant — re-read after the replace.
      expect(report.reload.received_at).to be > 1.second.ago
    end
  end

  describe "a run that does not exist" do
    # The never-fabricate rule, stated as a refusal: zero rows and zero runs.
    # @intent: { entity: "POST /api/v1/coverage", action: "refuse a run that was never ingested", behavior: "a report naming an unknown commit is refused with not_found and no TestRun is created from the coverage upload", layer: "request" }
    it "answers 404, creates no rows and fabricates no run" do
      expect {
        upload_coverage(coverage_report(commit_sha: "0000000000000000", files: fixture_files))
      }.to change(TestRun, :count).by(0)
        .and change(CoverageReport, :count).by(0)
        .and change(CoverageFileTotal, :count).by(0)

      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["error"]).to eq("not_found")
      expect(response.parsed_body["message"]).to include("ingest the run first")
    end

    # No fall-through: a named run id that misses is a refusal, not a reason to attach to the
    # commit's newest run — attaching elsewhere would misfile telemetry under a run the
    # client did not name.
    # @intent: { entity: "POST /api/v1/coverage", action: "refuse an unknown ci_run_id without falling back", behavior: "a report naming a ci_run_id that matches no run is refused even though the commit has ingested runs", layer: "request" }
    it "answers 404 for an unknown ci_run_id instead of falling back to the commit lookup" do
      expect {
        upload_coverage(coverage_report(ci_run_id: "ci-never-seen", files: fixture_files))
      }.not_to change(CoverageReport, :count)

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "refusals, each naming the offending location" do
    # Every refusal below is a 400 whose `details` names where the payload is wrong — the
    # collected-errors contract the ingest validator established, kept here too.
    def expect_named_refusal(body, *fragments)
      upload_coverage(body)

      expect(response).to have_http_status(:bad_request)
      details = response.parsed_body["details"]
      expect(details.join("\n")).to include(*fragments)
    end

    # @intent: { entity: "POST /api/v1/coverage", action: "refuse an absolute path", behavior: "a coverage key that is an absolute path is refused naming the path", layer: "request" }
    it "refuses an absolute path" do
      expect_named_refusal(
        coverage_report(files: { "/app/models/user.rb" => file(lines: [1]) }),
        "/app/models/user.rb", "repo-relative"
      )
    end

    # @intent: { entity: "POST /api/v1/coverage", action: "refuse a parent segment", behavior: "a coverage key containing a .. segment is refused naming the path", layer: "request" }
    it "refuses a `..` segment" do
      expect_named_refusal(
        coverage_report(files: { "app/../secret.rb" => file(lines: [1]) }),
        "app/../secret.rb", "`..`"
      )
    end

    # The duplicate rule is about NORMALISED paths: two spellings, one file.
    # @intent: { entity: "POST /api/v1/coverage", action: "refuse duplicates after normalisation", behavior: "two keys that normalise to one source path are refused naming both raw spellings", layer: "request" }
    it "refuses two keys that normalise to the same path, naming both" do
      expect_named_refusal(
        coverage_report(files: {
                          "app/models/user.rb" => file(lines: [1]),
                          "./app/models//user.rb" => file(lines: [0])
                        }),
        "app/models/user.rb", "./app/models//user.rb"
      )
    end

    # @intent: { entity: "POST /api/v1/coverage", action: "refuse a missing lines array", behavior: "a file entry without a lines array is refused naming the path", layer: "request" }
    it "refuses a file entry without a lines array" do
      expect_named_refusal(
        coverage_report(files: { "app/models/user.rb" => { "lines" => "all covered" } }),
        "app/models/user.rb", "lines is required"
      )
    end

    # @intent: { entity: "POST /api/v1/coverage", action: "refuse a non-integer hit count", behavior: "a lines entry that is neither null nor a non-negative integer is refused naming the path and index", layer: "request" }
    it "refuses a string entry in lines, naming the path and index" do
      expect_named_refusal(
        coverage_report(files: { "app/models/user.rb" => file(lines: [1, "ignored", 0]) }),
        "app/models/user.rb", "lines[1]", '"ignored"'
      )
    end

    # @intent: { entity: "POST /api/v1/coverage", action: "refuse a negative hit count", behavior: "a negative hit count is refused naming the path and index", layer: "request" }
    it "refuses a negative hit count" do
      expect_named_refusal(
        coverage_report(files: { "app/models/user.rb" => file(lines: [1, -2]) }),
        "app/models/user.rb", "lines[1]", "-2"
      )
    end

    # The form the contract does NOT accept, refused by name so a client piping the wrong
    # SimpleCov artefact learns which one is wanted.
    # @intent: { entity: "POST /api/v1/coverage", action: "refuse the resultset form", behavior: "a branches value shaped as SimpleCov's raw .resultset.json object is refused naming the path and the accepted form", layer: "request" }
    it "refuses the .resultset.json branches shape and names the accepted form" do
      expect_named_refusal(
        coverage_report(files: { "app/models/user.rb" =>
                                  { "lines" => [1], "branches" => { "[\"if\", 0, 4]" => { "[\"then\", 1, 4]" => 1 } } } }),
        "app/models/user.rb", "branches must be an array", ".resultset.json"
      )
    end

    # @intent: { entity: "POST /api/v1/coverage", action: "refuse a branch entry without coverage", behavior: "a branch entry carrying no integer coverage is refused naming the path and index", layer: "request" }
    it "refuses a branch entry without an integer coverage" do
      expect_named_refusal(
        coverage_report(files: { "app/models/user.rb" => file(lines: [1],
                                                              branches: [{ "type" => "if" }]) }),
        "app/models/user.rb", "branches[0]", "coverage is required"
      )
    end

    # `"branches": null` is refused, NOT silently dropped behind a 202 — the defect this
    # suite once shipped, where the key's presence steered the entry into a validator whose
    # bare-nil return recorded nothing. Neither SimpleCov JSON formatter emits a null there
    # (both omit the key when branch coverage is disabled), so the refusal costs a real
    # client nothing and names the omit-the-key remedy.
    # @intent: { entity: "POST /api/v1/coverage", action: "refuse a null branches value", behavior: "a branches key carried as null is refused naming the path and the omit-the-key remedy, and no rows are stored", layer: "request" }
    it "refuses a null branches value instead of dropping the file behind a 202" do
      expect {
        expect_named_refusal(
          coverage_report(files: {
                            "app/models/user.rb" => { "lines" => [1, 0], "branches" => nil },
                            "app/models/post.rb" => file(lines: [1])
                          }),
          "coverage[app/models/user.rb]", "branches must be an array", "got null", "omit the key"
        )
      }.to change(CoverageFileTotal, :count).by(0)
    end

    # @intent: { entity: "POST /api/v1/coverage", action: "refuse a report above the file cap", behavior: "a report naming more files than the stated cap is refused naming the cap", layer: "request" }
    it "refuses a report above the stated file cap" do
      files = (CoverageIngest::Payload::MAX_FILES + 1).times.index_with do |i|
        file(lines: [1])
      end
      expect_named_refusal(
        coverage_report(files: files),
        "above the maximum of #{CoverageIngest::Payload::MAX_FILES}"
      )
    end

    # @intent: { entity: "POST /api/v1/coverage", action: "refuse a missing commit_sha", behavior: "a body without a usable commit_sha is refused with the envelope's own message", layer: "request" }
    it "refuses a missing commit_sha" do
      expect_named_refusal(coverage_report(commit_sha: "", files: fixture_files),
                           "commit_sha is required")
    end

    # @intent: { entity: "POST /api/v1/coverage", action: "refuse an over-long commit_sha", behavior: "a commit_sha over the indexed-string byte cap is refused naming the cap", layer: "request" }
    it "refuses a commit_sha over the byte cap" do
      expect_named_refusal(
        coverage_report(commit_sha: "a" * (CoverageIngest::Payload::MAX_INDEXED_STRING_BYTES + 1)),
        "commit_sha must be at most #{CoverageIngest::Payload::MAX_INDEXED_STRING_BYTES} bytes"
      )
    end

    # @intent: { entity: "POST /api/v1/coverage", action: "refuse a non-string ci_run_id", behavior: "a ci_run_id sent as a JSON number is refused with the envelope's own message", layer: "request" }
    it "refuses a non-string ci_run_id" do
      expect_named_refusal(
        { commit_sha: "feedfacecafebabe", ci_run_id: 77, coverage: fixture_files }.to_json,
        "ci_run_id must be a string when present"
      )
    end

    # @intent: { entity: "POST /api/v1/coverage", action: "refuse a NUL anywhere", behavior: "a NUL character anywhere in the body is refused once, rendered escaped, and no other validator output rides the response", layer: "request" }
    it "refuses a NUL character and names its location escaped" do
      body = { commit_sha: "feedfacecafebabe", coverage: { "app/models/u\u0000ser.rb" => file(lines: [1]) } }

      expect_named_refusal(body.to_json,
                           "coverage.app/models/u\\u0000ser.rb", "NUL")
      expect(response.parsed_body["details"].join).not_to include("\u0000")
    end

    # The indexed-string byte cap, carried from the ingest validator for the two strings this
    # endpoint stores.
    # @intent: { entity: "POST /api/v1/coverage", action: "refuse an over-long source path", behavior: "a source path over the indexed-string byte cap is refused naming the cap", layer: "request" }
    it "refuses a source path over the byte cap" do
      long_path = "app/#{'a' * CoverageIngest::Payload::MAX_INDEXED_STRING_BYTES}.rb"
      expect_named_refusal(
        coverage_report(files: { long_path => file(lines: [1]) }),
        "at most #{CoverageIngest::Payload::MAX_INDEXED_STRING_BYTES} bytes"
      )
    end

    # @intent: { entity: "POST /api/v1/coverage", action: "refuse a non-object body", behavior: "a body that is not a JSON object is refused with the envelope's own message", layer: "request" }
    it "refuses a non-object body" do
      expect_named_refusal([1, 2, 3].to_json, "the request body must be a JSON object")
    end

    # The one behavioral consequence worth pinning: a refusal writes nothing anywhere.
    # @intent: { entity: "POST /api/v1/coverage", action: "store nothing on refusal", behavior: "a refused report leaves no coverage rows and no rejected-ingests row", layer: "request" }
    it "leaves no rows behind and records no rejected-ingest row" do
      expect {
        upload_coverage(coverage_report(files: { "/absolute.rb" => file(lines: [1]) }))
      }.to change(CoverageReport, :count).by(0)
        .and change(CoverageFileTotal, :count).by(0)

      expect(response).to have_http_status(:bad_request)
      expect(IngestRejection.count).to eq(0)
    end

    # A file that fails validation contributes no counts; the rest of the report is still
    # reported per-entry, so the client sees every file's problem at once.
    # @intent: { entity: "POST /api/v1/coverage", action: "collect every file's errors", behavior: "two files with separate defects produce both refusals in one response", layer: "request" }
    it "collects errors from every offending file at once" do
      expect_named_refusal(
        coverage_report(files: {
                          "app/one.rb" => { "lines" => "nope" },
                          "app/two.rb" => file(lines: [1, -1])
                        }),
        "coverage[app/one.rb]", "coverage[app/two.rb]"
      )
    end
  end

  describe "the run-removal cascade" do
    # The acceptance criterion named for the existing removal path: deleting a run through
    # the API's run-removal route takes the coverage rows with it and raises no FK error —
    # `TestRun`'s `dependent: :delete_all` on the reports and the database-level cascade on
    # the file rows are what make that hold.
    # @intent: { entity: "TestRun", action: "cascade coverage on run deletion", behavior: "a run deleted through the existing run-removal route leaves no coverage report and no file rows", layer: "request" }
    it "deletes the report and its file rows when the run is removed" do
      upload_coverage(coverage_report(files: fixture_files))
      report = CoverageReport.last
      expect(report).to be_present

      delete "/api/v1/repositories/#{repository.id}/runs/#{test_run.id}",
             headers: bearer(create_user_api_key(user: repository.user).raw_token)

      expect(response).to have_http_status(:no_content)
      expect(CoverageReport.exists?(report.id)).to be(false)
      expect(CoverageFileTotal.where(coverage_report_id: report.id)).to be_empty
    end
  end

  describe "credentials" do
    # @intent: { entity: "POST /api/v1/coverage", action: "refuse an unauthenticated call", behavior: "a request without a key is refused 401", layer: "request" }
    it "answers 401 without a key" do
      upload_coverage(coverage_report(files: fixture_files), key: nil)

      expect(response).to have_http_status(:unauthorized)
    end

    # A repository key SPEAKS FOR its repository — authentication is the authorization, so a
    # foreign key is not a 401 (the ingest credential seam's standing shape). The isolation is
    # the run lookup: this repository's commit has no run in the FOREIGN repository, so the
    # upload is refused and nothing is stored anywhere.
    # @intent: { entity: "POST /api/v1/coverage", action: "isolate a foreign key", behavior: "another repository's sgk_ key cannot attach coverage to this repository's run", layer: "request" }
    it "cannot attach coverage to another repository's run" do
      other = create_repository(user: create_user(github_uid: "77", github_handle: "other"),
                                github_full_name: "acme/other-coverage-repo")
      upload_coverage(coverage_report(files: fixture_files), key: other.api_keys.create!)

      expect(response).to have_http_status(:not_found)
      expect(CoverageReport.count).to eq(0)
    end

    # @intent: { entity: "POST /api/v1/coverage", action: "refuse a person key", behavior: "an sgu_ user key is refused at the credential door", layer: "request" }
    it "answers 401 for a user key" do
      upload_coverage(coverage_report(files: fixture_files),
                      key: create_user_api_key(user: repository.user))

      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe "the read side stays untouched" do
    # The fence slice 1 shipped: nothing a coverage upload does may change any other endpoint's
    # answer. SPGD-2159 moved the read side in — `latest_run.coverage` now serves the stored
    # report (see `repository_coverage_spec.rb`) — but the fence this example can still hold is
    # the one it always asserted: the TOP LEVEL of the overview, which the upload must not move.
    # The coverage read is nested inside `latest_run`; the one top-level coverage-named pair is the
    # previous-run companion `coverage_run_growth{,_window}` (SPGD-2197), present with or without an
    # upload, so the before/after key sets stay identical and the grep names only that pair.
    # @intent: { entity: "GET /api/v1/repository", action: "leave the top level untouched", behavior: "a coverage upload changes no top-level overview key, the coverage read living nested at latest_run.coverage beside the run-growth pair", layer: "request" }
    it "changes no top-level overview key when a report is uploaded" do
      get "/api/v1/repository", headers: bearer(api_key.raw_token)
      before_keys = response.parsed_body.keys

      upload_coverage(coverage_report(files: fixture_files))
      get "/api/v1/repository", headers: bearer(api_key.raw_token)

      expect(response.parsed_body.keys).to eq(before_keys)
      expect(response.parsed_body.keys.grep(/coverage/i))
        .to contain_exactly("coverage_run_growth_window", "coverage_run_growth")
    end
  end
end
