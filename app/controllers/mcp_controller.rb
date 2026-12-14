# frozen_string_literal: true

class McpController < ActionController::API
  SUPPORTED_PROTOCOL_VERSIONS = %w[2025-11-25 2025-06-18 2025-03-26].freeze
  LATEST_PROTOCOL_VERSION = SUPPORTED_PROTOCOL_VERSIONS.first
  PROTOCOL_HEADER = "MCP-Protocol-Version"
  REALM = 'Bearer realm="Shelfarr MCP"'
  PARSE_ERROR = -32_700
  INVALID_REQUEST = -32_600
  METHOD_NOT_FOUND = -32_601
  INVALID_PARAMS = -32_602
  INTERNAL_ERROR = -32_603
  INSTRUCTIONS = "Shelfarr is a self-hosted book and audiobook request manager. These tools configure and troubleshoot this Shelfarr server. " \
    "Start with inspect_instance. Test connections with probe_connection before saving. Use request_secret_from_user for API keys and passwords " \
    "so secrets never pass through the conversation. Shelfarr runs in its own container: localhost means Shelfarr itself."

  class RpcError < StandardError
    attr_reader :code

    def initialize(code, message)
      super(message)
      @code = code
    end
  end

  wrap_parameters false

  before_action :private_response
  before_action :refuse_foreign_origin
  before_action :authenticate_agent

  def create
    message = parse_message
    return if performed?
    return head(:accepted) if notification_or_response?(message)

    return render_rpc_error(nil, INVALID_REQUEST, "Invalid request", status: :bad_request) unless valid_request?(message)

    id = message["id"]
    return render_rpc_error(id, INVALID_REQUEST, "Unsupported MCP protocol version", status: :bad_request) unless supported_protocol_header?

    render json: { jsonrpc: "2.0", id: id, result: answer_rpc(message["method"], message["params"] || {}) }
  rescue RpcError => error
    render_rpc_error(id, error.code, error.message)
  rescue StandardError => error
    Rails.logger.error("[McpController] #{error.class}: #{error.message}")
    render_rpc_error(id, INTERNAL_ERROR, "Internal error")
  end

  def show
    response.set_header("Allow", "POST")
    head :method_not_allowed
  end

  def destroy
    response.set_header("Allow", "POST")
    head :method_not_allowed
  end

  private

  def private_response
    headers["Cache-Control"] = "private, no-store"
    headers["X-Content-Type-Options"] = "nosniff"
  end

  def refuse_foreign_origin
    origin = request.headers["Origin"]
    return if origin.blank?

    host = URI.parse(origin).host
    head :forbidden unless host.present? && host.casecmp?(request.host)
  rescue URI::InvalidURIError
    head :forbidden
  end

  def authenticate_agent
    scheme, raw = request.authorization.to_s.split(" ", 2)
    token = APIToken.authenticate(raw.to_s.strip) if scheme&.casecmp?("Bearer")
    return unauthorized unless token&.user && !token.user.deleted?
    return forbidden if token.consumer_device? || !token.user.admin? || !token.has_scope?(APIToken::ADMIN_CONFIGURE)

    Current.api_token = token
    Current.api_user = token.user
  end

  def unauthorized
    response.set_header("WWW-Authenticate", REALM)
    render json: { error: "unauthorized", message: "Send an Authorization: Bearer token from Shelfarr's agent setup page." }, status: :unauthorized
  end

  def forbidden
    response.set_header("WWW-Authenticate", "#{REALM}, error=\"insufficient_scope\", scope=\"#{APIToken::ADMIN_CONFIGURE}\"")
    render json: { error: "insufficient_scope", required_scope: APIToken::ADMIN_CONFIGURE }, status: :forbidden
  end

  def parse_message
    JSON.parse(request.raw_post.to_s)
  rescue JSON::ParserError
    render_rpc_error(nil, PARSE_ERROR, "Parse error", status: :bad_request)
  end

  def notification_or_response?(message)
    return false unless message.is_a?(Hash) && message["jsonrpc"] == "2.0"
    return true if !message.key?("id") && message["method"].is_a?(String)

    !message.key?("method") && (message.key?("result") || message.key?("error"))
  end

  def valid_request?(message)
    message.is_a?(Hash) && message["jsonrpc"] == "2.0" && message["method"].is_a?(String) &&
      (message["id"].is_a?(String) || message["id"].is_a?(Integer)) && (message["params"].nil? || message["params"].is_a?(Hash))
  end

  def supported_protocol_header?
    version = request.headers[PROTOCOL_HEADER]
    version.blank? || SUPPORTED_PROTOCOL_VERSIONS.include?(version)
  end

  def answer_rpc(method, payload)
    case method
    when "initialize" then initialize_result(payload)
    when "ping" then {}
    when "tools/list" then { tools: AgentConfig::Registry.definitions }
    when "tools/call" then call_tool(payload)
    when "prompts/list" then { prompts: AgentConfig::Prompts.definitions }
    when "prompts/get" then get_prompt(payload)
    else raise RpcError.new(METHOD_NOT_FOUND, "Method not found: #{method}")
    end
  end

  def initialize_result(payload)
    requested = payload["protocolVersion"]
    {
      protocolVersion: SUPPORTED_PROTOCOL_VERSIONS.include?(requested) ? requested : LATEST_PROTOCOL_VERSION,
      capabilities: { tools: { listChanged: false }, prompts: { listChanged: false } },
      serverInfo: { name: "shelfarr", title: "Shelfarr", version: AgentConfig.version },
      instructions: INSTRUCTIONS
    }
  end

  def call_tool(payload)
    name = payload["name"]
    raise RpcError.new(INVALID_PARAMS, "params.name must be a tool name") unless name.is_a?(String)

    result = AgentConfig::Registry.new(agent_context).call(name, payload["arguments"])
    {
      content: [ { type: "text", text: JSON.pretty_generate(result.payload) } ],
      structuredContent: result.payload,
      isError: result.error?
    }
  rescue AgentConfig::Registry::UnknownTool, AgentConfig::InvalidArguments => error
    raise RpcError.new(INVALID_PARAMS, AgentConfig::Redaction.new.text(error.message))
  end

  def get_prompt(payload)
    AgentConfig::Prompts.get(payload["name"], payload["arguments"] || {})
  rescue AgentConfig::Prompts::UnknownPrompt => error
    raise RpcError.new(INVALID_PARAMS, error.message)
  end

  def agent_context
    AgentConfig::Context.new(user: Current.api_user, api_token: Current.api_token, base_url: "#{request.base_url}#{request.script_name}")
  end

  def render_rpc_error(id, code, message, status: :ok)
    render json: { jsonrpc: "2.0", id: id, error: { code: code, message: message } }, status: status
  end
end
