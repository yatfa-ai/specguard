# frozen_string_literal: true

module SpecGuard
  # Raised when the signed-in user may see a record but not perform the action they asked for.
  #
  # Mapped to 403 in config/application.rb. It is deliberately distinct from
  # ActiveRecord::RecordNotFound (404), which stays reserved for "you may not even know this
  # exists" — see RepositoryPolicy#member?.
  #
  # `capability:` is OPTIONAL and names the capability whose check refused the request
  # (`:keys_manage`, `:owner`, …). `RepositoryAuthorization#authorize_repository!` is the one
  # raiser that knows it, and `Api::BaseController`'s 403 handler reads it back to name the
  # missing right and the next step in the body it renders. The web tree maps the CLASS to a
  # status and reads neither the message nor the capability, so a raise that carries one works
  # there exactly as before. Zero-argument construction keeps the default message, so every
  # raiser with nothing to name (a person-anchored refusal, say) is unchanged.
  class NotAuthorized < StandardError
    attr_reader :capability

    def initialize(message = "You do not have permission to do that.", capability: nil)
      @capability = capability
      super(message)
    end
  end
end
