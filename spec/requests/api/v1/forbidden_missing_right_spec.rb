# frozen_string_literal: true

require "rails_helper"

# SPGD-2161 — the 403 body names the missing right and the next step. Every capability refusal
# on the machine API used to render one generic sentence; `RepositoryAuthorization#authorize_
# repository!` now raises with the capability whose check refused, and `Api::BaseController#
# render_not_authorized` composes a body that says WHICH permission was missing (`reason` +
# `permission`) and what to do about it — ask the repository owner for a personal key, mint a
# new agent key for an `sga_` credential whose permission set is fixed when the key is minted.
# The owner-only sentinel (`:owner`, the rename gate) has no stored permission to name, so its
# body carries `reason: "owner_only"` and no `permission` key at all.
#
# One example per capability reachable over the API — `keys.manage`, `members.manage`,
# `repo.delete`, `runs.ingest` and the owner-only rename — with person and agent variants
# where both credentials can reach the arm. Reachability per capability, which is why the
# variants are not a full cross-product: `runs.ingest` is answerable only under an `sga_`
# key (a `sgu_` key is 401 at the door and an `sgk_` key's authentication IS its
# authorization), and the owner-only rename refuses an agent credential earlier, at
# `require_person_credential`. The named permission is the one the caller's own request
# required, and only an existing member reaches the 403 arm, so nothing new is disclosed;
# the body never lists what the key does hold.
#
# The existing 403 specs (members, agent keys, runs, admin, rename, ingest) assert
# `error: "forbidden"` only and still pass; the non-member 404 arm is pinned there and
# re-asserted here once, to keep the fork visible in the same file as the 403 it frames.
RSpec.describe "API v1 — the 403 body names the missing right", type: :request do
  let(:owner) { create_user(github_uid: "6001", github_handle: "repo-owner") }
  let(:repository) { create_repository(user: owner, github_full_name: "acme/billing-service") }

  let!(:member) { create_user(github_uid: "6002", github_handle: "view-only") }
  let!(:member_key) { create_user_api_key(user: member) }
  before { create_membership(repository: repository, user: member, permissions: %w[view]) }

  let!(:stranger) { create_user(github_uid: "6003", github_handle: "locutus") }
  let!(:stranger_key) { create_user_api_key(user: stranger) }

  # The minimal agent grant: the repository set alone, no permission ticked. Minted by the
  # repository's owner, the only minter the reachability bound allows for this repository.
  let!(:agent_key) do
    create_agent_api_key(user: owner, repositories: [repository], permissions: [])
  end

  def keys_path(repo = repository) = "/api/v1/repositories/#{repo.id}/api_keys"
  def members_path(repo = repository) = "/api/v1/repositories/#{repo.id}/members"
  def repository_path(repo = repository) = "/api/v1/repositories/#{repo.id}"
  def ingest_path(repo = repository) = "/api/v1/repositories/#{repo.id}/ingest"
  def coverage_path(repo = repository) = "/api/v1/repositories/#{repo.id}/coverage"

  describe "keys.manage" do
    # @intent: { entity: "api forbidden body", action: "name the missing permission to a person", behavior: "a personal key lacking keys.manage is refused 403 with reason missing_permission, permission keys.manage and the ask-the-owner step", layer: "request" }
    it "names keys.manage and the ask-the-owner step for a personal key" do
      post keys_path, headers: bearer(member_key.raw_token)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include(
        "error" => "forbidden",
        "reason" => "missing_permission",
        "permission" => "keys.manage"
      )
      expect(response.parsed_body["message"]).to include("`keys.manage`")
      expect(response.parsed_body["message"]).to include("Ask the repository owner to grant it.")
      expect(response.parsed_body["message"]).not_to include("mint a new agent key")
    end

    # @intent: { entity: "api forbidden body", action: "name the missing permission to an agent", behavior: "an agent key lacking keys.manage is refused 403 naming the permission and the mint-a-new-key step its fixed permission set owes", layer: "request" }
    it "names keys.manage and the mint-a-new-key step for an agent key" do
      post keys_path, headers: bearer(agent_key.raw_token)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include(
        "error" => "forbidden",
        "reason" => "missing_permission",
        "permission" => "keys.manage"
      )
      expect(response.parsed_body["message"]).to include("`keys.manage`")
      expect(response.parsed_body["message"]).to include("permissions are fixed when it is minted")
      expect(response.parsed_body["message"]).to include("mint a new agent key")
      expect(response.parsed_body["message"]).not_to include("Ask the repository owner")
    end
  end

  describe "members.manage" do
    # @intent: { entity: "api forbidden body", action: "name the missing member permission", behavior: "a personal key lacking members.manage is refused 403 with permission members.manage and the ask-the-owner step", layer: "request" }
    it "names members.manage and the ask-the-owner step for a personal key" do
      get members_path, headers: bearer(member_key.raw_token)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include(
        "error" => "forbidden",
        "reason" => "missing_permission",
        "permission" => "members.manage"
      )
      expect(response.parsed_body["message"]).to include("`members.manage`")
      expect(response.parsed_body["message"]).to include("Ask the repository owner to grant it.")
    end

    # @intent: { entity: "api forbidden body", action: "name the missing member permission to an agent", behavior: "an agent key lacking members.manage is refused 403 naming the permission and the mint-a-new-key step", layer: "request" }
    it "names members.manage and the mint-a-new-key step for an agent key" do
      get members_path, headers: bearer(agent_key.raw_token)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include(
        "error" => "forbidden",
        "reason" => "missing_permission",
        "permission" => "members.manage"
      )
      expect(response.parsed_body["message"]).to include("`members.manage`")
      expect(response.parsed_body["message"]).to include("mint a new agent key")
    end
  end

  describe "repo.delete" do
    # @intent: { entity: "api forbidden body", action: "name the missing delete permission", behavior: "a personal key lacking repo.delete is refused 403 with permission repo.delete and the ask-the-owner step", layer: "request" }
    it "names repo.delete and the ask-the-owner step for a personal key" do
      delete repository_path, headers: bearer(member_key.raw_token)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include(
        "error" => "forbidden",
        "reason" => "missing_permission",
        "permission" => "repo.delete"
      )
      expect(response.parsed_body["message"]).to include("`repo.delete`")
      expect(response.parsed_body["message"]).to include("Ask the repository owner to grant it.")
    end

    # @intent: { entity: "api forbidden body", action: "name the missing delete permission to an agent", behavior: "an agent key lacking repo.delete is refused 403 naming the permission and the mint-a-new-key step", layer: "request" }
    it "names repo.delete and the mint-a-new-key step for an agent key" do
      delete repository_path, headers: bearer(agent_key.raw_token)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include(
        "error" => "forbidden",
        "reason" => "missing_permission",
        "permission" => "repo.delete"
      )
      expect(response.parsed_body["message"]).to include("`repo.delete`")
      expect(response.parsed_body["message"]).to include("mint a new agent key")
    end
  end

  describe "runs.ingest" do
    # The ingest gate runs before the body is read, so an empty POST is enough to reach it.
    # @intent: { entity: "api forbidden body", action: "name the missing ingest permission", behavior: "an agent key lacking runs.ingest is refused 403 naming the permission and the mint-a-new-key step at the ingest route", layer: "request" }
    it "names runs.ingest and the mint-a-new-key step at the ingest route" do
      post ingest_path, headers: bearer(agent_key.raw_token)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include(
        "error" => "forbidden",
        "reason" => "missing_permission",
        "permission" => "runs.ingest"
      )
      expect(response.parsed_body["message"]).to include("`runs.ingest`")
      expect(response.parsed_body["message"]).to include("mint a new agent key")
    end

    # @intent: { entity: "api forbidden body", action: "name the missing ingest permission on coverage", behavior: "an agent key lacking runs.ingest is refused 403 naming the same permission at the coverage route", layer: "request" }
    it "names the same permission at the coverage route" do
      post coverage_path, headers: bearer(agent_key.raw_token)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include(
        "error" => "forbidden",
        "reason" => "missing_permission",
        "permission" => "runs.ingest"
      )
    end
  end

  describe "owner-only rename" do
    # @intent: { entity: "api forbidden body", action: "mark the owner-only refusal", behavior: "a non-owner member's rename is refused 403 with reason owner_only, the reserved-for-the-owner sentence and no permission key", layer: "request" }
    it "answers reason owner_only with no permission key for a non-owner member" do
      patch repository_path, params: { github_full_name: "acme/renamed" },
                             headers: bearer(member_key.raw_token)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include(
        "error" => "forbidden",
        "reason" => "owner_only"
      )
      expect(response.parsed_body).not_to have_key("permission")
      expect(response.parsed_body["message"]).to include("reserved for the repository owner")
    end
  end

  describe "the fork the 403 sits in" do
    # @intent: { entity: "api forbidden body", action: "keep the non-member 404", behavior: "a non-member is answered the unchanged 404 body, never the naming 403", layer: "request" }
    it "still answers a non-member the unchanged 404 body" do
      get members_path, headers: bearer(stranger_key.raw_token)

      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to include("error" => "not_found")
      expect(response.parsed_body).not_to have_key("reason")
      expect(response.parsed_body["message"]).not_to include("permission")
    end
  end
end
