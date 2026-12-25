# frozen_string_literal: true

require "test_helper"

class McpControllerTest < ActionDispatch::IntegrationTest
  SAVED_KEY = "saved-prowlarr-key-123"

  setup do
    @admin = users(:two)
    @member = users(:one)
    @token, @raw = APIToken.issue!(name: "Agent", user: @admin, scopes: [ APIToken::ADMIN_CONFIGURE ], expires_at: 2.hours.from_now, issued_via: APIToken::AGENT_SETUP)
    Setting.where(key: %w[indexer_provider prowlarr_url prowlarr_api_key setup_wizard_completed api_token]).delete_all
    DownloadClient.delete_all
  end

  def rpc(method, params = nil, id: 1, token: @raw, headers: {})
    body = { jsonrpc: "2.0", id: id, method: method }
    body[:params] = params if params
    post mcp_path, params: body.to_json, headers: { "Authorization" => "Bearer #{token}", "Content-Type" => "application/json", "Accept" => "application/json, text/event-stream" }.merge(headers)
    response.parsed_body
  end

  test "initialize negotiates the protocol and advertises tools and prompts" do
    result = rpc("initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "test", version: "1" } }).fetch("result")

    assert_response :success
    assert_equal "2025-06-18", result["protocolVersion"]
    assert_equal({ "tools" => { "listChanged" => false }, "prompts" => { "listChanged" => false } }, result["capabilities"])
    assert_equal "shelfarr", result.dig("serverInfo", "name")
    assert_includes result["instructions"], "request_secret_from_user"
    assert_equal "no-store", response.headers["Cache-Control"].split(", ").last

    assert_equal "2025-11-25", rpc("initialize", { protocolVersion: "1999-01-01" }).dig("result", "protocolVersion")
  end

  test "notifications are accepted without a body and ping answers empty" do
    post mcp_path, params: { jsonrpc: "2.0", method: "notifications/initialized" }.to_json, headers: { "Authorization" => "Bearer #{@raw}", "Content-Type" => "application/json" }
    assert_response :accepted
    assert_empty response.body

    assert_equal({}, rpc("ping")["result"])
  end

  test "tools and prompts are listed and called" do
    SettingsService.set(:prowlarr_api_key, SAVED_KEY)

    assert_equal AgentConfig::Registry::TOOL_NAMES, rpc("tools/list").dig("result", "tools").map { |tool| tool["name"] }
    assert_equal %w[guided-setup troubleshoot-health configure-download-routing], rpc("prompts/list").dig("result", "prompts").map { |prompt| prompt["name"] }
    assert_equal "user", rpc("prompts/get", { name: "troubleshoot-health", arguments: { service: "indexer" } }).dig("result", "messages", 0, "role")

    result = rpc("tools/call", { name: "inspect_instance", arguments: {} }).fetch("result")
    assert_equal false, result["isError"]
    assert_equal "text", result.dig("content", 0, "type")
    assert_equal result["structuredContent"], JSON.parse(result.dig("content", 0, "text"))
    assert_not_includes response.body, SAVED_KEY
  end

  test "tool failures come back as tool errors and bad arguments as invalid params" do
    failed = rpc("tools/call", { name: "describe_configuration", arguments: { category: "nope" } }).fetch("result")
    assert_equal true, failed["isError"]
    assert_match(/Unknown category/, failed.dig("structuredContent", "error"))

    assert_equal(-32_602, rpc("tools/call", { name: "apply_settings", arguments: { dry_run: true } }).dig("error", "code"))
    assert_equal(-32_602, rpc("tools/call", { name: "no_such_tool", arguments: {} }).dig("error", "code"))
    assert_equal(-32_602, rpc("prompts/get", { name: "nope" }).dig("error", "code"))
    assert_equal(-32_601, rpc("resources/list").dig("error", "code"))
  end

  test "secrets sent by the agent are never echoed back" do
    rpc("tools/call", { name: "apply_settings", arguments: { settings: { indexer_provider: "prowlarr", prowlarr_url: "http://prowlarr:9696", prowlarr_api_key: "agent-pasted-key-789" } } })

    assert_response :success
    assert_equal "agent-pasted-key-789", SettingsService.get(:prowlarr_api_key)
    assert_not_includes response.body, "agent-pasted-key-789"

    rpc("tools/call", { name: "apply_settings", arguments: { settings: { prowlarr_url: "http://other:9696?apikey=agent-pasted-key-789", made_up: "agent-pasted-key-789" } } })
    assert_not_includes response.body, "agent-pasted-key-789"
  end

  test "malformed bodies and unsupported protocol headers are refused" do
    post mcp_path, params: "{not json", headers: { "Authorization" => "Bearer #{@raw}", "Content-Type" => "application/json" }
    assert_response :bad_request
    assert_equal(-32_700, response.parsed_body.dig("error", "code"))

    post mcp_path, params: [ { jsonrpc: "2.0", id: 1, method: "ping" } ].to_json, headers: { "Authorization" => "Bearer #{@raw}", "Content-Type" => "application/json" }
    assert_response :bad_request
    assert_equal(-32_600, response.parsed_body.dig("error", "code"))

    rpc("ping", headers: { "MCP-Protocol-Version" => "1999-01-01" })
    assert_response :bad_request
  end

  test "GET and DELETE are not offered" do
    get mcp_path, headers: { "Authorization" => "Bearer #{@raw}" }
    assert_response :method_not_allowed
    assert_equal "POST", response.headers["Allow"]

    delete mcp_path, headers: { "Authorization" => "Bearer #{@raw}" }
    assert_response :method_not_allowed
  end

  test "requests without a usable token are unauthorized" do
    SettingsService.set(:api_token, "legacy-global-token")

    [ nil, "nope", "legacy-global-token" ].each do |token|
      post mcp_path, params: { jsonrpc: "2.0", id: 1, method: "ping" }.to_json, headers: { "Authorization" => token && "Bearer #{token}", "Content-Type" => "application/json" }.compact
      assert_response :unauthorized
      assert_equal 'Bearer realm="Shelfarr MCP"', response.headers["WWW-Authenticate"]
    end

    @token.revoke!
    rpc("ping")
    assert_response :unauthorized
  end

  test "tokens without admin:configure, member tokens and consumer device tokens are forbidden" do
    _, plain = APIToken.issue!(name: "Bot", user: @admin, scopes: %w[search:read requests:admin])
    _, member = APIToken.issue!(name: "Member", user: @member, scopes: [ APIToken::ADMIN_CONFIGURE ])
    _, device = APIToken.issue!(name: "Phone", user: @admin, scopes: [ APIToken::ADMIN_CONFIGURE ], issued_via: APIToken::CONSUMER_DEVICE)

    [ plain, member, device ].each do |token|
      rpc("ping", token: token)
      assert_response :forbidden
      assert_equal "insufficient_scope", response.parsed_body["error"]
    end
  end

  test "browser requests from another origin are refused" do
    rpc("ping", headers: { "Origin" => "https://evil.example" })
    assert_response :forbidden

    rpc("ping", headers: { "Origin" => "http://www.example.com" })
    assert_response :success
  end
end
