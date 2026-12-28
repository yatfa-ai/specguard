# frozen_string_literal: true

# The payloads and snippets the public integration guide publishes.
#
# They live here rather than inline in `app/views/pages/integrate.html.erb` for two reasons, and
# the second is the one that matters.
#
# 1. `UI::CopyableCodeComponent(multiline: true)` renders inside `whitespace-pre`, so a snippet
#    indented to sit tidily in the surrounding ERB would copy to the reader's clipboard with that
#    indentation on every line. Built here, each string starts at column 0 and is pasteable as-is.
#
# 2. **The example payload is a fixture, not prose.** The guide's whole claim is that a payload
#    built strictly from what it publishes is accepted by the server; a claim about the wire
#    format written only as page copy is a claim nothing can check, and this document exists
#    precisely because the contract was previously unreadable and therefore unverifiable.
#    `spec/requests/integration_guide_spec.rb` reads {EXAMPLE_PAYLOAD} straight off the *rendered
#    page* — parsing the JSON out of the HTML by its element id — and POSTs it to
#    `/api/v1/ingest`, so the published document is checked against the endpoint rather than
#    against a copy of itself. Editing the payload below into something the server refuses fails
#    the suite.
#
# What is deliberately NOT here: the field tables. Those are the document's body text, they carry
# a sentence of reasoning per row, and moving them out of the template would leave the guide as a
# page of method calls. Only the copy-pasteable payloads live here.
module IntegrationGuideHelper
  # The element id the worked payload is rendered under, and the handle the verification spec
  # finds it by. Named as a constant so the spec cannot drift from the template by a typo.
  EXAMPLE_PAYLOAD_ELEMENT_ID = "ingest-example-payload"

  # One complete, minimal, *accepted* ingest body.
  #
  # Deliberately a Python suite. Nothing in the ingest path is Ruby- or RSpec-specific —
  # `Ingest::Payload#validate_file_path` requires a non-empty string and nothing more, and the
  # directory rollups are string manipulation on that path — and a worked example whose every path
  # ended in `_spec.rb` would teach the opposite by illustration while the prose said otherwise.
  #
  # It carries one annotated and one unannotated spec on purpose: that pair is what makes
  # `annotated_specs` and `annotated_ratio` in the 202 response mean something, and a suite
  # mid-adoption is the ordinary shape rather than the exception.
  #
  # It also carries all three of the fields `Ingest::Payload` never validates and
  # `Ingest::ObservationRecorder` nonetheless consumes — `id`, `spec_file_path` and `outcome`.
  # A reader who builds from this example gets them by default, which is the point: they are the
  # difference between a per-example row that can be re-delivered, attributed to the file that ran
  # it, and followed across runs, and one that cannot.
  EXAMPLE_PAYLOAD = {
    "commit_sha" => "9f2c1ab4e7d3c05f1b8a6d24e0937c5b1a2f8e6d",
    "branch" => "main",
    "ci_run_id" => "17442",
    "shard_id" => "1",
    "duration_seconds" => 42.5,
    "specs" => [
      {
        "id" => "tests/test_checkout_service.py::test_rejects_expired_card",
        "spec_file_path" => "tests/test_checkout_service.py",
        "file_path" => "tests/test_checkout_service.py",
        "line_number" => 12,
        "name" => "CheckoutService rejects an expired card",
        "duration" => 0.184,
        "outcome" => "passed",
        "status" => "annotated",
        "intent" => {
          "entity" => "CheckoutService",
          "action" => "checkout",
          "behavior" => "rejects the transaction on an expired card and emits a payment_failed event",
          "layer" => "unit",
          "preconditions" => ["card is on file", "card is expired"]
        }
      },
      {
        "id" => "tests/test_checkout_service.py::test_applies_discount_before_tax",
        "spec_file_path" => "tests/test_checkout_service.py",
        "file_path" => "tests/test_checkout_service.py",
        "line_number" => 19,
        "name" => "CheckoutService applies the discount before tax",
        "duration" => 0.031,
        "outcome" => "passed",
        "status" => "unannotated",
        "intent" => nil
      }
    ]
  }.freeze

  # The element id the coverage example is rendered under, and the handle the verification spec
  # finds it by — the sibling of {EXAMPLE_PAYLOAD_ELEMENT_ID}, named as a constant for the same
  # reason.
  COVERAGE_EXAMPLE_PAYLOAD_ELEMENT_ID = "coverage-example-payload"

  # One complete, minimal, *accepted* `POST /api/v1/coverage` body, in the SimpleCov JSON
  # formatter's `coverage.json` form: a `coverage` map keyed by source path, one file carrying
  # `lines` AND `branches` and one carrying `lines` only (the key omitted — never `null` — is how a
  # file says it has no branch data).
  #
  # It names the run by the SAME `commit_sha` and `ci_run_id` as {EXAMPLE_PAYLOAD}, so the two
  # published bodies pair up: ingest the first, then upload this one against it. That pairing is
  # also what `spec/requests/integration_guide_spec.rb` does — it reads both bodies off the
  # rendered page and posts them in that order — so editing either one into something the server
  # refuses, or into a pair that no longer names the same run, fails the suite.
  #
  # A Python suite for the same reason {EXAMPLE_PAYLOAD} is one: nothing in the coverage contract
  # is Ruby-specific, and the source paths are repo-relative strings.
  COVERAGE_EXAMPLE_PAYLOAD = {
    "commit_sha" => EXAMPLE_PAYLOAD.fetch("commit_sha"),
    "ci_run_id" => EXAMPLE_PAYLOAD.fetch("ci_run_id"),
    "coverage" => {
      "src/checkout/service.py" => {
        "lines" => [nil, 1, 1, 0, 3, nil],
        "branches" => [
          { "type" => "if", "start_line" => 3, "end_line" => 5, "coverage" => 1 },
          { "type" => "else", "start_line" => 3, "end_line" => 6, "coverage" => 0 }
        ]
      },
      "src/checkout/prices.py" => {
        "lines" => [1, 1, nil, 2]
      }
    }
  }.freeze

  # The `SPECGUARD_ENDPOINT` value for THIS installation: scheme and host, no trailing slash.
  #
  # SpecGuard is self-hostable, so this is never a constant — it is whatever host the reader is
  # reading the page on. `root_url` supplies that, and the strip matters: the gem joins
  # `/api/v1/ingest` onto whatever it is given, so a trailing slash would produce a double one.
  #
  # It lives here because four surfaces need the same value — the guide's own env-var table, the
  # agent prompt on the persistent repository page, the prompt on the one-shot reveal, and the
  # prompt on each row of the bulk registration summary — and a regex spelled out four times is four
  # chances to fix three of them. The prompt itself was already centralised for exactly this reason;
  # the endpoint it embeds deserves the same.
  def integration_guide_endpoint = root_url.sub(%r{/+\z}, "")

  def integration_guide_example_payload = JSON.pretty_generate(EXAMPLE_PAYLOAD)

  def integration_guide_coverage_example_payload = JSON.pretty_generate(COVERAGE_EXAMPLE_PAYLOAD)

  # The Gemfile entry, verbatim from the client gem's own README so the two cannot disagree.
  # `require: false` because the reporters are loaded by the test frameworks, not by Bundler.
  def integration_guide_gemfile_snippet
    <<~RUBY.strip
      # Gemfile
      group :test do
        gem "specguard-ruby", require: false
      end
    RUBY
  end

  def integration_guide_rspec_config_snippet
    <<~RUBY.strip
      # spec/spec_helper.rb
      require "specguard/rspec/formatter"

      RSpec.configure do |config|
        config.add_formatter(SpecGuard::RSpecFormatter)
      end
    RUBY
  end

  # The Minitest half of the same gem: no registration step at all — Minitest discovers
  # the reporter as a plugin from the load path, so `bundle exec` running the suite is the
  # whole integration. The explicit form is for runners where plugin discovery must not be
  # assumed (or plain ruby without Bundler): attach the plugin after minitest itself, or the
  # require opens a bare `module Minitest` with nothing in it.
  def integration_guide_minitest_snippet
    <<~RUBY.strip
      # The suite runner you already have — the gem's plugin attaches itself:
      bundle exec ruby test/all.rb

      # Or explicitly, where discovery must not be assumed:
      bundle exec ruby -rminitest -rminitest/specguard_plugin \
        -e 'Minitest.extensions << "specguard"; load ARGV[0]' test/all.rb
    RUBY
  end

  # The `.rspec` form of the same registration. The `--require` is not optional: RSpec resolves
  # `--format` against constants that are already loaded and cannot guess the path this one lives
  # at.
  def integration_guide_dot_rspec_snippet
    <<~CONFIG.strip
      # .rspec
      --require specguard/rspec/formatter
      --format SpecGuard::RSpecFormatter
    CONFIG
  end

  # A whole GitHub Actions step, because the two variables have to be set on the process that runs
  # the suite and a fragment leaves the reader to work out where they go.
  def integration_guide_github_actions_snippet(endpoint)
    <<~YAML.strip
      # .github/workflows/ci.yml
      - name: Run the test suite
        run: bundle exec rspec
        env:
          SPECGUARD_ENDPOINT: #{endpoint}
          SPECGUARD_API_KEY: ${{ secrets.SPECGUARD_API_KEY }}
    YAML
  end

  # The matrix case, which is the one that needs saying: GitHub Actions exports no per-leg index,
  # so `SPECGUARD_SHARD_ID` has to be fed from the matrix value itself.
  def integration_guide_sharded_actions_snippet
    <<~YAML.strip
      strategy:
        matrix:
          shard: [1, 2, 3, 4]
      steps:
        - name: Run the test suite
          run: bundle exec rspec
          env:
            SPECGUARD_SHARD_ID: ${{ matrix.shard }}
    YAML
  end

  def integration_guide_curl_snippet(endpoint)
    <<~SHELL.strip
      curl -sS -X POST #{endpoint}/api/v1/ingest \\
        -H "Authorization: Bearer $SPECGUARD_API_KEY" \\
        -H "Content-Type: application/json" \\
        --data @run.json
    SHELL
  end

  def integration_guide_coverage_curl_snippet(endpoint)
    <<~SHELL.strip
      curl -sS -X POST #{endpoint}/api/v1/coverage \\
        -H "Authorization: Bearer $SPECGUARD_API_KEY" \\
        -H "Content-Type: application/json" \\
        --data @coverage-report.json
    SHELL
  end

  # -- The TypeScript client (@yatfa/specguard on npm) ----------------------------
  #
  # One snippet per runner because the wiring differs in kind, not in spelling: node:test has no
  # config file, so the reporter is flags on the command line; Vitest and Jest take it in their
  # existing configs. Every snippet is column-0 here for the same reason the rest are — the copy
  # button must not paste the template's indentation.

  def integration_guide_ts_install_snippet
    <<~SHELL.strip
      npm install --save-dev @yatfa/specguard
    SHELL
  end

  # One invocation that runs unchanged from Node 20 (the package's engines floor) through 25:
  # a quoted directory argument resolves as a module and dies from Node 24.19, and a quoted glob
  # needs Node 22 — but the shell expands this unquoted glob into a plain file list on every
  # line, and destinations are PAIRED per reporter, which Node 23+ enforces and every version
  # accepts.
  def integration_guide_ts_nodetest_snippet
    <<~SHELL.strip
      node --test --test-reporter=spec --test-reporter-destination=stdout \\
        --test-reporter=./node_modules/@yatfa/specguard/dist/node-test/reporter.js \\
        --test-reporter-destination=stdout
    SHELL
  end

  def integration_guide_ts_vitest_snippet
    <<~TS.strip
      // vitest.config.ts
      import { defineConfig } from "vitest/config";

      export default defineConfig({
        test: {
          reporters: ["default", "@yatfa/specguard/vitest"],
          includeTaskLocation: true, // without this, Vitest reports no line numbers
        },
      });
    TS
  end

  def integration_guide_ts_jest_snippet
    <<~JS.strip
      // jest.config.mjs
      export default {
        reporters: ["default", "@yatfa/specguard/jest"],
        testLocationInResults: true, // without this, Jest reports no line numbers
      };
    JS
  end

  def integration_guide_ts_actions_snippet(endpoint)
    <<~YAML.strip
      # .github/workflows/ci.yml
      - name: Run the test suite
        run: npm test   # the reporter is wired in the runner config above
        env:
          SPECGUARD_ENDPOINT: #{endpoint}
          SPECGUARD_API_KEY: ${{ secrets.SPECGUARD_API_KEY }}
    YAML
  end

  # The replay bin is the package's SECOND bin, so `npx @yatfa/specguard` alone would run the
  # first one (the lint CLI); `npm exec` names the bin explicitly. Verified against the registry
  # package, not a checkout.
  def integration_guide_ts_replay_snippet
    <<~SHELL.strip
      npm exec --package=@yatfa/specguard -- specguard-ingest log/test_results.jsonl
    SHELL
  end

  # Unlike the gem, the npm package does not download the validator binary itself — until an
  # npm-distributed prebuilt is published it resolves `validate-intent` only through
  # SPECGUARD_VALIDATE_INTENT. The gem's own auto-download (the cache default in the table
  # above) is one such binary, which is why the snippet points there. Verified end to end
  # against that cache: same schema digest on both sides.
  def integration_guide_ts_lint_snippet
    <<~SHELL.strip
      SPECGUARD_VALIDATE_INTENT=~/.cache/specguard-ruby/validate-intent/<tag>/validate-intent-linux-amd64 \\
        npx -y @yatfa/specguard lint
    SHELL
  end

  # The MCP bridge is on npm: `npx` fetches and runs it — no checkout, no build step, and no
  # absolute path for the config to go stale on. Verified against the registry package: it
  # answers a stdio `initialize` handshake.
  def integration_guide_mcp_install_snippet
    <<~SHELL.strip
      npx -y specguard-mcp
    SHELL
  end

  # `SPECGUARD_API_KEY` (sgk_, one repository) stays the default. `SPECGUARD_AGENT_API_KEY`
  # (sga_, a granted repository set) is the optional second slot: an agent holding only an sga_ key
  # needs it for the discovery/administration tools, and the bridge prefers it wherever a tool
  # answers either credential. `SPECGUARD_USER_API_KEY` (a person's key) is deliberately left out
  # of the copy-paste block — the panel prose names it for the reader who needs it.
  def integration_guide_mcp_config_snippet(endpoint)
    <<~JSON.strip
      {
        "mcpServers": {
          "specguard": {
            "command": "npx",
            "args": ["-y", "specguard-mcp"],
            "env": {
              "SPECGUARD_ENDPOINT": "#{endpoint}",
              "SPECGUARD_API_KEY": "sgk_…",
              "SPECGUARD_AGENT_API_KEY": "sga_…",
              "SPECGUARD_LINT_COMMAND": "bundle exec specguard-lint"
            }
          }
        }
      }
    JSON
  end

  # The copy-paste prompt that replaced the "Connect this repository" panel.
  #
  # == Why this is one method and not three blocks of template text
  #
  # It renders on three surfaces, split by whether the real token is on screen: the one-shot reveal
  # and each row of the bulk registration summary both inline it, so the prompt works exactly as
  # pasted, while the persistent repository page cannot, because only a digest is stored and a token
  # already shown once is unrecoverable. All three differ in *one paragraph* (`credential_line`).
  # Written three times they would differ in more than that within a release, and the one a reader
  # is likeliest to meet — the persistent one — is the one nobody re-reads.
  #
  # == Why it is short, and deliberately not the documentation
  #
  # It names the repository, states where the credential is, and sends the agent to the guide. It
  # does NOT restate the wire contract, the gem, or the annotation syntax: those live on a page that
  # is verified against the server (`spec/requests/integration_guide_spec.rb`), and a second copy
  # here would be an unverified one that goes stale silently. The guide URL is built from
  # `integration_guide_url`, never hand-written, so the prompt cannot outlive the page it points at.
  #
  # @param repository [Repository] the repository being wired up — named in the prompt because an
  #   agent may be pointed at a checkout it has to identify.
  # @param guide_url [String] absolute URL of the integration guide.
  # @param endpoint [String] this installation's base URL, no trailing slash.
  # @param token [String, nil] the raw credential when it is on screen, nil on every other render.
  def integration_guide_agent_prompt(repository:, guide_url:, endpoint:, token: nil)
    <<~PROMPT.strip
      Wire this project up to report its test runs to SpecGuard.

      Repository:  #{repository.github_full_name}
      Endpoint:    #{endpoint}
      #{credential_line(token)}

      Read #{guide_url} in full and follow it for whatever language and test framework
      this project actually uses. When you are done a CI run should reach
      #{endpoint}/api/v1/ingest and show up on the repository's SpecGuard page.
    PROMPT
  end

  private

  # The one paragraph those three surfaces differ in — and the split is 2-to-1 rather than even: the
  # one-shot reveal and each bulk summary row have the token, the persistent repository page does
  # not.
  #
  # The no-token wording says where the credential *is* rather than what it is, which is the only
  # honest thing the persistent page can say: `ApiKey` keeps a SHA-256 digest, so the server cannot
  # reproduce a token it has already shown. Naming the secret is also the more useful instruction of
  # the two — the agent's job is to get the value into CI, and on the token-bearing surfaces it is
  # already there.
  #
  # Written as heredocs and `chomp`ed rather than as one-line strings with `\n` in them, so the
  # continuation indent that lines the second line up under the first is visible here as the
  # alignment it is on the page.
  def credential_line(token)
    return <<~MISSING.chomp if token.blank?
      API key:     read it from the CI secret named SPECGUARD_API_KEY (SpecGuard stores
                   only a digest and cannot show an existing key again).
    MISSING

    <<~PRESENT.chomp
      API key:     #{token}
                   Store it as a CI secret named SPECGUARD_API_KEY. Do not commit it.
    PRESENT
  end
end
