# frozen_string_literal: true

# OIDC client settings are loaded from the database during the request-time setup phase.
Rails.application.config.middleware.use OmniAuth::Builder do
  provider :openid_connect, {
    name: :oidc,
    request_path: ->(env) { OidcLinkFlow.request_path?(env) },
    setup: ->(env) { OidcOmniauthSetup.call(env) }
  }
end

# Silence OmniAuth "authenticity error" for API-style callbacks
OmniAuth.config.silence_get_warning = true

OmniAuth.config.path_prefix = "/auth"

OmniAuth.config.before_request_phase = ->(env) { OidcLinkFlow.guard_request(env) }

OmniAuth.config.before_callback_phase = ->(env) { OidcLinkFlow.route_callback(env) }

OmniAuth.config.on_failure = ->(env) { OidcLinkFlow.failure_response(env) }
