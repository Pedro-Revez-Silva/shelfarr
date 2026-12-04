# frozen_string_literal: true

require "test_helper"
require_relative "../test_helpers/web_preview_test_helper"
require_relative "../test_helpers/android_updates_test_helper"

class WarmEntryTest < ActionDispatch::IntegrationTest
  include WebPreviewTestHelper
  include AndroidUpdatesTestHelper

  PASSWORD = "Password123!"
  WARM_CONTROLLERS = %w[sessions registrations consumer/connections android_apps].freeze
  RETIRED_WORDS = /\b(classic|preview|experimental)\b/i

  setup do
    @member = users(:one)
    @admin = users(:two)
    @member.update!(failed_login_count: 0, locked_until: nil)
    SettingsService.set(:auth_disabled, false)
    SettingsService.set(:oidc_enabled, false)
    SettingsService.set(:oidc_auto_redirect, false)
    SettingsService.set(:oidc_issuer, "")
    SettingsService.set(:oidc_client_id, "")
    SettingsService.set(:oidc_client_secret, "")
    setup_android_updates
  end

  teardown { teardown_android_updates }

  def with_warm_entry(&block)
    with_preview_users(@admin, &block)
  end

  def without_web_preview(&block)
    with_env(WebPreview::Access::VARIABLE => nil, &block)
  end

  def enable_oidc(auto_redirect: false)
    SettingsService.set(:oidc_enabled, true)
    SettingsService.set(:oidc_auto_redirect, auto_redirect)
    SettingsService.set(:oidc_issuer, "https://auth.example.com")
    SettingsService.set(:oidc_client_id, "client-id")
    SettingsService.set(:oidc_client_secret, "client-secret")
    SettingsService.set(:oidc_provider_name, "Pocket ID")
  end

  def assert_warm_page(cache_control: "private, no-store")
    assert_select "body.web-preview.entry-app[data-turbo=false]"
    assert_select "link[rel=stylesheet][href*='web/preview']"
    assert_select "nav[aria-label=Main]", false
    if css_select("#shelfarr-entry").present?
      assert_select "body > #shelfarr-entry"
      assert_select "script[src*='web/entry'][type=module]"
      assert_equal cache_control, response.headers["Cache-Control"]
    else
      assert_select "main#main .auth-card"
    end
    assert_no_match RETIRED_WORDS, visible_text
  end

  def assert_classic_page
    assert_select "body.entry-app", false
    assert_select "body.bg-gray-950"
  end

  def visible_text
    document = Nokogiri::HTML(response.body)
    document.css("script, style, head").each(&:remove)
    document.at("body").text.squish
  end

  def flash_alert
    return entry_data.fetch("messages").find { |message| message["kind"] == "alert" }.fetch("message") if css_select("#shelfarr-entry").present?

    css_select("[data-entry-flash=alert][role=alert]").sole.text.squish
  end

  def entry_data
    JSON.parse(css_select("script#shelfarr-entry-data").sole.content)
  end

  def fallback_forms
    css_select("#shelfarr-entry form")
  end

  def submit_fallback(form, **values)
    fields = form.css("input[type=hidden]").to_h { |input| [ input["name"], input["value"] ] }
    send(form["method"], form["action"], params: fields.merge(values.stringify_keys))
  end

  def assert_fallback_field(name, **attributes)
    input = css_select("#shelfarr-entry input[name='#{name}']").sole
    assert input.key?("required"), "#{name} is required"
    attributes.each { |attribute, value| assert_equal value, input[attribute.to_s.dasherize], "#{name} #{attribute}" }
  end

  def otp_user
    @member.update!(otp_secret: ROTP::Base32.random, otp_required: true)
    @member
  end

  def pending_grant(requesting: false)
    scope = requesting ? (ConsumerDeviceGrant::SCOPES + ConsumerDeviceGrant::REQUEST_SCOPES) : ConsumerDeviceGrant::SCOPES
    grant, _, code = ConsumerDeviceGrant.issue!(client_name: "Fixture phone", scope: scope.join(" "))
    [ grant, code ]
  end

  test "every template these pages render has a warm version, so the warm layout never wraps an old page" do
    WARM_CONTROLLERS.each do |directory|
      templates = Dir[Rails.root.join("app/views", directory, "*.html.erb")].reject { |path| File.basename(path).start_with?("_") }
      assert_not_empty templates, directory
      templates.each do |path|
        assert File.exist?(path.sub(/\.html\.erb\z/, ".html+warm.erb")), "#{path} has no warm version"
      end
    end
  end

  test "the stylesheet the warm pages link carries their layout rules" do
    with_warm_entry { get new_session_path }
    stylesheet = css_select("link[rel=stylesheet]").sole["href"]

    get stylesheet

    assert_response :success
    assert_includes response.body, ".entry-app .auth-main--wide{"
  end

  test "servers without the web preview keep the current pages at the same addresses" do
    without_web_preview { get new_session_path }
    assert_response :success
    assert_classic_page

    sign_in_as(@member)
    without_web_preview { get consumer_connect_path }
    assert_classic_page
  end

  def with_precompiled_assets(manifest, files: [])
    Dir.mktmpdir("warm-entry-assets", Rails.root.join("tmp")) do |directory|
      output = Pathname(directory)
      output.join(".manifest.json").write(JSON.generate(manifest))
      files.each { |file| output.join(file).tap { |path| path.dirname.mkpath }.write("") }
      resolver = Propshaft::Resolver::Static.new(manifest_path: output.join(".manifest.json"), prefix: "/assets")
      Rails.application.assets.stub(:resolver, resolver) { yield }
    end
  end

  test "a precompiled server whose web bundle was never built keeps the current sign-in page" do
    with_precompiled_assets({ "tailwind.css" => "tailwind-1.css" }, files: [ "tailwind-1.css" ]) do
      assert_not WarmEntry.stylesheet_built?
    end
  end

  test "a precompiled bundle counts only when its compiled file is there to serve" do
    manifest = { "web/preview.css" => { "digested_path" => "web/preview-1.css", "integrity" => nil } }

    with_precompiled_assets(manifest, files: [ "web/preview-1.css" ]) do
      assert WarmEntry.stylesheet_built?
    end
    with_precompiled_assets(manifest) do
      assert_not WarmEntry.stylesheet_built?
    end
  end

  test "the preview counts as built only when both its stylesheet and its script are there to serve" do
    manifest = { "web/preview.css" => { "digested_path" => "web/preview-1.css", "integrity" => nil },
                 "web/preview.js" => { "digested_path" => "web/preview-1.js", "integrity" => nil } }

    with_precompiled_assets(manifest, files: [ "web/preview-1.css", "web/preview-1.js" ]) do
      assert WarmEntry.preview_built?
    end
    with_precompiled_assets(manifest, files: [ "web/preview-1.css" ]) do
      assert WarmEntry.stylesheet_built?
      assert_not WarmEntry.preview_built?
    end
  end

  test "without a servable bundle the current sign-in page renders instead of failing" do
    WarmEntry.stub(:stylesheet_built?, false) do
      with_warm_entry { get new_session_path }
    end

    assert_response :success
    assert_classic_page
    assert_select "input[name=password]"
  end

  test "an older bundle without the entry script keeps the sign-in form usable" do
    available = WarmEntry.method(:asset_built?)
    WarmEntry.stub(:asset_built?, ->(path) { path != WarmEntry::ENTRY_SCRIPT && available.call(path) }) do
      with_warm_entry { get new_session_path }
    end

    assert_response :success
    assert_classic_page
    assert_select "input[name=password]"
  end

  test "a frame request with the preview off keeps the frame layout it had" do
    without_web_preview { get new_session_path, headers: { "Turbo-Frame" => "modal" } }

    assert_response :success
    assert_select "body[class]", false
    assert_select "link[rel=stylesheet]", false
    assert_select "nav[aria-label=Main]", false
    assert_select "input[name=password]"
  end

  test "the warm sign-in page still ends a session the server has expired" do
    sign_in_as(@member)
    expired = Current.session
    expired.update!(created_at: 2.days.ago)
    SettingsService.set(:session_max_age_days, 1)

    with_warm_entry { get new_session_path }

    assert_response :success
    assert_warm_page
    assert_not Session.exists?(expired.id)
    assert_empty cookies[:session_id].to_s
    assert_select "[data-entry-account]", false
    assert_nil entry_data.fetch("account_name")
  ensure
    SettingsService.set(:session_max_age_days, 30)
  end

  test "a signed-in visitor sees which account the entry page acts for" do
    sign_in_as(@member)

    with_warm_entry { get consumer_connect_path }

    assert_equal @member.name, entry_data.fetch("account_name")
  end

  test "password sign-in posts to the same session endpoint with a CSRF token and returns to the page that asked" do
    with_warm_entry do
      with_forgery_protection do
        get consumer_connect_path(user_code: "ABCD-EFGH")
        assert_redirected_to new_session_path
        follow_redirect!

        assert_response :success
        assert_warm_page
        assert_select "title", "Sign in · Shelfarr"
        assert_select "[data-controller=consumer-offline-signed-out]"
        data = entry_data
        assert_equal "sign_in", data.fetch("page")
        assert_equal session_path, data.dig("form", "action")
        token = data.dig("form", "token")
        assert token.present?
        assert data.fetch("password_required")
        assert_nil data.fetch("sso")
        assert_equal [ [ session_path, "post", token ] ], fallback_forms.map { |form| [ form["action"], form["method"], form.at_css("input[name=authenticity_token]")["value"] ] }

        post session_path, params: { username: @member.username, password: PASSWORD }
        assert_response :unprocessable_entity
        assert_nil cookies[:session_id].presence

        post session_path, params: { authenticity_token: token, username: @member.username, password: PASSWORD }
        assert_redirected_to consumer_connect_url(user_code: "ABCD-EFGH")
        follow_redirect!
        assert_warm_page
        assert_equal "ABCD-EFGH", entry_data.dig("connection", "code")
      end
    end
  end

  test "a wrong password, a locked account and an unknown user each explain themselves on the warm page" do
    with_warm_entry do
      post session_path, params: { username: @member.username, password: "wrong" }
      assert_redirected_to new_session_path
      follow_redirect!
      assert_warm_page
      assert_equal "Invalid username or password. 4 attempts remaining.", flash_alert

      post session_path, params: { username: "nobody", password: "wrong" }
      follow_redirect!
      assert_equal "Invalid username or password.", flash_alert

      @member.update!(locked_until: 10.minutes.from_now)
      post session_path, params: { username: @member.username, password: PASSWORD }
      follow_redirect!
      assert_match(/\AAccount is locked\. Try again in/, flash_alert)
      assert_nil cookies[:session_id].presence
    end
  end

  test "two-step verification takes the code, rejects a wrong one and accepts a backup code" do
    user = otp_user
    backup = user.generate_backup_codes!.first

    with_warm_entry do
      post session_path, params: { username: user.username, password: PASSWORD }
      assert_redirected_to verify_otp_session_path
      follow_redirect!

      assert_warm_page
      assert_equal "verify", entry_data.fetch("page")
      assert_equal submit_otp_session_path, entry_data.dig("form", "action")
      assert_equal new_session_path, entry_data.fetch("back")

      post submit_otp_session_path, params: { otp_code: "000000" }
      assert_redirected_to verify_otp_session_path
      follow_redirect!
      assert_equal "Invalid verification code. Please try again.", flash_alert
      assert_nil cookies[:session_id].presence

      post submit_otp_session_path, params: { otp_code: backup.downcase }
      assert_redirected_to root_path
      assert cookies[:session_id].present?
    end
  end

  test "without scripts, sign-in, two-step verification and app approval work through the server-rendered forms" do
    user = otp_user
    backup = user.generate_backup_codes!.first
    grant, code = pending_grant(requesting: true)

    with_preview_users(@admin, @member) do
      with_forgery_protection do
        get consumer_connect_path(user_code: code)
        follow_redirect!
        assert_select "#shelfarr-entry .boot-message", false
        assert_select "#shelfarr-entry h1", "Sign in"
        assert_fallback_field "username", autocomplete: "username", spellcheck: "false"
        assert_fallback_field "password", type: "password", autocomplete: "current-password", maxlength: "72"
        submit_fallback(fallback_forms.sole, username: user.username, password: PASSWORD)
        assert_redirected_to verify_otp_session_path
        follow_redirect!

        assert_select "#shelfarr-entry h1", "Two-step verification"
        assert_fallback_field "otp_code", autocomplete: "one-time-code", maxlength: "8"
        assert_select "#shelfarr-entry a[href='#{new_session_path}']", "Cancel and sign in again"
        submit_fallback(fallback_forms.sole, otp_code: backup)
        assert_redirected_to consumer_connect_url(user_code: code)
        follow_redirect!

        assert_select "#shelfarr-entry h1", "Connect your Shelfarr app"
        assert_select "#shelfarr-entry .user-code", code.upcase
        assert_select "#shelfarr-entry button[name=decision]", count: 2
        consent = fallback_forms.sole
        assert_equal entry_data.dig("form", "token"), consent.at_css("input[name=authenticity_token]")["value"]
        submit_fallback(consent, decision: "allow")
        assert_response :success
        assert_select "#shelfarr-entry h1", "App connected"
        assert_select "#shelfarr-entry a[href='#{web_preview_account_section_path(section: "security")}']"
        assert grant.reload.approved_at
        assert_equal user, grant.user
      end
    end
  end

  test "without scripts, the code entry, another account's app and the first account use server-rendered forms" do
    sign_in_as(@member)
    with_warm_entry do
      get consumer_connect_path(user_code: "ZZZZ-ZZZZ")
      assert_select "#shelfarr-entry .form-error[role=alert]", /wasn't found/
      entry = fallback_forms.sole
      assert_equal [ consumer_connect_path, "get" ], [ entry["action"], entry["method"] ]
      assert_fallback_field "user_code", value: "ZZZZ-ZZZZ", autocomplete: "off"

      token, = APIToken.issue!(name: "Admin phone", user: @admin, scopes: ConsumerDeviceGrant::SCOPES, issued_via: APIToken::CONSUMER_DEVICE)
      _, _, foreign = ConsumerDeviceGrant.issue!(client_name: "Admin phone", scope: ConsumerDeviceGrant::SCOPES.join(" "), replaces: token)
      get consumer_connect_path(user_code: foreign)
      assert_select "#shelfarr-entry h1", "Different account"
      assert_not_includes response.body, "Admin phone"
      submit_fallback(fallback_forms.sole)
      assert_nil cookies[:session_id].presence
    end

    User.find_each(&:destroy!)
    with_warm_entry do
      get sign_up_path
      submit_fallback(fallback_forms.sole, user: { name: "First", username: "first", password: "short", password_confirmation: "short" })
      assert_response :unprocessable_entity
      assert_select "#shelfarr-entry .form-error[role=alert] li"
      assert_fallback_field "user[name]", value: "First", autocomplete: "name"
      assert_fallback_field "user[password]", type: "password", autocomplete: "new-password", aria_invalid: "true"
      submit_fallback(fallback_forms.sole, user: { name: "First", username: "first", password: PASSWORD, password_confirmation: PASSWORD })
      assert_redirected_to admin_setup_wizard_path
      assert User.find_by!(username: "first").admin?
    end
  end

  test "without scripts, single sign-on hand-offs and the username-only sign-in keep a button that posts" do
    enable_oidc(auto_redirect: true)
    with_warm_entry do
      get new_session_path
      assert_select "#shelfarr-entry h1", "Redirecting to Pocket ID"
      assert_equal [ [ "/auth/oidc?oidc_sign_in=1", "post" ] ], fallback_forms.map { |form| [ form["action"], form["method"] ] }
      assert_select "#shelfarr-entry a[href=?]", new_session_path(local: 1), text: "use local sign-in instead"

      get new_session_path(local: 1)
      assert_equal [ "/auth/oidc?oidc_sign_in=1", session_path ], fallback_forms.map { |form| form["action"] }
      assert_select "#shelfarr-entry .notice[role=status]", /local sign-in fallback/
    end

    SettingsService.set(:auth_disabled, true)
    with_warm_entry do
      get new_session_path
      assert_select "#shelfarr-entry input[name=password]", false
      assert_select "#shelfarr-entry button[type=submit]", "Continue"
      submit_fallback(fallback_forms.sole, username: @member.username)
      assert cookies[:session_id].present?
    end
  end

  test "the code page without a pending sign-in goes back to sign in" do
    with_warm_entry { get verify_otp_session_path }

    assert_redirected_to new_session_path
  end

  test "single sign-on offers its button beside the password form" do
    enable_oidc

    with_warm_entry { get new_session_path }

    assert_warm_page
    assert_equal "/auth/oidc?oidc_sign_in=1", entry_data.dig("sso", "action")
    assert_equal "Pocket ID", entry_data.fetch("provider")
    assert entry_data.fetch("password_required")
    assert_equal "same-origin", response.headers["Referrer-Policy"]
  end

  test "mounted entry forms post to the mounted server and escape the supplied username" do
    enable_oidc
    username = "reader </script>"
    with_warm_entry do
      get new_session_path, params: { username: username }, env: { "SCRIPT_NAME" => "/shelf" }
    end

    assert_response :success
    assert_equal "/shelf/session", entry_data.dig("form", "action")
    assert_equal "/shelf/auth/oidc?oidc_sign_in=1", entry_data.dig("sso", "action")
    assert_equal username, entry_data.fetch("username")
    assert_not_includes response.body, username
  end

  test "single sign-on auto-redirect hands off, and its local fallback and failures land on the warm form" do
    enable_oidc(auto_redirect: true)

    with_warm_entry do
      get new_session_path
      assert_warm_page
      assert_equal "sso_sign_in", entry_data.fetch("page")
      assert_equal "/auth/oidc?oidc_sign_in=1", entry_data.dig("form", "action")
      assert_equal new_session_path(local: 1), entry_data.fetch("back")

      get "/auth/failure", params: { message: "invalid_credentials" }
      assert_redirected_to new_session_path(local: 1)
      follow_redirect!
      assert_warm_page
      assert_equal "sign_in", entry_data.fetch("page")
      assert_equal "SSO authentication failed: invalid_credentials", flash_alert
      assert entry_data.fetch("local_fallback")
      assert entry_data.fetch("password_required")
    end
  end

  test "sign-in off asks for the username only and still refuses a locked account" do
    SettingsService.set(:auth_disabled, true)
    enable_oidc(auto_redirect: true)

    with_warm_entry do
      get new_session_path
      assert_warm_page
      assert_equal "sign_in", entry_data.fetch("page")
      assert_not entry_data.fetch("password_required")
      assert_nil entry_data.fetch("sso")

      @member.update!(locked_until: 10.minutes.from_now)
      post session_path, params: { username: @member.username }
      follow_redirect!
      assert_match(/\AAccount is locked/, flash_alert)
    end
  end

  test "the first account is created on the warm page and goes on to server setup" do
    User.find_each(&:destroy!)

    with_warm_entry do
      get new_session_path
      assert_redirected_to sign_up_path
      follow_redirect!
      assert_warm_page
      assert_equal "sign_up", entry_data.fetch("page")
      assert_equal sign_up_path, entry_data.dig("form", "action")

      post sign_up_path, params: { user: { name: "First", username: "first", password: "short", password_confirmation: "short" } }
      assert_response :unprocessable_entity
      assert_warm_page
      entry = entry_data
      assert_equal "First", entry.fetch("name")
      assert_equal "first", entry.fetch("username")
      assert entry.fetch("errors").present?
      assert_includes entry.fetch("invalid"), "password"
      assert_not entry.key?("password")
      assert_equal 0, User.count

      post sign_up_path, params: { user: { name: "First", username: "first", password: PASSWORD, password_confirmation: PASSWORD } }
      assert_redirected_to admin_setup_wizard_path
      assert User.find_by!(username: "first").admin?
      assert cookies[:session_id].present?
    end
  end

  test "an administrator adding people opens the TypeScript people form when enabled" do
    sign_in_as(@admin)

    with_warm_entry { get sign_up_path }
    assert_redirected_to web_preview_server_new_person_path

    without_web_preview { get sign_up_path }
    assert_response :success
    assert_classic_page
    assert_select "select[name='user[role]']"
  end

  test "sign-up stays closed to visitors once an account exists" do
    with_warm_entry do
      get sign_up_path
      assert_redirected_to root_path

      sign_in_as(@member)
      get sign_up_path
      assert_redirected_to root_path
    end
  end

  test "the phone-app code page asks for the code, says when it is unknown and approves with the CSRF token" do
    grant, code = pending_grant(requesting: true)
    sign_in_as(@member)

    with_preview_users(@member) do
      with_forgery_protection do
        get consumer_connect_path
        assert_warm_page
        assert_equal consumer_connect_path, entry_data.dig("form", "action")
        assert_equal({ "state" => "enter", "code" => "", "unknown" => false }, entry_data.fetch("connection"))
        assert_equal "private, no-store", response.headers["Cache-Control"]

        get consumer_connect_path(user_code: "ZZZZ-ZZZZ")
        assert_equal({ "state" => "enter", "code" => "ZZZZ-ZZZZ", "unknown" => true }, entry_data.fetch("connection"))

        get consumer_connect_path(user_code: code)
        assert_warm_page
        assert_equal({ "state" => "decide", "code" => code, "client" => "Fixture phone", "requesting" => true, "upgrade" => false }, entry_data.fetch("connection"))
        token = entry_data.dig("form", "token")
        assert token.present?

        post consumer_connect_path, params: { authenticity_token: token, user_code: code, decision: "allow" }
        assert_response :success
        assert_warm_page
        assert_equal "connected", entry_data.fetch("page")
        assert_equal "App connected", entry_data.fetch("heading")
        assert_equal web_preview_account_section_path(section: "security"), entry_data.fetch("account")
        assert grant.reload.approved_at
        assert_equal @member, grant.user
      end
    end
  end

  test "denying, a used code and another account's app are all answered on warm pages" do
    sign_in_as(@member)

    with_warm_entry do
      _, code = pending_grant
      post consumer_connect_path, params: { user_code: code, decision: "deny" }
      assert_response :success
      assert_equal "Connection denied", entry_data.fetch("heading")

      post consumer_connect_path, params: { user_code: code, decision: "allow" }
      assert_response :unprocessable_entity
      assert_warm_page
      assert_match(/expired or has already been used/, flash_alert)

      token, = APIToken.issue!(name: "Admin phone", user: @admin, scopes: ConsumerDeviceGrant::SCOPES, issued_via: APIToken::CONSUMER_DEVICE)
      grant, _, foreign = ConsumerDeviceGrant.issue!(client_name: "Admin phone",
        scope: (ConsumerDeviceGrant::SCOPES + ConsumerDeviceGrant::REQUEST_SCOPES).join(" "), replaces: token)
      get consumer_connect_path(user_code: foreign)
      other = entry_data.fetch("connection")
      assert_equal %w[sign_out state], other.keys.sort
      assert_equal "other_account", other.fetch("state")
      assert_equal session_path, other.dig("sign_out", "action")
      assert_not_includes response.body, "Admin phone"

      post consumer_connect_path, params: { user_code: foreign, decision: "allow" }
      assert_response :forbidden
      assert_warm_page
      assert_equal "This app is connected to a different Shelfarr account. Nothing was changed.", flash_alert
      assert_not grant.reload.approved_at

      post consumer_connect_path, params: { user_code: foreign, decision: "maybe" }
      assert_response :bad_request
    end
  end

  def android_availability
    assert_equal "android", entry_data.fetch("page")
    entry_data.fetch("availability")
  end

  test "the Android page is public and warm, and only administrators see why a build is missing" do
    https!
    android_store.write_status("checked_at" => "2026-11-08T10:00:00Z", "channels" => { "release" => { "error" => "catalog_network" } })

    with_warm_entry do
      get android_app_path
      assert_response :ok
      assert_warm_page(cache_control: "no-store")
      assert_select "title", "Shelfarr for Android · Shelfarr"
      assert_equal({ "state" => "pending", "diagnostics" => nil }, android_availability)
      assert_equal "release", entry_data.fetch("channel")
      assert_nil entry_data.fetch("account_name")
      assert_not_includes response.body, "catalog_network"
      assert_select "noscript a", false

      sign_in_as(@member)
      get android_app_path
      assert_equal({ "state" => "pending", "diagnostics" => nil }, android_availability)
      assert_equal @member.name, entry_data.fetch("account_name")
      assert_not_includes response.body, "catalog_network"
      sign_out

      sign_in_as(@admin)
      get android_app_path
      assert_equal({ "state" => "pending", "diagnostics" => { "last_problem" => "catalog_network" } }, android_availability)

      get android_app_path, params: { channel: "development" }
      assert_response :not_found
      assert_warm_page(cache_control: "no-store")
      assert_select "title", "Shelfarr for Android (development) · Shelfarr"
      assert_equal "development", entry_data.fetch("channel")
      assert_equal({ "state" => "unavailable", "regular" => android_app_path, "diagnostics" => { "kind" => "channels" } }, android_availability)
      assert_select "noscript a[href=?]", android_app_path, text: "Get the regular Android app"
    end
  end

  test "the Android page names a configuration problem only to administrators" do
    with_warm_entry do
      with_env("ANDROID_UPDATE_CHANNELS" => "beta") { get android_app_path }
      assert_response :not_found
      assert_warm_page(cache_control: "no-store")
      assert_equal({ "state" => "unavailable", "regular" => nil, "diagnostics" => nil }, android_availability)
      assert_not_includes response.body, "ANDROID_UPDATE_CHANNELS"
      assert_select "noscript a", false

      sign_in_as(@admin)
      with_env("ANDROID_UPDATE_CHANNELS" => "beta") { get android_app_path }
      diagnostics = android_availability.fetch("diagnostics")
      assert_equal "misconfigured", diagnostics.fetch("kind")
      assert_match(/\AANDROID_UPDATE_CHANNELS may only list/, diagnostics.fetch("error"))
    end
  end

  test "the Android page offers the download and the connect link under a subpath" do
    https!
    host! "books.example.org:8443"
    release = promote_fixture(fake_apk("warm"), version_code: 34)

    with_warm_entry { get android_app_path, env: { "SCRIPT_NAME" => "/shelfarr" } }

    assert_response :ok
    assert_warm_page(cache_control: "no-store")
    assert_equal({
      "state" => "ready", "version" => "2026.11.34", "size" => ActiveSupport::NumberHelper.number_to_human_size(release.size_bytes),
      "min_sdk" => 26, "notes" => "Notes for 34",
      "download" => "/shelfarr/apps/android/release/#{release.file_name}",
      "connect" => {
        "server" => "https://books.example.org:8443/shelfarr",
        "url" => "shelfarr://connect?server=https%3A%2F%2Fbooks.example.org%3A8443%2Fshelfarr"
      }
    }, android_availability)
    assert_equal "/shelfarr/", entry_data.fetch("home")
    assert_select "noscript a[href=?]", "/shelfarr/apps/android/release/#{release.file_name}", text: "Download Shelfarr 2026.11.34"
    assert_select "noscript a[href=?]", "shelfarr://connect?server=https%3A%2F%2Fbooks.example.org%3A8443%2Fshelfarr", text: "Open Shelfarr"
  end

  test "without HTTPS the Android page offers the download and no connect link" do
    release = promote_fixture(fake_apk("warm-http"), version_code: 35)

    with_warm_entry { get android_app_path }

    assert_warm_page(cache_control: "no-store")
    assert_equal "/apps/android/release/#{release.file_name}", android_availability.fetch("download")
    assert_nil android_availability.fetch("connect")
    assert_select "noscript a[href=?]", "/apps/android/release/#{release.file_name}"
    assert_select "noscript a", count: 1
  end

  test "HEAD on the warm Android page writes nothing" do
    promote_fixture(fake_apk("warm-head"))
    tree = android_tree

    with_warm_entry do
      assert_no_database_writes do
        head android_app_path
        assert_response :ok
      end
    end
    assert_equal tree, android_tree
    assert_equal "no-store", response.headers["Cache-Control"]
  end
end

class WarmEntrySubpathTest < ActionDispatch::IntegrationTest
  include WebPreviewTestHelper

  BASE = "/shelf"

  setup do
    @previous_root = ActionController::Base.relative_url_root
    ActionController::Base.relative_url_root = BASE
  end

  teardown { ActionController::Base.relative_url_root = @previous_root }

  def app
    @app ||= Rack::URLMap.new(BASE => Rails.application)
  end

  test "sign-in, its assets and its form all live under the deployment path" do
    with_preview_users(users(:two)) do
      get "#{BASE}/preview/library"
      assert_redirected_to "http://www.example.com#{BASE}/session/new"
      follow_redirect!
    end

    assert_response :success
    assert_select "body.entry-app"
    assert_select "link[rel=stylesheet][href^='#{BASE}/assets/web/preview-']"
    assert_select "script[src^='#{BASE}/assets/web/entry-'][type=module]"
    assert_select "[data-consumer-offline-signed-out-base-value='#{BASE}']"
    data = JSON.parse(css_select("script#shelfarr-entry-data").sole.content)
    assert_equal "#{BASE}/session", data.dig("form", "action")
    assert_equal "#{BASE}/", data.fetch("home")
  end
end
