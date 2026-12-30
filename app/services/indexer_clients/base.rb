# frozen_string_literal: true

require "uri"

module IndexerClients
  class Base
    class Error < StandardError; end
    class ConnectionError < Error; end
    class AuthenticationError < Error; end
    class NotConfiguredError < Error; end
    class InvalidUrlError < Error; end

    class IndexerBackoffError < ConnectionError
      attr_reader :backed_off_indexers, :earliest_retry_at

      def initialize(message = nil, backed_off_indexers: [], earliest_retry_at: nil)
        @backed_off_indexers = backed_off_indexers
        @earliest_retry_at = earliest_retry_at
        super(message)
      end
    end

    class << self
      def search(...)
        raise NotImplementedError
      end

      def configured?
        raise NotImplementedError
      end

      def test_connection
        raise NotImplementedError
      end

      def health_check
        if RemoteResult.succeeded?(test_connection)
          { status: :healthy, message: "Connection successful" }
        else
          { status: :down, message: "Failed to connect to #{display_name}" }
        end
      end

      def reset_connection!
        @connection = nil
        @connection_settings_key = nil
      end

      def release_unconfigured_connection!
        reset_connection! unless configured?
      end

      def display_name
        name.demodulize
      end

      def validate_url!(url)
        normalize_base_url(url)
        true
      end

      private

      # Faraday keeps the settings it was built with. The jobs process does
      # not see reset_all_connections! from the web process, so rebuild when
      # those settings change.
      def connection
        ensure_configured!
        settings_key = connection_settings_key
        return @connection if @connection && @connection_settings_key == settings_key

        built = build_connection
        @connection = built
        @connection_settings_key = settings_key
        built
      end

      def connection_settings_key
        raise NotImplementedError
      end

      def build_connection
        raise NotImplementedError
      end

      def categories_for_type(book_type)
        SettingsService.indexer_category_ids_for(book_type)
      end

      def ensure_configured!
        return if configured?

        reset_connection!
        raise NotConfiguredError, "#{display_name} is not configured"
      end

      def request(idempotent: false)
        retried = false

        begin
          yield
        rescue Faraday::SSLError => e
          raise ConnectionError, "Failed to connect to #{display_name}: #{e.message}"
        rescue Faraday::ConnectionFailed, Faraday::TimeoutError => e
          unless idempotent && !retried
            raise ConnectionError, "Failed to connect to #{display_name}: #{e.message}"
          end

          retried = true
          # The failed client still holds its socket and the settings it was built with.
          @connection = nil
          retry
        end
      rescue Faraday::ConnectionFailed, Faraday::TimeoutError => e
        raise ConnectionError, "Failed to connect to #{display_name}: #{e.message}"
      rescue InvalidUrlError => e
        # Preserve connection-error classification for malformed stored URLs so
        # search/dispatch paths keep treating them like other connect failures.
        raise ConnectionError, e.message
      rescue URI::Error, ArgumentError => e
        raise ConnectionError, "Invalid #{display_name} URL: #{e.message}"
      end

      def normalize_base_url(url)
        value = url.to_s.strip
        raise InvalidUrlError, "#{display_name} URL is blank" if value.blank?

        uri = URI.parse(value)
        unless %w[http https].include?(uri.scheme) && uri.host.present?
          raise InvalidUrlError, "#{display_name} URL must be a valid http or https URL"
        end

        normalized = uri.to_s
        normalized.end_with?("/") ? normalized : "#{normalized}/"
      rescue URI::InvalidURIError => e
        raise InvalidUrlError, "Invalid #{display_name} URL: #{e.message}"
      end
    end
  end
end
