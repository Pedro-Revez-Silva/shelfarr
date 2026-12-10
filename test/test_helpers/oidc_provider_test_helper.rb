# frozen_string_literal: true

module OidcProviderTestHelper
  ISSUER = "https://auth.example.com"
  CLIENT_ID = "test-client"
  CLIENT_SECRET = "test-secret"

  def configure_oidc_provider(name: "Pocket ID")
    OmniAuth.config.test_mode = false
    SettingsService.set(:oidc_enabled, true)
    SettingsService.set(:oidc_issuer, ISSUER)
    SettingsService.set(:oidc_client_id, CLIENT_ID)
    SettingsService.set(:oidc_client_secret, CLIENT_SECRET)
    SettingsService.set(:oidc_scopes, "openid profile email")
    SettingsService.set(:oidc_provider_name, name)
    stub_request(:get, "#{ISSUER}/.well-known/openid-configuration").to_return(
      headers: { "Content-Type" => "application/json" },
      body: {
        issuer: ISSUER,
        authorization_endpoint: "#{ISSUER}/authorize",
        token_endpoint: "#{ISSUER}/token",
        userinfo_endpoint: "#{ISSUER}/userinfo",
        jwks_uri: "#{ISSUER}/jwks",
        response_types_supported: [ "code" ],
        subject_types_supported: [ "public" ],
        id_token_signing_alg_values_supported: [ "HS256" ]
      }.to_json
    )
  end

  def leave_for_provider(path)
    post path
    assert_response :redirect
    authorization = URI.parse(response.location)
    assert_equal URI.parse(ISSUER).host, authorization.host, "the request phase left for the provider"
    Rack::Utils.parse_query(authorization.query)
  end

  def provider_answers(authorization, subject, prefix: "", secret: CLIENT_SECRET, follow: true, cookie: nil, extra: {})
    token = JSON::JWT.new(
      iss: ISSUER, sub: subject, aud: CLIENT_ID,
      exp: 5.minutes.from_now.to_i, iat: Time.now.to_i, nonce: authorization.fetch("nonce")
    ).sign(secret, :HS256).to_s
    stub_request(:post, "#{ISSUER}/token").to_return(headers: { "Content-Type" => "application/json" }, body: {
      access_token: "access-#{subject}", token_type: "Bearer", id_token: token
    }.to_json)
    stub_request(:get, "#{ISSUER}/userinfo").to_return(
      headers: { "Content-Type" => "application/json" },
      body: { sub: subject, email: "#{subject}@example.test", name: "Provider Person" }.to_json
    )
    get "#{prefix}/auth/oidc/callback", params: { code: "code-#{subject}", state: authorization.fetch("state"), **extra }, headers: cookie ? { "Cookie" => cookie } : {}
    follow_link_result if follow
  end

  def provider_cancels(authorization, prefix: "")
    get "#{prefix}/auth/oidc/callback", params: { error: "access_denied", state: authorization.fetch("state") }
    assert_match %r{\A#{prefix}/auth/(failure\?message=access_denied|oidc/link/result\?)}, response.location
    follow_redirect!
  end

  def follow_link_result
    follow_redirect! if response.redirect? && response.location.to_s.include?("/auth/oidc/link/result")
  end

  def cookie_snapshot
    cookies.to_hash
  end

  def restore_cookies(snapshot)
    snapshot.each { |name, value| cookies[name] = value }
  end

  def change_cookie_session
    key = Rails.application.config.session_options.fetch(:key)
    jar = ActionDispatch::TestRequest.create.cookie_jar
    jar[key] = cookies[key]
    data = jar.encrypted[key]
    yield data
    jar.encrypted[key] = { value: data }
    cookies[key] = jar[key]
  end

  def provider_request_from(handoff)
    get handoff
    assert_response :success
    entry = css_select("script#shelfarr-entry-data").first
    return JSON.parse(entry.content).fetch("form").fetch("action") if entry

    css_select("form[method=post]").map { |form| form["action"] }.find { |path| path.include?("/auth/oidc") }
  end
end
