# frozen_string_literal: true

require "application_system_test_case"

class HardcoverDeviceSignInTest < ApplicationSystemTestCase
  test "the code page connects the account on its own once Hardcover approves the code" do
    SettingsService.set(:hardcover_enabled, true)
    SettingsService.set(:hardcover_oauth_client_id, "client-123")
    SettingsService.set(:hardcover_oauth_client_secret, "")
    SettingsService.set(:hardcover_oauth_device_flow_enabled, true)
    stub_request(:get, Hardcover::Oauth::DISCOVERY_URL).to_return(status: 404)
    stub_request(:post, "https://api.hardcover.app/oauth2/device")
      .to_return(status: 200, body: { device_code: "dev-1", user_code: "ABCD-1234", verification_uri: "https://hardcover.app/link", expires_in: 900, interval: 5 }.to_json)
    token = stub_request(:post, "https://api.hardcover.app/oauth2/token")
      .with(body: hash_including("device_code" => "dev-1"))
      .to_return(status: 200, body: { access_token: "hc_at_dev", refresh_token: "hc_rt_dev", expires_in: 604_800 }.to_json)
    stub_hardcover_graphql("ShelfarrMe" => { "me" => [ { "id" => 4242, "username" => "reader" } ] }, "ShelfarrUserLists" => { "lists" => [] })
    user = users(:one)
    sign_in_as(user)

    visit profile_path
    click_button "Sign in with a code"
    assert_text "ABCD-1234"

    assert_text "Connected Hardcover account @reader.", wait: 15
    assert_current_path hardcover_subscriptions_path
    assert_requested token, times: 1
    assert_equal [ 4242, "reader" ], [ user.reload.hardcover_connection.hardcover_user_id, user.hardcover_connection.hardcover_username ]
  end
end
