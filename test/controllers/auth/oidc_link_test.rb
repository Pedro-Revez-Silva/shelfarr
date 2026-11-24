# frozen_string_literal: true

require "test_helper"
require_relative "../../test_helpers/web_preview_test_helper"

class Auth::OidcLinkTest < ActionDispatch::IntegrationTest
  include WebPreviewTestHelper

  MARKER = OfflineContinuity.cookie_name("/preview")
  WARM_RETURN = "/preview/account/security#single-sign-on"

  setup do
    OmniAuth.config.test_mode = true
    OmniAuth.config.silence_get_warning = true
    SettingsService.set(:oidc_enabled, true)
    SettingsService.set(:oidc_issuer, "https://auth.example.com")
    SettingsService.set(:oidc_client_id, "test-client")
    SettingsService.set(:oidc_client_secret, "test-secret")
    SettingsService.set(:oidc_provider_name, "Pocket ID")
    SettingsService.set(:oidc_auto_create_users, false)
    SettingsService.set(:oidc_auto_redirect, false)
    @member = users(:one)
    @other = users(:two)
    @previous_preview = ENV[WebPreview::Access::VARIABLE]
    ENV[WebPreview::Access::VARIABLE] = [ @member, @other ].map { |user| user.id.to_s }.join(",")
  end

  teardown do
    ENV[WebPreview::Access::VARIABLE] = @previous_preview
    OmniAuth.config.test_mode = false
    OmniAuth.config.mock_auth[:oidc] = nil
  end

  def start_warm_link(user)
    post web_preview_api_account_oidc_link_path, headers: account_headers(user), as: :json
    assert_response :success
    response.parsed_body.dig("link", "page")
  end

  def provider_request_from(handoff)
    get handoff
    assert_response :success
    css_select("form[method=post]").map { |form| form["action"] }.find { |path| path.start_with?("/auth/oidc?") }
  end

  def provider_answers(uid)
    OmniAuth.config.mock_auth[:oidc] = OmniAuth::AuthHash.new(provider: "oidc", uid: uid, info: { email: "#{uid}@example.test", name: "Provider Person" })
  end

  def go_through_provider(handoff)
    post provider_request_from(handoff)
    assert_response :redirect
    get "/auth/oidc/callback"
  end

  def warm_outcome(user)
    preview_get web_preview_api_account_path, user: user
    assert_response :success
    response.parsed_body.dig("profile", "settings", "oidc", "outcome")
  end

  def offline_markers
    Array(response.headers["Set-Cookie"]).flat_map { |header| header.split("\n") }.select { |line| line.start_with?("#{MARKER}=") }
  end

  def assert_nobody_signed_in_or_created
    assert_no_difference([ "User.count", "Session.count" ]) { yield }
  end

  test "a member links from warm Account, returns there, and sees the result once without a new sign-in or offline marker" do
    sign_in_as(@member)
    login = Current.session
    action = start_warm_link(@member)
    assert_match %r{\A/auth/oidc/link\?oidc_link=warm-[A-Za-z0-9_-]{43}\z}, action
    provider_answers("member-uid")

    assert_no_difference("Session.count") { go_through_provider(action) }

    assert_response :see_other
    assert_equal "http://www.example.com#{WARM_RETURN}", response.location
    assert_equal "private, no-store", response.headers["Cache-Control"]
    assert_equal "no-referrer", response.headers["Referrer-Policy"]
    assert_empty offline_markers
    assert_equal [ "oidc", "member-uid" ], @member.reload.values_at(:oidc_provider, :oidc_uid)
    assert Session.exists?(login.id)
    assert_equal({ "tone" => "success", "message" => "Pocket ID is now linked to your account." }, warm_outcome(@member))
    assert_nil warm_outcome(@member)
  end

  test "the hand-off page posts only the waiting attempt of this sign-in to the provider, in the warm layout" do
    sign_in_as(@member)
    handoff = start_warm_link(@member)
    get handoff
    assert_response :success
    assert_select "body.entry-app"
    assert_select "h1", "Opening Pocket ID"
    assert_select "form[method=post][action='/auth/oidc?oidc_link=#{session[:oidc_link_attempt].fetch("id")}'][data-oidc-redirect-target=form]"
    assert_equal "private, no-store", response.headers["Cache-Control"]
    assert_nil response.headers["Content-Security-Policy"]

    get "/auth/oidc/link", params: { oidc_link: "warm-#{'x' * 43}" }
    assert_redirected_to WARM_RETURN
    travel OidcLinkAttempt::TTL + 1.second do
      get handoff
      assert_redirected_to WARM_RETURN
    end
    delete session_path
    get handoff
    assert_redirected_to new_session_path
    sign_in_as(@other)
    get handoff
    assert_redirected_to WARM_RETURN
  end

  test "the link marker stays out of request logs" do
    sign_in_as(@member)
    handoff = start_warm_link(@member)
    marker = session[:oidc_link_attempt].fetch("id")
    output = StringIO.new
    original = ActionController::Base.logger
    ActionController::Base.logger = ActiveSupport::Logger.new(output)

    get handoff

    assert_includes output.string, "Parameters:"
    assert_includes output.string, "[FILTERED]"
    assert_not_includes output.string, marker
  ensure
    ActionController::Base.logger = original
  end

  test "an identity that belongs to someone else, or a cancellation at the provider, returns to warm Account and changes nothing" do
    @other.update!(oidc_provider: "oidc", oidc_uid: "taken-uid")
    sign_in_as(@member)
    provider_answers("taken-uid")
    go_through_provider(start_warm_link(@member))
    assert_equal "http://www.example.com#{WARM_RETURN}", response.location
    assert_equal({ "tone" => "error", "message" => "That OIDC account is already linked to another Shelfarr user." }, warm_outcome(@member))

    post provider_request_from(start_warm_link(@member))
    get "/auth/failure", params: { message: "access_denied", strategy: "oidc" }
    assert_equal "http://www.example.com#{WARM_RETURN}", response.location
    assert_equal({ "tone" => "error", "message" => "Linking Pocket ID was cancelled. Nothing was changed." }, warm_outcome(@member))

    post provider_request_from(start_warm_link(@member))
    get "/auth/failure", params: { message: "<b>odd</b>" }
    assert_equal "Pocket ID did not link your account (unknown_error). Nothing was changed.", warm_outcome(@member).fetch("message")
    assert_nil @member.reload.oidc_uid
    assert_nil session[:oidc_link_attempt]
  end

  test "signing out before the provider answers links nothing and signs nobody in, even when the identity could make a new account" do
    SettingsService.set(:oidc_auto_create_users, true)
    SettingsService.set(:oidc_auto_redirect, true)
    sign_in_as(@member)
    post provider_request_from(start_warm_link(@member))
    delete session_path
    provider_answers("brand-new-uid")

    assert_nobody_signed_in_or_created { get "/auth/oidc/callback" }

    assert_redirected_to new_session_path(local: 1)
    assert_equal "Pocket ID was not linked because you are no longer signed in. Sign in and start linking again.", flash[:alert]
    assert_nil @member.reload.oidc_uid
  end

  test "another account signing in before the provider answers links neither account and keeps that sign-in" do
    sign_in_as(@member)
    post provider_request_from(start_warm_link(@member))
    delete session_path
    sign_in_as(@other)
    other_login = Current.session
    provider_answers("member-uid")

    assert_nobody_signed_in_or_created { get "/auth/oidc/callback" }

    assert_equal "http://www.example.com#{WARM_RETURN}", response.location
    assert_match(/signed in differently/, warm_outcome(@other).fetch("message"))
    assert_nil @member.reload.oidc_uid
    assert_nil @other.reload.oidc_uid
    assert Session.exists?(other_login.id)
  end

  test "an obsolete, repeated or expired link return is refused without signing anyone in" do
    SettingsService.set(:oidc_auto_create_users, true)
    sign_in_as(@member)
    provider_answers("brand-new-uid")

    first = provider_request_from(start_warm_link(@member))
    start_warm_link(@member)
    assert_nobody_signed_in_or_created { post first; get "/auth/oidc/callback" }
    assert_equal "http://www.example.com#{WARM_RETURN}", response.location
    assert_equal "That Pocket ID link has expired or was already used. Nothing was changed; start linking again.", warm_outcome(@member).fetch("message")

    assert_nobody_signed_in_or_created { post first; get "/auth/oidc/callback" }
    assert_match(/expired or was already used/, warm_outcome(@member).fetch("message"))

    expiring = provider_request_from(start_warm_link(@member))
    travel OidcLinkAttempt::TTL + 1.second do
      assert_nobody_signed_in_or_created { post expiring; get "/auth/oidc/callback" }
    end
    assert_match(/expired or was already used/, warm_outcome(@member).fetch("message"))
    assert_nil @member.reload.oidc_uid
  end

  test "a forged or malformed link marker is refused" do
    sign_in_as(@member)
    start_warm_link(@member)
    provider_answers("member-uid")

    post "/auth/oidc?oidc_link=warm-forged"
    get "/auth/oidc/callback"

    assert_match(/expired or was already used/, warm_outcome(@member).fetch("message"))
    assert_nil @member.reload.oidc_uid
  end

  test "changing the single sign-on provider while linking refuses the link" do
    sign_in_as(@member)
    action = start_warm_link(@member)
    SettingsService.set(:oidc_issuer, "https://other-auth.example.com")
    provider_answers("member-uid")

    go_through_provider(action)

    assert_equal "Single sign-on settings changed while you were linking. Nothing was changed; start linking again.", warm_outcome(@member).fetch("message")
    assert_nil @member.reload.oidc_uid
  end

  test "a member taken off the preview list while linking finishes on the classic account page" do
    sign_in_as(@member)
    handoff = start_warm_link(@member)
    ENV[WebPreview::Access::VARIABLE] = @other.id.to_s
    request_phase = provider_request_from(handoff)
    assert_select "body.entry-app", count: 0
    assert_select "h1", "Link Pocket ID to your account"
    provider_answers("member-uid")

    post request_phase
    get "/auth/oidc/callback"

    assert_redirected_to profile_path
    assert_equal "Pocket ID is now linked to your account.", flash[:notice]
    assert_equal "member-uid", @member.reload.oidc_uid
  end

  test "a pending link from an earlier sign-in neither blocks nor captures ordinary single sign-on" do
    @other.update!(oidc_provider: "oidc", oidc_uid: "other-uid")
    sign_in_as(@member)
    start_warm_link(@member)
    delete session_path
    provider_answers("other-uid")

    assert_difference("Session.count", 1) { post "/auth/oidc"; get "/auth/oidc/callback" }

    assert_redirected_to root_path
    assert_equal "Signed in via Pocket ID", flash[:notice]
    assert_equal @other.id, Session.order(:id).last.user_id
    assert_nil @member.reload.oidc_uid
  end

  test "unlinking forgets a link that was still waiting for the provider" do
    sign_in_as(@member)
    action = provider_request_from(start_warm_link(@member))
    @member.update!(oidc_provider: "oidc", oidc_uid: "first-uid")
    post web_preview_api_account_oidc_unlink_path, params: { current_password: "Password123!" }, headers: account_headers(@member), as: :json
    assert_response :success
    provider_answers("second-uid")

    post action
    get "/auth/oidc/callback"

    assert_match(/expired or was already used/, warm_outcome(@member).fetch("message"))
    assert_nil @member.reload.oidc_uid
  end

  test "a classic link keeps returning to the classic account page" do
    sign_in_as(@member)
    post link_oidc_profile_path
    action = css_select("form[method=post]").map { |form| form["action"] }.find { |path| path.start_with?("/auth/oidc?") }
    provider_answers("member-uid")

    post action
    get "/auth/oidc/callback"

    assert_redirected_to profile_path
    assert_equal "Pocket ID is now linked to your account.", flash[:notice]
    assert_equal "member-uid", @member.reload.oidc_uid
  end
end
