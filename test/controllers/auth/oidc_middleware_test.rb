# frozen_string_literal: true

require "test_helper"
require_relative "../../test_helpers/web_preview_test_helper"

class Auth::OidcMiddlewareTest < ActionDispatch::IntegrationTest
  include WebPreviewTestHelper

  def app
    @app ||= Rack::URLMap.new("/books" => Rails.application)
  end

  setup do
    OmniAuth.config.test_mode = false
    SettingsService.set(:oidc_enabled, true)
    SettingsService.set(:oidc_auto_redirect, false)
    SettingsService.set(:oidc_issuer, "https://auth.example.com")
    SettingsService.set(:oidc_client_id, "test-client")
    SettingsService.set(:oidc_client_secret, "test-secret")
    SettingsService.set(:oidc_scopes, "openid profile email")
    SettingsService.set(:oidc_auto_create_users, false)
    stub_request(:get, "https://auth.example.com/.well-known/openid-configuration").to_return(
      headers: { "Content-Type" => "application/json" },
      body: {
        issuer: "https://auth.example.com",
        authorization_endpoint: "https://auth.example.com/authorize",
        token_endpoint: "https://auth.example.com/token",
        userinfo_endpoint: "https://auth.example.com/userinfo",
        jwks_uri: "https://auth.example.com/jwks",
        response_types_supported: [ "code" ],
        subject_types_supported: [ "public" ],
        id_token_signing_alg_values_supported: [ "HS256" ]
      }.to_json
    )
  end

  def provider_signs_in(params, subject)
    token = JSON::JWT.new(
      iss: "https://auth.example.com", sub: subject, aud: "test-client",
      exp: 5.minutes.from_now.to_i, iat: Time.now.to_i, nonce: params.fetch("nonce")
    ).sign("test-secret", :HS256).to_s
    stub_request(:post, "https://auth.example.com/token").to_return(headers: { "Content-Type" => "application/json" }, body: {
      access_token: "link-access-token", token_type: "Bearer", id_token: token
    }.to_json)
    stub_request(:get, "https://auth.example.com/userinfo").to_return(
      headers: { "Content-Type" => "application/json" },
      body: { sub: subject, email: "link@example.com", name: "Link User" }.to_json
    )
  end

  def leave_for_provider_from_warm_account(user)
    post "/books/preview/api/v1/account/oidc/link", headers: account_headers(user), as: :json
    assert_response :success
    handoff = response.parsed_body.dig("link", "page")
    assert_match %r{\A/books/auth/oidc/link\?oidc_link=[A-Za-z0-9_-]{43}\z}, handoff
    get handoff
    assert_response :success
    assert_equal "strict-origin", response.headers["Referrer-Policy"]
    action = JSON.parse(css_select("script#shelfarr-entry-data").sole.content).dig("form", "action")
    assert_match %r{\A/books/auth/oidc/link\?oidc_link=[A-Za-z0-9_-]{43}\z}, action
    post action
    assert_response :redirect
    authorization = URI.parse(response.location)
    assert_equal "auth.example.com", authorization.host
    params = Rack::Utils.parse_query(authorization.query)
    assert_equal "http://www.example.com/books/auth/oidc/callback", params.fetch("redirect_uri")
    params
  end

  test "a warm link goes through the real provider redirect under the mounted prefix and a replayed return signs nobody in" do
    SettingsService.set(:oidc_auto_create_users, true)
    member = users(:one)
    with_preview_users(member) do
      sign_in_as(member)
      params = leave_for_provider_from_warm_account(member)
      provider_signs_in(params, "warm-linked-user")

      assert_no_difference([ "User.count", "Session.count" ]) do
        get "/books/auth/oidc/callback", params: { code: "link-code", state: params.fetch("state") }
        assert_match %r{\A/books/auth/oidc/link/result\?oidc_link_result=}, URI.parse(response.location).request_uri
        follow_redirect!
      end
      assert_response :see_other
      assert_equal "http://www.example.com/books/preview/account/security#single-sign-on", response.location
      assert_equal "warm-linked-user", member.reload.oidc_uid
      get "/books/preview/api/v1/account/oidc/outcome", headers: account_headers(member)
      assert_equal "SSO is now linked to your account.", response.parsed_body.dig("outcome", "message")

      member.update!(oidc_provider: nil, oidc_uid: nil)
      assert_no_difference([ "User.count", "Session.count" ]) do
        get "/books/auth/oidc/callback", params: { code: "link-code", state: params.fetch("state") }
        follow_redirect!
      end
      assert_equal "http://www.example.com/books/preview/account/security#single-sign-on", response.location
      get "/books/preview/api/v1/account/oidc/outcome", headers: account_headers(member)
      assert_nil response.parsed_body.fetch("outcome")
      assert_nil member.reload.oidc_uid
    end
  end

  test "cancelling at the provider returns a warm link to warm Account under the mounted prefix" do
    member = users(:one)
    with_preview_users(member) do
      sign_in_as(member)
      params = leave_for_provider_from_warm_account(member)
      get "/books/auth/oidc/callback", params: { error: "access_denied", state: params.fetch("state") }
      assert_match %r{\A/books/auth/oidc/link/result\?oidc_link_result=}, response.location
      follow_redirect!
      assert_equal "http://www.example.com/books/preview/account/security#single-sign-on", response.location
      get "/books/preview/api/v1/account/oidc/outcome", headers: account_headers(member)
      assert_equal "Linking SSO was cancelled. Nothing was changed.", response.parsed_body.dig("outcome", "message")
      assert_nil member.reload.oidc_uid
    end
  end

  test "real request discovery token exchange and callback honor mounted prefix" do
    users(:one).update!(oidc_provider: "oidc", oidc_uid: "mounted-user")
    post "/books/auth/oidc"
    assert_response :redirect
    authorization = URI.parse(response.location)
    assert_equal "auth.example.com", authorization.host
    params = Rack::Utils.parse_query(authorization.query)
    assert_equal "http://www.example.com/books/auth/oidc/callback", params.fetch("redirect_uri")
    token = JSON::JWT.new(
      iss: "https://auth.example.com", sub: "mounted-user", aud: "test-client",
      exp: 5.minutes.from_now.to_i, iat: Time.now.to_i, nonce: params.fetch("nonce")
    ).sign("test-secret", :HS256).to_s
    exchange = stub_request(:post, "https://auth.example.com/token").with(
      body: hash_including("redirect_uri" => params.fetch("redirect_uri"), "code" => "review-code")
    ).to_return(headers: { "Content-Type" => "application/json" }, body: {
      access_token: "review-access-token", token_type: "Bearer", id_token: token
    }.to_json)
    stub_request(:get, "https://auth.example.com/userinfo").to_return(
      headers: { "Content-Type" => "application/json" },
      body: { sub: "mounted-user", email: "review@example.com", name: "Review User" }.to_json
    )
    get "/books/auth/oidc/callback", params: { code: "review-code", state: params.fetch("state") }
    assert_redirected_to "/books/"
    assert_match(/Signed in via/, flash[:notice])
    assert_requested exchange
  end

  test "callback uses the externally forwarded HTTPS origin" do
    post "/books/auth/oidc", headers: {
      "X-Forwarded-Proto" => "https", "X-Forwarded-Host" => "shelf.example.com"
    }

    assert_response :redirect
    params = Rack::Utils.parse_query(URI.parse(response.location).query)
    assert_equal "https://shelf.example.com/books/auth/oidc/callback", params.fetch("redirect_uri")
  end

  test "allow-list accepts the configured forwarded host" do
    previous = OmniAuth.config.allowed_hosts
    OmniAuth.config.allowed_hosts = [ "shelf.example.com" ]

    post "/books/auth/oidc", headers: {
      "X-Forwarded-Proto" => "https", "X-Forwarded-Host" => "Shelf.Example.com"
    }

    assert_response :redirect
    params = Rack::Utils.parse_query(URI.parse(response.location).query)
    assert_equal "https://Shelf.Example.com/books/auth/oidc/callback", params.fetch("redirect_uri")
  ensure
    OmniAuth.config.allowed_hosts = previous
  end

  test "allow-list rejects a forged forwarded host" do
    previous = OmniAuth.config.allowed_hosts
    OmniAuth.config.allowed_hosts = [ "shelf.example.com" ]

    post "/books/auth/oidc", headers: {
      "X-Forwarded-Proto" => "https", "X-Forwarded-Host" => "evil.example"
    }

    assert_response :redirect
    assert_match %r{\A/books/auth/failure\?}, response.location
    assert_includes response.location, "invalid_host"
    refute_includes response.location, "evil.example"
  ensure
    OmniAuth.config.allowed_hosts = previous
  end

  test "provider rejection returns through mounted failure route" do
    post "/books/auth/oidc"
    params = Rack::Utils.parse_query(URI.parse(response.location).query)
    get "/books/auth/oidc/callback", params: { error: "access_denied", state: params.fetch("state") }
    assert_match %r{\A/books/auth/failure\?}, response.location
    follow_redirect!
    assert_redirected_to "/books/session/new"
  end
end
