# frozen_string_literal: true

require "rails_helper"

# The integration guide documents the CLIENT GEM but lives in the PLATFORM'S repository — two
# codebases, one page. That gap is how it drifted before: the page shipped a yanked gem name in
# its install snippet and described a Ruby validator arm the gem had deleted, for a full day
# before anyone noticed. This spec is the seal: it renders the page and holds it against the
# bundled gem itself, so the gem changing (a variable added or renamed, a default moved, a
# concept removed) reddens THIS suite until the page catches up. The gem is the source of truth
# because it is the code the reader will actually install.
#
# The page also documents the platform's own endpoint, and the server is a second source of
# truth with the same gap: `POST /api/v1/ingest`'s validators changed three times in a single
# day (non-finite durations, the int4 line_number bound, the NUL refusal) while the page stayed
# behind all three — its own header promises the opposite. The last example holds the page
# against `Ingest::Payload` itself the same way it holds the rest against the gem.
# `require: false` in the Gemfile — the gem is loaded by the reporters at test time, so a
# spec reading its constants says so itself.
require "specguard/rspec/configuration"
require "specguard/rspec/annotation_lookup"

RSpec.describe "docs/integrate drift against the client gem", type: :request do
  # The truth, read from the gem this application bundles — not a list copied into this file,
  # which would be a second document that drifts the same way the page does.
  def gem_environment_variables
    configuration = SpecGuard::RSpec::Configuration
    [
      configuration::ENDPOINT_KEYS, configuration::API_KEY_KEYS, configuration::TIMEOUT_KEYS,
      configuration::OUTPUT_PATH_KEYS, configuration::LOCAL_OUTPUT_PATH_KEYS,
      configuration::COMMIT_SHA_KEYS, configuration::BRANCH_KEYS,
      configuration::RUN_ID_KEYS, configuration::SHARD_ID_KEYS,
      [SpecGuard::RSpec::ValidatorBackend::ENV_VAR,
       SpecGuard::RSpec::ValidatorBackend::Installer::CACHE_DIR_VAR]
    ].flatten.grep(/\ASPECGUARD_/).uniq
  end

  # Every string here names something the gem once had and no longer does. The page mentioning
  # one is not a style problem: each of these misled a reader in the wild — the yanked gem name
  # broke a copy-paste install, the Ruby-validator wording described a code path that no longer
  # exists, and the flag it references was deleted with that path.
  BANNED_STRINGS = {
    "specguard-rspec" => "the client gem is specguard-ruby since the rename; the old name is " \
                         "yanked from rubygems, so the snippet fails to install",
    "validated in Ruby" => "annotations are validated by the validate-intent Go binary; there " \
                           "is no Ruby arm and no such output line",
    "vendored Ruby" => "the vendored Ruby schema copy no longer validates anything",
    "require-validator" => "the flag was deleted together with the Ruby validation arm"
  }.freeze

  # @intent: {"entity": "GET /docs/integrate", "action": "document gem env vars", "behavior": "the page returns ok and mentions every SPECGUARD_ environment variable the bundled gem's configuration constants read, with none missing", "layer": "request"}
  it "documents every SPECGUARD_ variable the bundled gem reads" do
    get integration_guide_path
    expect(response).to have_http_status(:ok)

    missing = gem_environment_variables.reject { |name| response.body.include?(name) }
    expect(missing).to be_empty,
          "the bundled gem reads #{missing.join(', ')}, which /docs/integrate does not mention — " \
          "the page has drifted behind the client"
  end

  # @intent: {"entity": "GET /docs/integrate", "action": "name default sink files", "behavior": "the page names the replay queue and the no-key development record by the gem's own DEFAULT_OUTPUT_PATH and DEFAULT_LOCAL_OUTPUT_PATH defaults", "layer": "request"}
  it "names the sink files by the gem's own defaults" do
    configuration = SpecGuard::RSpec::Configuration
    get integration_guide_path

    expect(response.body).to include(configuration::DEFAULT_OUTPUT_PATH),
          "the replay queue is #{configuration::DEFAULT_OUTPUT_PATH} in the gem"
    expect(response.body).to include(configuration::DEFAULT_LOCAL_OUTPUT_PATH),
          "the no-key development record is #{configuration::DEFAULT_LOCAL_OUTPUT_PATH} in the gem"
  end

  # @intent: {"entity": "GET /docs/integrate", "action": "omit removed gem strings", "behavior": "none of the banned strings the gem has removed \u2014 specguard-rspec, validated in Ruby, vendored Ruby, require-validator \u2014 appear anywhere on the page", "layer": "request"}
  it "carries nothing the gem has removed" do
    get integration_guide_path

    present = BANNED_STRINGS.keys.select { |stale| response.body.include?(stale) }
    expect(present).to be_empty,
          "stale on the page: #{present.map { |s| "#{s} (#{BANNED_STRINGS[s]})" }.join('; ')}"
  end

  # @intent: {"entity": "GET /docs/integrate", "action": "name current client", "behavior": "the page includes the strings specguard-ruby and Minitest, documenting the renamed client for both Ruby frameworks", "layer": "request"}
  it "documents the client under its current name, for both Ruby frameworks" do
    get integration_guide_path

    expect(response.body).to include("specguard-ruby")
    expect(response.body).to include("Minitest")
  end

  # @intent: {"entity": "GET /docs/integrate", "action": "state the loss arm, not an unconditional promise", "behavior": "the page neither promises replay-queue recovery unconditionally (the old 'so a run survives a network blip' sentence) nor omits the double-failure arm: when the replay queue cannot be written either, the page states that the run's telemetry was lost", "layer": "request"}
  it "does not promise queue recovery unconditionally, and states the double-failure loss arm" do
    get integration_guide_path

    # Negative-first, because every positive clause on this page ("specguard-ingest",
    # "log/test_results.jsonl", "replay queue") is already true on a page that collapsed both
    # delivery arms into one promise — which is exactly how the four name-checking examples
    # above missed that drift. The clients split the arms (specguard-rspec formatter.rb
    # sink_clause; specguard-ts transport.ts outcome "lost"): the queue line written means the
    # run can be re-delivered; the queue not written either means the telemetry is gone.
    expect(response.body).not_to include("so a run survives a network blip"),
          "/docs/integrate promises queue recovery unconditionally again — false whenever the " \
          "replay queue itself cannot be written"

    expect(response.body).to include("telemetry was lost"),
          "/docs/integrate states only the recoverable arm — it never says what happens when " \
          "the replay queue cannot be written either"
  end

  # @intent: {"entity": "GET /docs/integrate", "action": "document the --drain replay flag and the cost of replaying without it", "behavior": "the page names --drain on both Ruby replay surfaces (the no-key alert's replay paragraph and the SPECGUARD_OUTPUT_PATH row), states that draining is opt-in and removes only the lines that invocation got a 202 for, and states the consequence of replaying without it: the accepted runs are re-sent, and a line with no ci_run_id becomes a second, duplicate run", "layer": "request"}
  it "documents --drain on the Ruby replay surfaces, with its accepted-lines-only scope and the duplicate-run consequence of replaying without it" do
    get integration_guide_path

    # Negative-first, because every positive token about replay on this page ("specguard-ingest",
    # "log/test_results.jsonl", "re-delivers") is already true on the page that taught only the
    # bare re-send command — which is exactly the drift this seals: specguard-ruby 0.3.24
    # shipped --drain (SPGD-1450/1455/1456) and the page kept sending readers back to a gesture
    # that re-sends everything already accepted, so a replayed keyless line became a second
    # TestRun (Ingest::RunRecorder#create_run creates one per keyless POST).
    #
    # ⛔ Unlike every example above, --drain is deliberately a literal here, NEVER read from the
    # bundled gem: Gemfile.lock pins specguard-ruby 0.3.2, which predates the flag (published in
    # 0.3.24), so a gem-constant read would make this seal demand a flag the bundled dependency
    # does not have — and bumping the lock to light it is out of scope for a docs change.
    #
    # Both Ruby surfaces must name it — the replay paragraph and the SPECGUARD_OUTPUT_PATH row —
    # and each is asserted on its OWN element (Capybara.string, the scoped read
    # integration_guide_spec.rb already uses). A whole-page count cannot seal this pair: the
    # replay paragraph alone repeats --drain three times, so a "scan >= 2" stays green while the
    # row drops the flag entirely — the exact drift this example exists to catch, and it was
    # measured that way in review. (The refusal example's counts work only because each of its
    # phrases occurs once per surface; --drain does not.)
    page = Capybara.string(response.body)
    row = page.find(:xpath, "//tr[td[normalize-space()='SPECGUARD_OUTPUT_PATH']]")
    expect(row.text).to include("--drain"),
          "the SPECGUARD_OUTPUT_PATH row no longer names --drain — the page no longer says how " \
          "accepted lines leave the replay queue"
    para = page.find(:xpath, "//p[contains(., 'bundle exec specguard-ingest')]")
    expect(para.text).to include("specguard-ingest --drain"),
          "the Ruby replay paragraph no longer names the --drain command — the page is back to " \
          "teaching a re-delivery that re-sends every accepted run"

    # The consequence of replaying WITHOUT the flag: delivery does not consume the queue, so a
    # re-run re-sends the runs that already landed — and a line with no ci_run_id is not
    # reconciled to the run it already created, it becomes a new one.
    expect(response.body).to include("re-sends every line it reads"),
          "/docs/integrate does not state that replaying without --drain re-sends the runs " \
          "that already landed"
    expect(response.body).to include("second, duplicate run"),
          "/docs/integrate does not state that a replayed line with no ci_run_id becomes a " \
          "duplicate run"

    # The flag's scope, in the gem's own register: opt-in, and only the lines THAT invocation
    # got a 202 for leave the queue — refused and undelivered lines stay for the next attempt.
    expect(response.body).to include("only the lines that invocation got a 202 for"),
          "/docs/integrate does not state --drain's accepted-lines-only scope"
  end

  # @intent: {"entity": "GET /docs/integrate", "action": "state the keyless local sink's write-failure arm, not an unconditional promise", "behavior": "the page neither describes the keyless local write as unconditional (the old 'the run is written to a file' framing) nor omits the arm: when the local file cannot be written, the page states that the client prints one line naming the configured path (the clients' own warning wording) and that the test run is unaffected, while a successful write stays silent", "layer": "request"}
  it "does not promise the keyless local write unconditionally, and states its failure arm" do
    get integration_guide_path

    # Negative-first, because every positive token about this sink ("log/test_results.local.jsonl",
    # SPECGUARD_LOCAL_OUTPUT_PATH, "development record") is already true on a page that presented
    # the local write as something that always succeeds — which is exactly why the name-checking
    # examples above stayed green through that drift. The clients split the arms
    # (specguard-rspec formatter.rb append_local; specguard-ts transport.ts local branch): the
    # write succeeding is silent and ordinary; the write failing prints one line naming the
    # configured path and leaves the test run unaffected.
    expect(response.body).not_to include("the run is written to a file"),
          "/docs/integrate presents the keyless local write as unconditional again — false " \
          "whenever log/test_results.local.jsonl cannot be written"

    expect(response.body).to include("could not write telemetry"),
          "/docs/integrate states only the ordinary keyless arm — it never says what happens " \
          "when the local file cannot be written"

    expect(response.body).to include("nothing is printed"),
          "/docs/integrate no longer describes the successful keyless write as silent and " \
          "ordinary — the failure arm must not read as the usual case"
  end

  # @intent: {"entity": "GET /docs/integrate", "action": "hold the page against the ingest server's refusals", "behavior": "the page makes no unqualified per-field completeness promise and matches the server's current refusal contract: it names the line_number bound read from Ingest::Payload rather than a spec literal, states on both duration rows that the value must be finite as well as non-negative, and states that a NUL anywhere in the body \u2014 an unknown key's value included \u2014 is refused with a location-named entry, while a NUL-carrying 400 lists only the NUL entries, the other checks not running until a NUL-free resubmit returns the full list", "layer": "request"}
  it "matches the ingest server's current refusal contract, not last week's" do
    # Read from the server, never a literal here: the bound is derived from the column type's
    # own limit, so widening the int4 column changes what this expectation demands and reddens
    # the spec against a page still showing the old maximum. (`line_number_max` is private
    # because it is an implementation detail of one validator; the spec reads it through
    # `send` on a payload built from an empty body — which collects its errors without
    # raising, and only the bound is read.)
    line_number_max = Ingest::Payload.new({}).send(:line_number_max).to_s

    get integration_guide_path

    # Negative-first, because every positive token about the 400 ("details", "every failure",
    # "specs[0]") is already true on a page that promises the full list unconditionally — which
    # is exactly how this page stayed behind three validator fixes landed in one day. The
    # banned phrase is the unscoped completeness claim as it stood before the NUL short-circuit
    # existed: a revert of the rescoped wording reddens here.
    expect(response.body).not_to include("each field is checked independently"),
          "/docs/integrate promises the full details list unconditionally again — false while " \
          "a NUL in the body makes the endpoint list only the NUL entries"

    expect(response.body).to include(line_number_max),
          "the server refuses line_number above #{line_number_max} (read from " \
          "Ingest::Payload), which /docs/integrate does not state"

    # Both duration rows must state finiteness — `1e400` parses to Float::INFINITY and is
    # refused by the same non-negative arm, so "must not be negative" alone is not the
    # contract the server enforces.
    expect(response.body.scan("Must be a finite, non-negative number").length).to be >= 2,
          "both duration rows (the run's duration_seconds and the per-spec duration) must " \
          "state that the value must be finite as well as non-negative"

    # The indexed-string byte bound, read from the validator rather than retyped: changing
    # MAX_INDEXED_STRING_BYTES reddens this against a page still stating the old figure.
    max_bytes = Ingest::Payload::MAX_INDEXED_STRING_BYTES
    expect(response.body).to include("#{max_bytes} bytes"),
          "the server refuses btree-indexed strings above #{max_bytes} bytes (read from " \
          "Ingest::Payload), which /docs/integrate does not state"

    # The NUL refusal, worded as the server words its entries: the six characters \u0000, not
    # an actual NUL byte, which the page cannot render and the server never sends.
    expect(response.body).to include("\\u0000"),
          "/docs/integrate never states that a NUL (\\u0000) anywhere in the body is refused"
    expect(response.body).to include("NUL"),
          "/docs/integrate never names the NUL refusal"

    # The NUL-only arm, on both surfaces that make the completeness promise (the 400 response
    # row and the "If a run is refused" alert): a NUL-carrying body gets only the NUL entries,
    # and the NUL-free resubmit gets the full list.
    expect(response.body.scan("only the NUL entries").length).to be >= 2,
          "both completeness surfaces (the 400 row and the refusal alert) must state that a " \
          "NUL-carrying body is answered with only the NUL entries"
    expect(response.body.scan("gets the full list").length).to be >= 2,
          "both completeness surfaces (the 400 row and the refusal alert) must state that the " \
          "NUL-free resubmit gets the full list"
  end

  # @intent: {"entity": "GET /docs/integrate", "action": "document the sga_ agent-key ingest route", "behavior": "the page documents the repository-scoped ingest route read from the routes table, the runs.ingest permission read from RepositoryMembership::RUNS_INGEST, a SPECGUARD_REPOSITORY_ID row in the env-var table, and 403 and 404 rows inside the wire panel", "layer": "request"}
  it "documents the agent-key ingest route, its permission, its env var and its 403/404 refusals" do
    get integration_guide_path
    page = Capybara.string(response.body)

    # The route is read from the routes table, not retyped: the page spells the segment as
    # `<repository id>`, so the expectation rewrites the route's own `:repository_id` the same
    # way and a renamed or moved route reddens this against a page still showing the old URL.
    route = Rails.application.routes.routes.find do |candidate|
      candidate.verb == "POST" && candidate.defaults[:controller] == "api/v1/ingests" &&
        candidate.path.spec.to_s.include?(":repository_id")
    end
    expect(route).to be_present, "no repository-scoped POST route to api/v1/ingests exists any more"
    scoped_path = route.path.spec.to_s.delete_suffix("(.:format)").sub(":repository_id", "<repository id>")

    wire = page.find(:css, "#wire")
    agent_route = wire.find(:css, "#agent-key-route")
    expect(agent_route.text.squish).to include(scoped_path),
          "the #wire panel does not document the repository-scoped route #{scoped_path} " \
          "(read from the routes table) that an sga_ key must post to"

    # The permission, read from the constant the server checks.
    expect(agent_route.text.squish).to include(RepositoryMembership::RUNS_INGEST),
          "the agent-key route does not name the #{RepositoryMembership::RUNS_INGEST} permission " \
          "the server requires"

    # ⛔ A literal on purpose, NEVER read from the bundled gem: Gemfile.lock pins specguard-ruby
    # 0.3.2, which predates REPOSITORY_ID_KEYS, so a gem-constant read would not exist here —
    # and `gem_environment_variables` above therefore cannot go red for this variable. This
    # assertion is the interim guard; bumping the lock and teaching that helper to read the
    # constant is the follow-up.
    row = page.find(:xpath, "//tr[td[normalize-space()='SPECGUARD_REPOSITORY_ID']]")
    expect(row.text).to include("sga_"),
          "the SPECGUARD_REPOSITORY_ID row does not say it applies to sga_ agent keys"

    # 403 and 404 rows, scoped to the wire panel (the page has no other status table) and to the
    # agent route: the 404 wording must not claim a distinguishable "not allowed".
    %w[403 404].each do |status|
      status_row = wire.find(:xpath, ".//tr[td[normalize-space()='#{status}']]")
      expect(status_row.text).to include("Agent-key route only"),
            "the #{status} row in the #wire panel is not scoped to the agent-key route"
    end
    expect(wire.find(:xpath, ".//tr[td[normalize-space()='403']]").text.squish).to include("does not hold"),
          "the 403 row does not say the key covers the repository but lacks the permission"
    expect(wire.find(:xpath, ".//tr[td[normalize-space()='404']]").text.squish).to include("answered identically"),
          "the 404 row does not state that outside-the-set and nonexistent are indistinguishable"
  end

  # The agent-key contract the server now enforces (SPGD-2174, SPGD-2165): an sga_ key reaching one
  # repository needs none named; several answer a 400 listing names; the handle is owner/name or an
  # id. These phrases described the superseded contract and each one would tell a reader the
  # opposite of what the server does.
  STALE_AGENT_KEY_PHRASES = {
    "cannot say which one" => "an sga_ key reaching one repository needs no repository named",
    "segment-less" => "the plain /ingest and /coverage routes serve a single-repository sga_ key",
    "Letters, digits" => "SPECGUARD_REPOSITORY_ID takes owner/name as well as a numeric id"
  }.freeze

  # @intent: {"entity": "GET /docs/integrate", "action": "open with the shared Setup block", "behavior": "the first panel, Start here, opens with a Setup block naming SPECGUARD_ENDPOINT, SPECGUARD_API_KEY and SPECGUARD_REPOSITORY_ID and one answered question that points at latest_run.slowest_examples", "layer": "request"}
  it "opens with a Setup block that names both variables and answers one example question" do
    get integration_guide_path
    page = Capybara.string(response.body)

    first_panel = page.first(:css, "#start-here")
    expect(first_panel).to be_present

    setup = first_panel.find(:css, "#setup")
    expect(first_panel.first(:css, "div.space-y-4 > *")[:id]).to eq("setup"),
          "the Setup block is not the first content of Start here"

    text = setup.text.squish
    expect(text).to include("SPECGUARD_ENDPOINT", "SPECGUARD_API_KEY", "SPECGUARD_REPOSITORY_ID")
    expect(text).to include("owner/name")
    expect(text).to include("Which tests are slowest?")
    expect(text).to include("/api/v1/repository")
    expect(text).to include("latest_run.slowest_examples")
    %w[file_path line_number duration_seconds].each do |field|
      expect(text).to include(field)
    end
  end

  # The example's field names are read off a real response, so renaming one in the serializer
  # reddens this rather than leaving the page naming a key the endpoint no longer serves.
  # @intent: {"entity": "GET /docs/integrate", "action": "name only fields the repository endpoint serves", "behavior": "the slowest_examples row keys the Setup example names are present in latest_run.slowest_examples.rows of the live GET /api/v1/repository answer", "layer": "request"}
  it "names, in its Setup example, row fields the live repository endpoint serves" do
    repository = create_repository
    key = repository.api_keys.create!
    run = create_test_run(repository: repository, commit_sha: "setupexample1", branch: "main",
                          total_specs_count: 1, duration_seconds: 2.0)
    run.spec_observations.create!(
      repository: repository, example_id: "./spec/a_spec.rb[1:1]", file_path: "spec/a_spec.rb",
      spec_file_path: "spec/a_spec.rb", line_number: 1, status: "unannotated", duration_seconds: 1.5,
      name: "is slow", outcome: "passed"
    )

    get "/api/v1/repository", headers: { "Authorization" => "Bearer #{key.raw_token}" }
    row = response.parsed_body.dig("latest_run", "slowest_examples", "rows")&.first
    expect(row).to be_present, "the probe run served no slowest_examples row to check the page against"

    get integration_guide_path
    setup = Capybara.string(response.body).find(:css, "#setup-example").text.squish
    %w[file_path line_number duration_seconds].each do |field|
      expect(row.keys).to include(field)
      expect(setup).to include(field)
    end
  end

  # @intent: {"entity": "GET /docs/integrate", "action": "describe the current agent-key repository contract", "behavior": "the page no longer carries any phrase of the superseded agent-key contract and says an sga_ key reaching one repository needs no repository named, while several get a 400 listing names and owner/name is accepted", "layer": "request"}
  it "states the current agent-key contract and none of the superseded phrases" do
    get integration_guide_path
    text = Capybara.string(response.body).text.squish

    STALE_AGENT_KEY_PHRASES.each_key do |phrase|
      expect(text).not_to include(phrase),
            "/docs/integrate still says #{phrase.inspect}; the server contract is now: " \
            "#{STALE_AGENT_KEY_PHRASES.fetch(phrase)}"
    end

    pointer = Capybara.string(response.body).find(:css, "#agent-key-pointer").text.squish
    expect(pointer).to include("exactly one repository needs no repository named")
    route = Capybara.string(response.body).find(:css, "#agent-key-route").text.squish
    expect(route).to include("reaches exactly one").and include("listing their names").and include("owner%2Fname")
    expect(Capybara.string(response.body).find(:css, "#coverage-agent-key-route").text.squish)
      .to include("needs no repository named").and include("owner/name")
    row = Capybara.string(response.body).find(:xpath, "//tr[td[normalize-space()='SPECGUARD_REPOSITORY_ID']]")
    expect(row.text.squish).to include("owner/name").and include("needs no repository named")
  end

  # Negative control for the example above: the matcher has to be able to fail. Run against the
  # superseded wording it finds each stale phrase, so an empty result on the real page is a finding
  # about the page and not a property of the check.
  it "would catch each superseded phrase if it came back" do
    superseded = "it cannot say which one. The segment-less route. Letters, digits, - and _ only."
    expect(STALE_AGENT_KEY_PHRASES.keys.select { |phrase| superseded.include?(phrase) })
      .to match_array(STALE_AGENT_KEY_PHRASES.keys)
  end

  # ⛔ The MCP bridge (npm `specguard-mcp`) is NOT bundled with this application — unlike the gem
  # above it cannot be read at test time, so this list is a hand-pinned COPY of the bridge's tool
  # names and credential families, and all it does is narrow drift to one named place: the bridge
  # gaining or dropping a tool does NOT redden this suite by itself. Whoever bumps the pinned
  # version must re-read the bridge README's environment-variable table (`npm pack
  # specguard-mcp@<version>`, then `package/README.md`) and reconcile this list and the #mcp panel.
  MCP_BRIDGE_VERSION = "0.1.64"
  MCP_BRIDGE_TOOLS = %w[
    get_repository_overview near_duplicate_clusters find_tests_near_behavior
    lint_intent_annotations get_intent_schema get_server_version
    list_repositories registrable_repositories add_repository rename_repository remove_repository
    create_repository_api_key list_repository_api_keys revoke_repository_api_key
    list_repository_agent_keys list_repository_agent_keys_presented_revoked revoke_repository_agent_key
    list_repository_members add_repository_member update_repository_member_permissions
    remove_repository_member
  ].freeze
  MCP_BRIDGE_VARIABLES = %w[
    SPECGUARD_API_KEY SPECGUARD_USER_API_KEY SPECGUARD_AGENT_API_KEY SPECGUARD_TIMEOUT_MS
  ].freeze

  # @intent: {"entity": "GET /docs/integrate", "action": "document the MCP bridge's tools and credential slots", "behavior": "the #mcp panel no longer says the bridge exposes two things, names every one of the 21 tools of the pinned specguard-mcp version and each of the SPECGUARD_API_KEY, SPECGUARD_USER_API_KEY, SPECGUARD_AGENT_API_KEY and SPECGUARD_TIMEOUT_MS variables, and states the credential per tool family: sgk_ for the default repository reads, sga_ preferred or sgu_ for repository-keyed reads and administration, sgu_ for registration, and no key for the contract tools", "layer": "request"}
  it "documents every tool and credential slot of the pinned MCP bridge in the #mcp panel" do
    expect(MCP_BRIDGE_TOOLS.size).to eq(21)

    get integration_guide_path
    panel = Capybara.string(response.body).find(:css, "#mcp")
    text = panel.text.squish
    reread = "re-read the specguard-mcp@#{MCP_BRIDGE_VERSION} README environment-variable table " \
             "(npm pack specguard-mcp@#{MCP_BRIDGE_VERSION}) and bring the #mcp panel and " \
             "MCP_BRIDGE_TOOLS in line"

    expect(text).not_to include("two things"),
          "the #mcp panel is back to describing a two-tool bridge — #{reread}"

    # Compare the SET of tools the panel's table rows name against the pin. A substring test
    # would be vacuous for names that are prefixes of other tools (remove_repository inside
    # remove_repository_member, list_repository_agent_keys inside ..._presented_revoked,
    # add_repository inside add_repository_member), and a set comparison also catches a tool
    # added to the panel but not to the pin.
    panel_tools = panel.all(:xpath, ".//tr/td[1]").map { |cell| cell.text.squish }
    missing_tools = MCP_BRIDGE_TOOLS - panel_tools
    extra_tools = panel_tools - MCP_BRIDGE_TOOLS
    expect(missing_tools).to be_empty,
          "the #mcp panel does not name #{missing_tools.join(', ')} — #{reread}"
    expect(extra_tools).to be_empty,
          "the #mcp panel lists #{extra_tools.join(', ')}, which MCP_BRIDGE_TOOLS does not pin — #{reread}"

    missing_variables = MCP_BRIDGE_VARIABLES.reject { |name| text.include?(name) }
    expect(missing_variables).to be_empty,
          "the #mcp panel does not mention #{missing_variables.join(', ')} — #{reread}"

    # The three credential families, each read from the tool's own row: a reader who sets the
    # wrong key slot gets a "not set"-class refusal, so the row must say which slot it wants.
    credential = lambda do |tool|
      panel.find(:xpath, ".//tr[td[normalize-space()='#{tool}']]").text.squish
    end
    expect(credential.call("get_repository_overview")).to include("sgk_").and(include("sga_")),
          "get_repository_overview answers the sgk_ key by default and sga_/sgu_ with a repository — #{reread}"
    expect(credential.call("list_repository_members")).to include("sga_ (preferred)").and(include("sgu_")),
          "the members tools answer sga_ (preferred) or sgu_ — #{reread}"
    expect(credential.call("add_repository")).to include("sgu_").and(satisfy { |row| !row.include?("sga_") }),
          "add_repository needs a person's sgu_ key only — #{reread}"
    expect(credential.call("get_intent_schema")).to include("no key"),
          "get_intent_schema sends no key — #{reread}"
  end

  # @intent: {"entity": "GET /docs/integrate", "action": "document the one-variable MCP bridge setup", "behavior": "the #mcp registration config carries SPECGUARD_ENDPOINT, exactly one API-key variable (SPECGUARD_API_KEY) and the lint command, and the panel prose says one key of any kind is recognised from its prefix, that the two older variable names are still honoured, and no longer tells the reader to keep one key slot and delete another", "layer": "request"}
  it "presents the #mcp registration as SPECGUARD_ENDPOINT plus one SPECGUARD_API_KEY of any kind" do
    get integration_guide_path
    panel = Capybara.string(response.body).find(:css, "#mcp")
    text = panel.text.squish

    config_text = panel.all(:css, "code").map(&:text).find { |code| code.include?("mcpServers") }
    expect(config_text).to be_present, "the #mcp panel carries no MCP registration config"
    env = JSON.parse(config_text).dig("mcpServers", "specguard", "env")
    expect(env.keys).to match_array(%w[SPECGUARD_ENDPOINT SPECGUARD_API_KEY SPECGUARD_LINT_COMMAND]),
          "the registration config's env must carry the endpoint, one API-key variable and the lint command"

    expect(text).not_to include("Keep the key slot you hold")
    expect(text).not_to include("Set only the ones your tools need")
    expect(text).to include("any kind").and(include("recognises which it is from its prefix"))
    expect(text).to include("the same key works under either name")
  end

  # @intent: {"entity": "GET /docs/integrate", "action": "show a worked question in the #mcp panel", "behavior": "the #mcp panel answers 'Which tests are slowest?' with get_repository_overview and latest_run.slowest_examples, naming the row fields file_path, line_number and duration_seconds that the overview serves", "layer": "request"}
  it "answers 'Which tests are slowest?' in the #mcp panel with the slowest_examples row fields" do
    get integration_guide_path
    example = Capybara.string(response.body).find(:css, "#mcp #mcp-setup-example").text.squish

    expect(example).to include("Which tests are slowest?")
    expect(example).to include("get_repository_overview").and(include("latest_run.slowest_examples"))
    %w[file_path line_number duration_seconds].each { |field| expect(example).to include(field) }
  end

  # @intent: {"entity": "GET /docs/integrate", "action": "describe the find_tests_near_behavior tool in the #mcp panel", "behavior": "the find_tests_near_behavior row presents the tool as a ranked read that is not a coverage verdict and never as a way to check whether something is already tested, matching the tool's own description, the bridge README and NearProbe, which all disclaim that verdict", "layer": "request"}
  it "does not sell find_tests_near_behavior as an already-tested check in the #mcp panel" do
    get integration_guide_path
    panel = Capybara.string(response.body).find(:css, "#mcp")
    row = panel.find(:xpath, ".//tr[td[normalize-space()='find_tests_near_behavior']]").text.squish

    expect(row).not_to match(/already tested/i),
          "the find_tests_near_behavior row promises an 'already tested' check, a verdict the tool " \
          "never gives (see NearProbe, the bridge README and the tool description)"
    expect(row).to include("a ranked read, not a coverage verdict"),
          "the find_tests_near_behavior row must carry the disclaimer that a near hit is not coverage"
  end
end
