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
  end

  def in_flight(state = "state")
    token = OidcLinkAttempt.start!(user: @member, login: @login, warm: true)
    attempt = OidcLinkAttempt.by_token(token)
    assert attempt.leave_for_provider!(state: state, nonce: "nonce-#{state}")
    attempt
  end

  test "an account has one pending link, and only digests and an HMAC of the provider settings are kept" do
    first = OidcLinkAttempt.start!(user: @member, login: @login, warm: true)
    second = OidcLinkAttempt.start!(user: @member, login: @login, warm: false)
    assert_equal %w[void waiting], OidcLinkAttempt.order(:id).pluck(:status)
    stored = OidcLinkAttempt.order(:id).last
    assert_equal OidcLinkAttempt.digest(second), stored.token_digest
    assert_not_includes stored.attributes.values.map(&:to_s), second
    assert_not_includes stored.provider_fingerprint, "test-secret"
    assert_equal 64, stored.provider_fingerprint.length
    assert_not OidcLinkAttempt.by_token(first).waiting_for?(@login)

    SettingsService.set(:oidc_scopes, "openid")
    assert_not_equal stored.provider_fingerprint, OidcLinkAttempt.provider_fingerprint
  end

  test "an attempt moves to the provider once, and only a link out at the provider can end, each ending with one receipt" do
    token = OidcLinkAttempt.start!(user: @member, login: @login, warm: true)
    attempt = OidcLinkAttempt.by_token(token)
    assert attempt.waiting_for?(@login)
    assert_not attempt.waiting_for?(users(:two).sessions.create!)
    assert_nil attempt.conclude!(to: "refused", reason: "early")
    assert attempt.leave_for_provider!(state: "state", nonce: "nonce")
    assert_not attempt.leave_for_provider!(state: "other", nonce: "other")
    assert_equal [ attempt, "nonce" ], [ OidcLinkAttempt.by_state("state"), OidcLinkAttempt.by_state("state").nonce ]
    receipt = attempt.conclude!(to: "failed", reason: "access_denied")
    assert receipt
    assert_nil attempt.conclude!(to: "refused", reason: "late")
    assert_nil attempt.mark_stale!
    assert_equal :used, attempt.claim_and_link!(@member, provider: "oidc", uid: "uid").outcome
    assert_nil @member.reload.oidc_uid
    assert_equal [ "failed", "access_denied" ], OidcLinkAttempt.take_receipt(receipt).values_at(:status, :reason)
    assert_nil OidcLinkAttempt.take_receipt(receipt)
    assert_nil attempt.mark_stale!, "a finished attempt keeps its own result"
    replaced = OidcLinkAttempt.by_token(OidcLinkAttempt.start!(user: @member, login: @login, warm: true))
    OidcLinkAttempt.start!(user: @member, login: @login, warm: true)
    stale = replaced.reload.mark_stale!
    assert_equal [ "void", OidcLinkAttempt::STALE ], OidcLinkAttempt.take_receipt(stale).values_at(:status, :reason)
  end

  test "a claim links once, and a second claim of the same attempt is refused" do
    attempt = in_flight
    assert_equal :linked, attempt.claim_and_link!(@member, provider: "oidc", uid: "uid").outcome
    assert_equal :used, OidcLinkAttempt.find(attempt.id).claim_and_link!(@member, provider: "oidc", uid: "other-uid").outcome
    assert_equal [ "linked", "uid" ], [ attempt.reload.status, @member.reload.oidc_uid ]
  end

  test "a claim made after its Shelfarr session ended or after its deadline links nothing" do
    attempt = in_flight("signed-out")
    @login.destroy!
    assert_equal :used, attempt.claim_and_link!(@member, provider: "oidc", uid: "uid").outcome
    assert_nil @member.reload.oidc_uid

    @login = @member.sessions.create!
    attempt = in_flight("late")
    travel OidcLinkAttempt::TTL + 1.second do
      assert_equal :used, attempt.claim_and_link!(@member, provider: "oidc", uid: "uid").outcome
    end
    assert_nil @member.reload.oidc_uid
  end

  test "unlinking removes the identity and voids pending links together or not at all" do
    attempt = in_flight
    @member.update!(oidc_provider: "oidc", oidc_uid: "first")
    OidcLinkAttempt.stub(:void_pending_for!, ->(_) { raise ActiveRecord::StatementInvalid, "busy" }) do
      assert_raises(ActiveRecord::StatementInvalid) { OidcLinkFlow.new({}).unlink!(@member) }
    end
    assert_equal [ "first", "in_flight" ], [ @member.reload.oidc_uid, attempt.reload.status ]

    OidcLinkFlow.new({}).unlink!(@member)
    assert_equal [ nil, "void" ], [ @member.reload.oidc_uid, attempt.reload.status ]
    assert_equal :used, attempt.claim_and_link!(@member, provider: "oidc", uid: "second").outcome
    assert_nil @member.reload.oidc_uid
  end

  test "two claims at the same moment link at most once" do
    attempt = in_flight
    copies = [ OidcLinkAttempt.find(attempt.id), OidcLinkAttempt.find(attempt.id) ]
    users = [ User.find(@member.id), User.find(@member.id) ]
    gate = Queue.new
    results = copies.each_with_index.map do |copy, index|
      Thread.new do
        gate.pop
        copy.claim_and_link!(users[index], provider: "oidc", uid: "uid-#{index}").outcome
      end
    end
    2.times { gate << true }
    outcomes = results.map(&:value)
    assert_equal [ :linked, :used ], outcomes.sort
    assert_equal "uid-#{outcomes.index(:linked)}", @member.reload.oidc_uid
  end

  test "an identity held by someone else, or an account already linked differently, refuses the claim and keeps it used" do
    users(:two).update!(oidc_provider: "oidc", oidc_uid: "taken")
    attempt = in_flight("one")
    assert_equal :taken, attempt.claim_and_link!(@member, provider: "oidc", uid: "taken").outcome
    assert_equal [ "refused", "identity_taken" ], attempt.reload.values_at(:status, :reason)

    @member.update!(oidc_provider: "oidc", oidc_uid: "mine")
    attempt = in_flight("two")
    assert_equal :conflict, attempt.claim_and_link!(@member, provider: "oidc", uid: "different").outcome
    assert_equal "mine", @member.reload.oidc_uid
  end

  test "starting a link clears attempts that expired more than a day ago and voids the account's pending ones" do
    old = in_flight("old")
    old.update_columns(expires_at: 2.days.ago)
    recent = in_flight("recent")
    other = OidcLinkAttempt.start!(user: users(:two), login: users(:two).sessions.create!, warm: false)
    OidcLinkAttempt.start!(user: @member, login: @login, warm: true)
    assert_not OidcLinkAttempt.exists?(old.id)
    assert_equal "void", recent.reload.status
    assert_equal "waiting", OidcLinkAttempt.by_token(other).status
    OidcLinkAttempt.void_pending_for!(@member)
    assert_equal [ "void" ], OidcLinkAttempt.where(user: @member).distinct.pluck(:status)
  end
end
