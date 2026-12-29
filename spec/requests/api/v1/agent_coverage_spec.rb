# frozen_string_literal: true

require "rails_helper"

# SPGD-2152 — the `sga_` agent credential at `POST /api/v1/repositories/:repository_id/coverage`.
#
# The fork is `agent_ingest_spec.rb`'s, reused rather than re-decided: the repository is a PATH
# SEGMENT (the credential covers a set and cannot say which one), the gate is the SAME
# `runs.ingest` permission the ingest route answers — a coverage upload is telemetry delivered
# INTO a run, so no new permission is minted — and the boundary shapes are the standard fork:
# outside the key's repository set a 404, inside it without the permission a 403, and a path
# without the segment a legible 400.
RSpec.describe "POST /api/v1/repositories/:repository_id/coverage — the agent credential", type: :request do
  let(:person) { create_user(github_uid: "9101", github_handle: "agent-owner") }
  let(:repository) { create_repository(user: person) }
  let(:ingest_permission) { RepositoryMembership::RUNS_INGEST }
  let!(:test_run) do
    create_test_run(repository: repository, commit_sha: "feedfacecafebabe", total_specs_count: 3)
  end

  # Eager, for the reason `agent_ingest_spec.rb` gives: a lazily-minted key inside a measured
  # or counted block would count against the request.
  let!(:agent_key) do
    create_agent_api_key(user: person, repositories: [repository], permissions: [ingest_permission])
  end

  def agent_coverage(body, key: agent_key, repository_id: repository.id)
    post "/api/v1/repositories/#{repository_id}/coverage",
         params: body.to_json,
         headers: { "Content-Type" => "application/json" }
           .merge(key ? bearer(key.raw_token) : {})
  end

  def coverage_report(commit_sha: "feedfacecafebabe", files: {})
    { commit_sha: commit_sha, coverage: files }
  end

  def file(lines:, branches: nil)
    { "lines" => lines, "branches" => branches }.compact
  end

  describe "a key covering the repository and holding runs.ingest" do
    # @intent: { entity: "AgentApiKey", action: "upload coverage", behavior: "an sga_ key covering the repository and holding runs.ingest POSTs a valid report to the path-segment route and gets 202 with the report stored against that repository", layer: "request" }
    it "stores the report against the repository the path names" do
      expect { agent_coverage(coverage_report(files: { "app/models/user.rb" => file(lines: [1, 0, nil]) })) }
        .to change(CoverageReport, :count).by(1)

      expect(response).to have_http_status(:accepted)
      expect(CoverageReport.last.repository).to eq(repository)
    end

    # @intent: { entity: "AgentApiKey", action: "pick the repository by path", behavior: "a key covering two repositories stores the report on the one the path names", layer: "request" }
    it "writes to the named repository when the key covers several" do
      second = create_repository(user: person, github_full_name: "acme/second")
      second_run = create_test_run(repository: second, commit_sha: "feedfacecafebabe")
      key = create_agent_api_key(user: person, repositories: [repository, second],
                                 permissions: [ingest_permission])

      agent_coverage(coverage_report(files: { "app/models/user.rb" => file(lines: [1]) }),
                     key: key, repository_id: second.id)

      expect(response).to have_http_status(:accepted)
      expect(CoverageReport.last.test_run).to eq(second_run)
      expect(response.parsed_body["repository"]).to eq("acme/second")
    end

    # @intent: { entity: "AgentApiKey", action: "refuse a run that was never ingested", behavior: "a report naming an unknown commit is refused with not_found and no TestRun is fabricated", layer: "request" }
    it "refuses a report whose run does not exist, fabricating nothing" do
      expect {
        agent_coverage(coverage_report(commit_sha: "0000000000000000",
                                       files: { "app/models/user.rb" => file(lines: [1]) }))
      }.not_to change(TestRun, :count)

      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["message"]).to include("ingest the run first")
    end
  end

  describe "the boundary" do
    # @intent: { entity: "AgentApiKey", action: "refuse a key without the permission", behavior: "an sga_ key covering the repository but holding no runs.ingest is refused 403", layer: "request" }
    it "answers 403 for a key inside the set without runs.ingest" do
      reader = create_agent_api_key(user: person, repositories: [repository], permissions: [])

      agent_coverage(coverage_report(files: { "app/models/user.rb" => file(lines: [1]) }), key: reader)

      expect(response).to have_http_status(:forbidden)
      expect(CoverageReport.count).to eq(0)
    end

    # @intent: { entity: "AgentApiKey", action: "refuse a repository outside the set", behavior: "an sga_ key whose set does not cover the repository named in the path is refused 404", layer: "request" }
    it "answers 404 for a repository outside the key's set" do
      foreign = create_repository(user: create_user(github_uid: "202", github_handle: "not-yours"),
                                  github_full_name: "acme/foreign-coverage-repo")

      agent_coverage(coverage_report(files: { "app/models/user.rb" => file(lines: [1]) }),
                     repository_id: foreign.id)

      expect(response).to have_http_status(:not_found)
    end

    # @intent: { entity: "AgentApiKey", action: "upload coverage without naming a sole repository", behavior: "an sga_ key covering one repository with runs.ingest uploads at the segment-less route and the report is stored against that repository", layer: "request" }
    it "accepts the segment-less route when the key covers exactly one repository" do
      post "/api/v1/coverage",
           params: coverage_report(files: { "app/models/user.rb" => file(lines: [1]) }).to_json,
           headers: { "Content-Type" => "application/json" }.merge(bearer(agent_key.raw_token))

      expect(response).to have_http_status(:accepted)
      expect(CoverageReport.sole.repository).to eq(repository)
      expect(response.parsed_body["repository"]).to eq(repository.github_full_name)
    end

    # @intent: { entity: "AgentApiKey", action: "withhold coverage from a sole-repository key lacking the right", behavior: "an sga_ key covering one repository without runs.ingest is refused 403 naming runs.ingest at the segment-less coverage route", layer: "request" }
    it "answers the named-right 403 at the segment-less route without runs.ingest" do
      key = create_agent_api_key(user: person, repositories: [repository],
                                 permissions: [RepositoryMembership::KEYS_MANAGE])

      post "/api/v1/coverage", params: coverage_report.to_json,
                               headers: { "Content-Type" => "application/json" }.merge(bearer(key.raw_token))

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.to_s).to include("runs.ingest")
      expect(CoverageReport.count).to eq(0)
    end

    # @intent: { entity: "AgentApiKey", action: "refuse an unnamed repository for a multi-repository key", behavior: "an agent key covering two repositories at the path-less coverage route is refused 400 listing both full names and naming the segment route", layer: "request" }
    it "answers 400 listing the repositories when a several-repository key names none" do
      second = create_repository(user: person, github_full_name: "acme/coverage-second")
      key = create_agent_api_key(user: person, repositories: [repository, second],
                                 permissions: [ingest_permission])

      post "/api/v1/coverage",
           params: coverage_report.merge(repository_id: second.id).to_json,
           headers: { "Content-Type" => "application/json" }.merge(bearer(key.raw_token))

      expect(response).to have_http_status(:bad_request)
      expect(response.parsed_body).to include("error" => "bad_request", "reason" => "repository_required")
      message = response.parsed_body["details"].join
      expect(message).to include(repository.github_full_name, second.github_full_name)
      expect(message).to include("repositories/<owner/name>/coverage")
      expect(CoverageReport.count).to eq(0)
    end
  end

  describe "the sgk_ contract at the plural route" do
    # @intent: { entity: "AgentApiKey", action: "ignore a path under a repository key", behavior: "a sgk_ key POSTing to the segment route has the segment ignored and the report stored against the key's own repository", layer: "request" }
    it "ignores the path segment under a repository key, exactly as ingest does" do
      key = repository.api_keys.create!

      agent_coverage(coverage_report(files: { "app/models/user.rb" => file(lines: [1]) }), key: key)

      expect(response).to have_http_status(:accepted)
      expect(CoverageReport.last.repository).to eq(repository)
    end
  end
end
