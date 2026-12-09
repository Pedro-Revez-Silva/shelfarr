# frozen_string_literal: true

module AgentConfig
  class Diagnostics
    PROBES = (ServerSettings::Probe::NAMES - %w[telegram_webhook]).freeze
    DOWNLOAD_CLIENT_PROBE = "download_client"
    PROBE_CLIENT_KEYS = %w[client_type url username password api_key category].freeze
    FAILURE_ACTIONS = %w[request.failed download.failed upload.failed].freeze
    HINTS = {
      "indexer" => "Check the indexer address from inside Shelfarr's container. localhost is Shelfarr's own container; use the Docker service name or a LAN IP.",
      "download_client" => "Test each client with manage_download_clients action test to see which one fails.",
      "download_paths" => "Mount the download folder at the same path in Shelfarr and the download client, or set download_remote_path to the client's path.",
      "output_paths" => "Make sure the audiobook and ebook output folders exist and are writable inside Shelfarr's container.",
      "audiobookshelf" => "Check the library platform address and API token, and that its libraries scan the output folders.",
      "hardcover" => "Check the Hardcover API token."
    }.freeze

    def initialize(context)
      @context = context
    end

    def diagnose(service, run_checks:)
      checks_error = run_checks ? run(service) : nil
      snapshot = InstanceSnapshot.new
      health = snapshot.health.select { |entry| service.blank? || entry[:service] == service }
      {
        ran_checks: run_checks,
        checks_error: checks_error,
        health: health.map { |entry| entry.merge(hint: (HINTS[entry[:service]] if %w[down degraded].include?(entry[:status]))).compact },
        checklist: snapshot.checklist,
        path_warnings: path_warnings,
        unrecognized_env_overrides: SettingsService.unrecognized_env_override_names,
        recent_failures: ActivityLog.where(action: FAILURE_ACTIONS).recent.limit(10).map { |log| { action: log.action, at: log.created_at.iso8601 } }
      }
    end

    def probe(name, params)
      return probe_download_client(params) if name == DOWNLOAD_CLIENT_PROBE

      outcome = ServerSettings::Probe.new(posted: params.slice(*ServerSettings::Probe::POSTED_KEYS)).call(name)
      { probe: name, success: outcome.success?, message: outcome.message }
    end

    private

    attr_reader :context

    def run(service)
      HealthCheckJob.perform_now(service: service.presence)
      nil
    rescue StandardError => error
      "The health check did not finish: #{error.message}"
    end

    def path_warnings
      SetupWizard.path_warnings
    rescue StandardError => error
      [ "Folder checks did not finish: #{error.message}" ]
    end

    def probe_download_client(params)
      client = params["id"].present? ? DownloadClient.find_by(id: params["id"]) : DownloadClient.new(name: "Agent probe")
      raise ToolFailure, "No download client has id #{params['id']}" unless client

      overrides = params.slice(*PROBE_CLIENT_KEYS).reject { |key, value| %w[password api_key].include?(key) && value.blank? }
      raise ToolFailure, "Download client values must be text." unless overrides.values.all? { |value| value.is_a?(String) }
      if overrides.key?("client_type") && !DownloadClient.client_types.key?(overrides["client_type"].to_s)
        raise ToolFailure, "client_type must be one of: #{DownloadClient.client_types.keys.join(', ')}"
      end

      client.assign_attributes(overrides)
      raise ToolFailure, "Send client_type and url, or the id of a saved client." if client.client_type.blank? || client.url.blank?

      outcome = DownloadClientAdministration.test(client)
      { probe: DOWNLOAD_CLIENT_PROBE, success: outcome.success?, message: outcome.summary }
    ensure
      client&.restore_attributes if client&.persisted?
    end
  end
end
