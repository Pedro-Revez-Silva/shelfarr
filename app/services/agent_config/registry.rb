# frozen_string_literal: true

module AgentConfig
  class Registry
    class UnknownTool < StandardError; end

    Result = Data.define(:payload, :error) do
      def error?
        !error.nil?
      end
    end

    READ_ONLY = { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false }.freeze
    PROBING = { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: true }.freeze
    WRITING = { readOnlyHint: false, destructiveHint: false, idempotentHint: true, openWorldHint: false }.freeze
    MANAGING = { readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: true }.freeze

    TOOLS = [
      {
        name: "inspect_instance",
        title: "Inspect Shelfarr",
        description: "One snapshot of setup progress, service health, indexer and library platform, download clients, routing rules, folders, " \
          "per-category configuration, environment-locked settings and pending secret requests. Start here.",
        inputSchema: { type: "object", properties: {}, additionalProperties: false },
        annotations: READ_ONLY
      },
      {
        name: "describe_configuration",
        title: "Describe configuration",
        description: "Lists setting categories, or for one category every setting's type, default, description, allowed values, secret flag and environment lock. " \
          "Use category download_clients for download client types and fields. Secret values are never returned.",
        inputSchema: {
          type: "object",
          properties: { category: { type: "string", description: "A category from the overview, or download_clients. Omit for the overview." } },
          additionalProperties: false
        },
        annotations: READ_ONLY
      },
      {
        name: "diagnose",
        title: "Diagnose health",
        description: "Runs Shelfarr's live health checks (optionally for one service), then reports health with hints, folder warnings, " \
          "unrecognised SHELFARR_SETTING_* variables and recent failures.",
        inputSchema: {
          type: "object",
          properties: {
            service: { type: "string", enum: SystemHealth::SERVICES, description: "Limit the checks to one service." },
            run_checks: { type: "boolean", default: true, description: "Set false to read the last results without contacting services." }
          },
          additionalProperties: false
        },
        annotations: PROBING
      },
      {
        name: "probe_connection",
        title: "Test a connection",
        description: "Tests a connection without saving it. Pass unsaved values in params (for indexer: indexer_provider, prowlarr_url, prowlarr_api_key, …; " \
          "for audiobookshelf: library_platform, audiobookshelf_url, audiobookshelf_api_key). For download_client pass id of a saved client " \
          "and/or client_type, url, username, password, api_key, category. Blank secrets fall back to the saved ones.",
        inputSchema: {
          type: "object",
          properties: {
            probe: { type: "string", enum: Diagnostics::PROBES + [ Diagnostics::DOWNLOAD_CLIENT_PROBE ] },
            params: { type: "object", description: "Unsaved values to test with.", additionalProperties: true }
          },
          required: [ "probe" ],
          additionalProperties: false
        },
        annotations: PROBING
      },
      {
        name: "apply_settings",
        title: "Apply settings",
        description: "Validates and saves several settings at once through Shelfarr's own settings pipeline, then runs follow-up checks. " \
          "Either every setting is saved or none is. Use dry_run to validate first. Environment-locked settings are refused. " \
          "Blank secret values keep the saved secret. Prefer request_secret_from_user over sending secrets here.",
        inputSchema: {
          type: "object",
          properties: {
            settings: { type: "object", description: "Setting keys and values: text, numbers, true/false, or lists of text.", additionalProperties: true },
            dry_run: { type: "boolean", default: false }
          },
          required: [ "settings" ],
          additionalProperties: false
        },
        annotations: WRITING
      },
      {
        name: "manage_download_clients",
        title: "Manage download clients",
        description: "list, upsert (create without id, update with id), test or delete download clients such as qBittorrent, SABnzbd, NZBGet, Decypharr, Deluge and Transmission. " \
          "Passwords and API keys are never returned; the list shows password_saved and api_key_saved.",
        inputSchema: {
          type: "object",
          properties: {
            action: { type: "string", enum: %w[list upsert test delete] },
            id: { type: "string", description: "The client's id, for update, test and delete." },
            client: {
              type: "object",
              description: "Fields for upsert.",
              properties: {
                name: { type: "string" }, client_type: { type: "string", enum: DownloadClient.client_types.keys }, url: { type: "string" },
                username: { type: "string" }, password: { type: "string" }, api_key: { type: "string" }, category: { type: "string" },
                download_path: { type: "string" }, enabled: { type: "boolean" },
                torrent_verification_max_attempts: { type: "integer" }, torrent_verification_wait_time: { type: "integer" }
              },
              additionalProperties: false
            }
          },
          required: [ "action" ],
          additionalProperties: false
        },
        annotations: MANAGING
      },
      {
        name: "manage_routing_rules",
        title: "Manage download routing",
        description: "list, create or delete rules that send releases from one indexer and download type (torrent or usenet) to a specific download client.",
        inputSchema: {
          type: "object",
          properties: {
            action: { type: "string", enum: %w[list create delete] },
            id: { type: "string", description: "The rule's id, for delete." },
            rule: {
              type: "object",
              properties: {
                provider: { type: "string", enum: DownloadRoutingRule::PROVIDERS.keys }, indexer_name: { type: "string" },
                download_type: { type: "string", enum: DownloadRoutingRule::DOWNLOAD_TYPES }, download_client_id: { type: "string" }, enabled: { type: "boolean" }
              },
              additionalProperties: false
            }
          },
          required: [ "action" ],
          additionalProperties: false
        },
        annotations: MANAGING
      },
      {
        name: "request_secret_from_user",
        title: "Ask the user for a secret",
        description: "Shows the user a masked input in Shelfarr's setup page for one secret setting or a download client's password or api_key. " \
          "The user types or autofills it straight into Shelfarr; you never see it. Expires in 15 minutes. Returns handoff_url to give the user.",
        inputSchema: {
          type: "object",
          properties: {
            target_kind: { type: "string", enum: AgentSecretHandoff::TARGET_KINDS },
            target_key: { type: "string", description: "A secret setting key such as prowlarr_api_key, or password/api_key for a download client." },
            target_record_id: { type: "string", description: "The download client's id when target_kind is download_client." },
            label: { type: "string", maxLength: AgentSecretHandoff::MAX_LABEL_LENGTH, description: "Short title shown to the user." },
            hint: { type: "string", maxLength: AgentSecretHandoff::MAX_HINT_LENGTH, description: "Where the user can find the value." }
          },
          required: %w[target_kind target_key],
          additionalProperties: false
        },
        annotations: WRITING.merge(idempotentHint: false)
      },
      {
        name: "check_secret_request",
        title: "Check a secret request",
        description: "Reports whether a secret request is pending, fulfilled, cancelled or expired, and whether the target is now configured. Never returns the secret.",
        inputSchema: {
          type: "object",
          properties: { handoff_id: { type: "string" } },
          required: [ "handoff_id" ],
          additionalProperties: false
        },
        annotations: READ_ONLY
      },
      {
        name: "complete_setup",
        title: "Finish setup",
        description: "Marks Shelfarr's setup as finished and returns the final checklist and health. Tell the user to end the agent session in Shelfarr afterwards.",
        inputSchema: { type: "object", properties: {}, additionalProperties: false },
        annotations: WRITING
      }
    ].freeze
    TOOL_NAMES = TOOLS.map { |tool| tool[:name] }.freeze

    def self.definitions
      TOOLS
    end

    def initialize(context)
      @context = context
    end

    def call(name, arguments)
      tool = TOOLS.find { |entry| entry[:name] == name.to_s } or raise UnknownTool, "Unknown tool: #{name}"
      arguments = validate(tool, arguments.nil? ? {} : arguments)
      redaction = Redaction.new(secret_arguments(arguments))
      payload = dispatch(tool[:name], arguments)
      Result.new(payload: redaction.call(json_ready(payload)), error: nil)
    rescue ToolFailure => failure
      redaction ||= Redaction.new
      Result.new(payload: redaction.call(json_ready({ error: failure.message, **failure.details })), error: redaction.text(failure.message))
    end

    private

    attr_reader :context

    def dispatch(name, arguments)
      case name
      when "inspect_instance" then InstanceSnapshot.new.representation(base_url: context.base_url).merge(mcp_url: context.mcp_url)
      when "describe_configuration" then SettingsTools.new(context).describe(arguments["category"])
      when "diagnose" then Diagnostics.new(context).diagnose(arguments["service"], run_checks: arguments.fetch("run_checks", true))
      when "probe_connection" then Diagnostics.new(context).probe(arguments["probe"], arguments.fetch("params", {}))
      when "apply_settings" then SettingsTools.new(context).apply(arguments["settings"], dry_run: arguments.fetch("dry_run", false))
      when "manage_download_clients" then DownloadTools.new(context).clients(arguments["action"], id: arguments["id"], client: arguments["client"])
      when "manage_routing_rules" then DownloadTools.new(context).rules(arguments["action"], id: arguments["id"], rule: arguments["rule"])
      when "request_secret_from_user" then SecretRequests.new(context).request(**arguments.slice(*%w[target_kind target_key label hint target_record_id]).symbolize_keys)
      when "check_secret_request" then SecretRequests.new(context).check(arguments["handoff_id"])
      when "complete_setup" then complete_setup
      end
    end

    def complete_setup
      SetupWizard.complete!
      ActivityLog.track(action: "agent.configured", user: context.user, details: context.audit_details.merge(tool: "complete_setup"))
      snapshot = InstanceSnapshot.new
      { setup_completed: SetupWizard.completed?, checklist: snapshot.checklist, health: snapshot.health,
        next: "Tell the user setup is finished and that they can end the agent session from Shelfarr's setup page to revoke this token." }
    end

    def validate(tool, arguments)
      raise InvalidArguments, "arguments must be an object" unless arguments.is_a?(Hash)

      check_object(tool[:inputSchema], arguments.deep_stringify_keys, "arguments")
    end

    def check_object(schema, value, path)
      properties = schema.fetch(:properties, {}).transform_keys(&:to_s)
      missing = Array(schema[:required]) - value.keys
      raise InvalidArguments, "#{path} is missing #{missing.join(', ')}" if missing.any?

      unknown = value.keys - properties.keys
      raise InvalidArguments, "#{path} has unknown fields: #{unknown.join(', ')}" if unknown.any? && schema[:additionalProperties] == false

      value.each do |key, item|
        property = properties[key]
        check_value(property, item, "#{path}.#{key}") if property
      end
      value
    end

    def check_value(schema, value, path)
      case schema[:type]
      when "string"
        raise InvalidArguments, "#{path} must be a string" unless value.is_a?(String)
        raise InvalidArguments, "#{path} must be at most #{schema[:maxLength]} characters" if schema[:maxLength] && value.length > schema[:maxLength]
      when "boolean"
        raise InvalidArguments, "#{path} must be true or false" unless [ true, false ].include?(value)
      when "integer"
        raise InvalidArguments, "#{path} must be an integer" unless value.is_a?(Integer)
      when "object"
        raise InvalidArguments, "#{path} must be an object" unless value.is_a?(Hash)

        check_object(schema, value, path) if schema.key?(:properties)
      end
      raise InvalidArguments, "#{path} must be one of: #{schema[:enum].join(', ')}" if schema[:enum] && !schema[:enum].include?(value)
    end

    def secret_arguments(arguments)
      settings = arguments["settings"].is_a?(Hash) ? arguments["settings"].select { |key, _| SettingsService.secret_setting_key?(key) }.values : []
      nested = [ arguments["client"], arguments["params"] ].select { |value| value.is_a?(Hash) }.flat_map { |value| value.values_at("password", "api_key", *ServerSettings::Probe::POSTED_KEYS.select { |key| SettingsService.secret_setting_key?(key) }) }
      (settings + nested).select { |value| value.is_a?(String) }
    end

    def json_ready(value)
      JSON.parse(value.to_json)
    end
  end
end
