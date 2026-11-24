# frozen_string_literal: true

require "test_helper"

class OidcLinkAttemptTest < ActiveSupport::TestCase
  setup do
    SettingsService.set(:oidc_enabled, true)
    SettingsService.set(:oidc_issuer, "https://auth.example.com")
    SettingsService.set(:oidc_client_id, "test-client")
    SettingsService.set(:oidc_client_secret, "test-secret")
    @member = users(:one)
    @login = @member.sessions.create!
    @session = {}
    @attempts = OidcLinkAttempt.new(@session)
  end

  def verdict(claimed, login: @login)
    found = @attempts.take(claimed, login: login)
    [ found.status, found.warm ]
  end

  test "an attempt links only once, only for the sign-in that started it, and remembers where it started" do
    id = @attempts.start(user: @member, login: @login, warm: true)
    assert_equal [ :linkable, true ], verdict(id)
    assert_equal [ :expired, true ], verdict(id)

    classic = @attempts.start(user: @member, login: @login, warm: false)
    assert_equal [ :other_sign_in, false ], verdict(classic, login: users(:two).sessions.create!)
    classic = @attempts.start(user: @member, login: @login, warm: false)
    assert_equal [ :signed_out, false ], verdict(classic, login: nil)
    @attempts.start(user: @member, login: @login, warm: false)
    assert_equal [ :linkable, false ], verdict(nil)
    @attempts.start(user: @member, login: @login, warm: false)
    assert_equal [ :expired, false ], verdict([ "classic-x" ])
    assert_empty @session
  end

  test "a link started before this release is honoured only for the same account and never with a new marker" do
    @session[:pending_oidc_link_user_id] = @member.id
    assert @attempts.pending?
    assert_equal [ :linkable, false ], verdict(nil)
    @session[:pending_oidc_link_user_id] = @member.id
    assert_equal [ :other_sign_in, false ], verdict(nil, login: users(:two).sessions.create!)
    @session[:pending_oidc_link_user_id] = @member.id
    assert_equal [ :expired, false ], verdict("classic-#{'a' * 43}")
    @session[:pending_oidc_link_user_id] = @member.id
    @attempts.start(user: @member, login: @login, warm: true)
    assert_not @session.key?(:pending_oidc_link_user_id)
    @session[:pending_oidc_link_user_id] = @member.id
    @attempts.forget
    assert_empty @session
  end

  test "an outcome is read once, by its own account, before it expires" do
    @attempts.remember_outcome(@member, "success", "Linked")
    assert_nil @attempts.take_outcome(users(:two))
    @attempts.remember_outcome(@member, "success", "x" * 400)
    assert_equal({ tone: "success", message: "#{'x' * 297}..." }, @attempts.take_outcome(@member))
    assert_nil @attempts.take_outcome(@member)
    @attempts.remember_outcome(@member, "error", "Late")
    travel OidcLinkAttempt::OUTCOME_TTL + 1.second do
      assert_nil @attempts.take_outcome(@member)
    end
  end
end
