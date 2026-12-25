# frozen_string_literal: true

require "test_helper"
require_relative "../../../test_helpers/web_preview_test_helper"

class WebPreview::Admin::SetupAgentControllerTest < ActionDispatch::IntegrationTest
  include WebPreviewTestHelper

  TYPED_SECRET = "typed-into-shelfarr-321"

  setup do
    @member = users(:one)
    @admin = users(:two)
    @previous_enabled = ENV[WebPreview::Access::VARIABLE]
    ENV[WebPreview::Access::VARIABLE] = [ @member, @admin ].map { |user| user.id.to_s }.join(",")
    Setting.where(key: %w[indexer_provider prowlarr_url prowlarr_api_key setup_wizard_completed]).delete_all
    DownloadClient.delete_all
  end

  teardown do
    ENV[WebPreview::Access::VARIABLE] = @previous_enabled
  end

  def handoff(**attributes)
    AgentSecretHandoff.create!(user: @admin, target_kind: "setting", target_key: "prowlarr_api_key", label: "Prowlarr API key", **attributes)
  end

  test "members and people outside the preview get not found and nothing changes" do
    sign_in_as(@member)
    preview_get web_preview_api_admin_setup_agent_path, user: @member
    assert_response :not_found
    post web_preview_api_admin_setup_agent_sessions_path, headers: account_headers(@member), as: :json
    assert_response :not_found
    assert_equal 0, APIToken.count

    sign_in_as(@admin)
    with_env(WebPreview::Access::VARIABLE => nil) do
      preview_get web_preview_api_admin_setup_agent_path, user: @admin
      assert_response :not_found
    end
  end

  test "status reports the MCP address, checklist, sessions, pending requests and agent activity" do
    sign_in_as(@admin)
    pending = handoff(hint: "Settings > General")
    handoff(expires_at: 1.minute.ago)
    ActivityLog.track(action: "agent.configured", user: @admin, details: { tool: "apply_settings", keys: [ "prowlarr_url" ] })

    preview_get web_preview_api_admin_setup_agent_path, user: @admin

    assert_response :success
    body = response.parsed_body
    assert_equal "http://www.example.com/mcp", body["mcp_url"]
    assert_equal %w[indexer download_client folders audiobookshelf search], body["checklist"].map { |item| item["id"] }
    assert_equal [ pending.public_id ], body["pending_handoffs"].map { |entry| entry["handoff_id"] }
    assert_equal "http://www.example.com/admin/setup_wizard/secret_handoffs/#{pending.public_id}", body["pending_handoffs"].sole["handoff_url"]
    assert_equal "Apply settings: prowlarr_url", body["recent_activity"].sole["summary"]
    assert_equal [], body["sessions"]
  end

  test "starting a session returns the token once, and ending it revokes the token and cancels its requests" do
    sign_in_as(@admin)

    post web_preview_api_admin_setup_agent_sessions_path, headers: account_headers(@admin), as: :json

    assert_response :created
    started = response.parsed_body.fetch("started")
    raw = started.fetch("raw_token")
    token = APIToken.authenticate(raw)
    assert_equal [ APIToken::ADMIN_CONFIGURE ], token.scope_list
    assert_includes started["claude_code_command"], "Bearer #{raw}"
    assert_includes started["starter_prompt"], "inspect_instance"
    assert_equal [ token.id.to_s ], response.parsed_body["sessions"].map { |session| session["id"] }

    preview_get web_preview_api_admin_setup_agent_path, user: @admin
    assert_not_includes response.body, raw

    request = handoff(api_token: token)
    delete web_preview_api_admin_setup_agent_session_path(token.id), headers: account_headers(@admin), as: :json

    assert_response :success
    assert_nil APIToken.authenticate(raw)
    assert_equal "cancelled", request.reload.status
    assert_equal [], response.parsed_body["sessions"]

    delete web_preview_api_admin_setup_agent_session_path(token.id), headers: account_headers(@admin), as: :json
    assert_response :not_found
  end

  test "a secret typed into the setup page is saved without being echoed" do
    sign_in_as(@admin)
    request = handoff

    post web_preview_api_admin_setup_agent_handoff_fulfill_path(request.public_id), params: { secret: TYPED_SECRET }, headers: account_headers(@admin), as: :json

    assert_response :success
    assert_not_includes response.body, TYPED_SECRET
    assert_equal TYPED_SECRET, SettingsService.get(:prowlarr_api_key)
    assert_equal "fulfilled", request.reload.status
    assert_equal [], response.parsed_body["pending_handoffs"]

    post web_preview_api_admin_setup_agent_handoff_fulfill_path(request.public_id), params: { secret: "again" }, headers: account_headers(@admin), as: :json
    assert_response :not_found
  end

  test "blank or non-text secrets are refused and declining saves nothing" do
    sign_in_as(@admin)
    request = handoff

    post web_preview_api_admin_setup_agent_handoff_fulfill_path(request.public_id), params: { secret: { nested: "x" } }, headers: account_headers(@admin), as: :json
    assert_response :bad_request
    post web_preview_api_admin_setup_agent_handoff_fulfill_path(request.public_id), params: { secret: "  " }, headers: account_headers(@admin), as: :json
    assert_response :unprocessable_entity
    assert_equal "secret_rejected", response.parsed_body["error"]

    post web_preview_api_admin_setup_agent_handoff_cancel_path(request.public_id), headers: account_headers(@admin), as: :json
    assert_response :success
    assert_equal "cancelled", request.reload.status
    assert_nil Setting.find_by(key: "prowlarr_api_key")
  end
end
