# frozen_string_literal: true

require "test_helper"

class Admin::AgentSetupControllerTest < ActionDispatch::IntegrationTest
  TYPED_SECRET = "typed-into-classic-654"

  setup do
    @admin = users(:two)
    sign_in_as(@admin)
    Setting.where(key: %w[indexer_provider prowlarr_url prowlarr_api_key setup_wizard_completed]).delete_all
    DownloadClient.delete_all
  end

  def handoff(**attributes)
    AgentSecretHandoff.create!(user: @admin, target_kind: "setting", target_key: "prowlarr_api_key", label: "Prowlarr API key", hint: "Settings > General", **attributes)
  end

  test "members cannot open agent setup or answer secret requests" do
    request = handoff
    sign_out
    sign_in_as(users(:one))

    get admin_setup_wizard_agent_path
    assert_redirected_to root_path
    get admin_setup_wizard_secret_handoff_path(request.public_id)
    assert_redirected_to root_path
    post admin_setup_wizard_secret_handoff_path(request.public_id), params: { secret: TYPED_SECRET }
    assert_redirected_to root_path
    assert_nil Setting.find_by(key: "prowlarr_api_key")
  end

  test "the step by step wizard links to agent setup, which shows progress and pending requests" do
    request = handoff

    get admin_setup_wizard_path
    assert_select "#agent-setup-banner a[href='#{admin_setup_wizard_agent_path}']", "Set up with your AI agent"

    get admin_setup_wizard_agent_path
    assert_response :success
    assert_select "h1", "Set up with your AI agent"
    assert_select "#agent-check-indexer", /Indexer/
    assert_select "#secret-request-#{request.public_id} input[type=password][autocomplete=new-password]"
    assert_select "#secret-request-#{request.public_id}", /never sent to your AI/
    assert_select "button", "Start agent setup session"
  end

  test "starting a session shows the connection snippets once and ending it revokes the token" do
    post admin_setup_wizard_agent_sessions_path

    assert_response :created
    token = APIToken.where(issued_via: APIToken::AGENT_SETUP).sole
    raw = css_select("#agent-claude-command").sole.text[/shf_\w+/]
    assert_equal token, APIToken.authenticate(raw)
    assert_select "#agent-mcp-json", /mcpServers/
    assert_select "#agent-starter-prompt", /inspect_instance/

    get admin_setup_wizard_agent_path
    assert_not_includes response.body, raw
    assert_select "button", "End session & revoke"

    delete admin_setup_wizard_agent_session_path(token.id)
    assert_redirected_to admin_setup_wizard_agent_path
    assert_nil APIToken.authenticate(raw)
  end

  test "the handoff page saves the secret directly and never shows it" do
    request = handoff

    get admin_setup_wizard_secret_handoff_path(request.public_id)
    assert_response :success
    assert_select "input[type=password][name=secret]"
    assert_select "p", /Settings &gt; General|Settings > General/

    post admin_setup_wizard_secret_handoff_path(request.public_id), params: { secret: TYPED_SECRET }
    assert_redirected_to admin_setup_wizard_agent_path
    assert_equal TYPED_SECRET, SettingsService.get(:prowlarr_api_key)
    follow_redirect!
    assert_not_includes response.body, TYPED_SECRET

    get admin_setup_wizard_secret_handoff_path(request.public_id)
    assert_select "p[role=status]", /already saved/
    post admin_setup_wizard_secret_handoff_path(request.public_id), params: { secret: "again" }
    assert_response :gone
    assert_equal TYPED_SECRET, SettingsService.get(:prowlarr_api_key)
  end

  test "blank secrets are refused, requests can be declined and unknown ids are not found" do
    request = handoff

    post admin_setup_wizard_secret_handoff_path(request.public_id), params: { secret: "" }
    assert_response :unprocessable_entity
    assert_select "#handoff-error", /Enter the secret/

    post admin_setup_wizard_secret_handoff_cancel_path(request.public_id)
    assert_redirected_to admin_setup_wizard_agent_path
    assert_equal "cancelled", request.reload.status

    get admin_setup_wizard_secret_handoff_path("shh_doesnotexist")
    assert_response :not_found
  end
end
