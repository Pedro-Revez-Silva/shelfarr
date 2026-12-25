# frozen_string_literal: true

class DnbClient
  BASE_URL = "https://services.dnb.de"
  SRU_PATH = "/sru/dnb"
  COVERS_URL = "https://portal.dnb.de/opac/mvb/cover"
  CATALOG_URL = "https://d-nb.info"
  SRU_VERSION = "1.1"
  RECORD_SCHEMA = "MARC21-xml"
  MAX_RESULTS = 100
  MAX_QUERY_TERMS = 12
  MAX_RESPONSE_BYTES = 8 * 1024 * 1024
  OPEN_TIMEOUT = 5
  READ_TIMEOUT = 15
  TOTAL_TIMEOUT = 20
  MIN_READ_TIMEOUT = 0.05
  TIMEOUT_MESSAGE = "Deutsche Nationalbibliothek took too long to respond"
  TOO_LARGE_MESSAGE = "Deutsche Nationalbibliothek response is too large"
  CONNECTION_TEST_IDN = "958577617"
  NAMESPACES = {
    "diag" => "http://www.loc.gov/zing/srw/diagnostic/",
    "marc" => "http://www.loc.gov/MARC21/slim"
  }.freeze
  ISBN_PATTERN = /\A(?:97[89]\d{10}|\d{9}[\dXx])\z/
  REQUEST_HEADERS = { "Accept-Encoding" => "identity", "User-Agent" => "Shelfarr/1.0" }.freeze
  TIMEOUT_ERRORS = [ Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout, Errno::ETIMEDOUT ].freeze
  NETWORK_ERRORS = [
    IOError, SocketError, SystemCallError, OpenSSL::SSL::SSLError,
    Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Net::ProtocolError
  ].freeze
  QUERY_DIAGNOSTIC_PATTERN = %r{\Ainfo:srw/diagnostic/1/[1-4]\d\z}

  class Error < StandardError; end
  class ConnectionError < Error; end
  class NotFoundError < Error; end
  class RateLimitError < Error; end
  class QueryError < Error; end

  class SingleUseHTTP < Net::HTTP
    def initialize(*args)
      super
      @connected_once = false
    end

    def abort_io!
      io = @socket&.io
      return unless io.respond_to?(:close)
      return if io.respond_to?(:closed?) && io.closed?

      io.close
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError => e
      Rails.logger.debug { "[DnbClient] Ignored error closing connection: #{e.message}" }
    end

    private

    def connect
      raise IOError, "HTTP session already closed" if @connected_once

      @connected_once = true
      super
    end
  end

  Edition = Data.define(
    :id, :title, :author, :description, :release_year, :publisher,
    :isbn_10, :isbn_13, :language, :series_name, :series_position,
    :subjects, :has_audiobook, :has_ebook, :cover_url
  ) do
    def work_id
      "dnb:#{id}"
    end

    def first_publish_year
      release_year
    end

    def cover_id
      nil
    end

    def source_url
      MetadataSources.dnb_book_url(id)
    end
  end

  class << self
    def configured?
      SettingsService.dnb_configured?
    end

    def search(query, limit: nil)
      cql = cql_for(query)
      return [] if cql.nil?

      limit = normalize_limit(limit || SettingsService.get(:dnb_search_limit, default: 20))
      fetch_records(cql, limit: limit).select(&:book?).filter_map(&:edition)
    end

    def book(idn)
      idn = idn.to_s.strip
      raise NotFoundError, "Invalid DNB record id" unless MetadataSources::DNB_BOOK_ID_PATTERN.match?(idn)

      edition = fetch_records("idn=#{idn}", limit: 1).filter_map(&:edition).first
      edition || raise(NotFoundError, "DNB record not found")
    end

    def test_connection
      return RemoteResult::Failed.new(Error.new("Deutsche Nationalbibliothek is not enabled")) unless configured?

      RemoteResult::Ok.new(book(CONNECTION_TEST_IDN))
    rescue Error => e
      Rails.logger.error "[DnbClient] Connection test failed: #{e.message}"
      RemoteResult::Failed.new(e)
    end

    private

    def connection
      uri = URI(BASE_URL)
      proxy = uri.find_proxy
      http = if proxy
        unless proxy.scheme.to_s.downcase == "http"
          raise ConnectionError, "Unsupported proxy scheme for Deutsche Nationalbibliothek: #{proxy.scheme}"
        end

        SingleUseHTTP.new(
          uri.hostname,
          uri.port,
          proxy.hostname,
          proxy.port,
          proxy.user&.then { |value| URI.decode_uri_component(value) },
          proxy.password&.then { |value| URI.decode_uri_component(value) }
        )
      else
        SingleUseHTTP.new(uri.hostname, uri.port, nil)
      end

      http.tap do |client|
        client.use_ssl = true
        client.verify_mode = OpenSSL::SSL::VERIFY_PEER
        client.open_timeout = [ OPEN_TIMEOUT, TOTAL_TIMEOUT ].min
        client.read_timeout = [ READ_TIMEOUT, TOTAL_TIMEOUT ].min
        client.write_timeout = [ OPEN_TIMEOUT, TOTAL_TIMEOUT ].min if client.respond_to?(:write_timeout=)
        client.max_retries = 0
      end
    end

    def cql_for(query)
      text = query.to_s.scrub("").unicode_normalize(:nfc)
      isbn = text.gsub(/[\s\p{Pd}]/, "")
      return "num=#{isbn.upcase}" if ISBN_PATTERN.match?(isbn)

      terms = text.downcase.gsub(/[^\p{L}\p{M}\p{N}'’.\-]+/, " ").split.grep(/[\p{L}\p{N}]/).uniq
      terms.first(MAX_QUERY_TERMS).map { |term| %{(tit="#{term}" or per="#{term}")} }.join(" and ").presence
    end

    def fetch_records(cql, limit:)
      status, body = capped_get({
        version: SRU_VERSION,
        operation: "searchRetrieve",
        query: cql,
        recordSchema: RECORD_SCHEMA,
        maximumRecords: limit
      })

      handle_response(status) { parse_records(body, limit: limit) }
    end

    def capped_get(params)
      request = Net::HTTP::Get.new("#{SRU_PATH}?#{URI.encode_www_form(params)}", REQUEST_HEADERS)
      deadline = monotonic_now + TOTAL_TIMEOUT
      body = String.new
      lock = Mutex.new
      done = ConditionVariable.new
      finished = false
      abort_error = nil
      http = nil
      abandon = lambda do |error|
        lock.synchronize do
          abort_error ||= error
          http&.abort_io! unless finished
          abort_error
        end
      end

      Timeout.timeout(TOTAL_TIMEOUT, ConnectionError, TIMEOUT_MESSAGE) do
        http = connection
        http.start
      end
      raise ConnectionError, TIMEOUT_MESSAGE if monotonic_now > deadline

      watchdog = Thread.new do
        lock.synchronize do
          until finished
            remaining = deadline - monotonic_now
            break unless remaining.positive?

            done.wait(lock, remaining)
          end
          unless finished
            abort_error ||= ConnectionError.new(TIMEOUT_MESSAGE)
            http.abort_io!
          end
        end
      end

      http.read_timeout = remaining_read_timeout(deadline)
      response = http.request(request) do |incoming|
        header_error = response_header_error(incoming)
        raise abandon.call(header_error) if header_error

        http.read_timeout = remaining_read_timeout(deadline)
        incoming.read_body do |chunk|
          error = body_error(body.bytesize + chunk.bytesize, deadline)
          raise abandon.call(error) if error

          body << chunk
          http.read_timeout = remaining_read_timeout(deadline)
        end
      end

      late_error = lock.synchronize { abort_error }
      raise late_error if late_error

      [ response.code.to_i, body ]
    rescue *TIMEOUT_ERRORS
      raise lock.synchronize { abort_error } || ConnectionError.new(TIMEOUT_MESSAGE)
    rescue *NETWORK_ERRORS => e
      raise lock.synchronize { abort_error } || ConnectionError.new("Failed to connect to Deutsche Nationalbibliothek: #{e.message}")
    ensure
      lock&.synchronize do
        finished = true
        done.signal
      end
      watchdog&.join
      finish_connection(http)
    end

    def finish_connection(http)
      http.finish if http&.started?
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError => e
      Rails.logger.debug { "[DnbClient] Ignored error closing connection: #{e.message}" }
    end

    def response_header_error(response)
      unless [ "", "identity" ].include?(response["Content-Encoding"].to_s.strip.downcase)
        return Error.new("Deutsche Nationalbibliothek sent a compressed response")
      end

      Error.new(TOO_LARGE_MESSAGE) if response["Content-Length"].to_i > MAX_RESPONSE_BYTES
    end

    def body_error(total_bytes, deadline)
      return ConnectionError.new(TIMEOUT_MESSAGE) if monotonic_now > deadline

      Error.new(TOO_LARGE_MESSAGE) if total_bytes > MAX_RESPONSE_BYTES
    end

    def remaining_read_timeout(deadline)
      (deadline - monotonic_now).clamp(MIN_READ_TIMEOUT, READ_TIMEOUT)
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def handle_response(status)
      case status
      when 200
        yield
      when 400, 422
        raise QueryError, "API request failed with status #{status}"
      when 404
        raise NotFoundError, "Resource not found"
      when 429
        raise RateLimitError, "Rate limit exceeded"
      else
        raise Error, "API request failed with status #{status}"
      end
    end

    def parse_records(body, limit:)
      document = Nokogiri::XML(body) { |config| config.strict.nonet }
      unless document.internal_subset.nil? && document.root&.name == "searchRetrieveResponse"
        raise Error, "Unexpected response from Deutsche Nationalbibliothek"
      end

      raise_diagnostic!(document)
      document.xpath("//marc:record", NAMESPACES).first(limit).map { |node| MarcRecord.new(node) }
    rescue Nokogiri::XML::SyntaxError => e
      raise Error, "Invalid response from Deutsche Nationalbibliothek: #{e.message}"
    end

    def raise_diagnostic!(document)
      diagnostic = document.at_xpath("//diag:diagnostic", NAMESPACES)
      return unless diagnostic

      uri, details, message = %w[uri details message].map do |name|
        diagnostic.at_xpath("diag:#{name}", NAMESPACES)&.text.to_s.squish
      end
      error_class = QUERY_DIAGNOSTIC_PATTERN.match?(uri) ? QueryError : Error
      raise error_class, "Deutsche Nationalbibliothek rejected the request: #{[ details, message ].compact_blank.join(': ')}"
    end

    def normalize_limit(limit)
      limit.to_i.clamp(1, MAX_RESULTS)
    end
  end
end
