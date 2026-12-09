# frozen_string_literal: true

module AgentConfig
  class Prompts
    class UnknownPrompt < StandardError; end

    SECRET_RULE = "Whenever you need an API key, token or password, call request_secret_from_user and give the user the handoff_url instead of asking them to paste it in chat. " \
      "Poll check_secret_request until it is fulfilled. Never print or guess secrets."

    PROMPTS = [
      {
        name: "guided-setup",
        title: "Guided setup",
        description: "Interview the user, inspect Shelfarr, connect the indexer, download client, folders and library platform, test everything and finish setup.",
        arguments: [ { name: "stack", description: "Optional notes about the services the user runs, such as a docker-compose summary.", required: false } ]
      },
      {
        name: "troubleshoot-health",
        title: "Troubleshoot health",
        description: "Run diagnostics, explain degraded or down services in plain language and apply verified fixes.",
        arguments: [ { name: "service", description: "Optional service to focus on: #{SystemHealth::SERVICES.join(', ')}.", required: false } ]
      },
      {
        name: "configure-download-routing",
        title: "Configure download routing",
        description: "Review indexers and download clients, then route releases from specific indexers to the right client.",
        arguments: []
      }
    ].freeze

    def self.definitions
      PROMPTS
    end

    def self.get(name, arguments = {})
      prompt = PROMPTS.find { |entry| entry[:name] == name.to_s } or raise UnknownPrompt, "Unknown prompt: #{name}"
      arguments = arguments.is_a?(Hash) ? arguments.transform_keys(&:to_s) : {}
      { description: prompt[:description], messages: [ { role: "user", content: { type: "text", text: text_for(prompt[:name], arguments) } } ] }
    end

    def self.text_for(name, arguments)
      case name
      when "guided-setup" then guided_setup(arguments["stack"].to_s)
      when "troubleshoot-health" then troubleshoot(arguments["service"].to_s)
      when "configure-download-routing" then routing
      end
    end

    def self.guided_setup(stack)
      <<~TEXT.strip
        Help me set up Shelfarr using the shelfarr MCP tools.
        1. Call inspect_instance and summarise what is configured, missing, environment-locked or unhealthy.
        2. Ask me which indexer (Prowlarr, Jackett or Newznab), download client and library platform I use, or read my local docker-compose files if you can. Shelfarr runs in its own container, so use Docker service names or LAN addresses, not localhost.
        3. Use describe_configuration for exact setting keys. Test each connection with probe_connection before saving it with apply_settings (try dry_run first) or manage_download_clients.
        4. #{SECRET_RULE}
        5. Set the folders (audiobook_output_path, ebook_output_path, download_local_path and, if the download client sees a different path, download_remote_path), then call diagnose and fix any folder warnings.
        6. When the checklist is healthy or configured, ask me how requests should start (immediate_search_enabled, auto_select_enabled), then call complete_setup.
        #{"Notes about my stack: #{stack}" if stack.present?}
      TEXT
    end

    def self.troubleshoot(service)
      focus = service.present? ? "Focus on the #{service} service." : "Look at every service."
      <<~TEXT.strip
        Shelfarr's health needs attention. #{focus}
        1. Call diagnose (run_checks true) and explain each degraded or down service in plain language.
        2. Use inspect_instance and describe_configuration to find the settings involved, and probe_connection or manage_download_clients action test to confirm the cause.
        3. Propose a fix, apply it with apply_settings (dry_run first) or manage_download_clients, then run diagnose again to verify.
        4. #{SECRET_RULE}
      TEXT
    end

    def self.routing
      <<~TEXT.strip
        Help me route downloads in Shelfarr.
        1. Call inspect_instance, then manage_download_clients action list and manage_routing_rules action list.
        2. Ask which indexers should go to which download client, keeping torrent indexers on torrent clients and usenet indexers on usenet clients.
        3. Create the rules with manage_routing_rules action create, list them again and summarise the result.
        4. #{SECRET_RULE}
      TEXT
    end
  end
end
