# frozen_string_literal: true

require "test_helper"

class OidcLinkAttemptTest < ActiveSupport::TestCase
  setup do
    SettingsService.set(:oidc_enabled, true)
    SettingsService.set(:oidc_issuer, "https://auth.example.com")
    SettingsService.set(:oidc_client_id, "test-client")
    SettingsService.set(:oidc_client_secret, "test-secret")
    SettingsService.set(:oidc_scopes, "openid profile email")
    @member = users(:one)
    @login = @member.sessions.create!
    @session = {}
    @attempts = OidcLinkAttempt.new(@session)
  end

  def land(state, login: @login)
    verdict = @attempts.land(state) { login }
    verdict && [ verdict.status, verdict.warm ]
  end

  test "only the provider state a link left with lands as that link, once" do
    id = @attempts.start(user: @member, login: @login, warm: true)
    assert @attempts.waiting?(id, @login)
    @attempts.leave_for_provider(id, "state-1")
    assert_not @attempts.waiting?(id, @login)
    assert_nil land("state-2")
    assert_equal [ :linkable, true ], land("state-1")
    assert_nil land("state-1")
    assert_empty @session
  end

  test "a request without a link marker drops a link that was out at the provider, and a bad marker is never linkable" do
    id = @attempts.start(user: @member, login: @login, warm: false)
    @attempts.leave_for_provider(id, "link-state")
    @attempts.leave_for_provider(nil, "sign-in-state")
    assert_nil land("link-state")
    assert_nil land("sign-in-state")

    @attempts.leave_for_provider("warm-#{'x' * 43}", "forged-state")
    assert_equal [ :expired, true ], land("forged-state")
  end

  test "a link lands only for the sign-in that started it, before expiry, with the same provider settings, unless it was forgotten" do
    [
      [ -> { }, users(:two).sessions.create!, :other_sign_in ],
      [ -> { }, nil, :signed_out ],
      [ -> { travel OidcLinkAttempt::TTL + 1.second }, @login, :expired ],
      [ -> { SettingsService.set(:oidc_client_secret, "rotated") }, @login, :provider_changed ],
      [ -> { SettingsService.set(:oidc_scopes, "openid") }, @login, :provider_changed ],
      [ -> { @attempts.forget }, @login, :expired ]
    ].each do |change, login, status|
      id = @attempts.start(user: @member, login: @login, warm: false)
      @attempts.leave_for_provider(id, "state")
      change.call
      assert_equal [ status, false ], land("state", login: login), status.to_s
      travel_back
      SettingsService.set(:oidc_client_secret, "test-secret")
      SettingsService.set(:oidc_scopes, "openid profile email")
    end
  end

  test "a link started before this release is refused as expired, and never becomes a sign-in" do
    @session[OidcLinkAttempt::LEGACY_KEY] = @member.id
    assert_equal [ :expired, false ], land("old-state")
    assert_nil land("old-state")

    @session[OidcLinkAttempt::LEGACY_KEY] = @member.id
    assert_equal [ :signed_out, false ], land("old-state", login: nil)

    @session[OidcLinkAttempt::LEGACY_KEY] = @member.id
    @attempts.leave_for_provider(nil, "new-state")
    assert_equal [ :expired, false ], land("new-state")
    assert_empty @session

    @session[OidcLinkAttempt::LEGACY_KEY] = @member.id
    @attempts.start(user: @member, login: @login, warm: true)
    @attempts.forget
    assert_equal [ :expired, false ], land("old-state")
  end

  test "starting a link voids one that is still out at the provider, and only a different state is a stale return" do
    older = @attempts.start(user: @member, login: @login, warm: true)
    @attempts.leave_for_provider(older, "older-state")
    @attempts.protect_flight("older-state")
    @attempts.start(user: @member, login: @login, warm: true)
    assert_raises(OidcLinkAttempt::StaleReturn) { @attempts.protect_flight("other-state") }
    assert_equal [ :expired, true ], land("older-state")
    @attempts.protect_flight("anything")
  end

  test "a provider failure is kept only for the link it belongs to and read once by its own sign-in" do
    id = @attempts.start(user: @member, login: @login, warm: true)
    @attempts.leave_for_provider(id, "state")
    assert_nil @attempts.note_failure(state: "other-state", claimed: nil, reason: :csrf_detected)
    marker = @attempts.note_failure(state: "state", claimed: nil, reason: "<b>")
    assert_nil @attempts.take_failure(marker) { users(:two).sessions.create! }

    id = @attempts.start(user: @member, login: @login, warm: true)
    @attempts.leave_for_provider(id, "state")
    marker = @attempts.note_failure(state: "state", claimed: nil, reason: :access_denied)
    assert_nil @attempts.take_failure(nil) { @login }
    assert_nil @attempts.take_failure("other") { @login }
    verdict = @attempts.take_failure(marker) { @login }
    assert_equal [ :failed, true, "access_denied" ], [ verdict.status, verdict.warm, verdict.reason ]
    assert_nil @attempts.take_failure(marker) { @login }

    id = @attempts.start(user: @member, login: @login, warm: false)
    marker = @attempts.note_failure(state: nil, claimed: id, reason: "<script>")
    verdict = @attempts.take_failure(marker) { @login }
    assert_equal [ :failed, false, "unknown_error" ], [ verdict.status, verdict.warm, verdict.reason ]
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
