# frozen_string_literal: true

module AgentConfig
  class Sessions
    TTL = 2.hours
    ACTIVITY_LIMIT = 10
    AGENT_ACTIONS = %w[agent.session_started agent.session_revoked agent.configured agent.secret_fulfilled].freeze
    ACTIVITY_DETAIL_KEYS = %w[tool action keys fields target_kind target_key].freeze
    SERVER_NAME = "shelfarr"

    def initialize(base_url:)
      @base_url = base_url
    end

    def mcp_url
      "#{base_url}/mcp"
    end

    def start!(user:)
      token, raw = APIToken.issue!(name: "AI agent setup", user: user, scopes: [ APIToken::ADMIN_CONFIGURE ], expires_at: TTL.from_now, issued_via: APIToken::AGENT_SETUP)
      ActivityLog.track(action: "agent.session_started", user: user, details: { api_token_id: token.id, scopes: [ APIToken::ADMIN_CONFIGURE ] })
      {
        session: session_json(token),
        raw_token: raw,
        mcp_url: mcp_url,
        claude_code_command: claude_code_command(raw),
        mcp_json: mcp_json(raw),
        starter_prompt: starter_prompt
      }
    end

    def revoke!(token, actor:)
      token.revoke!
      AgentSecretHandoff.pending.where(api_token_id: token.id).find_each(&:cancel!)
      ActivityLog.track(action: "agent.session_revoked", user: actor, details: { api_token_id: token.id })
      token
    end

    def active_tokens
      APIToken.active.includes(:user).where("scopes LIKE ?", "%#{APIToken::ADMIN_CONFIGURE}%").order(created_at: :desc).select { |token| token.has_scope?(APIToken::ADMIN_CONFIGURE) }
    end

    def find_active(id)
      active_tokens.find { |token| token.id.to_s == id.to_s }
    end

    def status
      context = Context.new(user: nil, api_token: nil, base_url: base_url)
      Redaction.new.call({
        mcp_url: mcp_url,
        setup_completed: SetupWizard.completed?,
        checklist: InstanceSnapshot.checklist,
        sessions: active_tokens.map { |token| session_json(token) },
        pending_handoffs: AgentSecretHandoff.awaiting.order(:created_at).map { |handoff| SecretRequests.summary(handoff, context) },
        recent_activity: recent_activity
      })
    end

    def session_json(token)
      {
        id: token.id.to_s,
        name: token.name,
        token_prefix: token.token_prefix,
        agent_setup: token.agent_setup?,
        owner: token.user&.name.to_s,
        expires_at: token.expires_at&.iso8601,
        last_used_at: token.last_used_at&.iso8601,
        created_at: token.created_at.iso8601
      }
    end

    def claude_code_command(raw)
      "claude mcp add --transport http #{SERVER_NAME} #{mcp_url} --header \"Authorization: Bearer #{raw}\""
    end

    def mcp_json(raw)
      JSON.pretty_generate({ mcpServers: { SERVER_NAME => { type: "http", url: mcp_url, headers: { Authorization: "Bearer #{raw}" } } } })
    end

    def starter_prompt
      <<~TEXT.strip
        Use the shelfarr MCP server to set up my Shelfarr instance. Start with inspect_instance, then follow the guided-setup prompt:
        test every connection with probe_connection before saving, use request_secret_from_user for any API key or password instead of asking me to paste it here,
        fix anything diagnose reports, and call complete_setup when everything is healthy.
      TEXT
    end

    private

    attr_reader :base_url

    def recent_activity
      ActivityLog.where(action: AGENT_ACTIONS).recent.includes(:user).limit(ACTIVITY_LIMIT).map do |log|
        details = log.details.is_a?(Hash) ? log.details.slice(*ACTIVITY_DETAIL_KEYS) : {}
        { id: log.id.to_s, action: log.action, at: log.created_at.iso8601, actor: log.user&.name.to_s, summary: summary(log.action, details) }
      end
    end

    def summary(action, details)
      case action
      when "agent.session_started" then "Agent session started"
      when "agent.session_revoked" then "Agent session ended and revoked"
      when "agent.secret_fulfilled" then "Secret saved for #{details['target_key']}"
      else
        subject = Array(details["keys"]).first(6).join(", ").presence || details["action"].to_s.tr("_", " ")
        [ details["tool"].to_s.tr("_", " ").capitalize, subject.presence ].compact.join(": ")
      end
    end
  end
end
