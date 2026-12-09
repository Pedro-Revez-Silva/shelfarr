# frozen_string_literal: true

module AgentConfig
  Context = Data.define(:user, :api_token, :base_url) do
    def mcp_url
      "#{base_url}/mcp"
    end

    def handoff_url(public_id)
      "#{base_url}#{Rails.application.routes.url_helpers.admin_setup_wizard_secret_handoff_path(public_id)}"
    end

    def setup_url
      "#{base_url}#{Rails.application.routes.url_helpers.admin_setup_wizard_agent_path}"
    end

    def audit_details
      { via: "mcp", api_token_id: api_token&.id }.compact
    end
  end
end
