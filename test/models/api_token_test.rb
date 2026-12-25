# frozen_string_literal: true

require "test_helper"

class APITokenTest < ActiveSupport::TestCase
  test "issue! returns a raw token and stores only the digest" do
    token, raw = APIToken.issue!(
      name: "Bot",
      user: users(:one),
      scopes: %w[search:read requests:read]
    )

    assert_match(/\Ashf_/, raw)
    assert_equal raw.first(12), token.token_prefix
    assert_not_equal raw, token.token_digest
    assert_equal token, APIToken.authenticate(raw)
  end

  test "revoked tokens do not authenticate" do
    token, raw = APIToken.issue!(
      name: "Bot",
      user: users(:one),
      scopes: %w[search:read]
    )

    token.revoke!

    assert_nil APIToken.authenticate(raw)
  end

  test "rejects unknown scopes" do
    token = APIToken.new(
      name: "Bad",
      user: users(:one),
      scopes: [ "bad:scope" ].to_json,
      token_digest: APIToken.digest("raw"),
      token_prefix: "raw"
    )

    assert_not token.valid?
    assert token.errors[:scopes].any?
  end

  test "admin:configure is a privileged scope that only works for administrators" do
    assert_includes APIToken::PRIVILEGED_SCOPES, APIToken::ADMIN_CONFIGURE
    assert_not_includes APIToken::SELF_SERVICE_SCOPES, APIToken::ADMIN_CONFIGURE

    admin_token, = APIToken.issue!(name: "Agent", user: users(:two), scopes: [ APIToken::ADMIN_CONFIGURE ], issued_via: APIToken::AGENT_SETUP)
    member_token, = APIToken.issue!(name: "Agent", user: users(:one), scopes: [ APIToken::ADMIN_CONFIGURE ])

    assert admin_token.has_scope?(APIToken::ADMIN_CONFIGURE)
    assert admin_token.agent_setup?
    assert_not member_token.has_scope?(APIToken::ADMIN_CONFIGURE)
    assert_not member_token.agent_setup?
  end
end
