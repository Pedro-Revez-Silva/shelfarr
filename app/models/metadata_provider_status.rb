# frozen_string_literal: true

class MetadataProviderStatus < ApplicationRecord
  STATUSES = %w[unknown healthy degraded rate_limited auth_failed down].freeze

  validates :provider, presence: true, uniqueness: true
  validates :status, presence: true, inclusion: { in: STATUSES }

  class << self
    def for_provider(provider)
      find_or_create_by!(provider: provider.to_s) do |record|
        record.status = "unknown"
      end
    end

    def clear_after_credential_change!(provider)
      record = find_by(provider: provider.to_s)
      return unless record

      record.clear_after_credential_change!
    end

    def clear_after_credential_change_for_settings!(changed_keys)
      providers = []
      reset_all = false

      Array(changed_keys).each do |key|
        provider = provider_for_setting(key)
        reset_all ||= provider == :all
        providers << provider if provider.is_a?(String)
      end

      target_providers = reset_all ? MetadataSources::NAMES.keys : providers.uniq
      target_providers.each { |provider| clear_after_credential_change!(provider) }
    end

    def provider_for_setting(key)
      case key.to_s
      when /\Ahardcover_/ then "hardcover"
      when /\Agoogle_books_/ then "google_books"
      when /\Aopen_library_/ then "openlibrary"
      when /\Adnb_/ then "dnb"
      when "metadata_source", "metadata_provider_priority" then :all
      end
    end
  end

  def clear_after_credential_change!
    update!(
      status: "unknown",
      rate_limited_until: nil,
      last_error: nil,
      failure_count: 0
    )
  end

  def available?
    status != "auth_failed" && !rate_limited?
  end

  def rate_limited?
    rate_limited_until.present? && rate_limited_until.future?
  end

  def record_success!
    update!(
      status: "healthy",
      rate_limited_until: nil,
      last_error: nil,
      last_success_at: Time.current,
      failure_count: 0
    )
  end

  def record_failure!(error)
    retry_at = backoff_until_for(error)
    if rate_limit_error?(error)
      retry_at = [ rate_limited_until, retry_at ].compact.max
    end

    update!(
      status: status_for(error),
      rate_limited_until: retry_at,
      last_error: error.message,
      last_failure_at: Time.current,
      failure_count: failure_count.to_i + 1
    )
  end

  private

  def status_for(error)
    return "rate_limited" if rate_limit_error?(error)
    return "auth_failed" if auth_error?(error)
    return "down" if connection_error?(error)

    "degraded"
  end

  def backoff_until_for(error)
    return nil if auth_error?(error)

    server_retry_at = error.retry_at if rate_limit_error?(error) && error.respond_to?(:retry_at)
    return server_retry_at if server_retry_at&.future?

    seconds = if rate_limit_error?(error)
      15.minutes.to_i
    elsif connection_error?(error)
      2.minutes.to_i
    else
      5.minutes.to_i
    end

    Time.current + [ seconds * (2**failure_count.to_i), 6.hours.to_i ].min
  end

  def rate_limit_error?(error)
    error.class.name.ends_with?("::RateLimitError")
  end

  def auth_error?(error)
    error.class.name.ends_with?("::AuthenticationError")
  end

  def connection_error?(error)
    error.class.name.ends_with?("::ConnectionError")
  end
end
