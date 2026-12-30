# frozen_string_literal: true

require "rails_helper"

# The public integration guide, and the one claim it makes that could otherwise only be asserted in
# prose: that a payload built strictly from what this page publishes is accepted by the endpoint.
#
# == Why the payload is read back off the RENDERED PAGE
#
# The obvious spec here posts `IntegrationGuideHelper::EXAMPLE_PAYLOAD` directly, and it would be
# worth very little: it would prove that a Ruby constant satisfies `Ingest::Payload`, while the
# thing a reader actually copies is the HTML. The two come apart the moment the template stops
# rendering that constant — an interpolation edited into a hand-written literal, a block that stops
# being emitted, an escaping change that turns `"` into something `JSON.parse` refuses. Every one of
# those leaves the constant valid and the *document* wrong, which is the failure this whole ticket
# exists to close.
#
# So the example below GETs the guide as a signed-out visitor, pulls the JSON out of the response
# body by element id, parses it, and POSTs the result to the live ingest endpoint. What is verified
# is the published document, against the server, end to end.
#
# The corollary is worth stating for whoever edits the guide next: if you change what the page
# publishes about the wire format, this file is where you find out whether the server agrees. Where
# the two disagree, the guide is wrong — the server is not adjusted to match a document.
RSpec.describe "The public integration guide", type: :request do
  # So this file names the endpoint the same single way the view surfaces do — through the helper,
  # whose own comment in `integration_guide_helper.rb` names the surfaces that share it. Asserting
  # on a locally re-spelled `root_url.sub(...)` would keep passing if the helper's own stripping
  # broke, which is exactly the drift the helper was extracted to prevent.
  include IntegrationGuideHelper

  # The `<code>` payload inside the wrapper div the template stamps the shared id onto. Scoped to
  # the wrapper rather than matched on the whole page because the guide renders many copyable
  # blocks and only this one is the fixture.
  def published_payload
    id = IntegrationGuideHelper::EXAMPLE_PAYLOAD_ELEMENT_ID
    node = Capybara.string(response.body).find(:css, "##{id} code")

    JSON.parse(node.text)
  end

  describe "reachability" do
    # The audience includes an agent handed nothing but the URL, so a redirect to sign-in is not a
    # degraded experience here — it is the guide failing to exist for the reader it is written for.
    # @intent: {"entity": "GET /integration_guide", "action": "render for anonymous visitor", "behavior": "a GET with no session at all answers 200 OK with the Integration guide heading in the body rather than bouncing to sign-in", "layer": "request"}
    it "renders for a visitor with no session at all" do
      get integration_guide_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Integration guide")
    end

    # `PagesController#home` redirects a signed-in visitor to their repositories. This action
    # deliberately does not, or the URL in the repository page's prompt block would work for an
    # agent and bounce the person who copied it.
    # @intent: {"entity": "GET /integration_guide", "action": "render for signed-in visitor", "behavior": "a GitHub-signed-in GET of the guide also answers 200 OK with the Integration guide heading in the body rather than redirecting away like the home route does", "layer": "request"}
    it "renders for a signed-in visitor too" do
      sign_in_via_github

      get integration_guide_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Integration guide")
    end
  end

  describe "the published wire contract" do
    let(:repository) { create_repository }
    let(:api_key) { repository.api_keys.create! }

    before { get integration_guide_path }

    # @intent: {"entity": "POST /api/v1/ingest", "action": "accept published payload", "behavior": "posting the JSON parsed out of the rendered fixture block with the Bearer api key is answered 202 accepted, so the published document matches the live wire contract", "layer": "request"}
    it "publishes a payload the ingest endpoint accepts" do
      post "/api/v1/ingest",
           params: published_payload.to_json,
           headers: { "Content-Type" => "application/json",
                      "Authorization" => "Bearer #{api_key.raw_token}" }

      expect(response).to have_http_status(:accepted), -> {
        "the guide publishes a payload the endpoint refuses: #{response.parsed_body["details"].inspect}"
      }
    end

    # Not merely accepted — accepted as the guide says it will be. The 202 body is documented on the
    # page as carrying the run's totals and an annotated ratio as a 0–1 fraction, and the fixture is
    # deliberately one annotated example and one unannotated one so those numbers are not both
    # trivially zero or one.
    # @intent: {"entity": "POST /api/v1/ingest", "action": "return documented totals", "behavior": "the 202 body includes total_specs 2, annotated_specs 1 and annotated_ratio 0.5 for the fixture of one annotated and one unannotated example", "layer": "request"}
    it "produces the run the guide says it will" do
      post "/api/v1/ingest",
           params: published_payload.to_json,
           headers: { "Content-Type" => "application/json",
                      "Authorization" => "Bearer #{api_key.raw_token}" }

      expect(response.parsed_body).to include("total_specs" => 2, "annotated_specs" => 1,
                                              "annotated_ratio" => 0.5)
    end

    # The guide endorses `specs: []` ("An empty array is accepted") and separately documents the
    # shape of the 202. Those two statements have to hold TOGETHER, and in the first version of this
    # page they did not: `annotated_ratio` was published as "a 0–1 fraction" with no null case, while
    # `TestRun#annotated_fraction` deliberately returns nil on a zero denominator — so a reporter
    # built strictly from the published contract broke on the very run the page called fine.
    #
    # Asserted with `fetch` rather than `include`, because the bug being guarded is a null where a
    # number was promised: `include("annotated_ratio" => nil)` would also pass against a body that
    # omitted the key entirely, and the contract says it is present.
    # @intent: {"entity": "POST /api/v1/ingest", "action": "accept empty specs run", "behavior": "posting the fixture with specs emptied out is answered 202 accepted with total_specs 0 and an annotated_ratio key that is present and nil", "layer": "request"}
    it "answers the empty-specs run the page says is accepted, in the shape the page documents" do
      post "/api/v1/ingest",
           params: published_payload.merge("specs" => []).to_json,
           headers: { "Content-Type" => "application/json",
                      "Authorization" => "Bearer #{api_key.raw_token}" }

      expect(response).to have_http_status(:accepted)
      expect(response.parsed_body.fetch("total_specs")).to eq(0)
      expect(response.parsed_body.fetch("annotated_ratio")).to be_nil
    end

    # The three fields `Ingest::Payload` never validates and `Ingest::ObservationRecorder`
    # nonetheless consumes. A guide that quietly dropped them from its worked example would still
    # pass every assertion above — the endpoint accepts a payload without them — and would have lost
    # the one thing a reader cannot discover by probing the API. So they are pinned on the payload,
    # and their effect is pinned on the stored row.
    # @intent: {"entity": "POST /api/v1/ingest", "action": "persist observation fields", "behavior": "the fixture's first spec carries id, spec_file_path and outcome, and posting it stores a SpecObservation found by that example_id with the same path and outcome", "layer": "request"}
    it "carries the three fields the request validator never mentions, and they land" do
      spec = published_payload["specs"].first
      expect(spec).to include("id", "spec_file_path", "outcome")

      post "/api/v1/ingest",
           params: published_payload.to_json,
           headers: { "Content-Type" => "application/json",
                      "Authorization" => "Bearer #{api_key.raw_token}" }

      observation = SpecObservation.find_by(example_id: spec["id"])
      expect(observation).to be_present
      expect(observation.spec_file_path).to eq(spec["spec_file_path"])
      expect(observation.outcome).to eq(spec["outcome"])
    end

    # The guide's language-agnostic claim, made as an assertion rather than as a sentence: the
    # worked example is a Python suite, and it is accepted. An example whose paths all ended in
    # `_spec.rb` would teach the opposite of what the page says, and nothing would notice.
    # @intent: {"entity": "GET /integration_guide", "action": "publish language-agnostic example", "behavior": "every file_path in the rendered fixture payload ends in .py, working the page's claim that nothing about the path format is Ruby-specific", "layer": "request"}
    it "works the claim that nothing in the path is Ruby-specific" do
      expect(published_payload["specs"].map { |spec| spec["file_path"] })
        .to all(end_with(".py"))
    end
  end

  # The coverage half of the guide, held to the same standard as the ingest half: the example is
  # read off the RENDERED page and posted to the live endpoint, after the ingest example it pairs
  # with (the coverage body names that run by `commit_sha` and `ci_run_id`).
  describe "the published coverage contract" do
    let(:repository) { create_repository }
    let(:api_key) { repository.api_keys.create! }
    let(:json_headers) do
      { "Content-Type" => "application/json", "Authorization" => "Bearer #{api_key.raw_token}" }
    end

    # Read once, in the `before`, because the examples POST afterwards and `response` then holds
    # the API's answer rather than the page.
    let(:published_coverage_payload) { @coverage_payload }
    let(:ingest_example) { @ingest_example }
    let(:page_text) { @page_text }

    before do
      get integration_guide_path
      id = IntegrationGuideHelper::COVERAGE_EXAMPLE_PAYLOAD_ELEMENT_ID
      page = Capybara.string(response.body)
      @coverage_payload = JSON.parse(page.find(:css, "##{id} code").text)
      @ingest_example = published_payload
      @page_text = page.text.gsub(/\s+/, " ")
      @page_html = response.body
    end

    # @intent: {"entity": "POST /api/v1/coverage", "action": "accept published coverage payload", "behavior": "after posting the published ingest example, the JSON parsed out of the rendered coverage example block is answered 202 accepted with the stored counts and a report id", "layer": "request"}
    it "publishes a coverage body the live endpoint accepts for the run the ingest example creates" do
      post "/api/v1/ingest", params: ingest_example.to_json, headers: json_headers
      expect(response).to have_http_status(:accepted)
      test_run_id = response.parsed_body.fetch("test_run_id")

      post "/api/v1/coverage", params: published_coverage_payload.to_json, headers: json_headers

      expect(response).to have_http_status(:accepted), -> {
        "the guide publishes a coverage body the endpoint refuses: #{response.parsed_body.inspect}"
      }
      expect(response.parsed_body).to include(
        "test_run_id" => test_run_id, "files" => 2, "lines_relevant" => 7, "lines_covered" => 6,
        "branches_total" => 2, "branches_covered" => 1
      )
      expect(response.parsed_body).to have_key("coverage_report_id")
      expect(response.parsed_body).to have_key("repository")
    end

    # @intent: {"entity": "POST /api/v1/coverage", "action": "refuse coverage before ingest", "behavior": "posting the published coverage example with no ingested run answers 404 not_found, as the page's table says", "layer": "request"}
    it "answers the 404 the page documents when the run was not ingested first" do
      post "/api/v1/coverage", params: published_coverage_payload.to_json, headers: json_headers

      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to include("error" => "not_found")
    end

    # @intent: {"entity": "GET /docs/integrate", "action": "publish coverage example shape", "behavior": "the rendered coverage example carries one file with lines and branches and one with lines only, naming the same run as the ingest example", "layer": "request"}
    it "shows one file with branches and one without, naming the ingest example's run" do
      files = published_coverage_payload.fetch("coverage").values

      expect(files.map { |file| file.key?("branches") }).to contain_exactly(true, false)
      expect(published_coverage_payload.slice("commit_sha", "ci_run_id"))
        .to eq(ingest_example.slice("commit_sha", "ci_run_id"))
    end

    # @intent: {"entity": "GET /docs/integrate", "action": "state coverage file cap", "behavior": "the page text states the file cap read from CoverageIngest::Payload::MAX_FILES", "layer": "request"}
    it "states the file cap read from the validator's own constant" do
      expect(page_text).to include("at most #{CoverageIngest::Payload::MAX_FILES} files")
    end

    # @intent: {"entity": "GET /docs/integrate", "action": "name coverage routes", "behavior": "the page names both coverage routes, the repository-naming one with its permission", "layer": "request"}
    it "names both coverage routes and the permission the agent route needs" do
      expect(@page_html).to include("#{integration_guide_endpoint}/api/v1/coverage")
      expect(@page_html).to include("/api/v1/repositories/&lt;repository id&gt;/coverage")
      expect(page_text).to include(RepositoryMembership::RUNS_INGEST)
    end

    # The routes the page names have to be routes. Recognised, not requested: a route that was
    # renamed out from under the page fails here rather than in a reader's CI.
    it "names only routes that exist" do
      expect(Rails.application.routes.recognize_path("/api/v1/coverage", method: :post))
        .to include(controller: "api/v1/coverages", action: "create")
      expect(Rails.application.routes.recognize_path("/api/v1/repositories/1/coverage", method: :post))
        .to include(controller: "api/v1/coverages", action: "create")
    end

    # Each refusal the page tells a client to work around is a refusal the endpoint really makes —
    # and the remedy sentence is the one the page gives.
    # @intent: {"entity": "POST /api/v1/coverage", "action": "refuse documented shapes", "behavior": "the three shapes the page lists as refused (resultset-form branches, the string ignored in lines, branches null) each answer 400 against the live endpoint", "layer": "request"}
    it "refuses each shape the page lists as refused" do
      post "/api/v1/ingest", params: ingest_example.to_json, headers: json_headers
      base = published_coverage_payload
      path = base.fetch("coverage").keys.first

      refused = {
        "a .resultset.json branches object" => { "lines" => [1], "branches" => { "[1, 0]" => { "[2, 0]" => 1 } } },
        "the string ignored in lines" => { "lines" => [1, "ignored"] },
        "branches null" => { "lines" => [1], "branches" => nil }
      }

      refused.each do |label, file|
        post "/api/v1/coverage", params: base.merge("coverage" => { path => file }).to_json,
                                 headers: json_headers
        expect(response).to have_http_status(:bad_request), "#{label} was not refused"
      end
    end

    # @intent: {"entity": "GET /docs/integrate", "action": "state coverage is optional", "behavior": "the page says SpecGuard instruments nothing and that a coverage report is optional", "layer": "request"}
    it "says SpecGuard instruments nothing and that a report is optional" do
      expect(page_text).to include("produces and instruments nothing")
      expect(page_text).to include("a report is optional")
    end

    # @intent: {"entity": "GET /docs/integrate", "action": "name coverage read surfaces", "behavior": "the page names latest_run.coverage, the history coverage key and the What is exercised section", "layer": "request"}
    it "names where a stored report surfaces" do
      expect(page_text).to include("latest_run.coverage")
      expect(page_text).to include("What is exercised")
      expect(page_text).to match(/coverage on each row of history\[\]/)
    end
  end

  # The one 400 that is a setup refusal rather than a payload verdict. The page prints its `reason`
  # in the ingest row and the coverage row of the error table; what is held here is that the string
  # the page prints is the string the live endpoints answer, read off the rendered page and off the
  # response rather than retyped in this file.
  describe "the repository_required 400 the error table documents" do
    let(:person) { create_user(github_uid: "9301", github_handle: "guide-agent-owner") }
    let(:first_repository) { create_repository(user: person, github_full_name: "acme/guide-first") }
    let(:second_repository) { create_repository(user: person, github_full_name: "acme/guide-second") }
    let(:several_key) do
      create_agent_api_key(user: person, repositories: [first_repository, second_repository],
                           permissions: [RepositoryMembership::RUNS_INGEST])
    end
    let(:agent_headers) { { "Content-Type" => "application/json" }.merge(bearer(several_key.raw_token)) }

    before do
      get integration_guide_path
      @page = Capybara.string(response.body)
      @page_html = response.body
      @ingest_example = published_payload
      @coverage_example = JSON.parse(
        @page.find(:css, "##{IntegrationGuideHelper::COVERAGE_EXAMPLE_PAYLOAD_ELEMENT_ID} code").text
      )
    end

    # The reasons the page prints, one per row that documents it: the `reason: "…"` prose and the
    # second body shape in the Body column.
    def printed_reasons
      @page.text.scan(/reason: "([a-z_]+)"/).flatten.select { |reason| reason.include?("repository") }
    end

    # @intent: {"entity": "GET /docs/integrate", "action": "document repository_required refusal", "behavior": "the page names the repository_required reason and SPECGUARD_REPOSITORY_ID as the next step in both the ingest and the coverage 400 rows, printing the controller's own constant", "layer": "request"}
    it "prints the controller's reason and the next step in the ingest and the coverage rows" do
      reason = Api::BaseController::REPOSITORY_REQUIRED_REASON
      rows = @page.all(:css, "tr").select { |row| row.text.include?(%(reason: "#{reason}")) }

      expect(rows.size).to eq(2), "expected the ingest and the coverage 400 rows to print the reason"
      rows.each do |row|
        expect(row.text).to include("SPECGUARD_REPOSITORY_ID")
        expect(row.text).to include(%("reason":"#{reason}"))
      end
      expect(@page_html).to include("/api/v1/ingest").and include("/api/v1/coverage")
    end

    # @intent: {"entity": "POST /api/v1/ingest", "action": "refuse an unnamed repository", "behavior": "an sga_ key reaching two repositories posting the published ingest example with none named answers 400 whose reason equals the string the page prints", "layer": "request"}
    it "answers the ingest 400 with the reason the page prints" do
      post "/api/v1/ingest", params: @ingest_example.to_json, headers: agent_headers

      expect(response).to have_http_status(:bad_request)
      expect(printed_reasons).not_to be_empty
      expect(printed_reasons.uniq).to eq([response.parsed_body.fetch("reason")])
      expect(TestRun.count).to eq(0)
    end

    # @intent: {"entity": "POST /api/v1/coverage", "action": "refuse an unnamed repository", "behavior": "an sga_ key reaching two repositories posting the published coverage example with none named answers 400 whose reason equals the string the page prints", "layer": "request"}
    it "answers the coverage 400 with the reason the page prints" do
      post "/api/v1/coverage", params: @coverage_example.to_json, headers: agent_headers

      expect(response).to have_http_status(:bad_request)
      expect(printed_reasons).not_to be_empty
      expect(printed_reasons.uniq).to eq([response.parsed_body.fetch("reason")])
      expect(CoverageReport.count).to eq(0)
    end
  end

  describe "what the page must not stop saying" do
    before { get integration_guide_path }

    # The whole point of the document. The read endpoint is a connectivity check; the write endpoint
    # is the integration, and it is what was missing from every surface the product shipped before
    # this page existed.
    # @intent: {"entity": "GET /integration_guide", "action": "name write endpoint", "behavior": "the page body includes the site endpoint string followed by /api/v1/ingest, so the write endpoint is named on the page", "layer": "request"}
    it "names the write endpoint" do
      expect(response.body).to include("#{integration_guide_endpoint}/api/v1/ingest")
    end

    # @intent: {"entity": "GET /integration_guide", "action": "cover client surface", "behavior": "the page text names specguard-ruby, SpecGuard::RSpecFormatter, Minitest, specguard-lint and specguard-mcp plus the SPECGUARD_ENDPOINT and SPECGUARD_API_KEY variables", "layer": "request"}
    it "covers the Ruby client, the linter, the annotation protocol and the MCP bridge" do
      text = Capybara.string(response.body).text.gsub(/\s+/, " ")

      expect(text).to include("specguard-ruby")
      expect(text).to include("SpecGuard::RSpecFormatter")
      expect(text).to include("Minitest")
      expect(text).to include("specguard-lint")
      expect(text).to include("specguard-mcp")
      expect(text).to include("SPECGUARD_ENDPOINT")
      expect(text).to include("SPECGUARD_API_KEY")
    end

    # The TypeScript client is a shipped, published npm package covering the three JavaScript
    # runners. Asserted as a set for the same reason the field test below is: the failure being
    # guarded is a panel going missing during an edit, which no single-string assertion catches.
    it "documents the TypeScript client under its published npm name, for all three runners" do
      text = Capybara.string(response.body).text.gsub(/\s+/, " ")

      expect(text).to include("@yatfa/specguard")
      expect(text).to include("node:test")
      expect(text).to include("Vitest")
      expect(text).to include("Jest")
      expect(text).to include("npm exec --package=@yatfa/specguard -- specguard-ingest")
    end

    # Bare `specguard` on npm is an UNRELATED package. Install advice that dropped the scope
    # would teach the one spelling that runs someone else's code — so the two bare forms a
    # copy-paste reader would actually type are banned outright, scoped spellings aside.
    it "never teaches an unscoped install or invocation of the TypeScript client" do
      text = Capybara.string(response.body).text.gsub(/\s+/, " ")

      expect(text).not_to include("npm install --save-dev specguard")
      expect(text).not_to include("npx specguard lint")
    end

    # A companion to the response-shape example above, and the reason both exist. That one pins what
    # the SERVER does; this one pins that the PAGE still says so. Either alone permits the drift this
    # ticket's review caught — the server answering null while the document promises a fraction — and
    # only the pair closes it.
    # @intent: {"entity": "GET /integration_guide", "action": "document null ratio", "behavior": "the page text mentions annotated_ratio within 120 characters of the word null, keeping the documented null case visible", "layer": "request"}
    it "tells the reader that annotated_ratio can be null" do
      text = Capybara.string(response.body).text.gsub(/\s+/, " ")

      expect(text).to match(/annotated_ratio.{0,120}null/m),
                      "the guide documents annotated_ratio without its null case"
    end

    # The mirror at `/schemas/open-test-intent.v1.json` exists for exactly one reader — the one on
    # SpecGuard's own documentation who wants the contract as a file rather than as HTML — and it
    # shipped with no page linking it, so the only way to reach it was to already know the URL. The
    # assertion is on the ANCHOR's href, not on the text: a sentence naming the path would read the
    # same to a human and still leave a non-Ruby adopter scraping JSON out of rendered markup.
    # @intent: {"entity": "GET /integration_guide", "action": "link schema document", "behavior": "an anchor with the schema mirror's href renders with non-empty text, offering the machine-readable contract as a download rather than only as HTML", "layer": "request"}
    it "offers the schema as a downloadable document, not only as reproduced HTML" do
      page = Capybara.string(response.body)

      expect(page).to have_css("a[href='#{open_test_intent_schema_path}']"),
                      "the guide no longer links the schema mirror at " \
                      "#{open_test_intent_schema_path}; a reader wanting the machine-readable " \
                      "contract is back to scraping it out of this HTML"

      anchor_text = page.first("a[href='#{open_test_intent_schema_path}']").text.strip

      expect(anchor_text).not_to be_empty,
                                "the schema link renders with no text for a reader to click"
    end

    # Every field of the envelope and of a spec entry, so a reader never has to open server source.
    # Asserted as a set because the failure this guards against is a field going missing during an
    # edit, which no single-field assertion would catch.
    # @intent: {"entity": "GET /integration_guide", "action": "document every field", "behavior": "the page text includes all twenty envelope and spec-entry field names from commit_sha through preconditions", "layer": "request"}
    it "documents every field the endpoint reads" do
      text = Capybara.string(response.body).text

      %w[commit_sha branch ci_run_id shard_id duration_seconds specs
         file_path line_number status intent name duration id spec_file_path outcome
         entity action behavior layer preconditions].each do |field|
        expect(text).to include(field), "the guide no longer documents `#{field}`"
      end
    end
  end
end
