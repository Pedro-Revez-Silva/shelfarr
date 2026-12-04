# frozen_string_literal: true

class SearchResult < ApplicationRecord
  belongs_to :request
  belongs_to :acquisition_provider, optional: true
  has_many :downloads, dependent: :nullify

  after_commit :broadcast_request_show_refresh_later

  enum :status, {
    pending: 0,
    selected: 1,
    rejected: 2
  }

  SOURCE_PROWLARR = "prowlarr"
  SOURCE_JACKETT = "jackett"
  SOURCE_NEWZNAB = "newznab"
  SOURCE_ANNA_ARCHIVE = "anna_archive"
  SOURCE_ZLIBRARY = "zlibrary"
  SOURCE_GUTENBERG = "gutenberg"
  SOURCE_LIBRIVOX = "librivox"
  SOURCE_CUSTOM = "custom"
  SOURCE_MANUAL_MAGNET = "manual_magnet"
  SOURCE_MANUAL_NZB = "manual_nzb"
  MANUAL_SOURCES = [ SOURCE_MANUAL_MAGNET, SOURCE_MANUAL_NZB ].freeze

  validates :guid, presence: true, uniqueness: { scope: :request_id }
  validates :title, presence: true

  scope :selectable, -> { pending }
  scope :blocklisted, -> { where.not(blocklisted_at: nil) }
  scope :not_blocklisted, -> { where(blocklisted_at: nil) }

  # Provider metadata supplies this link. Escaping an href does not make an
  # executable URL scheme safe, even on the administrator's results screen.
  def safe_info_url
    uri = URI.parse(info_url.to_s)
    uri.to_s if uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil?
  rescue URI::InvalidURIError, ArgumentError
    nil # Missing or malformed provider links are optional, not render failures.
  end

  scope :preferred_first, -> {
    ordered_types = SettingsService.preferred_download_types
    type_order_sql = ordered_types.each_with_index.map { |type, index| "WHEN '#{type}' THEN #{index}" }.join(" ")
    custom_type_sql = <<~SQL.squish
      LOWER(COALESCE(
        json_extract(provider_payload, '$.download_type'),
        json_extract(provider_payload, '$.type'),
        ''
      ))
    SQL
    custom_direct_url_sql = "NULLIF(json_extract(provider_payload, '$.direct_url'), '')"
    custom_nzb_url_sql = "NULLIF(json_extract(provider_payload, '$.nzb_url'), '')"
    custom_magnet_url_sql = "NULLIF(json_extract(provider_payload, '$.magnet_url'), '')"
    type_aliases_sql = CustomAcquisitionProviderClient::DOWNLOAD_TYPE_ALIASES.transform_values { |aliases|
      aliases.map { |value| "'#{value}'" }.join(", ")
    }
    download_type_sql = <<~SQL.squish
      CASE
        WHEN source = '#{SOURCE_CUSTOM}' AND #{custom_type_sql} IN (#{type_aliases_sql["direct"]}) THEN 'direct'
        WHEN source = '#{SOURCE_CUSTOM}' AND #{custom_type_sql} IN (#{type_aliases_sql["usenet"]}) THEN 'usenet'
        WHEN source = '#{SOURCE_CUSTOM}' AND #{custom_type_sql} IN (#{type_aliases_sql["torrent"]}) THEN 'torrent'
        WHEN source = '#{SOURCE_CUSTOM}' AND #{custom_type_sql} = '' AND #{custom_direct_url_sql} IS NOT NULL THEN 'direct'
        WHEN source = '#{SOURCE_CUSTOM}' AND #{custom_type_sql} = '' AND #{custom_nzb_url_sql} IS NOT NULL THEN 'usenet'
        WHEN source = '#{SOURCE_CUSTOM}' AND #{custom_type_sql} = '' AND #{custom_magnet_url_sql} IS NOT NULL THEN 'torrent'
        WHEN source IN ('#{SOURCE_ANNA_ARCHIVE}', '#{SOURCE_ZLIBRARY}', '#{SOURCE_GUTENBERG}', '#{SOURCE_LIBRIVOX}') THEN 'direct'
        WHEN download_url IS NOT NULL AND magnet_url IS NULL AND seeders IS NULL THEN 'usenet'
        ELSE 'torrent'
      END
    SQL

    order(Arel.sql("CASE #{download_type_sql} #{type_order_sql} ELSE #{ordered_types.length} END"))
  }

  scope :best_first, -> { preferred_first.order(confidence_score: :desc, seeders: :desc, size_bytes: :asc, id: :asc) }

  scope :high_confidence, ->(threshold = nil) {
    min_score = threshold || SettingsService.get(:min_match_confidence)
    where("confidence_score >= ?", min_score)
  }

  scope :matches_language, ->(lang) {
    where(detected_language: [ lang, nil ])
  }

  scope :auto_selectable, ->(threshold = nil) {
    min_score = threshold || SettingsService.get(:auto_select_confidence_threshold)
    high_confidence(min_score)
  }

  def downloadable?
    if from_custom_provider?
      return false unless acquisition_provider&.enabled?
      return false unless custom_provider_available?

      return true
    end
    return true if direct_download?

    download_url.present? || magnet_url.present?
  end

  def blocklisted?
    blocklisted_at.present?
  end

  def dispatched_magnet_info_hash
    hashes = dispatched_magnet_info_hashes
    hashes.first if hashes.one?
  end

  def torrent_info_hash
    hashes = torrent_info_hashes
    hashes.first if hashes.one?
  end

  def torrent_info_hashes
    dispatched_magnet_info_hashes.presence || [ MagnetLink.normalize_info_hash(info_hash) ].compact
  end

  def blocklist!(reason)
    attributes = {
      blocklisted_at: Time.current,
      blocklist_reason: reason.to_s.truncate(255)
    }
    attributes[:status] = :rejected if selected?

    update!(attributes)
  end

  def clear_blocklist!
    update!(blocklisted_at: nil, blocklist_reason: nil)
  end

  def download_link
    magnet_url.presence || download_url
  end

  def usenet?
    download_url.present? && magnet_url.blank? && seeders.nil?
  end

  def torrent?
    magnet_url.present? || (download_url.present? && !usenet?)
  end

  def direct_download?
    from_anna_archive? ||
      from_zlibrary? ||
      from_gutenberg? ||
      from_librivox? ||
      (from_custom_provider? && custom_provider_download_type == "direct")
  end

  def download_type
    return custom_provider_download_type if from_custom_provider? && custom_provider_download_type.present?
    return "direct" if direct_download?
    return "usenet" if usenet?
    return "torrent" if torrent?

    nil
  end

  def size_human
    return nil unless size_bytes

    ActiveSupport::NumberHelper.number_to_human_size(size_bytes)
  end

  def calculate_score!
    return unless request

    result = ReleaseScorer.score(self, request)
    update!(
      detected_language: result.detected_languages.first,
      confidence_score: result.total,
      score_breakdown: result.breakdown
    )
    result
  end

  def language_display_name
    return nil unless detected_language

    info = ReleaseParserService.language_info(detected_language)
    info ? info[:name] : detected_language
  end

  def language_flag
    return nil unless detected_language

    info = ReleaseParserService.language_info(detected_language)
    info&.dig(:flag)
  end

  def language_matches_request?
    return true if detected_language.blank?

    requested = request&.effective_language
    return true if requested.blank?

    detected_language == requested
  end

  def high_confidence?
    return false unless confidence_score

    confidence_score >= SettingsService.get(:auto_select_confidence_threshold)
  end

  def confidence_level
    return :unknown unless confidence_score

    if confidence_score >= 90
      :high
    elsif confidence_score >= 70
      :medium
    else
      :low
    end
  end

  def primary_extension
    score_detail(:extension).presence
  end

  def detected_extensions
    Array(score_detail(:extensions)).map(&:to_s)
  end

  def audiobook_structure
    structure = score_detail(:audiobook_structure)
    structure&.to_sym
  end

  def audio_bitrate_kbps
    bitrate = score_detail(:audio_bitrate_kbps)
    bitrate.present? ? bitrate.to_i : nil
  end

  def auto_select_allowed_by_preferences?
    auto_select_allowed = score_detail(:auto_select_allowed)
    return auto_select_allowed unless auto_select_allowed.nil?

    FormatPreferenceService.evaluate(title: title, book_type: request&.book&.book_type).auto_select_allowed
  end

  def preference_adjustment
    score_detail(:preference_adjustment).to_i
  end

  def file_size_adjustment
    score_detail(:file_size_adjustment).to_i
  end

  def file_size_limit_status
    status = score_detail(:file_size_status)
    status.present? ? status.to_sym : nil
  end

  def file_size_adjustment_label
    adjustment = file_size_adjustment
    return nil if adjustment.zero?

    reason = case file_size_limit_status
    when :below_min then "too small"
    when :above_max then "too large"
    end
    reason ? "Size #{adjustment} (#{reason})" : "Size #{adjustment}"
  end

  def file_size_limit_explanation
    case file_size_limit_status
    when :below_min
      "Smaller than the configured minimum file size"
    when :above_max
      "Larger than the configured maximum file size"
    end
  end

  def from_prowlarr?
    source == SOURCE_PROWLARR || source.blank?
  end

  def from_jackett?
    source == SOURCE_JACKETT
  end

  def from_newznab?
    source == SOURCE_NEWZNAB
  end

  def from_indexer?
    from_prowlarr? || from_jackett? || from_newznab?
  end

  def dispatches_own_torrent_link?
    from_indexer? || source == SOURCE_MANUAL_MAGNET
  end

  def dispatched_magnet_info_hashes
    return [] unless dispatches_own_torrent_link?

    MagnetLink.info_hashes(download_link)
  end
  private :dispatched_magnet_info_hashes

  def from_anna_archive?
    source == SOURCE_ANNA_ARCHIVE
  end

  def from_zlibrary?
    source == SOURCE_ZLIBRARY
  end

  def from_gutenberg?
    source == SOURCE_GUTENBERG
  end

  def from_librivox?
    source == SOURCE_LIBRIVOX
  end

  def from_custom_provider?
    source == SOURCE_CUSTOM
  end

  def from_manual_nzb?
    source == SOURCE_MANUAL_NZB
  end

  def source_display_name
    case source
    when SOURCE_JACKETT
      indexer.presence || "Jackett"
    when SOURCE_NEWZNAB
      indexer.presence || "NZBHydra2 / Newznab"
    when SOURCE_ANNA_ARCHIVE
      "Anna's Archive"
    when SOURCE_ZLIBRARY
      "Z-Library"
    when SOURCE_GUTENBERG
      "Project Gutenberg"
    when SOURCE_LIBRIVOX
      "LibriVox"
    when SOURCE_CUSTOM
      acquisition_provider&.name || indexer.presence || "Custom Provider"
    when SOURCE_MANUAL_MAGNET
      "Manual Magnet"
    when SOURCE_MANUAL_NZB
      "Manual NZB"
    else
      indexer.presence || "Prowlarr"
    end
  end

  private

  def custom_provider_download_type
    value = provider_payload_value(:download_type) || provider_payload_value(:type)
    normalized = CustomAcquisitionProviderClient.normalize_download_type(value)
    return normalized if normalized.present?

    return "direct" if provider_payload_value(:direct_url).present?
    return "torrent" if provider_payload_value(:magnet_url).present?
    return "usenet" if provider_payload_value(:nzb_url).present?

    nil
  end

  def custom_provider_available?
    availability = provider_payload_value(:availability).to_s.strip.downcase
    availability.blank? || availability == "available"
  end

  def provider_payload_value(key)
    return nil unless provider_payload.is_a?(Hash)

    provider_payload[key.to_s]
  end

  def score_detail(key)
    return nil unless score_breakdown.is_a?(Hash)

    return score_breakdown[key.to_s] if score_breakdown.key?(key.to_s)
    return score_breakdown[key.to_sym] if score_breakdown.key?(key.to_sym)

    nil
  end

  def broadcast_request_show_refresh_later
    Request.find_by(id: request_id)&.broadcast_show_refresh_later
  end
  private :broadcast_request_show_refresh_later
end
