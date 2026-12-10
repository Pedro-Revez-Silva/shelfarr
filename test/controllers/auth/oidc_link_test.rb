# frozen_string_literal: true

require "test_helper"
require_relative "../../test_helpers/web_preview_test_helper"
require_relative "../../test_helpers/oidc_provider_test_helper"

module LinkCommittedFirst
  mattr_accessor :uid

  def lock!(...)
    committed = LinkCommittedFirst.uid
    LinkCommittedFirst.uid = nil
    self.class.where(id: id).update_all(oidc_provider: "oidc", oidc_uid: committed) if committed
    super
  end
end
User.prepend(LinkCommittedFirst)

class Auth::OidcLinkTest < ActionDispatch::IntegrationTest
  include WebPreviewTestHelper
  include OidcProviderTestHelper

  MARKER = OfflineContinuity.cookie_name("/preview")
  WARM_RETURN = "/preview/account/security#single-sign-on"
  PASSWORD = "Password123!"
  SIGN_IN = "/auth/oidc?oidc_sign_in=1"

  setup do
    configure_oidc_provider
    SettingsService.set(:oidc_auto_create_users, false)
    SettingsService.set(:oidc_auto_redirect, false)
    SettingsService.set(:oidc_link_existing_users, false)
    @member = users(:one)
    @other = users(:two)
    @previous_preview = ENV[WebPreview::Access::VARIABLE]
    ENV[WebPreview::Access::VARIABLE] = [ @member, @other ].map { |user| user.id.to_s }.join(",")
  end

  teardown do
    ENV[WebPreview::Access::VARIABLE] = @previous_preview
    LinkCommittedFirst.uid = nil
  end

  def token_of(handoff)
    Rack::Utils.parse_query(URI.parse(handoff).query).fetch("oidc_link")
  end

  def start_warm_link(user)
    post web_preview_api_account_oidc_link_path, headers: account_headers(user), as: :json
    assert_response :success
    response.parsed_body.dig("link", "page")
  end

  def leave_from_warm_account(user)
    leave_for_provider(provider_request_from(start_warm_link(user)))
  end

  def warm_outcome(user)
    preview_get web_preview_api_account_oidc_outcome_path, user: user
    assert_response :success
    response.parsed_body.fetch("outcome")
  end

  def assert_returned_to_warm_account
    assert_response :see_other
    assert_equal "http://www.example.com#{WARM_RETURN}", response.location
  end

  def session_cookie_written?
    Array(response.headers["Set-Cookie"]).join("\n").include?("_shelfarr_session=")
  end

  def offline_markers
    Array(response.headers["Set-Cookie"]).flat_map { |header| header.split("\n") }.select { |line| line.start_with?("#{MARKER}=") }
  end

  def assert_nobody_signed_in_or_created(&)
    assert_no_difference([ "User.count", "Session.count" ], &)
  end

  def classic_request_phase
    css_select("form[method=post]").map { |form| form["action"] }.find { |path| path.start_with?("/auth/oidc/link?") }
  end

  test "a member links from warm Account through the provider, returns there, and reads the result once without a new sign-in or offline marker" do
    sign_in_as(@member)
    login = Current.session
    handoff = start_warm_link(@member)
    assert_match %r{\A/auth/oidc/link\?oidc_link=[A-Za-z0-9_-]{43}\z}, handoff
    authorization = leave_for_provider(provider_request_from(handoff))
    assert_not session_cookie_written?, "a link request leaves the browser's session cookie alone"
    attempt = OidcLinkAttempt.sole
    assert_equal [ @member.id, login.id, "warm", "in_flight" ], attempt.values_at(:user_id, :session_id, :origin, :status)
    assert_equal OidcLinkAttempt.digest(authorization.fetch("state")), attempt.state_digest

    assert_no_difference("Session.count") { provider_answers(authorization, "member-uid") }

    assert_returned_to_warm_account
    assert_equal "private, no-store", response.headers["Cache-Control"]
    assert_empty offline_markers
    assert_equal [ "oidc", "member-uid" ], @member.reload.values_at(:oidc_provider, :oidc_uid)
    assert Session.exists?(login.id)
    assert_equal "linked", attempt.reload.status
    preview_get web_preview_api_account_path, user: @member
    assert_not response.parsed_body.dig("profile", "settings", "oidc").key?("outcome")
    assert_equal({ "tone" => "success", "message" => "Pocket ID is now linked to your account." }, warm_outcome(@member))
    assert_nil warm_outcome(@member)
  end

  test "the hand-off page posts only the waiting attempt of this sign-in to the provider, in the warm layout" do
    sign_in_as(@member)
    handoff = start_warm_link(@member)
    get handoff
    assert_response :success
    assert_select "body.entry-app"
    assert_select "title", "Link Pocket ID · Shelfarr"
    assert_select "body > #shelfarr-entry"
    entry = JSON.parse(css_select("script#shelfarr-entry-data").sole.content)
    assert_equal "sso_link", entry.fetch("page")
    assert_equal "Pocket ID", entry.fetch("provider")
    assert_equal "/auth/oidc/link?oidc_link=#{token_of(handoff)}", entry.dig("form", "action")
    assert_equal "private, no-store", response.headers["Cache-Control"]
    assert_equal "strict-origin", response.headers["Referrer-Policy"]

    get "/auth/oidc/link", params: { oidc_link: "x" * 43 }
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
    marker = token_of(handoff)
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

  test "an identity that belongs to someone else, a cancellation, or a provider error returns to warm Account and changes nothing" do
    @other.update!(oidc_provider: "oidc", oidc_uid: "taken-uid")
    sign_in_as(@member)
    provider_answers(leave_from_warm_account(@member), "taken-uid")
    assert_returned_to_warm_account
    assert_equal({ "tone" => "error", "message" => "That OIDC account is already linked to another Shelfarr user." }, warm_outcome(@member))

    provider_cancels(leave_from_warm_account(@member))
    assert_returned_to_warm_account
    assert_equal({ "tone" => "error", "message" => "Linking Pocket ID was cancelled. Nothing was changed." }, warm_outcome(@member))

    authorization = leave_from_warm_account(@member)
    get "/auth/oidc/callback", params: { error: "<b>odd</b>", state: authorization.fetch("state") }
    follow_redirect!
    assert_returned_to_warm_account
    assert_equal "Pocket ID did not link your account (unknown_error). Nothing was changed.", warm_outcome(@member).fetch("message")
    assert_nil @member.reload.oidc_uid
  end

  test "signing out before the provider answers links nothing and signs nobody in, even when the identity could make a new account" do
    SettingsService.set(:oidc_auto_create_users, true)
    SettingsService.set(:oidc_auto_redirect, true)
    sign_in_as(@member)
    authorization = leave_from_warm_account(@member)
    delete session_path

    assert_nobody_signed_in_or_created { provider_answers(authorization, "brand-new-uid") }

    assert_redirected_to new_session_path(local: 1)
    assert_equal "Pocket ID was not linked because you are no longer signed in. Sign in and start linking again.", flash[:alert]
    assert_nil @member.reload.oidc_uid
  end

  test "another account signing in before the provider answers links neither account and keeps that sign-in" do
    sign_in_as(@member)
    authorization = leave_from_warm_account(@member)
    delete session_path
    sign_in_as(@other)
    other_login = Current.session

    assert_nobody_signed_in_or_created { provider_answers(authorization, "member-uid") }

    assert_returned_to_warm_account
    assert_match(/signed in differently/, warm_outcome(@other).fetch("message"))
    assert_nil @member.reload.oidc_uid
    assert_nil @other.reload.oidc_uid
    assert Session.exists?(other_login.id)
  end

  test "an abandoned link never captures single sign-on that this browser starts afterwards" do
    @other.update!(oidc_provider: "oidc", oidc_uid: "other-uid")
    sign_in_as(@member)
    start_warm_link(@member)
    assert_difference("Session.count", 1) { provider_answers(leave_for_provider(SIGN_IN), "other-uid") }
    assert_redirected_to web_preview_library_path
    assert_equal @other.id, Session.order(:id).last.user_id
    assert_nil @member.reload.oidc_uid

    sign_in_as(@member)
    link = leave_from_warm_account(@member)
    sign_in = leave_for_provider(SIGN_IN)
    assert_nobody_signed_in_or_created { provider_answers(link, "member-uid") }
    assert_returned_to_warm_account
    assert_equal "member-uid", @member.reload.oidc_uid
    assert_difference("Session.count", 1) { provider_answers(sign_in, "other-uid") }
    assert_redirected_to web_preview_library_path
    assert_equal @other.id, Session.order(:id).last.user_id
  end

  test "a sign-in request that fails its own checks cannot turn a link that is out at the provider into a sign-in" do
    SettingsService.set(:oidc_auto_create_users, true)
    sign_in_as(@member)
    authorization = leave_from_warm_account(@member)
    with_forgery_protection do
      post "/auth/oidc"
      assert_match %r{/auth/failure\?message=ActionController%3A%3AInvalidAuthenticityToken}, response.location
    end

    assert_nobody_signed_in_or_created { provider_answers(authorization, "brand-new-uid") }

    assert_returned_to_warm_account
    assert_equal "brand-new-uid", @member.reload.oidc_uid
  end

  test "a newer link replaces an older one, and the older return neither links nor spoils the newer one" do
    SettingsService.set(:oidc_auto_create_users, true)
    sign_in_as(@member)

    older = leave_from_warm_account(@member)
    stale_handoff = provider_request_from(start_warm_link(@member))
    newer = leave_from_warm_account(@member)
    assert_nobody_signed_in_or_created { provider_answers(older, "older-uid") }
    assert_returned_to_warm_account
    assert_match(/expired or was already used/, warm_outcome(@member).fetch("message"))
    post stale_handoff
    assert_match %r{\A/auth/oidc/link/result\?oidc_link_result=}, response.location
    assert_not session_cookie_written?
    assert_nil @member.reload.oidc_uid
    assert_nobody_signed_in_or_created { provider_answers(newer, "newer-uid") }
    assert_returned_to_warm_account
    assert_equal "newer-uid", @member.reload.oidc_uid

    @member.update!(oidc_provider: nil, oidc_uid: nil)
    older = leave_from_warm_account(@member)
    start_warm_link(@member)
    assert_nobody_signed_in_or_created { provider_answers(older, "older-uid") }
    assert_returned_to_warm_account
    assert_match(/expired or was already used/, warm_outcome(@member).fetch("message"))
    assert_nil @member.reload.oidc_uid
  end

  test "a provider failure is shown only by the redirect it came with" do
    sign_in_as(@member)
    authorization = leave_from_warm_account(@member)
    get "/auth/oidc/callback", params: { error: "access_denied", state: authorization.fetch("state") }
    own_redirect = response.location
    assert_match %r{\A/auth/oidc/link/result\?oidc_link_result=}, own_redirect
    assert_not session_cookie_written?

    get "/auth/failure", params: { message: "access_denied" }
    assert_redirected_to new_session_path
    get own_redirect
    assert_returned_to_warm_account
    assert_equal "Linking Pocket ID was cancelled. Nothing was changed.", warm_outcome(@member).fetch("message")
    get own_redirect
    assert_redirected_to WARM_RETURN
    assert_nil warm_outcome(@member)
  end

  test "a link is written under the account's row lock, so a link that commits first wins" do
    sign_in_as(@member)
    authorization = leave_from_warm_account(@member)
    LinkCommittedFirst.uid = "first-uid"

    provider_answers(authorization, "second-uid")

    assert_returned_to_warm_account
    assert_equal "This Shelfarr account is already linked to a different OIDC identity.", warm_outcome(@member).fetch("message")
    assert_equal "first-uid", @member.reload.oidc_uid
  end

  test "a repeated, forged or expired link return is refused without signing anyone in" do
    SettingsService.set(:oidc_auto_create_users, true)
    sign_in_as(@member)

    request_phase = provider_request_from(start_warm_link(@member))
    first = leave_for_provider(request_phase)
    post request_phase
    assert_match %r{\A/auth/oidc/link/result\?oidc_link_result=}, response.location
    follow_redirect!
    assert_returned_to_warm_account
    assert_equal "That Pocket ID link has expired or was already used. Nothing was changed; start linking again.", warm_outcome(@member).fetch("message")
    assert_nobody_signed_in_or_created { provider_answers(first, "first-uid") }
    assert_returned_to_warm_account
    assert_equal "first-uid", @member.reload.oidc_uid
    assert_equal "Pocket ID is now linked to your account.", warm_outcome(@member).fetch("message")
    assert_nobody_signed_in_or_created { provider_answers(first, "first-uid") }
    assert_returned_to_warm_account
    assert_nil warm_outcome(@member), "a repeated return adds no result of its own"
    @member.update!(oidc_provider: nil, oidc_uid: nil)

    start_warm_link(@member)
    [ "/auth/oidc/link?oidc_link=forged", "/auth/oidc?oidc_link=forged" ].each do |forged|
      post forged
      assert_match %r{\A/auth/failure\?message=stale_link}, response.location
      assert_not session_cookie_written?
    end

    expiring = leave_from_warm_account(@member)
    travel OidcLinkAttempt::TTL + 1.second do
      assert_nobody_signed_in_or_created { provider_answers(expiring, "brand-new-uid") }
    end
    assert_match(/expired or was already used/, warm_outcome(@member).fetch("message"))
    assert_nil @member.reload.oidc_uid
  end

  test "overlapping returns of one authorization link once, and a delayed duplicate cannot link again after unlink" do
    sign_in_as(@member)
    authorization = leave_from_warm_account(@member)
    before_return = cookie_snapshot

    assert_difference(-> { ActivityLog.where(action: "user.oidc_linked").count }, 1) do
      provider_answers(authorization, "member-uid")
      restore_cookies(before_return)
      provider_answers(authorization, "member-uid")
    end
    assert_returned_to_warm_account
    assert_equal "member-uid", @member.reload.oidc_uid
    assert_equal "Pocket ID is now linked to your account.", warm_outcome(@member).fetch("message")

    post web_preview_api_account_oidc_unlink_path, params: { current_password: PASSWORD }, headers: account_headers(@member), as: :json
    assert_response :success
    restore_cookies(before_return)
    assert_nobody_signed_in_or_created { provider_answers(authorization, "second-uid") }

    assert_returned_to_warm_account
    assert_nil warm_outcome(@member)
    assert_nil @member.reload.oidc_uid
    assert_equal "linked", OidcLinkAttempt.sole.status
  end

  test "a link from before this release, at the provider or still on its page, is refused, and a fresh sign-in page still works" do
    SettingsService.set(:oidc_auto_create_users, true)
    @member.update!(oidc_provider: "oidc", oidc_uid: "member-uid")
    sign_in_as(@member)
    modern = leave_for_provider(SIGN_IN)
    cookies.delete(OidcLinkFlow.sign_in_cookie_name(modern.fetch("state")))
    pre_upgrade = modern.merge("state" => SecureRandom.hex(16))
    change_cookie_session do |data|
      data["omniauth.state"] = pre_upgrade.fetch("state")
      data["pending_oidc_link_user_id"] = @member.id
    end

    assert_nobody_signed_in_or_created { provider_answers(pre_upgrade, "brand-new-uid") }
    assert_redirected_to profile_path
    assert_match(/expired or was already used/, flash[:alert])

    change_cookie_session { |data| data["pending_oidc_link_user_id"] = @member.id }
    assert_nobody_signed_in_or_created do
      post "/auth/oidc"
      assert_match %r{\A/auth/failure\?message=stale_link}, response.location
      follow_redirect!
    end
    change_cookie_session { |data| assert_equal @member.id, data["pending_oidc_link_user_id"] }

    delete session_path
    get new_session_path
    fresh_form = JSON.parse(css_select("script#shelfarr-entry-data").sole.content).dig("sso", "action")
    assert_equal SIGN_IN, fresh_form
    fresh = leave_for_provider(fresh_form)
    change_cookie_session { |data| assert_equal OidcLinkFlow::LEGACY_REFUSAL, data["pending_oidc_link_user_id"], "a rolled-back release must not find the pre-release account here" }
    assert_difference("Session.count", 1) { provider_answers(fresh, "member-uid") }
    assert_redirected_to web_preview_library_path
    assert_equal "Signed in via Pocket ID", flash[:notice]
    assert_equal @member.id, Session.order(:id).last.user_id

    assert_nobody_signed_in_or_created do
      post "/auth/oidc"
      assert_match %r{\A/auth/failure\?message=stale_link}, response.location
    end
  end

  test "an older hand-off still being sent when a newer link reaches the provider publishes nothing and leaves the newer link usable" do
    sign_in_as(@member)
    older_request = provider_request_from(start_warm_link(@member))
    older_cookie = request.env["HTTP_COOKIE"]
    older_token = Rack::Utils.parse_query(URI.parse(older_request).query).fetch("oidc_link")
    newer = leave_from_warm_account(@member)
    checked_before_replacement = lambda do |token|
      OidcLinkAttempt.find_by(token_digest: OidcLinkAttempt.digest(token)).tap do |attempt|
        attempt.define_singleton_method(:waiting_for?) { |_login| true } if token == older_token
      end
    end

    OidcLinkAttempt.stub(:by_token, checked_before_replacement) do
      post older_request, headers: { "Cookie" => older_cookie }
    end

    assert_match %r{\A/auth/oidc/link/result\?oidc_link_result=}, response.location
    assert_not session_cookie_written?, "the delayed request must not publish its older session"
    assert_nobody_signed_in_or_created { provider_answers(newer, "newer-uid") }
    assert_returned_to_warm_account
    assert_equal "newer-uid", @member.reload.oidc_uid
  end

  test "a late older link return carrying its older cookie publishes nothing and leaves the newest authorization usable" do
    @other.update!(oidc_provider: "oidc", oidc_uid: "other-uid")
    sign_in_as(@member)
    older = leave_from_warm_account(@member)
    get WARM_RETURN.delete_suffix("#single-sign-on")
    older_cookie = request.env["HTTP_COOKIE"]
    newer = leave_from_warm_account(@member)

    assert_nobody_signed_in_or_created { provider_answers(older, "older-uid", follow: false, cookie: older_cookie) }
    assert_not session_cookie_written?, "a link return must not publish its older session"
    follow_redirect!
    assert_returned_to_warm_account
    assert_match(/expired or was already used/, warm_outcome(@member).fetch("message"))
    assert_nobody_signed_in_or_created { provider_answers(newer, "newer-uid") }
    assert_returned_to_warm_account
    assert_equal "newer-uid", @member.reload.oidc_uid

    @member.update!(oidc_provider: nil, oidc_uid: nil)
    link = leave_from_warm_account(@member)
    get WARM_RETURN.delete_suffix("#single-sign-on")
    before_sign_in = request.env["HTTP_COOKIE"]
    sign_in = leave_for_provider(SIGN_IN)
    provider_answers(link, "member-uid", follow: false, cookie: before_sign_in)
    assert_not session_cookie_written?, "a link return must not publish its older session"
    assert_equal "member-uid", @member.reload.oidc_uid
    assert_difference("Session.count", 1) { provider_answers(sign_in, "other-uid") }
    assert_redirected_to web_preview_library_path
    assert_equal @other.id, Session.order(:id).last.user_id
  end

  test "a late link result page carrying an older cookie publishes nothing and leaves a newer ordinary sign-in usable" do
    @other.update!(oidc_provider: "oidc", oidc_uid: "other-uid")
    sign_in_as(@member)
    link = leave_from_warm_account(@member)
    provider_answers(link, "member-uid", follow: false)
    result = response.location
    get WARM_RETURN.delete_suffix("#single-sign-on")
    before_sign_in = request.env["HTTP_COOKIE"]
    sign_in = leave_for_provider(SIGN_IN)

    get result, headers: { "Cookie" => before_sign_in }
    assert_redirected_to WARM_RETURN
    assert_not session_cookie_written?, "a link result must not publish its older session"
    preview_get web_preview_api_account_oidc_outcome_path, user: @member, headers: { "Cookie" => before_sign_in }
    assert_equal "Pocket ID is now linked to your account.", response.parsed_body.dig("outcome", "message")
    assert_not session_cookie_written?, "reading the result must not publish an older session"

    assert_difference("Session.count", 1) { provider_answers(sign_in, "other-uid") }
    assert_redirected_to web_preview_library_path
    assert_equal @other.id, Session.order(:id).last.user_id
  end

  test "a successful link is announced only to the sign-in that started it" do
    sign_in_as(@member)
    provider_answers(leave_from_warm_account(@member), "member-uid", follow: false)
    result = response.location
    delete session_path
    sign_in_as(@other)

    get result
    assert_redirected_to WARM_RETURN
    assert_nil warm_outcome(@other)
    assert_equal "member-uid", @member.reload.oidc_uid
  end

  test "a link return that names its own nonce, or a link hand-off without a provider state, is refused" do
    SettingsService.set(:oidc_auto_create_users, true)
    sign_in_as(@member)
    authorization = leave_from_warm_account(@member)
    elsewhere = authorization.merge("nonce" => "nonce-of-another-authorization")
    assert_nobody_signed_in_or_created { provider_answers(elsewhere, "member-uid", extra: { nonce: elsewhere.fetch("nonce") }) }
    assert_nil @member.reload.oidc_uid
    assert_equal "failed", OidcLinkAttempt.sole.status

    OmniAuth.config.test_mode = true
    OmniAuth.config.mock_auth[:oidc] = OmniAuth::AuthHash.new(provider: "oidc", uid: "mock-uid", info: { email: "mock@example.test", name: "Mock" })
    request_phase = provider_request_from(start_warm_link(@member))
    delete session_path
    assert_nobody_signed_in_or_created do
      post request_phase
      follow_redirect! while response.redirect? && response.location.include?("/auth/oidc/callback")
    end
    assert_nil User.find_by(oidc_uid: "mock-uid")
  ensure
    OmniAuth.config.test_mode = false
    OmniAuth.config.mock_auth[:oidc] = nil
  end

  test "the sign-in and link request paths accept a trailing slash like the base release" do
    sign_in_as(@member)
    leave_for_provider("/auth/oidc/?oidc_sign_in=1")
    linked = leave_for_provider(provider_request_from(start_warm_link(@member)).sub("/auth/oidc/link?", "/auth/oidc/link/?"))
    assert_nobody_signed_in_or_created { provider_answers(linked, "member-uid") }
    assert_returned_to_warm_account
    assert_equal "member-uid", @member.reload.oidc_uid
  end

  test "an ordinary sign-in in progress survives a page response that puts back an older session cookie" do
    @other.update!(oidc_provider: "oidc", oidc_uid: "other-uid")
    sign_in_as(@member)
    provider_answers(leave_from_warm_account(@member), "member-uid")
    leave_for_provider(SIGN_IN)
    older_session = cookie_snapshot.fetch("_shelfarr_session")
    sign_in = leave_for_provider(SIGN_IN)

    cookies["_shelfarr_session"] = older_session
    with_env(WebPreview::Access::VARIABLE => nil) do
      get profile_path
      assert_response :success
    end
    get profile_path
    assert_redirected_to web_preview_account_path
    get WARM_RETURN.delete_suffix("#single-sign-on")
    assert_response :success

    assert_difference("Session.count", 1) { provider_answers(sign_in, "other-uid") }
    assert_redirected_to web_preview_library_path
    assert_equal @other.id, Session.order(:id).last.user_id
  end

  test "cancelling an older ordinary sign-in never removes a newer one's state" do
    @other.update!(oidc_provider: "oidc", oidc_uid: "other-uid")
    older = leave_for_provider(SIGN_IN)
    older_session = cookie_snapshot.fetch("_shelfarr_session")
    newer = leave_for_provider(SIGN_IN)

    provider_cancels(older)
    cookies["_shelfarr_session"] = older_session

    assert_difference("Session.count", 1) { provider_answers(newer, "other-uid") }
    assert_redirected_to web_preview_library_path
    assert_equal @other.id, Session.order(:id).last.user_id
  end

  test "ordinary sign-in completion and sign-out invalidate other pending returns" do
    @member.update!(oidc_provider: "oidc", oidc_uid: "member-uid")
    @other.update!(oidc_provider: "oidc", oidc_uid: "other-uid")
    pending_before_login = leave_for_provider(SIGN_IN)
    current = leave_for_provider(SIGN_IN)
    assert_difference("Session.count", 1) { provider_answers(current, "other-uid") }
    assert_redirected_to web_preview_library_path
    assert_no_difference("Session.count") { provider_answers(pending_before_login, "member-uid") }
    assert_match %r{\A/auth/failure\?}, response.location
    get profile_path
    assert_response :success
    assert_equal @other.id, Session.order(:id).last.user_id

    pending_before_logout = leave_for_provider(SIGN_IN)
    assert_difference("Session.count", -1) { delete session_path }
    assert_no_difference("Session.count") { provider_answers(pending_before_logout, "member-uid") }
    assert_match %r{\A/auth/failure\?}, response.location
    get profile_path
    assert_redirected_to new_session_path

    next_sign_in = leave_for_provider(SIGN_IN)
    assert_difference("Session.count", 1) { provider_answers(next_sign_in, "member-uid") }
    assert_redirected_to profile_path
    assert_equal @member.id, Session.order(:id).last.user_id
  end

  test "a new ordinary sign-in must return with its dedicated authorization cookie" do
    @other.update!(oidc_provider: "oidc", oidc_uid: "other-uid")
    pending = leave_for_provider(SIGN_IN)
    assert cookies[OidcLinkFlow.sign_in_cookie_name(pending.fetch("state"))].present?
    cookies.delete(OidcLinkFlow.sign_in_cookie_name(pending.fetch("state")))

    assert_no_difference("Session.count") { provider_answers(pending, "other-uid") }
    assert_match %r{\A/auth/failure\?}, response.location
  end

  test "an ordinary sign-in that started on the previous release can still finish" do
    @other.update!(oidc_provider: "oidc", oidc_uid: "other-uid")
    modern = leave_for_provider(SIGN_IN)
    cookies.delete(OidcLinkFlow.sign_in_cookie_name(modern.fetch("state")))
    pre_upgrade = modern.merge("state" => SecureRandom.hex(16))
    change_cookie_session { |data| data["omniauth.state"] = pre_upgrade.fetch("state") }

    assert_difference("Session.count", 1) { provider_answers(pre_upgrade, "other-uid") }
    assert_redirected_to web_preview_library_path
    assert_equal @other.id, Session.order(:id).last.user_id
  end

  test "a repeated link return that the provider refuses still comes back to warm Account without a new result" do
    sign_in_as(@member)
    authorization = leave_from_warm_account(@member)
    provider_answers(authorization, "member-uid")
    assert_equal "Pocket ID is now linked to your account.", warm_outcome(@member).fetch("message")
    stub_request(:post, "#{OidcProviderTestHelper::ISSUER}/token").to_return(status: 400, headers: { "Content-Type" => "application/json" }, body: { error: "invalid_grant" }.to_json)

    assert_nobody_signed_in_or_created do
      get "/auth/oidc/callback", params: { code: "code-member-uid", state: authorization.fetch("state") }
      assert_match %r{\A/auth/oidc/link/result\?oidc_link_origin=warm\z}, response.location
      follow_redirect!
    end
    assert_returned_to_warm_account
    assert_nil warm_outcome(@member)
    assert_equal [ "member-uid", "linked" ], [ @member.reload.oidc_uid, OidcLinkAttempt.sole.status ]
  end

  test "a link return must come as a plain GET with a signed ID token, and never names its own nonce" do
    sign_in_as(@member)
    authorization = leave_from_warm_account(@member)
    elsewhere = authorization.merge("nonce" => "nonce-of-another-authorization")
    provider_answers(elsewhere, "member-uid", follow: false)
    assert_nobody_signed_in_or_created do
      post "/auth/oidc/callback?#{{ code: "code-member-uid", state: authorization.fetch("state") }.to_query}", params: { nonce: elsewhere.fetch("nonce") }
      follow_redirect!
    end
    assert_nil @member.reload.oidc_uid

    authorization = leave_from_warm_account(@member)
    stub_request(:post, "#{OidcProviderTestHelper::ISSUER}/token").to_return(headers: { "Content-Type" => "application/json" }, body: { access_token: "access-member-uid", token_type: "Bearer" }.to_json)
    stub_request(:get, "#{OidcProviderTestHelper::ISSUER}/userinfo").to_return(headers: { "Content-Type" => "application/json" }, body: { sub: "member-uid", email: "member-uid@example.test" }.to_json)
    assert_nobody_signed_in_or_created do
      get "/auth/oidc/callback", params: { code: "code-member-uid", state: authorization.fetch("state") }
      follow_link_result
    end
    assert_returned_to_warm_account
    assert_equal "Pocket ID did not send an identity. Nothing was changed.", warm_outcome(@member).fetch("message")
    assert_nil @member.reload.oidc_uid
  end

  test "a warm result is read only by warm Account, and only while it is recent" do
    sign_in_as(@member)
    provider_cancels(leave_from_warm_account(@member))
    get profile_path
    assert_nil flash[:alert]
    assert_equal "Linking Pocket ID was cancelled. Nothing was changed.", warm_outcome(@member).fetch("message")

    provider_cancels(leave_from_warm_account(@member))
    travel OidcLinkAttempt::OUTCOME_TTL + 1.second do
      assert_nil warm_outcome(@member)
    end
  end

  test "a duplicate return cannot replace the cancellation its first redirect will show" do
    sign_in_as(@member)
    authorization = leave_from_warm_account(@member)
    get "/auth/oidc/callback", params: { error: "access_denied", state: authorization.fetch("state") }
    cancellation = response.location
    get "/auth/oidc/callback", params: { error: "access_denied", state: authorization.fetch("state") }
    assert_no_match(/oidc_link_result/, response.location)

    get cancellation
    assert_returned_to_warm_account
    assert_equal "Linking Pocket ID was cancelled. Nothing was changed.", warm_outcome(@member).fetch("message")
  end

  test "a link stays a link when provider setup or the link lookup fails for a moment" do
    SettingsService.set(:oidc_auto_create_users, true)
    sign_in_as(@member)
    authorization = leave_from_warm_account(@member)
    SettingsService.stub(:oidc_configured?, -> { raise ActiveRecord::ConnectionTimeoutError, "busy" }) do
      assert_nobody_signed_in_or_created { provider_answers(authorization, "brand-new-uid") }
    end
    assert_returned_to_warm_account
    assert_equal "Pocket ID did not link your account (busy). Nothing was changed.", warm_outcome(@member).fetch("message")
    assert_nobody_signed_in_or_created { provider_answers(authorization, "brand-new-uid") }
    assert_returned_to_warm_account
    assert_nil warm_outcome(@member)
    assert_equal "failed", OidcLinkAttempt.order(:id).last.status
    assert_nil @member.reload.oidc_uid

    authorization = leave_from_warm_account(@member)
    OidcLinkAttempt.stub(:by_state, ->(_) { raise ActiveRecord::ConnectionTimeoutError, "busy" }) do
      assert_nobody_signed_in_or_created { provider_answers(authorization, "brand-new-uid") }
    end
    assert_match %r{\A/auth/failure\?message=busy}, response.location
    assert_not session_cookie_written?
    assert_nobody_signed_in_or_created { provider_answers(authorization, "brand-new-uid") }
    assert_returned_to_warm_account
    assert_equal "brand-new-uid", @member.reload.oidc_uid
    @member.update!(oidc_provider: nil, oidc_uid: nil)

    authorization = leave_from_warm_account(@member)
    SettingsService.stub(:oidc_configured?, -> { raise ActiveRecord::ConnectionTimeoutError, "busy" }) do
      OidcLinkAttempt.stub(:by_state, ->(_) { raise ActiveRecord::ConnectionTimeoutError, "busy" }) do
        assert_nobody_signed_in_or_created { provider_answers(authorization, "brand-new-uid") }
      end
    end
    assert_no_match(/oidc_link_result/, response.location)
    assert_nobody_signed_in_or_created { provider_answers(authorization, "brand-new-uid") }
    assert_returned_to_warm_account
    assert_equal "brand-new-uid", @member.reload.oidc_uid
    assert_not User.where.not(id: @member.id).exists?(oidc_uid: "brand-new-uid")
  end

  test "changing the provider's scopes or secret while linking refuses the link" do
    sign_in_as(@member)
    [ [ :oidc_scopes, "openid profile" ], [ :oidc_client_secret, "rotated-secret" ] ].each do |key, value|
      authorization = leave_from_warm_account(@member)
      original = SettingsService.get(key)
      SettingsService.set(key, value)
      begin
        provider_answers(authorization, "member-uid", secret: SettingsService.get(:oidc_client_secret))
      ensure
        SettingsService.set(key, original)
      end

      assert_returned_to_warm_account
      assert_equal "Single sign-on settings changed while you were linking. Nothing was changed; start linking again.", warm_outcome(@member).fetch("message"), key.to_s
      assert_nil @member.reload.oidc_uid, key.to_s
    end
  end

  test "a member taken off the preview list while linking finishes on the classic account page" do
    sign_in_as(@member)
    handoff = start_warm_link(@member)
    ENV[WebPreview::Access::VARIABLE] = @other.id.to_s
    request_phase = provider_request_from(handoff)
    assert_select "body.entry-app", count: 0
    assert_select "h1", "Link Pocket ID to your account"

    provider_answers(leave_for_provider(request_phase), "member-uid")

    assert_redirected_to profile_path
    follow_redirect!
    assert_equal "Pocket ID is now linked to your account.", flash[:notice]
    assert_equal "member-uid", @member.reload.oidc_uid
  end

  test "unlinking voids a link that is out at the provider" do
    sign_in_as(@member)
    authorization = leave_from_warm_account(@member)
    @member.update!(oidc_provider: "oidc", oidc_uid: "first-uid")
    post web_preview_api_account_oidc_unlink_path, params: { current_password: PASSWORD }, headers: account_headers(@member), as: :json
    assert_response :success

    assert_nobody_signed_in_or_created { provider_answers(authorization, "second-uid") }

    assert_match(/expired or was already used/, warm_outcome(@member).fetch("message"))
    assert_nil @member.reload.oidc_uid
  end

  test "a classic link, refusal or cancellation returns to the classic account page" do
    @other.update!(oidc_provider: "oidc", oidc_uid: "taken-uid")
    sign_in_as(@member)
    post link_oidc_profile_path
    provider_answers(leave_for_provider(classic_request_phase), "taken-uid")
    assert_redirected_to profile_path
    follow_redirect!
    assert_equal "That OIDC account is already linked to another Shelfarr user.", flash[:alert]

    post link_oidc_profile_path
    provider_cancels(leave_for_provider(classic_request_phase))
    assert_redirected_to profile_path
    follow_redirect!
    assert_equal "Linking Pocket ID was cancelled. Nothing was changed.", flash[:alert]

    post link_oidc_profile_path
    provider_answers(leave_for_provider(classic_request_phase), "member-uid")
    assert_redirected_to profile_path
    follow_redirect!
    assert_equal "Pocket ID is now linked to your account.", flash[:notice]
    assert_equal "member-uid", @member.reload.oidc_uid
  end
end
