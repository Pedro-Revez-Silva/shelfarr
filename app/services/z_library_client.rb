# frozen_string_literal: true

require "digest"
require "cgi"
require "ipaddr"
require "nokogiri"
require "public_suffix"
require "uri"

class ZLibraryClient
  class Error < StandardError; end
  class ConnectionError < Error; end
  class SearchBotWallError < ConnectionError; end
  class SearchRejectedError < ConnectionError; end
  class AuthenticationError < Error; end
  class NotConfiguredError < Error; end
  class RateLimitError < Error; end
  class ConfigurationError < Error; end
  class SearchCancelled < StandardError; end

  Result = Data.define(
    :id, :hash, :title, :author, :year,
    :file_type, :file_size, :language
  ) do
    def downloadable?
      id.present? && hash.present?
    end
  end

  AUTH_TTL_SECONDS = 30.minutes
  ALLOWED_DOWNLOAD_SCHEMES = %w[http https].freeze
  SEARCH_ROW_TEXT_FIELDS = %w[name title author extension language].freeze
  SEARCH_ROW_NUMBER_FIELDS = %w[year filesize].freeze
  SEARCH_ROW_NUMBER_RANGE = (-(2**63))..((2**63) - 1)
  MAX_LOGIN_ERROR_LENGTH = 200
  MAX_LOGIN_REDIRECTS = 5
  LOGIN_REDIRECT_STATUSES = [ 301, 302, 303, 307, 308 ].freeze
  # 307/308 keep the POST body. 301/302/303 are followed as GET so the
  # password is not replayed to the next URL.
  LOGIN_METHOD_PRESERVING_STATUSES = [ 307, 308 ].freeze
  COOKIE_NAME_PATTERN = "[!#$%&'*+\\-.0-9A-Z^_`a-z|~]+"
  DOMAIN_HEALTH_TTL_SECONDS = 5.minutes
  # DiamWall answers some VPN and datacenter addresses with 517, not a 3xx.
  BOT_WALL_HTTP_STATUS = 517
  MAX_BOT_WALL_EXCERPT = 160
  # Mirrors that are not in the preferred default list, but are still Z-Library
  # hosts a login redirect may land on.
  ADDITIONAL_KNOWN_ZLIBRARY_HOSTS = %w[
    z-library.sk z-library.bz z-library.rs 1lib.sk z-lib.fm z-lib.sk
  ].freeze
  BOT_WALL_BODY_PATTERN = /
    diamwall |
    verify(?:ing)?\ your\ browser |
    checking\ your\ browser |
    just\ a\ moment |
    cf-browser-verification |
    attention\ required
  /ix

  class << self
    def configured?
      SettingsService.zlibrary_configured?
    end

    def test_connection
      RemoteResult::Ok.new(test_connection!)
    rescue Error => e
      Rails.logger.error "[ZLibraryClient] Connection test failed: #{e.message}"
      RemoteResult::Failed.new(e)
    end

    def test_connection!
      ensure_configured!
      auth = login
      validate_saved_session!(auth) if saved_remix_auth
      # Login can succeed while /eapi/book/search is still bot-walled.
      search("test", limit: 1)
      true
    end

    def search(query, file_types: %w[epub pdf], limit: 50, language: nil, after_attempt: nil)
      ensure_configured!

      with_authenticated_retry(context: "search", after_attempt: after_attempt) do |auth|
        Rails.logger.info "[ZLibraryClient] Searching for '#{query}'"
        results = fetch_search_results(
          auth,
          query: query,
          file_types: file_types,
          limit: limit,
          language: language,
          after_attempt: after_attempt
        )
        auth_cache_for(auth)&.delete(:search_rejected)
        results
      end
    end

    def get_download_url(id:, hash:, after_attempt: nil)
      ensure_configured!

      with_authenticated_retry(context: "download lookup", after_attempt: after_attempt) do |auth|
        exchange = get_file_exchange(auth, id: id, hash: hash, after_attempt: after_attempt)
        mislabelled_link = mislabelled_eapi_download_url(exchange, eapi_file_url(auth, id: id, hash: hash))
        return mislabelled_link if mislabelled_link

        response = usable_search_response(exchange)
        # Collect walled and eAPI-rejected alternates even when this exchange is not a wall.
        html_fallback_auths = []

        if response.nil? || download_html_fallback_response?(response)
          alternate_download_url = get_download_url_from_alternate_domains(
            auth,
            id: id,
            hash: hash,
            html_fallback_auths: html_fallback_auths,
            after_attempt: after_attempt
          )
          return alternate_download_url if alternate_download_url

          if response.nil? && !search_exchange_walled?(exchange)
            raise ConnectionError, "Z-Library download lookup failed: #{exchange[:error].presence || "no response"}"
          end

          recovered = download_html_fallbacks(
            html_fallback_auths,
            id: id,
            hash: hash,
            after_attempt: after_attempt
          )
          return recovered unless recovered.nil?

          Rails.logger.warn "[ZLibraryClient] eAPI download lookup unavailable; falling back to HTML book page"
          recovered = get_html_download_url(auth, id: id, hash: hash, after_attempt: after_attempt)
          return recovered unless recovered == :bot_wall

          raise_download_bot_wall!(download_wall_domains(auth, html_fallback_auths))
        end

        data = parse_response(response, context: "download lookup")
        download_link = data.dig("file", "downloadLink")
        raise Error, "Z-Library did not return a download link" if download_link.blank?

        validate_download_url!(download_link)
        download_link
      end
    end

    def reset_connection!
      @auth_cache = nil
      @domain_health_cache = nil
      @connection = nil
    end

    private

    def validate_saved_session!(auth)
      response = connection.get("#{auth[:base_url]}/eapi/user/profile") do |req|
        req.headers["Cookie"] = cookie_header(auth)
      end

      if [ 401, 403 ].include?(response.status)
        raise AuthenticationError, "Invalid Z-Library saved session"
      end
      unless response.status == 200
        raise ConnectionError, "Z-Library session validation failed with status #{response.status}"
      end

      data = parse_json_body(response)
      unless data.is_a?(Hash) && data["success"] == 1 &&
          data["user"].is_a?(Hash) && data.dig("user", "id").to_s == auth[:remix_userid]
        raise AuthenticationError, "Invalid Z-Library saved session"
      end
    rescue JSON::ParserError, Faraday::ParsingError
      raise ConnectionError, "Z-Library session validation returned an invalid response"
    rescue Faraday::Error
      raise ConnectionError, "Failed to connect to Z-Library for session validation"
    end

    def login(after_attempt: nil)
      cached = @auth_cache
      signature = credential_signature

      if cached.present? &&
          cached[:signature] == signature &&
          cached[:expires_at] > Time.current
        @last_auth_from_cache = true
        return cached[:auth]
      end

      @last_auth_from_cache = false
      auth = perform_login(signature, after_attempt: after_attempt)

      login_failed = auth.nil? || (auth.is_a?(Hash) && auth.key?(:errors))
      if login_failed
        if auth.is_a?(Hash) && auth[:bot_walled]
          raise AuthenticationError, auth[:errors].first.to_s
        end

        error_details = auth.is_a?(Hash) && auth[:errors].present? ? " (#{auth[:errors].join('; ')})" : ""
        raise AuthenticationError, "Z-Library login failed#{error_details}"
      end

      auth
    end

    def perform_login(signature, after_attempt: nil)
      errors = []
      bot_walled = []

      ordered_login_uris.each do |uri|
        domain = uri.host
        health = domain_health(uri, after_attempt: after_attempt)

        if health == :bot_wall
          bot_walled << domain
          next
        elsif !health.is_a?(URI::HTTP)
          errors << "#{domain}: #{health}"
          next
        end

        auth = auth_for_domain(health, after_attempt: after_attempt)

        if auth.nil?
          next
        elsif auth.is_a?(Hash) && auth[:bot_wall]
          forget_healthy_domain(uri)
          bot_walled << domain
          next
        elsif auth.is_a?(Hash) && auth[:error].present?
          errors << "#{domain}: #{auth[:error]}"
          next
        end

        Rails.logger.info "[ZLibraryClient] Login succeeded via #{domain}"
        auth = auth.merge(signature: signature)
        cache_auth(signature, auth)
        remember_healthy_domain(uri, health)
        return auth
      rescue JSON::ParserError, Faraday::Error => e
        Rails.logger.debug "[ZLibraryClient] Login failed on #{domain}: #{e.message}"
        errors << "#{domain}: #{e.class.name.split('::').last}"
      end

      login_failure(errors, bot_walled)
    end

    def authenticate_uri(uri, after_attempt: nil)
      email = SettingsService.get(:zlibrary_email).to_s.strip
      password = SettingsService.get(:zlibrary_password).to_s
      login_url = "#{uri.to_s.delete_suffix("/")}/eapi/user/login"
      body = URI.encode_www_form(email: email, password: password)

      exchange = follow_exchange(login_url, method: :post, body: body, after_attempt: after_attempt)
      if exchange[:bot_wall]
        Rails.logger.debug "[ZLibraryClient] Login blocked by a bot wall on #{uri.host}"
        return { error: "bot wall", bot_wall: true }
      end
      if exchange[:error]
        Rails.logger.debug "[ZLibraryClient] Login failed on #{uri.host}: #{exchange[:error]}"
        return { error: exchange[:error] }
      end

      response = exchange[:response]
      final_uri = URI.parse(exchange[:url])

      if bot_wall_response?(response)
        Rails.logger.debug "[ZLibraryClient] Login blocked by a bot wall on #{uri.host}"
        return { error: "bot wall", bot_wall: true }
      end

      unless response.status == 200
        Rails.logger.debug "[ZLibraryClient] Login failed on #{uri.host}: HTTP #{response.status}"
        return { error: "HTTP #{response.status}" }
      end

      data = parse_json_body(response)
      unless data.is_a?(Hash)
        Rails.logger.debug "[ZLibraryClient] Login failed on #{uri.host}: invalid response"
        return { error: "invalid response" }
      end

      unless data["success"] == 1
        error_message = normalized_login_error(data["error"]) || "login rejected"
        Rails.logger.debug "[ZLibraryClient] Login failed on #{uri.host}: #{error_message}"
        return { error: error_message }
      end

      user = data["user"].is_a?(Hash) ? data["user"] : {}
      auth = {
        remix_userid: user["id"]&.to_s,
        remix_userkey: user["remix_userkey"]&.to_s,
        domain: final_uri.host,
        base_url: login_base_url(final_uri, uri)
      }

      unless auth[:remix_userid].present? && auth[:remix_userkey].present?
        missing = []
        missing << "user id" unless auth[:remix_userid].present?
        missing << "remix_userkey" unless auth[:remix_userkey].present?
        error_message = "incomplete response (missing #{missing.join(' and ')})"
        Rails.logger.debug "[ZLibraryClient] Login failed on #{uri.host}: #{error_message}"
        return { error: error_message }
      end

      auth
    end

    def follow_exchange(url, method:, body: nil, accept: nil, after_attempt: nil, seed_cookies: nil)
      cookies = {}
      visited = {}
      redirects_followed = 0
      hop_urls = [ url ]

      loop do
        # Replay a same-URL redirect when its cookies change, even if the body
        # looks like a challenge. An unchanged jar is a loop.
        visit_key = [ method, normalize_login_url(url), login_cookie_header(cookies, url).to_s ]
        return { error: "redirect loop", url: url } if visited[visit_key]

        visited[visit_key] = true
        if bot_wall_url?(url)
          return { bot_wall: true, error: "bot wall", url: url }
        end

        response = observe_search_attempt(after_attempt) do
          send_login_request(
            method,
            url,
            body: body,
            cookies: cookies,
            accept: accept,
            seed_cookies: seed_cookies
          )
        end

        if bot_wall_response?(response) && !replayable_same_url_challenge?(response, url, cookies)
          return { bot_wall: true, error: "bot wall", response: response, url: url, hop_urls: hop_urls }
        end
        return { response: response, url: url, hop_urls: hop_urls } unless login_redirect?(response)
        return { error: "too many redirects", response: response, url: url } if redirects_followed >= MAX_LOGIN_REDIRECTS

        location = redirect_location(response)
        return { error: "HTTP #{response.status}", response: response, url: url } if location.blank?
        if location.match?(/diamwall/i)
          return { bot_wall: true, error: "bot wall", response: response, url: url }
        end

        target = safe_login_redirect_target(url, location)
        return { error: "HTTP #{response.status} untrusted redirect", response: response, url: url } unless target.is_a?(String)

        store_login_cookies!(cookies, response, url)
        unless method == :get || LOGIN_METHOD_PRESERVING_STATUSES.include?(response.status)
          method = :get
          body = nil
        end

        url = target
        hop_urls << url
        redirects_followed += 1
      end
    end

    def send_login_request(method, url, body:, cookies:, accept: nil, seed_cookies: nil)
      header = combined_cookie_header(cookies, url, seed_cookies)
      connection.public_send(method, url) do |req|
        req.headers["Accept"] = accept if accept.present?
        req.headers["source"] = "android" if eapi_book_search_url?(url)
        req.headers["Cookie"] = header if header.present?
        req.body = body if body.present? && method != :get
      end
    end

    def eapi_book_search_url?(url)
      URI.parse(url).path == "/eapi/book/search"
    end

    def combined_cookie_header(cookies, url, seed_cookies)
      parts = []
      jar = login_cookie_header(cookies, url)
      parts << jar if jar.is_a?(String) && jar.present?
      seeded = seed_cookie_header(url, seed_cookies)
      parts << seeded if seeded.present?
      parts.join("; ").presence
    end

    # Remix cookies stay off DiamWall and off any host that is not a Z-Library mirror.
    def seed_cookie_header(url, seed_cookies)
      return if seed_cookies.blank?
      return if bot_wall_url?(url)

      allowed = saved_session_cookie_target?(url)
      return unless allowed == true

      seed_cookies
    end

    def saved_session_cookie_target?(url)
      uri = URI.parse(url)
      ALLOWED_DOWNLOAD_SCHEMES.include?(uri.scheme) && allowed_login_redirect_host?(uri.host)
    rescue URI::InvalidURIError => error
      RemoteResult::Failed.new(error)
    end

    def bot_wall_url?(url)
      url.to_s.match?(/diamwall/i)
    end

    # A same-URL redirect that changes the cookie jar can be a clearance page.
    # Challenge-path targets and untrusted hosts are not replayed.
    def replayable_same_url_challenge?(response, url, cookies)
      return false unless same_url_redirect?(response, url)

      updated = cookies.dup
      store_login_cookies!(updated, response, url)
      login_cookie_header(updated, url).to_s != login_cookie_header(cookies, url).to_s
    end

    def same_url_redirect?(response, url)
      return false unless response && login_redirect?(response)

      location = redirect_location(response)
      return false if location.blank? || location.match?(/diamwall/i)

      target = safe_login_redirect_target(url, location)
      target.is_a?(String) && normalize_login_url(target) == normalize_login_url(url)
    end

    def login_redirect?(response)
      LOGIN_REDIRECT_STATUSES.include?(response.status)
    end

    def redirect_location(response)
      location = response.headers["location"]
      location = location.first if location.is_a?(Array)
      location.to_s.strip
    end

    def safe_login_redirect_target(current_url, location)
      return if location.match?(/[[:cntrl:]]/)

      current = URI.parse(current_url)
      target = URI.join(current, location)
      return unless target.is_a?(URI::HTTP)
      return if target.userinfo.present?
      return unless ALLOWED_DOWNLOAD_SCHEMES.include?(target.scheme)
      return if current.scheme == "https" && target.scheme != "https"
      return unless allowed_login_redirect_host?(target.host)

      target.fragment = nil
      target.to_s
    rescue URI::InvalidURIError, URI::InvalidComponentError => error
      RemoteResult::Failed.new(error)
    end

    def allowed_login_redirect_host?(host)
      candidate = normalized_host(host)
      return false if candidate.blank? || !safe_login_hostname?(candidate)
      return true if configured_login_hosts.include?(candidate) || known_zlibrary_hosts.include?(candidate)

      candidate_domain = registrable_domain(candidate)
      return false if candidate_domain.blank?

      (configured_login_hosts + known_zlibrary_hosts).any? do |allowed|
        registrable_domain(allowed) == candidate_domain
      end
    end

    def configured_login_hosts
      configured_uris.map { |configured| normalized_host(configured.host) }
    end

    def known_zlibrary_hosts
      (SettingsService::PREFERRED_EAPI_HOSTS + ADDITIONAL_KNOWN_ZLIBRARY_HOSTS).map { |host| normalized_host(host) }.uniq
    end

    def safe_login_hostname?(host)
      return true if ip_address_host?(host) == true

      host.match?(/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*\z/)
    end

    def normalize_login_url(url)
      uri = URI.parse(url)
      host = normalized_host(uri.host)
      port = uri.port
      port_suffix = port && uri.default_port && port != uri.default_port ? ":#{port}" : ""
      path = uri.path.presence || "/"
      query = uri.query ? "?#{uri.query}" : ""
      "#{uri.scheme.to_s.downcase}://#{host}#{port_suffix}#{path}#{query}"
    rescue URI::InvalidURIError
      url.to_s
    end

    def login_base_url(final_uri, configured_uri)
      same_origin = final_uri.scheme == configured_uri.scheme &&
        final_uri.host.casecmp?(configured_uri.host) &&
        final_uri.port == configured_uri.port
      return configured_uri.to_s.delete_suffix("/") if same_origin

      port = final_uri.port
      port_suffix = port && port != final_uri.default_port ? ":#{port}" : ""
      "#{final_uri.scheme}://#{final_uri.host}#{port_suffix}"
    end

    def normalized_host(host)
      host.to_s.strip.downcase.delete_suffix(".").presence
    end

    def registrable_domain(host)
      normalized = normalized_host(host)
      return if normalized.blank? || ip_address_host?(normalized) == true

      PublicSuffix.domain(normalized, default_rule: nil)
    end

    def ip_address_host?(host)
      IPAddr.new(host)
      true
    rescue IPAddr::InvalidAddressError, IPAddr::AddressFamilyError, ArgumentError => error
      RemoteResult::Failed.new(error)
    end

    def store_login_cookies!(cookies, response, request_url)
      request_uri = URI.parse(request_url)
      each_set_cookie(response) do |raw|
        cookie = parse_login_cookie(raw, request_uri)
        next unless cookie

        key = [ cookie[:name], cookie[:domain], cookie[:path] ]
        if cookie[:delete]
          cookies.delete(key)
        else
          cookies[key] = cookie
        end
      end
    end

    def each_set_cookie(response)
      header = response.headers["set-cookie"]
      values = case header
      when Array
        header.flat_map { |value| split_combined_set_cookie(value.to_s) }
      when String
        split_combined_set_cookie(header)
      else
        []
      end

      values.each { |value| yield value if value.present? }
    end

    def split_combined_set_cookie(header)
      header.split(/,(?=\s*#{COOKIE_NAME_PATTERN}=)/)
    end

    def parse_login_cookie(raw, request_uri)
      segments = raw.to_s.split(";").map(&:strip).reject(&:empty?)
      name, value = segments.shift.to_s.split("=", 2)
      return if name.blank? || value.nil?
      return unless name.match?(/\A#{COOKIE_NAME_PATTERN}\z/o)

      attributes = cookie_attributes(segments)
      host_only = !attributes.key?("domain")
      domain = if host_only
        normalized_host(request_uri.host)
      else
        cookie_domain = normalized_host(attributes["domain"].to_s.delete_prefix("."))
        return unless acceptable_cookie_domain?(cookie_domain, request_uri.host)

        cookie_domain
      end
      return if domain.blank?

      {
        name: name,
        value: value,
        domain: domain,
        host_only: host_only,
        path: cookie_default_path(attributes["path"], request_uri),
        secure: attributes.key?("secure"),
        delete: attributes["max-age"].to_s.strip == "0"
      }
    end

    def cookie_attributes(segments)
      segments.each_with_object({}) do |segment, attributes|
        attribute, attribute_value = segment.split("=", 2)
        attributes[attribute.to_s.downcase] = attribute_value.to_s
      end
    end

    def acceptable_cookie_domain?(cookie_domain, request_host)
      cookie_domain.present? &&
        registrable_domain(cookie_domain).present? &&
        domain_matches_host?(cookie_domain, request_host)
    end

    def domain_matches_host?(domain, host)
      host = normalized_host(host)
      domain = normalized_host(domain)
      return false if host.blank? || domain.blank?

      host == domain || host.end_with?(".#{domain}")
    end

    def cookie_default_path(attribute, request_uri)
      return attribute if attribute.to_s.start_with?("/")

      path = request_uri.path.to_s
      return "/" if path.empty? || !path.start_with?("/")

      slash = path.rindex("/")
      return "/" if slash.nil? || slash.zero?

      path[0...slash]
    end

    def login_cookie_header(cookies, url)
      uri = URI.parse(url)
      pairs = cookies.each_value.filter_map do |cookie|
        next unless login_cookie_matches?(cookie, uri)

        "#{cookie[:name]}=#{cookie[:value]}"
      end
      pairs.join("; ").presence
    rescue URI::InvalidURIError => error
      RemoteResult::Failed.new(error)
    end

    def login_cookie_matches?(cookie, uri)
      return false if cookie[:secure] && uri.scheme != "https"
      return false if cookie[:host_only] && normalized_host(uri.host) != cookie[:domain]
      return false unless domain_matches_host?(cookie[:domain], uri.host)

      cookie_path_matches?(cookie[:path], uri.path)
    end

    def cookie_path_matches?(cookie_path, request_path)
      request_path = request_path.presence || "/"
      cookie_path = cookie_path.presence || "/"
      return true if request_path == cookie_path
      return false unless request_path.start_with?(cookie_path)

      cookie_path.end_with?("/") || request_path[cookie_path.length] == "/"
    end

    def auth_for_domain(uri, after_attempt:)
      if (saved = saved_remix_auth)
        return saved.merge(domain: uri.host, base_url: uri.to_s.delete_suffix("/"))
      end

      authenticate_uri(uri, after_attempt: after_attempt)
    end

    def saved_remix_auth
      return if password_credentials_present?

      userid = SettingsService.get(:zlibrary_remix_userid).to_s.strip
      userkey = SettingsService.get(:zlibrary_remix_userkey).to_s
      return if userid.blank? || userkey.blank?

      { remix_userid: userid, remix_userkey: userkey }
    end

    def password_credentials_present?
      SettingsService.get(:zlibrary_email).to_s.strip.present? &&
        SettingsService.get(:zlibrary_password).to_s.present?
    end

    def ordered_login_uris
      cached = remembered_uri
      uris = configured_uris
      return uris unless cached

      [ cached ] + uris.reject { |uri| same_site_uri?(uri, cached) }
    end

    def domain_health(uri, after_attempt:)
      return @domain_health_cache[:healthy_uri] if remembered_uri && same_site_uri?(uri, remembered_uri)

      probe_domain(uri, after_attempt: after_attempt)
    end

    def probe_domain(uri, after_attempt: nil)
      probed = probe_domains_endpoint(uri, after_attempt: after_attempt)
      return probed if probed.is_a?(URI::HTTP)

      # /eapi/info/domains is anonymous, so a VPN address can bot-wall it while the saved session still works.
      saved = saved_remix_auth
      return probed unless saved && confirm_saved_session_probe?(probed)

      probe_saved_session_domain(uri, saved, after_attempt: after_attempt)
    end

    def probe_domains_endpoint(uri, after_attempt:)
      url = "#{uri.to_s.delete_suffix("/")}/eapi/info/domains"
      exchange = follow_exchange(url, method: :get, accept: "application/json", after_attempt: after_attempt)
      interpret_domains_probe(exchange, uri)
    rescue Faraday::Error, JSON::ParserError => e
      e.class.name.split("::").last
    end

    def interpret_domains_probe(exchange, uri)
      return :bot_wall if exchange[:bot_wall]

      response = exchange[:response]
      return exchange[:error] || "unhealthy" if response.nil?
      return normalized_uri(login_base_url(URI.parse(exchange[:url]), uri)) if domains_json_body?(response)
      return :bot_wall if bot_wall_response?(response)

      response.status == 200 ? "invalid response" : "HTTP #{response.status}"
    end

    def confirm_saved_session_probe?(probed)
      probed == :bot_wall || probed == "HTTP #{BOT_WALL_HTTP_STATUS}"
    end

    def probe_saved_session_domain(uri, auth, after_attempt:)
      url = "#{uri.to_s.delete_suffix("/")}/eapi/user/profile"
      exchange = follow_exchange(
        url,
        method: :get,
        accept: "application/json",
        after_attempt: after_attempt,
        seed_cookies: cookie_header(auth)
      )
      interpret_saved_session_probe(exchange, uri, auth)
    rescue Faraday::Error, JSON::ParserError => e
      e.class.name.split("::").last
    end

    def interpret_saved_session_probe(exchange, uri, auth)
      return :bot_wall if exchange[:bot_wall]

      response = exchange[:response]
      return exchange[:error] || "unhealthy" if response.nil?
      return :bot_wall if saved_session_probe_walled?(response)

      # Parse failures return RemoteResult::Failed, which is truthy, so only an exact true is a healthy profile.
      if saved_session_profile?(response, auth) == true
        return normalized_uri(login_base_url(URI.parse(exchange[:url]), uri))
      end

      response.status == 200 ? "invalid session" : "HTTP #{response.status}"
    end

    def saved_session_probe_walled?(response)
      response.status == BOT_WALL_HTTP_STATUS || bot_wall_response?(response)
    end

    def saved_session_profile?(response, auth)
      return false unless response.status == 200

      data = parse_json_body(response)
      data.is_a?(Hash) && data["success"] == 1 &&
        data["user"].is_a?(Hash) && data.dig("user", "id").to_s == auth[:remix_userid]
    rescue JSON::ParserError => error
      RemoteResult::Failed.new(error)
    end

    def domains_json_body?(response)
      return false unless response.status == 200

      body = response_body_string(response)
      return false if body.lstrip.start_with?("<")

      parse_json_body(response).is_a?(Hash)
    rescue JSON::ParserError => error
      RemoteResult::Failed.new(error)
    end

    def bot_wall_response?(response)
      return true if redirect_location(response).match?(/diamwall/i)
      # A book title can contain a challenge phrase. JSON, a results page, and a
      # book page that already has a download link are not the wall.
      return false if response.headers["content-type"].to_s.match?(/\bjson\b/i)

      body = response_body_string(response)
      return false if html_search_results_page?(body)
      return false if response.status == 200 && html_book_download_page?(body)

      body.match?(BOT_WALL_BODY_PATTERN)
    end

    def html_search_results_page?(body)
      return false if body.blank? || !body.lstrip.start_with?("<")

      Nokogiri::HTML(body).at_css("z-bookcard, #searchResultBox, .notFound")
    end

    def html_book_download_page?(body)
      return false if body.blank? || !body.lstrip.start_with?("<")

      html_download_link(Nokogiri::HTML(body)).present?
    end

    def html_download_link(doc)
      doc.at_css("a.addDownloadedBook[href]")&.[]("href").presence ||
        doc.at_css('a[href^="/dl/"], a[href*="/dl/"]')&.[]("href").presence
    end

    def response_body_string(response)
      body = response.body
      body.is_a?(String) ? body : body.to_json
    end

    def login_failure(errors, bot_walled)
      bot_walled = bot_walled.uniq
      if bot_walled.any? && errors.empty?
        message = "Z-Library domains are bot-walled (#{bot_walled.join(', ')}). Configure another domain that serves the eAPI."
        Rails.logger.error "[ZLibraryClient] #{message}"
        return { errors: [ message ], bot_walled: true }
      end

      bot_walled.each { |domain| errors << "#{domain}: bot wall" }
      unless errors.empty?
        Rails.logger.error "[ZLibraryClient] Login failed on all configured domains: #{errors.join('; ')}"
      end

      { errors: errors }
    end

    def remembered_uri
      cached = @domain_health_cache
      return unless cached
      return unless cached[:signature] == domain_list_signature
      return unless cached[:expires_at] > Time.current

      configured_uris.find { |uri| same_site_uri?(uri, cached[:uri]) }
    end

    def remember_healthy_domain(uri, healthy_uri)
      @domain_health_cache = {
        signature: domain_list_signature,
        uri: uri,
        healthy_uri: healthy_uri,
        expires_at: Time.current + DOMAIN_HEALTH_TTL_SECONDS
      }
    end

    def forget_healthy_domain(uri)
      cached = remembered_uri
      @domain_health_cache = nil if cached && same_site_uri?(cached, uri)
    end

    def domain_list_signature
      configured_uris.map { |uri| "#{uri.scheme}://#{normalized_host(uri.host)}:#{uri.port}" }.join("\n")
    end

    def same_site_uri?(left, right)
      left.scheme == right.scheme &&
        normalized_host(left.host) == normalized_host(right.host) &&
        left.port == right.port
    end

    def normalized_login_error(error)
      error.to_s.scrub("?").gsub(/[[:cntrl:]]+/, " ").squish
        .truncate(MAX_LOGIN_ERROR_LENGTH, omission: "...").presence
    end

    def cache_auth(signature, auth)
      @auth_cache = {
        signature: signature,
        auth: auth,
        expires_at: Time.current + AUTH_TTL_SECONDS
      }
    end

    def auth_cache_for(auth)
      cached = @auth_cache
      cached if cached && cached[:auth].equal?(auth)
    end

    def ensure_configured!
      raise NotConfiguredError, "Z-Library is not configured" unless configured?
      configured_uris
    end

    def credential_signature
      Digest::SHA256.hexdigest([
        SettingsService.get(:zlibrary_enabled, default: false),
        SettingsService.get(:zlibrary_url).to_s,
        SettingsService.get(:zlibrary_email).to_s,
        SettingsService.get(:zlibrary_password).to_s,
        SettingsService.get(:zlibrary_remix_userid).to_s,
        SettingsService.get(:zlibrary_remix_userkey).to_s
      ].join("\0"))
    end

    def configured_uris
      raw_url = SettingsService.get(:zlibrary_url).to_s
      raise ConfigurationError, "Z-Library URL is not configured" if raw_url.blank?

      raw_url.split(/[,\s]+/).filter_map do |url|
        normalized_uri(url.strip)
      end.uniq { |uri| [ uri.scheme, uri.host, uri.port ] }.tap do |uris|
        raise ConfigurationError, "At least one valid Z-Library URL is required" if uris.empty?
      end
    end

    def normalized_uri(url)
      return if url.blank?

      uri = URI.parse(url)
      unless ALLOWED_DOWNLOAD_SCHEMES.include?(uri.scheme) && uri.host.present?
        raise ConfigurationError, "Z-Library URL must be a valid http or https URL"
      end

      if uri.path.present? && uri.path != "/"
        raise ConfigurationError, "Z-Library URL must not include a path"
      end

      if uri.query.present? || uri.fragment.present? || uri.userinfo.present?
        raise ConfigurationError, "Z-Library URL must only include the site origin"
      end

      uri
    rescue URI::InvalidURIError => e
      raise ConfigurationError, "Z-Library URL is invalid: #{e.message}"
    end

    def with_authenticated_retry(context:, after_attempt: nil)
      attempted_retry = false

      begin
        auth = login(after_attempt: after_attempt)
        using_cached_auth = @last_auth_from_cache

        yield auth
      rescue Faraday::ConnectionFailed, Faraday::TimeoutError, Faraday::SSLError,
             JSON::ParserError, Error => e
        # Refreshing the session repeats a rotation that already found every mirror walled.
        raise if e.is_a?(SearchBotWallError)

        if e.is_a?(SearchRejectedError)
          raise if saved_remix_auth

          cached = auth_cache_for(auth)
          cached[:search_rejected] = true if cached && !using_cached_auth
          raise if cached&.fetch(:search_rejected, false)
        end

        raise ConnectionError, "Failed to connect to Z-Library: #{e.message}" if transport_error?(e) && attempted_retry

        unless using_cached_auth && !attempted_retry
          raise ConnectionError, "Failed to connect to Z-Library: #{e.message}" if transport_error?(e)

          raise
        end

        Rails.logger.debug "[ZLibraryClient] #{context} failed on cached domain: #{e.message}"
        @auth_cache = nil
        attempted_retry = true
        retry
      end
    end

    def transport_error?(error)
      error.is_a?(Faraday::ConnectionFailed) ||
        error.is_a?(Faraday::TimeoutError) ||
        error.is_a?(Faraday::SSLError)
    end

    def connection
      @connection ||= Faraday.new do |f|
        f.request :url_encoded
        f.response :json, parser_options: { symbolize_names: false }, content_type: /\bjson$/
        f.adapter Faraday.default_adapter
        f.headers["Content-Type"] = "application/x-www-form-urlencoded"
        f.headers["User-Agent"] = "Shelfarr/1.0"
        f.options.timeout = 30
        f.options.open_timeout = 10
      end
    end

    def cookie_header(auth)
      "remix_userid=#{auth[:remix_userid]}; remix_userkey=#{auth[:remix_userkey]}"
    end

    def fetch_search_results(auth, query:, file_types:, limit:, language:, after_attempt:)
      payload = [ [ "message", query ], [ "limit", limit.to_s ] ]
      Array(file_types).each { |ext| payload << [ "extensions[]", ext ] }
      payload << [ "languages[]", language ] if language.present?

      exchange = post_search_exchange(auth, payload, after_attempt: after_attempt)
      mislabelled_results = mislabelled_eapi_search_results(exchange, auth, limit)
      if mislabelled_results
        remember_search_origin!(auth, exchange)
        return mislabelled_results
      end

      response = usable_search_response(exchange)
      primary_rejected = eapi_access_denied?(response) == true
      rejected_domains = primary_rejected ? [ URI.parse(exchange.fetch(:url)).host ] : []
      walled = search_exchange_walled?(exchange)
      walled_domains = []
      walled_domains << auth[:domain] if walled
      # Rejected and walled mirrors can still serve HTML. A wall is final only
      # after every configured domain has been tried.
      html_fallback_auths = []

      if response.nil? || search_html_fallback_response?(response)
        alternate_results = search_eapi_alternate_domains(
          auth,
          payload,
          limit,
          after_attempt: after_attempt,
          walled_domains: walled_domains,
          html_fallback_auths: html_fallback_auths,
          rejected_domains: rejected_domains
        )
        return alternate_results if alternate_results
      end

      if primary_rejected || walled || (response.nil? && rejected_domains.any?)
        recovered = search_html_fallbacks(
          html_fallback_auths,
          walled_domains,
          query: query,
          file_types: file_types,
          limit: limit,
          language: language,
          after_attempt: after_attempt
        )
        return recovered unless recovered.nil?

        if walled
          return html_search_or_bot_wall(
            auth,
            walled_domains,
            rejected_domains: rejected_domains,
            query: query,
            file_types: file_types,
            limit: limit,
            language: language,
            after_attempt: after_attempt
          )
        end

        raise_search_rejected!(rejected_domains)
      end

      if response.nil?
        raise ConnectionError, "Z-Library search failed: #{exchange[:error].presence || "no response"}"
      end

      if search_html_fallback_response?(response)
        Rails.logger.warn "[ZLibraryClient] eAPI search unavailable; falling back to HTML search"
        result = read_html_search(
          auth,
          query: query,
          file_types: file_types,
          limit: limit,
          language: language,
          after_attempt: after_attempt
        )
        return result unless result == :bot_wall

        walled_domains << auth[:domain]
        recovered = search_html_fallbacks(
          html_fallback_auths,
          walled_domains,
          query: query,
          file_types: file_types,
          limit: limit,
          language: language,
          after_attempt: after_attempt
        )
        return recovered unless recovered.nil?

        raise_search_fallback_error!(walled_domains, rejected_domains)
      end

      remember_search_origin!(auth, exchange)
      data = parse_response(response, context: "search")
      parse_search_results(data.fetch("books", []), limit)
    end

    def post_search_exchange(auth, payload, after_attempt: nil)
      follow_exchange(
        eapi_search_url(auth),
        method: :post,
        body: URI.encode_www_form(payload),
        after_attempt: after_attempt,
        seed_cookies: cookie_header(auth)
      )
    end

    # The file endpoint can 307 to the same bot wall search already follows.
    def get_file_exchange(auth, id:, hash:, after_attempt: nil)
      follow_exchange(
        eapi_file_url(auth, id: id, hash: hash),
        method: :get,
        after_attempt: after_attempt,
        seed_cookies: cookie_header(auth)
      )
    end

    def parse_response(response, context:)
      case response.status
      when 200
        data = parse_json_body(response)
        unless data.is_a?(Hash)
          raise Error, "Z-Library #{context} returned an invalid response"
        end
        if data["success"] == 0
          error_message = data["error"].presence || "unknown Z-Library error"
          raise Error, "Z-Library #{context} failed: #{error_message}"
        end
        data
      when 401, 403
        raise AuthenticationError, "Invalid Z-Library credentials"
      when 429
        raise RateLimitError, "Z-Library rate limit exceeded"
      else
        raise ConnectionError, "Z-Library #{context} failed with status #{response.status}"
      end
    end

    def parse_json_body(response)
      return response.body unless response.body.is_a?(String)

      JSON.parse(response.body)
    end

    def search_eapi_alternate_domains(
      current_auth,
      payload,
      limit,
      after_attempt: nil,
      walled_domains:,
      html_fallback_auths:,
      rejected_domains:
    )
      each_alternate_auth(
        current_auth,
        after_attempt: after_attempt,
        reuse_session_when_probe_answers: true
      ) do |auth|
        exchange = post_search_exchange(auth, payload, after_attempt: after_attempt)
        mislabelled_results = mislabelled_eapi_search_results(exchange, auth, limit)
        if mislabelled_results
          cache_auth(auth[:signature], auth)
          remember_search_origin!(auth, exchange)
          return mislabelled_results
        end

        if search_exchange_walled?(exchange)
          walled_domains << auth[:domain]
          html_fallback_auths << auth
          next
        end

        response = usable_search_response(exchange)
        if eapi_access_denied?(response) == true
          rejected_domains << URI.parse(exchange.fetch(:url)).host
          next
        end
        if response && search_html_fallback_response?(response)
          html_fallback_auths << auth
          next
        end
        next if response.nil?

        data = parse_response(response, context: "search")
        results = parse_search_results(data.fetch("books", []), limit)
        cache_auth(auth[:signature], auth)
        remember_search_origin!(auth, exchange)
        return results
      end

      nil
    end

    def get_download_url_from_alternate_domains(current_auth, id:, hash:, html_fallback_auths: nil, after_attempt: nil)
      each_alternate_auth(current_auth, after_attempt: after_attempt) do |auth|
        cache_auth(auth[:signature], auth)
        exchange = get_file_exchange(auth, id: id, hash: hash, after_attempt: after_attempt)
        mislabelled_link = mislabelled_eapi_download_url(exchange, eapi_file_url(auth, id: id, hash: hash))
        return mislabelled_link if mislabelled_link

        if search_exchange_walled?(exchange)
          html_fallback_auths << auth if html_fallback_auths
          next
        end

        response = usable_search_response(exchange)
        if response && download_html_fallback_response?(response)
          html_fallback_auths << auth if html_fallback_auths
          next
        end
        next if response.nil?

        data = parse_response(response, context: "download lookup")
        download_link = data.dig("file", "downloadLink")
        next if download_link.blank?

        validate_download_url!(download_link)
        return download_link
      end

      nil
    end

    def download_html_fallbacks(auths, id:, hash:, after_attempt: nil)
      Array(auths).each do |auth|
        result = get_html_download_url(auth, id: id, hash: hash, after_attempt: after_attempt)
        return result unless result == :bot_wall
      rescue JSON::ParserError, Faraday::Error, Error => error
        Rails.logger.debug "[ZLibraryClient] HTML download retry failed on #{auth[:domain]}: #{error.class}"
      end

      nil
    end

    def each_alternate_auth(current_auth, after_attempt: nil, reuse_session_when_probe_answers: false)
      signature = credential_signature

      configured_uris.each do |uri|
        base_url = uri.to_s.delete_suffix("/")
        next if base_url == current_auth[:base_url]

        healthy_uri = probe_domain(uri, after_attempt: after_attempt)
        auth = auth_for_alternate(
          current_auth,
          uri,
          healthy_uri,
          after_attempt: after_attempt,
          reuse_session_when_probe_answers: reuse_session_when_probe_answers
        )
        next if auth.nil? || (auth.is_a?(Hash) && auth[:error].present?)

        Rails.logger.info "[ZLibraryClient] Retrying eAPI via #{auth[:domain]}"
        auth = auth.merge(signature: signature)
        yield auth
      rescue JSON::ParserError, Faraday::Error, Error => e
        Rails.logger.debug "[ZLibraryClient] eAPI retry failed on #{uri.host}: #{e.message}"
      end
    end

    def auth_for_alternate(current_auth, uri, healthy_uri, after_attempt:, reuse_session_when_probe_answers:)
      if healthy_uri.is_a?(URI::HTTP)
        return if healthy_uri.to_s.delete_suffix("/") == current_auth[:base_url]

        return auth_for_domain(healthy_uri, after_attempt: after_attempt)
      end

      # /eapi/info/domains can reject a mirror whose search still accepts this session.
      # Reuse it; posting login again is what Z-Library counts as too many logins.
      return unless reuse_session_when_probe_answers && probe_answered?(healthy_uri)
      return if current_auth[:remix_userid].blank? || current_auth[:remix_userkey].blank?

      current_auth.merge(domain: uri.host, base_url: uri.to_s.delete_suffix("/"))
    end

    def probe_answered?(probed)
      probed == :bot_wall || probed.to_s.match?(/\AHTTP \d{3}\z/) ||
        [ "invalid response", "invalid session" ].include?(probed)
    end

    def search_html_fallbacks(auths, walled_domains, query:, file_types:, limit:, language:, after_attempt:)
      Array(auths).each do |auth|
        result = read_html_search(
          auth,
          query: query,
          file_types: file_types,
          limit: limit,
          language: language,
          after_attempt: after_attempt
        )
        return result unless result == :bot_wall

        walled_domains << auth[:domain]
      rescue JSON::ParserError, Faraday::Error, Error => error
        Rails.logger.debug "[ZLibraryClient] HTML retry failed on #{auth[:domain]}: #{error.class}"
      end

      nil
    end

    def html_search_or_bot_wall(auth, walled_domains, rejected_domains:, query:, file_types:, limit:, language:, after_attempt:)
      result = read_html_search(
        auth,
        query: query,
        file_types: file_types,
        limit: limit,
        language: language,
        after_attempt: after_attempt
      )
      return result unless result == :bot_wall

      walled_domains << auth[:domain]
      raise_search_fallback_error!(walled_domains, rejected_domains)
    end

    def read_html_search(auth, query:, file_types:, limit:, language:, after_attempt:)
      exchange = follow_exchange(
        html_search_url(auth[:base_url], query, file_types: file_types, language: language),
        method: :get,
        after_attempt: after_attempt,
        seed_cookies: cookie_header(auth)
      )
      return :bot_wall if search_exchange_walled?(exchange)

      response = exchange[:response]
      unless response&.status == 200
        raise ConnectionError, "Z-Library HTML search failed with status #{response&.status || exchange[:error]}"
      end

      remember_search_origin!(auth, exchange)
      parse_html_search_results(response_body_string(response), limit)
    end

    # A same-URL 307 whose cookie jar never changes comes back as a redirect loop.
    # A rotating clearance cookie never repeats a visit key, so that wall hits
    # the redirect cap instead. Exhausting those same-URL hops is still a wall.
    def search_exchange_walled?(exchange)
      walled = exchange[:bot_wall] || exchange[:error] == "redirect loop" || same_url_redirects_exhausted?(exchange)
      response = exchange[:response]
      walled ||= response && (response.status == BOT_WALL_HTTP_STATUS || bot_wall_response?(response))
      return false unless walled

      note_bot_wall(exchange)
      true
    end

    def note_bot_wall(exchange)
      return if exchange[:bot_wall_logged]

      exchange[:bot_wall_logged] = true
      response = exchange[:response]
      status = response&.status || exchange[:error] || "none"
      content_type = response_content_type(response)
      Rails.logger.warn(
        "[ZLibraryClient] Bot wall response from #{bot_wall_target(exchange[:url])}: " \
        "status=#{status} content_type=#{content_type.inspect} excerpt=#{bot_wall_excerpt(response).inspect}"
      )
    end

    def bot_wall_target(url)
      uri = URI.parse(url.to_s)
      "#{uri.host.presence || "unknown"}#{uri.path.presence || "/"}"
    rescue URI::InvalidURIError
      "unknown"
    end

    def response_content_type(response)
      return "" unless response

      value = response.headers["content-type"]
      value = value.first if value.is_a?(Array)
      value.to_s.gsub(/[[:cntrl:]]+/, " ").squish.truncate(80)
    end

    def bot_wall_excerpt(response)
      return "" unless response

      text = response_body_string(response).scrub("?").gsub(/[[:cntrl:]]+/, " ").squish
      redact_bot_wall_secrets(text).truncate(MAX_BOT_WALL_EXCERPT, omission: "...")
    end

    def redact_bot_wall_secrets(text)
      redacted = text.gsub(/(remix_user(?:id|key)|password|cookie)\s*[=:]\s*[^;\s"'&,]+/i, "\\1=[redacted]")
      [ SettingsService.get(:zlibrary_password), SettingsService.get(:zlibrary_remix_userkey) ].each do |secret|
        value = secret.to_s
        next if value.length < 4

        redacted = redacted.gsub(value, "[redacted]")
      end
      redacted
    end

    def same_url_redirects_exhausted?(exchange)
      exchange[:error] == "too many redirects" && same_url_redirect?(exchange[:response], exchange[:url])
    end

    def usable_search_response(exchange)
      return if search_exchange_walled?(exchange)

      response = exchange[:response]
      return if response.nil? || login_redirect?(response)

      response
    end

    def remember_search_origin!(auth, exchange)
      final_url = exchange[:url].to_s
      signature = auth[:signature]
      return if final_url.blank? || signature.blank?

      final_uri = URI.parse(final_url)
      base_url = login_base_url(final_uri, URI.parse(auth[:base_url]))
      return if base_url == auth[:base_url].to_s.delete_suffix("/")

      cache_auth(signature, auth.merge(domain: final_uri.host, base_url: base_url))
    end

    def raise_search_bot_wall!(domains)
      raise_terminal_bot_wall!("search", domains)
    end

    def raise_download_bot_wall!(domains)
      raise_terminal_bot_wall!("download lookup", domains)
    end

    # SearchBotWallError is terminal: with_authenticated_retry will not log in again.
    def raise_terminal_bot_wall!(context, domains)
      names = Array(domains).map { |domain| domain.to_s }.uniq
      message = "Z-Library #{context} is bot-walled (#{names.join(', ')}). Configure another domain that serves the eAPI."
      Rails.logger.error "[ZLibraryClient] #{message}"
      raise SearchBotWallError, message
    end

    def download_wall_domains(auth, html_fallback_auths)
      [ auth[:domain], *Array(html_fallback_auths).map { |candidate| candidate[:domain] } ]
    end

    def observe_search_attempt(after_attempt)
      yield
    ensure
      ensure_search_continues!(after_attempt)
    end

    def ensure_search_continues!(after_attempt)
      return if after_attempt.nil? || after_attempt.call

      raise SearchCancelled, "Search ownership changed"
    end

    def html_search_url(base_url, query, file_types:, language:)
      params = []
      Array(file_types).each { |ext| params << [ "extensions[]", ext.to_s.upcase ] }
      params << [ "languages[]", language ] if language.present?

      encoded_query = CGI.escape(query.to_s).gsub("+", "%20")
      query_string = URI.encode_www_form(params)

      [ "#{base_url}/s/#{encoded_query}", query_string.presence ].compact.join("?")
    end

    def parse_html_search_results(html, limit)
      doc = Nokogiri::HTML(html)
      return [] if doc.at_css(".notFound")

      doc.css("z-bookcard").first(limit).filter_map do |card|
        parse_html_book_card(card)
      end
    end

    def parse_html_book_card(card)
      href = card["href"].to_s
      id = card["id"].presence || href[%r{/book/(\d+)}, 1]
      hash = href[%r{/book/\d+/([^/?#]+)}, 1]
      return if id.blank? || hash.blank?

      Result.new(
        id: id,
        hash: hash,
        title: card.at_css('[slot="title"]')&.text&.strip.presence || "Unknown",
        author: html_card_author(card),
        year: card["year"]&.to_i&.nonzero?,
        file_type: card["extension"]&.to_s&.downcase,
        file_size: parse_file_size(card["filesize"]),
        language: normalize_language(card["language"])
      )
    end

    def html_card_author(card)
      card.at_css('[slot="author"]')&.text.to_s.split(";").map(&:strip).reject(&:blank?).join(", ").presence
    end

    def get_html_download_url(auth, id:, hash:, after_attempt: nil)
      exchange = follow_exchange(
        "#{auth[:base_url]}/book/#{id}/#{hash}",
        method: :get,
        after_attempt: after_attempt,
        seed_cookies: cookie_header(auth)
      )
      return :bot_wall if search_exchange_walled?(exchange)

      response = usable_search_response(exchange)

      unless response&.status == 200
        status = response&.status || exchange[:error]
        raise ConnectionError, "Z-Library HTML download lookup failed with status #{status}"
      end

      download_link = html_download_link(Nokogiri::HTML(response.body.to_s))
      raise Error, "Z-Library did not return a download link" if download_link.blank?

      base_url = login_base_url(URI.parse(exchange[:url]), URI.parse(auth[:base_url]))
      absolute_url(base_url, download_link).tap { |url| validate_download_url!(url) }
    end

    def absolute_url(base_url, url)
      URI.join("#{base_url}/", url).to_s
    rescue URI::InvalidURIError => e
      raise Error, "Z-Library returned an invalid download URL: #{e.message}"
    end

    def search_html_fallback_response?(response)
      response.status == 400 || eapi_html_response?(response) || generic_zlibrary_error?(response)
    end

    def eapi_access_denied?(response)
      return false unless response&.status == 400

      data = parse_json_body(response)
      data.is_a?(Hash) && data["success"] == 0 && data["error"].to_s.strip.casecmp?("Access denied")
    rescue JSON::ParserError => error
      RemoteResult::Failed.new(error)
    end

    def raise_search_fallback_error!(walled_domains, rejected_domains)
      raise_search_rejected!(rejected_domains) if rejected_domains.any?

      raise_search_bot_wall!(walled_domains)
    end

    def raise_search_rejected!(domains)
      raise SearchRejectedError, "Z-Library eAPI rejected the search (#{domains.uniq.join(', ')})"
    end

    def download_html_fallback_response?(response)
      response.status == 400 || eapi_html_response?(response) || generic_zlibrary_error?(response)
    end

    def generic_zlibrary_error?(response)
      return false unless response.status == 200

      data = parse_json_body(response)
      data["success"] == 0 && data["error"].to_s.match?(/Some errors? occurr?ed/i)
    rescue JSON::ParserError => error
      RemoteResult::Failed.new(error)
    end

    def eapi_html_response?(response)
      return false unless response.status == 200

      content_type = response.headers["content-type"].to_s
      body = response.body.to_s.lstrip

      content_type.match?(%r{text/html|application/xhtml\+xml}i) ||
        body.start_with?("<!doctype", "<!DOCTYPE", "<html", "<HTML")
    end

    def eapi_search_url(auth)
      "#{auth[:base_url]}/eapi/book/search"
    end

    def eapi_file_url(auth, id:, hash:)
      "#{auth[:base_url]}/eapi/book/#{id}/#{hash}/file"
    end

    def mislabelled_eapi_search_results(exchange, auth, limit)
      books = mislabelled_eapi_data(exchange, eapi_search_url(auth))&.fetch("books", nil)
      return unless books.is_a?(Array)

      parse_search_results(books.select { |book| usable_search_row?(book, auth) }, limit).presence
    end

    def usable_search_row?(book, auth)
      book.is_a?(Hash) && search_row_id?(book["id"]) && search_row_key?(book["hash"]) &&
        book.values_at(*SEARCH_ROW_TEXT_FIELDS).all? { |value| value.nil? || search_row_scalar?(value) } &&
        book.values_at(*SEARCH_ROW_NUMBER_FIELDS).all? { |value| value.nil? || search_row_number?(value) } &&
        requestable_file_url?(eapi_file_url(auth, id: book["id"], hash: book["hash"]))
    end

    def requestable_file_url?(url)
      !bot_wall_url?(url) && parsed_download_uri(url).is_a?(URI::Generic)
    end

    def search_row_number?(value)
      number = value.to_i if search_row_scalar?(value) || (value.is_a?(Float) && value.finite?)
      SEARCH_ROW_NUMBER_RANGE.cover?(number)
    end

    def search_row_id?(value)
      search_row_key?(value) && !value.to_s.include?(":")
    end

    def search_row_key?(value)
      value.is_a?(Integer) ||
        (search_row_scalar?(value) && value.present? && !value.match?(%r{[/?#]}) && !%w[. ..].include?(value))
    end

    def search_row_scalar?(value)
      value.is_a?(Integer) || (value.is_a?(String) && value.valid_encoding?)
    end

    def mislabelled_eapi_download_url(exchange, url)
      file = mislabelled_eapi_data(exchange, url)&.fetch("file", nil)
      link = file["downloadLink"] if file.is_a?(Hash)
      link if allowed_download_url?(link)
    end

    def mislabelled_eapi_data(exchange, url)
      response = exchange[:response]
      return unless response&.status == 200 && response_content_type(response).match?(%r{\Atext/html\s*(;|\z)}i)
      hop_urls = exchange[:hop_urls]
      return unless hop_urls.is_a?(Array) && hop_urls.all? { |hop_url| same_eapi_url?(hop_url, url) }

      data = parsed_text_body(response)
      data if data.is_a?(Hash) && data["success"] == 1
    end

    def same_eapi_url?(final_url, url)
      final_key = eapi_url_key(final_url)
      final_key.is_a?(Array) && final_key == eapi_url_key(url)
    end

    def eapi_url_key(url)
      uri = URI.parse(url)
      [ uri.scheme.to_s.downcase, uri.host.to_s.downcase, uri.port, uri.path.delete_suffix("/"), uri.query ]
    rescue URI::InvalidURIError => error
      RemoteResult::Failed.new(error)
    end

    def parsed_text_body(response)
      JSON.parse(response.body.to_s)
    rescue JSON::ParserError => error
      RemoteResult::Failed.new(error)
    end

    def allowed_download_url?(url)
      return false unless url.is_a?(String)

      uri = parsed_download_uri(url)
      uri.is_a?(URI::Generic) && ALLOWED_DOWNLOAD_SCHEMES.include?(uri.scheme) && uri.host.present?
    end

    def parsed_download_uri(url)
      URI.parse(url)
    rescue URI::InvalidURIError => error
      RemoteResult::Failed.new(error)
    end

    def validate_download_url!(url)
      uri = URI.parse(url)
      unless ALLOWED_DOWNLOAD_SCHEMES.include?(uri.scheme) && uri.host.present?
        raise Error, "Z-Library returned an invalid download URL"
      end
    rescue URI::InvalidURIError => e
      raise Error, "Z-Library returned an invalid download URL: #{e.message}"
    end

    def parse_file_size(value)
      text = value.to_s.strip
      return if text.blank?

      number, unit = text.match(/\A([\d.]+)\s*([kmgt]?b)?/i)&.captures
      return text.to_i if number.blank?

      multiplier = case unit.to_s.downcase
      when "kb" then 1024
      when "mb" then 1024**2
      when "gb" then 1024**3
      when "tb" then 1024**4
      else 1
      end

      (number.to_f * multiplier).round
    end

    def parse_search_results(books, limit)
      Array(books).first(limit).filter_map do |book|
        id = book["id"]&.to_s
        hash = book["hash"]&.to_s
        next if id.blank? || hash.blank?

        Result.new(
          id: id,
          hash: hash,
          title: book["name"].presence || book["title"].presence || "Unknown",
          author: book["author"].presence,
          year: book["year"]&.to_i&.nonzero?,
          file_type: book["extension"]&.to_s&.downcase,
          file_size: book["filesize"]&.to_i&.nonzero?,
          language: normalize_language(book["language"])
        )
      end
    end

    def normalize_language(language)
      value = language.to_s.strip
      return if value.blank?

      direct_match = ReleaseParserService.language_info(value)
      return value if direct_match

      matched_code, = ReleaseParserService::LANGUAGES.find do |code, info|
        code.casecmp?(value) || info[:name].casecmp?(value)
      end

      matched_code || value.downcase
    end
  end
end
