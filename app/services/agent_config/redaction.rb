# frozen_string_literal: true

module AgentConfig
  class Redaction
    MASK = WebPreview::SecretRedaction::MASK

    def initialize(extra_secrets = [])
      @secrets = collect(extra_secrets)
    end

    def call(value)
      case value
      when String then text(value)
      when Hash then value.to_h { |key, item| [ key, call(item) ] }
      when Array then value.map { |item| call(item) }
      else value
      end
    end

    def text(value)
      masked = @secrets.reduce(value.to_s) { |result, secret| result.gsub(secret, MASK) }
      masked.gsub(WebPreview::AdminSetup::ADDRESS_USERINFO, "\\1#{MASK}@").gsub(WebPreview::AdminSetup::ADDRESS_QUERY_VALUE, "\\1#{MASK}")
    end

    private

    def collect(extra_secrets)
      addresses = SettingsService::DEFINITIONS.keys.select { |key| key.to_s.end_with?("_url") }.flat_map { |key| WebPreview::AdminSetup.address_secrets(SettingsService.get(key)) }
      clients = DownloadClient.all.flat_map { |client| [ client.password, client.api_key, *WebPreview::AdminSetup.address_secrets(client.url) ] }
      [ *Array(extra_secrets), *WebPreview::SecretRedaction.secret_values, *addresses, *clients ]
        .map(&:to_s)
        .select { |secret| secret.length >= WebPreview::SecretRedaction::MIN_SECRET_LENGTH }
        .uniq
        .sort_by { |secret| -secret.length }
    end
  end
end
