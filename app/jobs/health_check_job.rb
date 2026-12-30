# frozen_string_literal: true

class HealthCheckJob < ApplicationJob
  queue_as :default

  class << self
    def scheduled_due?
      last_checks = SystemHealth.where(service: SystemHealth::SERVICES).pluck(:last_check_at)
      return true if last_checks.size < SystemHealth::SERVICES.size || last_checks.any?(&:nil?)

      interval = [ SettingsService.get(:health_check_interval, default: 300).to_i, SettingsService::MIN_HEALTH_CHECK_INTERVAL ].max
      last_checks.min.beginning_of_minute <= interval.ceildiv(60).minutes.ago.beginning_of_minute
    end

    def discard_legacy_scheduled_chains!
      discarded = 0
      legacy_scheduled_jobs.find_each do |job|
        next unless full_health_check_arguments?(job.arguments)
        next unless job.status.in?([ :ready, :scheduled ])

        job.discard
        discarded += 1
      rescue SolidQueue::Execution::UndiscardableError, ActiveRecord::RecordNotFound
        next
      end
      discarded
    end

    private

    def legacy_scheduled_jobs
      SolidQueue::Job
        .where(class_name: name, finished_at: nil)
        .where('"solid_queue_jobs"."scheduled_at" > "solid_queue_jobs"."created_at"')
        .where.missing(:recurring_execution, :claimed_execution, :failed_execution)
    end

    def full_health_check_arguments?(payload)
      payload.is_a?(Hash) && Array(payload["arguments"]).empty?
    end
  end

  def perform(service: nil, scheduled: false)
    if service.present?
      run_check_for(service)
    else
      return if scheduled && !self.class.scheduled_due?

      check_indexer
      check_download_clients
      check_download_paths
      check_output_paths
      check_audiobookshelf
      check_hardcover
    end
  end

  private

  def run_check_for(service)
    case service.to_s
    when "indexer", "prowlarr" then check_indexer
    when "download_client" then check_download_clients
    when "download_paths" then check_download_paths
    when "output_paths" then check_output_paths
    when "audiobookshelf" then check_audiobookshelf
    when "hardcover" then check_hardcover
    else
      Rails.logger.warn "[HealthCheckJob] Unknown service: #{service}"
    end
  end

  def check_indexer
    health = SystemHealth.for_service("indexer")

    unless IndexerClient.configured?
      health.mark_not_configured!
      return
    end

    result = IndexerClient.health_check
    if result.is_a?(Hash) && result[:status] == :healthy
      health.check_succeeded!(message: result[:message] || "Connection successful")
    elsif result.is_a?(Hash) && result[:status] == :degraded
      health.check_failed!(message: result[:message], degraded: true)
    else
      health.check_failed!(message: (result.is_a?(Hash) && result[:message]) || "Failed to connect to #{IndexerClient.display_name}")
    end
  rescue IndexerClients::Base::AuthenticationError => e
    health.check_failed!(message: "Authentication failed: #{e.message}")
  rescue IndexerClients::Base::IndexerBackoffError => e
    health.check_failed!(message: e.message, degraded: true)
  rescue IndexerClients::Base::ConnectionError => e
    health.check_failed!(message: "Connection error: #{e.message}")
  rescue => e
    health.check_failed!(message: "Error: #{e.message}")
    Rails.logger.error "[HealthCheckJob] Indexer check failed: #{e.message}"
  end

  def check_download_clients
    health = SystemHealth.for_service("download_client")
    clients = DownloadClient.enabled.to_a

    if clients.empty?
      health.mark_not_configured!(message: "No download clients configured")
      return
    end

    results = clients.map do |client|
      begin
        connected = client.test_connection
        { client: client, success: RemoteResult.succeeded?(connected), reason: nil }
      rescue => e
        Rails.logger.error "[HealthCheckJob] Download client #{client.name} check failed: #{ConnectionErrorClassifier.describe(e)}"
        { client: client, success: false, reason: ConnectionErrorClassifier.describe(e) }
      end
    end

    successful = results.count { |r| r[:success] }
    failed = results.count { |r| !r[:success] }

    if failed == 0
      health.check_succeeded!(message: "All #{successful} clients connected")
    elsif successful == 0
      health.check_failed!(message: "All clients failed: #{download_client_failure_labels(results)}")
    else
      health.check_failed!(
        message: "#{successful}/#{clients.size} working. Failed: #{download_client_failure_labels(results)}",
        degraded: true
      )
    end
  end

  def check_download_paths
    health = SystemHealth.for_service("download_paths")
    clients = DownloadClient.enabled.torrent_clients.to_a

    if clients.empty?
      health.mark_not_configured!(message: "No torrent clients configured")
      return
    end

    issues = []
    local_path = SettingsService.get(:download_local_path, default: "/downloads")
    local_visibility = visible_download_directory(local_path)

    case local_visibility[:status]
    when :blank
      issues << "Base download path not configured"
    when :error
      issues << "Base download path '#{local_path}' could not be checked: #{local_visibility[:error].message}"
    when :missing
      issues << "Base download path '#{local_path}' does not exist in container"
    end

    clients.each do |client|
      if client.download_path.present?
        visibility = visible_download_directory(client.download_path, infer_client_prefix: true)
        case visibility[:status]
        when :error
          issues << "#{client.name}: configured download path '#{client.download_path}' " \
                    "could not be checked: #{visibility[:error].message}"
        when :missing
          issues << "#{client.name}: configured download path '#{client.download_path}' does not exist"
        end
      end

      path_issues = qbittorrent_save_path_issues(client, local_path)
      if RemoteResult.failed?(path_issues)
        issues << "#{client.name}: save path could not be checked: #{path_issues.error.class}"
      else
        issues.concat(path_issues)
      end
    end

    if issues.empty?
      health.check_succeeded!(message: "Download paths accessible")
    else
      health.check_failed!(
        message: issues.join("; ").truncate(500),
        degraded: issues.none? { |issue| hard_download_path_failure?(issue) }
      )
    end
  rescue StandardError => e
    SystemHealth.for_service("download_paths").check_failed!(
      message: "Download paths could not be checked: #{e.message}".truncate(500)
    )
    Rails.logger.error "[HealthCheckJob] Download paths check failed: #{e.message}"
  end

  def download_client_failure_labels(results)
    results.reject { |result| result[:success] }.map do |result|
      reason = result[:reason]
      reason.present? ? "#{result[:client].name} (#{reason})" : result[:client].name
    end.join(", ")
  end

  def qbittorrent_save_path_issues(client, local_path)
    return [] unless client.qbittorrent_compatible?
    # Import remaps the client's own download path; that path is checked above.
    return [] if client.download_path.present?

    diagnostics = client.adapter.connection_diagnostics
    return [] if diagnostics.blank?

    save_path = diagnostics[:save_path]
    category_save_path = diagnostics[:category_save_path]
    Rails.logger.info "[HealthCheckJob] #{client.name}: qBit save_path=#{save_path}, " \
                      "category_save_path=#{category_save_path.presence || '(default)'}"
    warning = LibraryPathCheck.qbittorrent_message(
      save_path: save_path,
      category_save_path: category_save_path,
      category: client.category,
      local_path: local_path,
      remote_path: SettingsService.get(:download_remote_path)
    )
    warning.present? ? [ "#{client.name}: #{warning}" ] : []
  rescue StandardError => e
    Rails.logger.warn "[HealthCheckJob] Path diagnostics for #{client.name} failed: #{e.message}"
    RemoteResult::Failed.new(e)
  end

  def audiobookshelf_path_messages
    return [] unless LibraryPlatformClient.active_platform == "audiobookshelf"

    LibraryPathCheck.audiobookshelf_messages(
      libraries: LibraryPlatformClient.libraries,
      audiobook_library_id: SettingsService.get(:audiobookshelf_audiobook_library_id),
      ebook_library_id: SettingsService.get(:audiobookshelf_ebook_library_id),
      audiobook_output_path: SettingsService.get(:audiobook_output_path),
      ebook_output_path: SettingsService.get(:ebook_output_path)
    )
  rescue LibraryPlatformClient::Error => e
    Rails.logger.warn "[HealthCheckJob] Audiobookshelf path check failed: #{e.message}"
    RemoteResult::Failed.new(e)
  end

  def hard_download_path_failure?(issue)
    issue.include?("does not exist in container") || issue.include?("could not be checked") ||
      issue.include?("not configured")
  end

  def visible_download_directory(path, infer_client_prefix: false)
    inspection = inspect_download_directory(path)
    return inspection if inspection[:status] == :ok || inspection[:status] == :blank

    remapped = remap_download_directory_to_local(path)
    if remapped.blank? && infer_client_prefix && inspection[:status] == :missing &&
        SettingsService.get(:download_remote_path).blank?
      local_path = normalize_download_path_separators(SettingsService.get(:download_local_path, default: "/downloads"))
      remapped = local_path unless local_path.blank? || download_path_prefix_match?(inspection[:path], local_path)
    end
    return inspection if remapped.blank? || remapped == path

    remapped_inspection = inspect_download_directory(remapped)
    remapped_inspection[:status] == :ok ? remapped_inspection : inspection
  end

  def inspect_download_directory(path)
    normalized = normalize_download_path_separators(path)
    return { status: :blank } if normalized.blank?

    begin
      return { status: :ok, path: normalized } if Dir.exist?(normalized)
    rescue SystemCallError => error
      return { status: :error, path: normalized, error: error }
    end

    { status: :missing, path: normalized }
  end

  def remap_download_directory_to_local(path)
    normalized = normalize_download_path_separators(path)
    remote_path = normalize_download_path_separators(SettingsService.get(:download_remote_path))
    local_path = normalize_download_path_separators(SettingsService.get(:download_local_path, default: "/downloads"))
    return if normalized.blank? || local_path.blank?
    return unless remote_path.present? && download_path_prefix_match?(normalized, remote_path)

    replace_download_path_prefix(normalized, remote_path, local_path)
  end

  def normalize_download_path_separators(path)
    path.to_s.tr("\\", "/") if path.present?
  end

  def download_path_prefix_match?(path, prefix)
    return false unless path.start_with?(prefix)

    path.length == prefix.length || prefix.end_with?("/") || path[prefix.length] == "/"
  end

  def replace_download_path_prefix(path, remote_path, local_path)
    suffix = path.delete_prefix(remote_path).sub(%r{\A/+}, "")
    suffix.present? ? File.join(local_path, suffix) : local_path
  end

  def check_output_paths
    health = SystemHealth.for_service("output_paths")
    findings = [
      check_path("Audiobook", SettingsService.get(:audiobook_output_path)),
      check_path("Ebook", SettingsService.get(:ebook_output_path))
    ].compact

    if findings.empty?
      health.check_succeeded!(message: "All output paths accessible")
      return
    end

    hard_failures = findings.count { |finding| finding[:severity] == :hard }
    health.check_failed!(
      message: findings.map { |finding| finding[:message] }.join("; "),
      degraded: hard_failures == 0 || findings.size == 1
    )
  end

  def check_path(name, path)
    return { severity: :hard, message: "#{name} path not configured" } if path.blank?

    begin
      return { severity: :hard, message: "#{name} path does not exist" } unless Dir.exist?(path)
      return { severity: :hard, message: "#{name} path not writable" } unless File.writable?(path)
    rescue SystemCallError => error
      return { severity: :hard, message: "#{name} path could not be checked: #{error.message}" }
    end

    # Leave leftover-staging diagnostics intact; they already carry their own inspect failures.
    legacy_diagnostic = DirectDownloadFileService.legacy_staging_diagnostic(root: path)
    if legacy_diagnostic.is_a?(String)
      return { severity: :legacy, message: "#{name} #{legacy_diagnostic}" }
    end

    nil
  end

  def check_audiobookshelf
    health = SystemHealth.for_service("audiobookshelf")

    unless LibraryPlatformClient.configured?
      health.mark_not_configured!
      return
    end

    if RemoteResult.succeeded?(LibraryPlatformClient.test_connection)
      messages = audiobookshelf_path_messages
      if RemoteResult.failed?(messages)
        health.check_failed!(
          message: "#{LibraryPlatformClient.display_name} paths could not be checked: #{messages.error.class}",
          degraded: true
        )
      elsif messages.any?
        health.check_failed!(message: messages.join("; ").truncate(500), degraded: true)
      else
        health.check_succeeded!(message: "Connection successful")
      end
    else
      health.check_failed!(message: "Failed to connect to #{LibraryPlatformClient.display_name}")
    end
  rescue LibraryPlatformClient::AuthenticationError => e
    health.check_failed!(message: "Authentication failed: #{e.message}")
  rescue LibraryPlatformClient::ConnectionError => e
    health.check_failed!(message: "Connection error: #{e.message}")
  rescue => e
    health.check_failed!(message: "Error: #{e.message}")
    Rails.logger.error "[HealthCheckJob] #{LibraryPlatformClient.display_name} check failed: #{e.message}"
  end

  def check_hardcover
    health = SystemHealth.for_service("hardcover")

    unless HardcoverClient.configured?
      health.mark_not_configured!
      return
    end

    if RemoteResult.succeeded?(HardcoverClient.test_connection)
      MetadataProviderStatus.for_provider("hardcover").record_success!
      health.check_succeeded!(message: "Connection successful")
    else
      health.check_failed!(message: "Failed to connect to Hardcover")
    end
  rescue HardcoverClient::RateLimitError => e
    MetadataProviderStatus.for_provider("hardcover").record_failure!(e)
    health.check_failed!(message: e.message, degraded: true)
  rescue HardcoverClient::AuthenticationError => e
    health.check_failed!(message: "Authentication failed: #{e.message}")
  rescue HardcoverClient::ConnectionError => e
    health.check_failed!(message: "Connection error: #{e.message}")
  rescue => e
    health.check_failed!(message: "Error: #{e.message}")
    Rails.logger.error "[HealthCheckJob] Hardcover check failed: #{e.message}"
  end
end
