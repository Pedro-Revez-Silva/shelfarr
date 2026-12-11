# frozen_string_literal: true

require "test_helper"

class AgentConfig::ToolsTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  SAVED_KEY = "saved-prowlarr-key-123"
  CLIENT_PASSWORD = "client-password-987"
  NEW_KEY = "typed-by-user-key-456"
  TOOL_NAMES = %w[
    inspect_instance describe_configuration diagnose probe_connection apply_settings
    manage_download_clients manage_routing_rules request_secret_from_user check_secret_request complete_setup
  ].freeze

  setup do
    @admin = users(:two)
    @token, = APIToken.issue!(name: "Agent", user: @admin, scopes: [ APIToken::ADMIN_CONFIGURE ], expires_at: 2.hours.from_now, issued_via: APIToken::AGENT_SETUP)
    @registry = AgentConfig::Registry.new(AgentConfig::Context.new(user: @admin, api_token: @token, base_url: "http://shelfarr.test"))
    IndexerClient.reset_all_connections!
    Setting.where(key: %w[indexer_provider prowlarr_url prowlarr_api_key setup_wizard_completed oidc_provider_name oidc_client_secret]).delete_all
    DownloadClient.delete_all
  end

  teardown do
    IndexerClient.reset_all_connections!
  end

  def call(name, arguments = {})
    @registry.call(name, arguments)
  end

  def save_prowlarr
    SettingsService.set(:indexer_provider, "prowlarr")
    SettingsService.set(:prowlarr_url, "http://prowlarr:9696")
    SettingsService.set(:prowlarr_api_key, SAVED_KEY)
  end

  def add_client
    DownloadClient.create!(name: "qBittorrent", client_type: "qbittorrent", url: "http://qbittorrent:8080", username: "admin", password: CLIENT_PASSWORD, enabled: true)
  end

  test "the registry lists the ten tools with closed object schemas" do
    definitions = AgentConfig::Registry.definitions

    assert_equal TOOL_NAMES, definitions.map { |tool| tool[:name] }
    definitions.each do |tool|
      assert_equal "object", tool.dig(:inputSchema, :type), tool[:name]
      assert_equal false, tool.dig(:inputSchema, :additionalProperties), tool[:name]
      assert tool[:description].present?, tool[:name]
    end
  end

  test "inspect_instance reports setup state without any saved secret" do
    save_prowlarr
    add_client

    result = call("inspect_instance")

    assert_not result.error?
    text = result.payload.to_json
    assert_not_includes text, SAVED_KEY
    assert_not_includes text, CLIENT_PASSWORD
    assert_equal %w[indexer download_client folders audiobookshelf search], result.payload["checklist"].map { |item| item["id"] }
    assert_equal({ "provider" => "prowlarr", "configured" => true }, result.payload["indexer"])
    assert_equal true, result.payload["download_clients"].sole["password_saved"]
    assert_includes result.payload.dig("categories").find { |entry| entry["category"] == "indexer" }["secrets_configured"], "prowlarr_api_key"
    assert_equal "http://shelfarr.test/mcp", result.payload["mcp_url"]
  end

  test "describe_configuration shows secrets as configured flags and rejects unknown categories" do
    save_prowlarr

    settings = call("describe_configuration", "category" => "indexer").payload.fetch("settings")
    secret = settings.find { |entry| entry["key"] == "prowlarr_api_key" }
    assert_equal true, secret["secret"]
    assert_equal true, secret["configured"]
    assert_not secret.key?("value")
    assert_equal "http://prowlarr:9696", settings.find { |entry| entry["key"] == "prowlarr_url" }["value"]

    overview = call("describe_configuration").payload
    assert_includes overview["categories"].map { |entry| entry["category"] }, "download_clients"

    unknown = call("describe_configuration", "category" => "nope")
    assert unknown.error?
    assert_includes unknown.payload["categories"], "indexer"
  end

  test "apply_settings validates on a dry run, then saves through the settings pipeline and logs only key names" do
    preview = call("apply_settings", "settings" => { "prowlarr_url" => "not a url", "indexer_provider" => "prowlarr" }, "dry_run" => true)
    assert_equal false, preview.payload["valid"]
    assert_equal [ "prowlarr_url" ], preview.payload["rejections"].map { |entry| entry["key"] }
    assert_nil Setting.find_by(key: "indexer_provider")

    applied = call("apply_settings", "settings" => { "indexer_provider" => "prowlarr", "prowlarr_url" => "http://prowlarr:9696", "prowlarr_api_key" => NEW_KEY })

    assert_not applied.error?
    assert_equal %w[indexer_provider prowlarr_url prowlarr_api_key].sort, applied.payload["changed_keys"].sort
    assert_equal NEW_KEY, SettingsService.get(:prowlarr_api_key)
    assert_not_includes applied.payload.to_json, NEW_KEY
    log = ActivityLog.where(action: "agent.configured").last
    assert_equal "apply_settings", log.details["tool"]
    assert_not_includes log.details.to_json, NEW_KEY
    assert_enqueued_with(job: HealthCheckJob, args: [ { service: "indexer" } ])
  end

  test "apply_settings saves nothing when one setting is refused or locked by the environment" do
    with_env("SHELFARR_SETTING_OIDC_PROVIDER_NAME" => "Locked") do
      result = call("apply_settings", "settings" => { "indexer_provider" => "prowlarr", "oidc_provider_name" => "Mine", "made_up" => "x" })

      assert result.error?
      assert_equal %w[made_up oidc_provider_name], result.payload["rejections"].map { |entry| entry["key"] }.sort
      assert_includes result.payload["rejections"].find { |entry| entry["key"] == "oidc_provider_name" }["message"], "SHELFARR_SETTING_OIDC_PROVIDER_NAME"
      assert_nil Setting.find_by(key: "indexer_provider")
    end
  end

  test "arguments that do not match the schema are refused before any tool runs" do
    assert_raises(AgentConfig::InvalidArguments) { call("apply_settings", "settings" => { "indexer_provider" => "prowlarr" }, "dry_run" => "yes") }
    assert_raises(AgentConfig::InvalidArguments) { call("apply_settings", {}) }
    assert_raises(AgentConfig::InvalidArguments) { call("inspect_instance", "extra" => 1) }
    assert_raises(AgentConfig::InvalidArguments) { call("probe_connection", "probe" => "telegram_webhook") }
    assert_raises(AgentConfig::InvalidArguments) { call("manage_download_clients", "action" => "upsert", "client" => { "secret_sauce" => "x" }) }
    assert_raises(AgentConfig::Registry::UnknownTool) { call("drop_database") }
  end

  test "probe_connection tests unsaved indexer values without saving them" do
    stub_request(:get, "http://prowlarr:9696/api/v1/indexer").with(headers: { "X-Api-Key" => NEW_KEY }).to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

    result = call("probe_connection", "probe" => "indexer", "params" => { "indexer_provider" => "prowlarr", "prowlarr_url" => "http://prowlarr:9696", "prowlarr_api_key" => NEW_KEY })

    assert_equal true, result.payload["success"]
    assert_not_includes result.payload.to_json, NEW_KEY
    assert_nil Setting.find_by(key: "prowlarr_url")
  end

  test "probe_connection tests an unsaved download client without saving it" do
    stub_qbittorrent_connection("http://qbittorrent:8080")

    result = call("probe_connection", "probe" => "download_client", "params" => { "client_type" => "qbittorrent", "url" => "http://qbittorrent:8080", "username" => "admin", "password" => CLIENT_PASSWORD })

    assert_equal true, result.payload["success"], result.payload.inspect
    assert_not_includes result.payload.to_json, CLIENT_PASSWORD
    assert_equal 0, DownloadClient.count
    assert call("probe_connection", "probe" => "download_client", "params" => { "client_type" => "qbittorrent", "url" => { "nested" => true } }).error?
  end

  test "a secret request is answered out of band and the agent only learns that it is configured" do
    refused = call("request_secret_from_user", "target_kind" => "setting", "target_key" => "prowlarr_url")
    assert refused.error?
    assert_match(/not a secret setting/, refused.payload["error"])

    requested = call("request_secret_from_user", "target_kind" => "setting", "target_key" => "prowlarr_api_key", "label" => "Prowlarr API key", "hint" => "Settings > General")
    handoff_id = requested.payload.fetch("handoff_id")
    assert_match(AgentSecretHandoff::PUBLIC_ID_FORMAT, handoff_id)
    assert_equal "http://shelfarr.test/admin/setup_wizard/secret_handoffs/#{handoff_id}", requested.payload["handoff_url"]
    assert_equal "pending", call("check_secret_request", "handoff_id" => handoff_id).payload["status"]

    AgentSecretHandoff.find_by!(public_id: handoff_id).fulfill!(NEW_KEY, actor: @admin)

    checked = call("check_secret_request", "handoff_id" => handoff_id).payload
    assert_equal "fulfilled", checked["status"]
    assert_equal true, checked["configured"]
    assert_equal %w[configured expires_at fulfilled_at handoff_id status target_key target_kind], checked.keys.sort
    assert_equal NEW_KEY, SettingsService.get(:prowlarr_api_key)
    assert_not_includes ActivityLog.where(action: "agent.secret_fulfilled").sole.details.to_json, NEW_KEY
    assert_not_includes call("inspect_instance").payload.to_json, NEW_KEY
  end

  test "secret requests refuse environment-locked settings and unknown download clients" do
    with_env("SHELFARR_SETTING_OIDC_CLIENT_SECRET" => "from-env") do
      assert_match(/SHELFARR_SETTING_OIDC_CLIENT_SECRET/, call("request_secret_from_user", "target_kind" => "setting", "target_key" => "oidc_client_secret").payload["error"])
    end
    assert call("request_secret_from_user", "target_kind" => "download_client", "target_key" => "password", "target_record_id" => "999999").error?
    assert call("request_secret_from_user", "target_kind" => "download_client", "target_key" => "url", "target_record_id" => add_client.id.to_s).error?
    assert_equal 0, AgentSecretHandoff.count
  end

  test "a download client password handoff writes the encrypted column" do
    client = add_client
    handoff_id = call("request_secret_from_user", "target_kind" => "download_client", "target_key" => "password", "target_record_id" => client.id.to_s).payload["handoff_id"]

    AgentSecretHandoff.find_by!(public_id: handoff_id).fulfill!("brand-new-password", actor: @admin)

    assert_equal "brand-new-password", client.reload.password
    assert_equal "qBittorrent password", AgentSecretHandoff.find_by!(public_id: handoff_id).target_name
  end

  test "expired and declined requests cannot be fulfilled" do
    expired = AgentSecretHandoff.create!(user: @admin, api_token: @token, target_kind: "setting", target_key: "prowlarr_api_key", label: "Key", expires_at: 1.minute.ago)
    declined = AgentSecretHandoff.create!(user: @admin, api_token: @token, target_kind: "setting", target_key: "prowlarr_api_key", label: "Key").cancel!

    assert_raises(AgentSecretHandoff::Unavailable) { expired.fulfill!(NEW_KEY, actor: @admin) }
    assert_raises(AgentSecretHandoff::Unavailable) { declined.fulfill!(NEW_KEY, actor: @admin) }
    assert_raises(AgentSecretHandoff::Rejected) { AgentSecretHandoff.create!(user: @admin, target_kind: "setting", target_key: "prowlarr_api_key", label: "Key").fulfill!("   ", actor: @admin) }
    assert_equal "expired", call("check_secret_request", "handoff_id" => expired.public_id).payload["status"]
    assert_equal "cancelled", call("check_secret_request", "handoff_id" => declined.public_id).payload["status"]
    assert_nil Setting.find_by(key: "prowlarr_api_key")
  end

  test "download clients and routing rules are managed without exposing credentials" do
    stub_qbittorrent_connection("http://qbittorrent:8080")

    created = call("manage_download_clients", "action" => "upsert", "client" => { "name" => "Torrents", "client_type" => "qbittorrent", "url" => "http://qbittorrent:8080", "username" => "admin", "password" => CLIENT_PASSWORD })
    assert_not created.error?, created.payload.inspect
    client_id = created.payload.dig("client", "id")
    assert_not_includes created.payload.to_json, CLIENT_PASSWORD
    assert_equal CLIENT_PASSWORD, DownloadClient.find(client_id).password

    listed = call("manage_download_clients", "action" => "list").payload
    assert_equal [ client_id ], listed["clients"].map { |entry| entry["id"] }
    assert_not_includes listed.to_json, CLIENT_PASSWORD

    tested = call("manage_download_clients", "action" => "test", "id" => client_id).payload
    assert_equal true, tested["success"]

    rule = call("manage_routing_rules", "action" => "create", "rule" => { "provider" => "prowlarr", "indexer_name" => "MyAnonamouse", "download_type" => "torrent", "download_client_id" => client_id })
    assert_not rule.error?, rule.payload.inspect
    assert_equal [ "MyAnonamouse" ], call("manage_routing_rules", "action" => "list").payload["rules"].map { |entry| entry["indexer_name"] }

    deleted = call("manage_download_clients", "action" => "delete", "id" => client_id).payload
    assert_equal 1, deleted["removed_routing_rules"]
    assert_equal 0, DownloadRoutingRule.count
    assert_equal %w[create_rule delete upsert], ActivityLog.where(action: "agent.configured").map { |log| log.details["action"] }.sort
  end

  test "complete_setup finishes setup" do
    result = call("complete_setup")

    assert SetupWizard.completed?
    assert_equal true, result.payload["setup_completed"]
    assert_equal "configured", result.payload["checklist"].find { |item| item["id"] == "search" }["status"]
  end

  test "prompts are grounded in the tool names" do
    assert_equal %w[guided-setup troubleshoot-health configure-download-routing], AgentConfig::Prompts.definitions.map { |prompt| prompt[:name] }
    text = AgentConfig::Prompts.get("guided-setup", "stack" => "compose with prowlarr")[:messages].sole.dig(:content, :text)
    %w[inspect_instance probe_connection apply_settings request_secret_from_user complete_setup].each { |tool| assert_includes text, tool }
    assert_includes text, "compose with prowlarr"
    assert_raises(AgentConfig::Prompts::UnknownPrompt) { AgentConfig::Prompts.get("nope") }
  end

  test "sessions mint a two hour admin:configure token and revoking cancels its pending requests" do
    sessions = AgentConfig::Sessions.new(base_url: "http://shelfarr.test")
    started = sessions.start!(user: @admin)
    token = APIToken.authenticate(started[:raw_token])

    assert_equal [ APIToken::ADMIN_CONFIGURE ], token.scope_list
    assert token.agent_setup?
    assert_in_delta 2.hours.from_now, token.expires_at, 5
    assert_includes started[:claude_code_command], "claude mcp add --transport http shelfarr http://shelfarr.test/mcp"
    assert_includes JSON.parse(started[:mcp_json]).dig("mcpServers", "shelfarr", "headers", "Authorization"), started[:raw_token]
    assert_includes sessions.status[:sessions].map { |session| session[:id] }, token.id.to_s
    assert_not_includes sessions.status.to_json, started[:raw_token]

    handoff = AgentSecretHandoff.create!(user: @admin, api_token: token, target_kind: "setting", target_key: "prowlarr_api_key", label: "Key")
    sessions.revoke!(token, actor: @admin)

    assert_nil APIToken.authenticate(started[:raw_token])
    assert_equal "cancelled", handoff.reload.status
    assert_equal %w[agent.session_started agent.session_revoked], ActivityLog.where(action: AgentConfig::Sessions::AGENT_ACTIONS).order(:id).pluck(:action)
  end
end
