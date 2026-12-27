# frozen_string_literal: true

require "rails_helper"

# SPGD-2165: a repository ROUTE SEGMENT accepts `owner/name` (URL-encoded) as well as the numeric
# id, on both credentials the sgu_/sga_ surface answers. Until this change a client that knew the
# `github_full_name` had to run `GET /api/v1/repositories` first to learn a numeric id it did not
# otherwise need; now the segment the resolver reads (`Repository.find_by_handle`, called from
# `UserRepositoriesController#show` and `RepositoryAuthorization#current_repository`) carries
# either spelling.
#
# ## The 404 contract is untouched, and that is the point of the negative examples
#
# The authorization step is unchanged, so a name outside the caller's reach answers the identical
# 404 an unreachable id does — the two negative examples below assert the BODIES are identical, not
# merely both 404, because that indistinguishability is the enumeration fence the surface
# documents (`Api::BaseController#authorized_repositories`, `#show`'s nil-is-404 note). The pinned
# sentence ("No repository with that id is available to this key.") is asserted by
# `agent_credential_spec.rb` and is not restated here.
RSpec.describe "API v1 — repository routes named by handle, SPGD-2165", type: :request do
  let(:person) { create_user(github_uid: "1001", github_handle: "octocat") }
  let(:stranger) { create_user(github_uid: "2002", github_handle: "hubot") }

  let!(:owned) { create_repository(user: person, github_full_name: "acme/billing-service") }
  let!(:dotted) { create_repository(user: person, github_full_name: "acme/tax.calc.js") }
  let!(:invisible) { create_repository(user: stranger, github_full_name: "acme/secret-payroll") }

  let(:user_api_key) { create_user_api_key(user: person) }
  # The minimal, read-only grant (`agent_credential_spec.rb`'s convention): the repository set
  # alone. `view` is implied by the set, and the show route bounds the agent read by the set, not
  # by a capability.
  let!(:agent_key) { create_agent_api_key(user: person, repositories: [owned, dotted]) }

  def get_repository(handle, token: user_api_key.raw_token)
    get "/api/v1/repositories/#{handle}", headers: bearer(token)

    response.parsed_body
  end

  # The segment arrives as ONE segment: the router matched the still-encoded path and unescaped
  # the capture, so `params[:id]` is the name the client sent — pinned here explicitly because the
  # whole feature rests on it (an alternative router would have delivered `%2F` split and made the
  # name lookup impossible without a route change).
  # @intent: { entity: "repository routes", action: "deliver the encoded name as one segment", behavior: "the router hands %2Fbilling to the resolver as one acme/billing segment and a dotted name whole with no format split", layer: "request" }
  it "routes the encoded handle as one segment, dotted names included" do
    expect(Rails.application.routes.recognize_path("/api/v1/repositories/acme%2Fbilling-service",
                                                   method: :get))
      .to include(controller: "api/v1/user_repositories", action: "show",
                  id: "acme/billing-service")

    recognized = Rails.application.routes.recognize_path("/api/v1/repositories/acme%2Ftax.calc.js",
                                                         method: :get)
    expect(recognized).to include(controller: "api/v1/user_repositories", action: "show",
                                  id: "acme/tax.calc.js")
    expect(recognized).not_to have_key(:format)
  end

  describe "GET /api/v1/repositories/:id under an sgu_ key" do
    # @intent: { entity: "repository overview", action: "serve by name", behavior: "the full-name spelling serves byte-identically the body the numeric id serves", layer: "request" }
    it "serves the same body for the encoded full name as for the numeric id" do
      by_id = get_repository(owned.id)
      by_name = get_repository("acme%2Fbilling-service")

      expect(response).to have_http_status(:ok)
      expect(by_name).to eq(by_id)
      expect(by_name.dig("repository", "full_name")).to eq("acme/billing-service")
    end

    # @intent: { entity: "repository overview", action: "resolve a dotted name", behavior: "a dotted github_full_name reaches the resolver whole and serves the repository it names", layer: "request" }
    it "resolves a dotted full name, which the router's default segment pattern would split" do
      by_name = get_repository("acme%2Ftax.calc.js")

      expect(response).to have_http_status(:ok)
      expect(by_name.dig("repository", "full_name")).to eq("acme/tax.calc.js")
    end

    # Case-insensitive because the uniqueness rule on `github_full_name` is — the resolver must
    # find `acme/billing-service` behind the spelling the caller typed, and serve the STORED
    # spelling, not echo the request's.
    # @intent: { entity: "repository overview", action: "resolve a mixed-case name", behavior: "a mixed-case spelling of the full name resolves and the body carries the stored spelling", layer: "request" }
    it "resolves a mixed-case spelling and serves the stored full name" do
      by_name = get_repository("ACME%2FBilling-Service")

      expect(response).to have_http_status(:ok)
      expect(by_name.dig("repository", "full_name")).to eq("acme/billing-service")
    end

    # The enumeration fence, at the new spelling: a repository that exists but is outside the
    # key's boundary and one that was never registered are indistinguishable — same status, same
    # body — exactly as they are for ids.
    # @intent: { entity: "repository overview", action: "hide unreachable names", behavior: "a full name outside the key's boundary and a nonexistent name answer the identical 404 body", layer: "request" }
    it "answers the identical 404 for an unreachable name and a nonexistent name" do
      unreachable = get_repository("acme%2Fsecret-payroll")
      nonexistent = get_repository("acme%2Fnever-registered")

      expect(response).to have_http_status(:not_found)
      expect(unreachable).to eq(nonexistent)
      expect(unreachable["error"]).to eq("not_found")
    end

    # A NUL byte can never be part of a stored `github_full_name` (`Repository::NUL`), and the
    # adapter raises out of a comparison handed one — so the resolver refuses the segment before
    # the query instead of turning a hostile URL into a 500.
    # @intent: { entity: "repository overview", action: "refuse a hostile segment", behavior: "a handle carrying a NUL byte answers the ordinary 404, never a raise", layer: "request" }
    it "answers 404, not 500, for a handle carrying a NUL byte" do
      get_repository("acme%00%2Fbilling-service")

      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["error"]).to eq("not_found")
    end

    # A literal `/` in the segment is a DIFFERENT address — the client contract is the URL-encoded
    # form (specguard-mcp already sends `encodeURIComponent(repository)`), so the unencoded
    # spelling never dispatches here and the resolver never sees it.
    # @intent: { entity: "repository overview", action: "keep the unencoded spelling unrouted", behavior: "a full name with a literal slash in the path does not dispatch to the show route", layer: "request" }
    it "does not route a full name whose slash is not URL-encoded" do
      expect do
        Rails.application.routes.recognize_path("/api/v1/repositories/acme/billing-service",
                                                method: :get)
      end.to raise_error(ActionController::RoutingError)
    end
  end

  describe "GET /api/v1/repositories/:id under an sga_ key" do
    # The agent credential's read boundary is the key's own mint-time set, so the name lookup
    # inside `authorized_repositories` must find exactly that set's members — the same body the
    # numeric id serves.
    # @intent: { entity: "repository overview", action: "serve a granted repository by name", behavior: "an agent key opening a set member by full name serves the same body the numeric id serves", layer: "request" }
    it "serves the same body for the encoded full name as for the numeric id" do
      by_id = get_repository(owned.id, token: agent_key.raw_token)
      by_name = get_repository("acme%2Fbilling-service", token: agent_key.raw_token)

      expect(response).to have_http_status(:ok)
      expect(by_name).to eq(by_id)
      expect(by_name.dig("repository", "full_name")).to eq("acme/billing-service")
    end

    # @intent: { entity: "repository overview", action: "hide an ungranted name", behavior: "a full name outside the key's set and a nonexistent name answer the identical 404 body", layer: "request" }
    it "answers the identical 404 for a name outside the set and a nonexistent name" do
      unreachable = get_repository("acme%2Fsecret-payroll", token: agent_key.raw_token)
      nonexistent = get_repository("acme%2Fnever-registered", token: agent_key.raw_token)

      expect(response).to have_http_status(:not_found)
      expect(unreachable).to eq(nonexistent)
    end
  end

  # One representative of the `repositories/:repository_id/...` family — every route in it reads
  # its segment through the same `RepositoryAuthorization#current_repository`, so one example pins
  # the family's behavior the way the routing probe pins all of them at once.
  describe "GET /api/v1/repositories/:repository_id/api_keys" do
    # @intent: { entity: "repository api keys", action: "list by name", behavior: "the key listing resolves the repository by encoded full name and serves the same body the numeric id serves", layer: "request" }
    it "resolves the repository by encoded full name" do
      get "/api/v1/repositories/#{owned.id}/api_keys", headers: bearer(user_api_key.raw_token)
      by_id = response.parsed_body

      get "/api/v1/repositories/acme%2Fbilling-service/api_keys",
          headers: bearer(user_api_key.raw_token)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq(by_id)
    end
  end
end
