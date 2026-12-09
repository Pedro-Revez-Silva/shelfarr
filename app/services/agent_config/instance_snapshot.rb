# frozen_string_literal: true

module AgentConfig
  class InstanceSnapshot
    HEALTH_STATUSES = {
      "healthy" => "healthy",
      "degraded" => "warning",
      "down" => "down"
    }.freeze
    SEVERITY = %w[healthy configured warning down].freeze
    PATH_KEYS = %i[audiobook_output_path ebook_output_path download_local_path download_remote_path].freeze

    def self.checklist
      new.checklist
    end

    def checklist
      health = SystemHealth.where(service: SystemHealth::SERVICES).index_by(&:service)
      [
        indexer_item(health["indexer"]),
        download_client_item(health["download_client"]),
        folders_item(health["download_paths"], health["output_paths"]),
        library_item(health["audiobookshelf"]),
        search_item
      ]
    end

    def representation(base_url:)
      {
        shelfarr: {
          version: AgentConfig.version,
          base_url: base_url,
          setup_completed: SetupWizard.completed?,
          setup_pending: SetupWizard.pending?
        },
        checklist: checklist,
        health: health,
        indexer: { provider: SettingsService.active_indexer_provider, configured: SettingsService.active_indexer_configured? },
        library_platform: { platform: SettingsService.active_library_platform, configured: SettingsService.library_platform_configured? },
        download_clients: downloads[:clients],
        routing_rules: downloads[:rules],
        paths: PATH_KEYS.to_h { |key| [ key, SettingsService.get(key).to_s ] },
        categories: categories,
        env_managed_settings: SettingsService.env_managed_keys.map { |key| { key: key.to_s, env_var: SettingsService.env_override_name(key) } },
        pending_secret_requests: AgentSecretHandoff.awaiting.order(:created_at).map { |handoff| SecretRequests.summary(handoff) },
        next_steps: next_steps
      }
    end

    def health
      SystemHealth::SERVICES.map do |service|
        record = SystemHealth.find_by(service: service)
        { service: service, status: record&.status || "unknown", message: record&.message, checked_at: record&.last_check_at&.iso8601 }
      end
    end

    private

    def downloads
      @downloads ||= WebPreview::DownloadManagement.new.representation
    end

    def categories
      stored = Setting.pluck(:key, :value).to_h
      SettingsService::DEFINITIONS.group_by { |_, definition| definition[:category] }.map do |category, entries|
        keys = entries.map(&:first)
        secrets = keys.select { |key| SettingsService.secret_setting_key?(key) }
        {
          category: category,
          settings: keys.size,
          customized: (keys - secrets).count { |key| stored.key?(key.to_s) && stored[key.to_s].to_s != SettingsService::DEFINITIONS[key][:default].to_s },
          secrets_configured: secrets.select { |key| SettingsService.configured?(key) }.map(&:to_s)
        }
      end
    end

    def next_steps
      checklist.reject { |item| %w[healthy configured].include?(item[:status]) }.map { |item| "#{item[:label]}: #{item[:detail]}" }
    end

    def item(id, label, status, detail)
      { id: id, label: label, status: status, detail: detail }
    end

    def from_health(record, configured_detail)
      return [ "configured", configured_detail ] if record.nil? || record.not_configured?

      [ HEALTH_STATUSES.fetch(record.status, "configured"), record.message.presence || configured_detail ]
    end

    def indexer_item(record)
      provider = SettingsService.active_indexer_provider
      return item("indexer", "Indexer", "pending", "Connect Prowlarr, Jackett or Newznab so Shelfarr can find copies.") unless SettingsService.active_indexer_configured?

      name = IndexerClient::PROVIDERS[provider]&.display_name || provider.to_s.titleize
      item("indexer", "Indexer", *from_health(record, "#{name} is saved but has not been checked yet."))
    end

    def download_client_item(record)
      count = DownloadClient.enabled.count
      return item("download_client", "Download client", "pending", "Add qBittorrent, SABnzbd or another download client.") if count.zero?

      item("download_client", "Download client", *from_health(record, "#{count} enabled #{'client'.pluralize(count)} saved."))
    end

    def folders_item(download_paths, output_paths)
      if SettingsService.get(:audiobook_output_path).blank? && SettingsService.get(:ebook_output_path).blank?
        return item("folders", "Folders", "pending", "Choose where finished audiobooks and ebooks go.")
      end

      checks = [ download_paths, output_paths ].compact.reject(&:not_configured?)
      worst = checks.max_by { |record| SEVERITY.index(HEALTH_STATUSES.fetch(record.status, "configured")) }
      return item("folders", "Folders", "configured", "Output folders are saved.") unless worst

      item("folders", "Folders", *from_health(worst, "Output folders are saved."))
    end

    def library_item(record)
      platform = SettingsService.active_library_platform
      name = LibraryPlatformClient.display_name(platform)
      return item("audiobookshelf", "Library platform", "pending", "Connect #{name} so readers can see finished books.") unless SettingsService.library_platform_configured?

      item("audiobookshelf", "Library platform", *from_health(record, "#{name} is saved but has not been checked yet."))
    end

    def search_item
      return item("search", "Search and finish", "pending", "Choose how new requests start, then finish setup.") unless SetupWizard.completed?

      immediate = SettingsService.get(:immediate_search_enabled) ? "start straight away" : "wait for the next queue run"
      auto = SettingsService.get(:auto_select_enabled) ? "the best match downloads automatically" : "you pick each release"
      item("search", "Search and finish", "configured", "Setup is complete. Requests #{immediate} and #{auto}.")
    end
  end
end
