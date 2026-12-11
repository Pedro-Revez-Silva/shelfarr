# frozen_string_literal: true

require "bencode"
require "digest/sha1"
require "faraday/multipart"
require "stringio"

module DownloadClients
  class Qbittorrent < Base
    DEFAULT_TORRENT_VERIFICATION_MAX_ATTEMPTS = 10
    DEFAULT_TORRENT_VERIFICATION_WAIT_TIME = 2
    HASH_DETECTION_ATTEMPTS = 30
    HASH_DETECTION_INTERVAL = 1
    # Tags on torrents/add arrived in WebAPI 2.6.2. Older clients ignore the field.
    DISPATCH_TAG_MIN_WEBAPI = Gem::Version.new("2.6.2")
    DISPATCH_TAG_PATTERN = /\Ashelfarr-[0-9a-f]{16}\z/
    WEBAPI_VERSION_PATTERN = /\A\d+(?:\.\d+){0,3}\z/

    def add_torrent(url, options = {})
      ensure_authenticated!

      prepared = prepare_torrent_submission(url, validate_source_url: options[:validate_source_url])
      submit_url = prepared[:url]
      precomputed_hash = prepared[:hash]
      torrent_data = prepared[:torrent_data]
      source_fetch_error = prepared[:transient_error]

      category = config.category.presence
      # The info hash is unknown, so this tag is the only proof the torrent came from this add.
      # Check tag support before the remote add; a client that drops tags cannot be correlated safely.
      dispatch_tag = nil
      # Mark reconciliation before the add. A later poll error must still schedule
      # cleanup, because qBittorrent can recreate the tag when a URL fetch finishes.
      needs_tag_reconciliation = false
      tag_delete_attempted = false
      if precomputed_hash.blank?
        ensure_dispatch_tags_supported!
        dispatch_tag = new_dispatch_tag
        needs_tag_reconciliation = true
      end

      begin
        response = if torrent_data.present?
          upload_torrent_file(torrent_data, options)
        else
          params = build_add_torrent_params(urls: submit_url, options: options, tag: dispatch_tag)
          connection.post("api/v2/torrents/add", params)
        end

        case response.status
        when 200, 202
          success_response = parse_add_torrent_success_response(response.body)
          unless success_response
            raise Base::ConnectionError, source_fetch_error if source_fetch_error.present?

            return nil
          end

          if success_response[:torrent_id].present?
            if dispatch_tag
              tag_delete_attempted = true
              needs_tag_reconciliation = !dispatch_tag_deleted?(dispatch_tag)
            end
            return success_response[:torrent_id]
          end

          # Return pre-computed hash if available (eliminates race condition)
          if precomputed_hash.present?
            Rails.logger.info "[Qbittorrent] Using pre-computed hash: #{precomputed_hash}"

            # Verify torrent was actually added (qBittorrent returns "Ok." even when it fails silently)
            if verify_torrent_added(precomputed_hash)
              return precomputed_hash
            else
              Rails.logger.error "[Qbittorrent] Torrent #{precomputed_hash} not found after adding to #{config.name} - " \
                                 "qBittorrent may have rejected it (check disk permissions, save path, or duplicate torrent)"
              return nil
            end
          end

          Rails.logger.warn "[Qbittorrent] Falling back to tagged hash detection for #{dispatch_tag}"
          hash = find_torrent_hash_by_dispatch_tag(dispatch_tag, category: category)
          if hash.present?
            tag_delete_attempted = true
            needs_tag_reconciliation = !dispatch_tag_deleted?(dispatch_tag)
            return hash
          end

          raise Base::ConnectionError, source_fetch_error if source_fetch_error.present?

          nil
        when 409
          conflict_hash = handle_add_conflict(precomputed_hash)
          return conflict_hash if conflict_hash.present?
          raise Base::ConnectionError, source_fetch_error if source_fetch_error.present?

          nil
        when 401, 403
          clear_session!
          raise Base::AuthenticationError, "qBittorrent authentication failed"
        else
          Rails.logger.error "[Qbittorrent] Failed to add torrent: HTTP #{response.status}"
          if transient_http_status?(response.status)
            raise Base::ConnectionError, "qBittorrent API error: #{response.status}"
          end
          raise Base::ConnectionError, source_fetch_error if source_fetch_error.present?

          nil
        end
      ensure
        if needs_tag_reconciliation && dispatch_tag
          delete_dispatch_tag(dispatch_tag) unless tag_delete_attempted
          schedule_abandoned_dispatch_tag_cleanup(dispatch_tag)
        end
      end
    rescue Faraday::Error => e
      raise Base::ConnectionError, "Failed to connect to qBittorrent: #{e.message}"
    end

    def torrent_info(hash)
      ensure_authenticated!

      response = connection.get("api/v2/torrents/info", { hashes: hash })

      handle_response(response) do |data|
        return nil if data.blank?

        parse_torrent(data.first)
      end
    end

    def list_torrents(filter = {})
      ensure_authenticated!

      response = connection.get("api/v2/torrents/info", filter)

      handle_response(response) do |data|
        Array(data).map { |t| parse_torrent(t) }
      end
    end

    # Test connection - verifies both authentication AND API accessibility
    # This catches seedbox subpath issues where auth works but API endpoints return 404
    def test_connection
      ensure_authenticated!

      response = connection.get("api/v2/app/version")

      if response.status == 200
        Rails.logger.info "[Qbittorrent] Connection test passed - version: #{response.body}"
        return true
      end

      clear_session! if response.status == 401 || response.status == 403
      classified = ConnectionErrorClassifier.classify(status: response.status)
      if classified
        raise Base::AuthenticationError, classified.message
      end

      raise Base::Error, "qBittorrent API error: #{response.status}"
    rescue Base::Error, Faraday::Error => e
      Rails.logger.error "[Qbittorrent] Connection test failed for #{config.name} at #{base_url}: #{ConnectionErrorClassifier.describe(e)}"
      ConnectionErrorClassifier.reraise!(
        e,
        connection_error: Base::ConnectionError,
        authentication_error: Base::AuthenticationError
      )
    end

    def remove_dispatch_tag(tag)
      return unless tag.is_a?(String) && tag.match?(DISPATCH_TAG_PATTERN)

      delete_dispatch_tag(tag)
    end

    def remove_torrent(hash, delete_files: false)
      ensure_authenticated!

      response = connection.post("api/v2/torrents/delete", {
        hashes: hash,
        deleteFiles: delete_files.to_s
      })

      case response.status
      when 200
        Rails.logger.info "[Qbittorrent] Removed torrent #{hash} (delete_files: #{delete_files})"
        true
      when 401, 403
        clear_session!
        raise Base::AuthenticationError, "qBittorrent authentication failed (HTTP #{response.status}) at #{base_url}"
      else
        Rails.logger.error "[Qbittorrent] Failed to remove torrent: #{response.status}"
        false
      end
    rescue Faraday::Error => e
      raise Base::ConnectionError, "Failed to connect to qBittorrent: #{e.message}"
    end

    # Fetch qBittorrent's save path and category info for diagnostics
    def connection_diagnostics
      ensure_authenticated!

      prefs = {}
      cats = {}

      prefs_response = connection.get("api/v2/app/preferences")
      prefs = prefs_response.body if prefs_response.status == 200

      cats_response = connection.get("api/v2/torrents/categories")
      cats = cats_response.body if cats_response.status == 200

      {
        save_path: prefs["save_path"],
        categories: cats,
        category_save_path: config.category.present? ? cats.dig(config.category, "savePath") : nil
      }
    rescue => e
      Rails.logger.warn "[Qbittorrent] Failed to fetch diagnostics: #{e.message}"
      RemoteResult::Failed.new(e)
    end

    private

    # Verify that a torrent was actually added to qBittorrent
    # qBittorrent may return "Ok." but fail to add the torrent due to:
    # - Disk permissions issues
    # - Invalid save path
    # - Duplicate torrent (if configured to reject)
    # - Torrent file rejection
    def verify_torrent_added(hash)
      max_attempts = config.torrent_verification_max_attempts || DEFAULT_TORRENT_VERIFICATION_MAX_ATTEMPTS
      wait_time = config.torrent_verification_wait_time.nil? ? DEFAULT_TORRENT_VERIFICATION_WAIT_TIME : config.torrent_verification_wait_time

      max_attempts.times do |attempt|
        # Only sleep on retry attempts to avoid unnecessary delay if torrent is immediately available
        sleep wait_time if attempt > 0

        info = torrent_info(hash)
        if info.present?
          Rails.logger.info "[Qbittorrent] Verified torrent #{hash} exists in client (attempt #{attempt + 1})"
          return true
        end
        Rails.logger.debug "[Qbittorrent] Torrent #{hash} not found yet (attempt #{attempt + 1}/#{max_attempts})"
      end
      false
    end

    # Prepare submission data for qBittorrent.
    # Returns:
    # - url: String URL/magnet to submit when we don't have a torrent file payload
    # - hash: String precomputed info hash when available
    # - torrent_data: String bencoded torrent payload for direct multipart upload
    def prepare_torrent_submission(url, validate_source_url: false)
      return { url: url } if url.blank?
      if url.start_with?("magnet:")
        url = sanitize_untrusted_magnet!(url) if validate_source_url
        return { url: url, hash: extract_hash_from_magnet(url) }
      end
      return { url: url } unless torrent_file_url?(url)

      source = if validate_source_url
        resolve_guarded_torrent_source(url)
      else
        resolve_torrent_source(url)
      end
      if RemoteResult.failed?(source) || source.blank?
        raise Base::Error, "Could not safely fetch torrent source" if validate_source_url

        return fallback_torrent_submission(url, source)
      end

      resolved_url = source[:url].presence || url
      if resolved_url.start_with?("magnet:")
        return { url: resolved_url, hash: extract_hash_from_magnet(resolved_url) }
      end

      torrent_data = source[:torrent_data]
      if torrent_data.blank?
        raise Base::Error, "Torrent source did not return a valid torrent file" if validate_source_url

        return fallback_torrent_submission(resolved_url, source)
      end

      hash = extract_hash_from_torrent_data(torrent_data)
      if RemoteResult.succeeded?(hash)
        { url: resolved_url, hash: hash, torrent_data: torrent_data }
      else
        raise Base::Error, "Torrent source did not return a valid torrent file" if validate_source_url

        { url: resolved_url }
      end
    end

    def fallback_torrent_submission(url, source)
      transient_error = transient_source_fetch_error(source)
      return { url: url } if transient_error.blank?

      { url: url, transient_error: transient_error }
    end

    def transient_source_fetch_error(source)
      if RemoteResult.failed?(source)
        return "Failed to fetch torrent source" if transient_faraday_error?(source.error)

        return nil
      end

      source[:transient_error] if source.is_a?(Hash)
    end

    def transient_faraday_error?(error)
      case error
      when Faraday::ConnectionFailed, Faraday::TimeoutError, Faraday::SSLError
        true
      else
        false
      end
    end

    def extract_hash_from_magnet(url)
      MagnetLink.info_hash(url)
    end

    def torrent_file_url?(url)
      return false if url.blank?

      return true if url.match?(/\.torrent(\?|$)/i)

      # Many private trackers use URLs like /download.php?id=123 that return torrent files
      # We'll attempt to download and parse - if it fails, we fall back to polling
      true
    end

    def resolve_torrent_source(raw_url)
      normalized_url = normalized_torrent_url(raw_url)
      return nil if RemoteResult.failed?(normalized_url) || normalized_url.blank?

      current_url = normalized_url
      max_redirects = 10

      max_redirects.times do
        response = torrent_download_connection.get do |req|
          # Use req.url so Faraday treats this as a full URL and not a path.
          req.url current_url
        end

        location = response.headers["location"]
        if response.status.between?(300, 399) && location.present?
          redirected_url = absolutize_redirect_url(current_url, location)
          return { url: current_url } if RemoteResult.failed?(redirected_url) || redirected_url.blank?
          return { url: redirected_url } if redirected_url.start_with?("magnet:")

          current_url = redirected_url
          next
        end

        magnet = extract_magnet_from_body(response.body.to_s)
        return { url: magnet } if magnet.present?

        return { url: current_url, torrent_data: response.body } if response.success? && response.body.present?

        if transient_http_status?(response.status)
          return { url: current_url, transient_error: "Torrent source returned HTTP #{response.status}" }
        end

        return { url: current_url }
      end

      Rails.logger.warn "[Qbittorrent] Too many redirects while fetching torrent"
      { url: current_url }
    rescue URI::InvalidURIError => e
      Rails.logger.warn "[Qbittorrent] Invalid torrent URL for hash extraction: #{e.class}"
      RemoteResult::Failed.new(e)
    rescue Faraday::Error => e
      Rails.logger.warn "[Qbittorrent] Failed to download torrent file: #{e.class}"
      RemoteResult::Failed.new(e)
    rescue => e
      Rails.logger.warn "[Qbittorrent] Unexpected error extracting hash: #{e.class}"
      RemoteResult::Failed.new(e)
    end

    # Extract the torrent info hash from bencoded torrent content.
    def extract_hash_from_torrent_data(torrent_data)
      return nil if torrent_data.blank?

      parsed = BEncode.load(torrent_data.dup)
      return nil unless parsed.is_a?(Hash) && parsed["info"].is_a?(Hash)

      # The info hash is the SHA1 of the bencoded "info" dictionary
      info_bencoded = parsed["info"].bencode
      Digest::SHA1.hexdigest(info_bencoded).downcase
    rescue BEncode::DecodeError => e
      Rails.logger.warn "[Qbittorrent] Failed to parse torrent file (not valid bencode): #{e.message}"
      RemoteResult::Failed.new(e)
    end

    def normalized_torrent_url(raw_url)
      return nil if raw_url.blank?

      uri = URI.parse(raw_url.to_s.strip)
      return nil unless uri.is_a?(URI::HTTP) || uri.is_a?(URI::HTTPS)

      uri.to_s
    rescue URI::InvalidURIError => e
      Rails.logger.warn "[Qbittorrent] Invalid torrent URL for hash extraction: #{e.class}"
      RemoteResult::Failed.new(e)
    end

    # Separate connection for downloading torrent files (different from qBittorrent API)
    def torrent_download_connection
      Faraday.new do |f|
        f.adapter Faraday.default_adapter
        f.options.timeout = 30
        f.options.open_timeout = 10
        # Accept any content type (torrent files have various content types)
        f.headers["Accept"] = "*/*"
        # Some trackers require a user agent
        f.headers["User-Agent"] = "Shelfarr/1.0"
      end
    end

    def absolutize_redirect_url(base_url, location)
      return location if location.start_with?("magnet:")

      resolved = URI.join(base_url, location).to_s
      uri = URI.parse(resolved)
      return nil unless uri.is_a?(URI::HTTP) || uri.is_a?(URI::HTTPS)

      resolved
    rescue URI::InvalidURIError => error
      RemoteResult::Failed.new(error)
    end

    def extract_magnet_from_body(body)
      text = body.to_s
      return nil unless text.encoding.ascii_compatible? && text.valid_encoding?

      text.match(/magnet:\?[^\s"'<>]+/i)&.to_s
    end

    # Upload a .torrent file directly to qBittorrent via multipart form upload.
    def upload_torrent_file(torrent_data, options = {})
      upload_conn = api_connection(timeout: 30, open_timeout: 10, multipart: true, authenticate: true)

      payload = {
        torrents: Faraday::Multipart::FilePart.new(
          StringIO.new(torrent_data),
          "application/x-bittorrent",
          "torrent.torrent"
        )
      }
      payload.merge!(build_add_torrent_params(options: options))

      upload_conn.post("api/v2/torrents/add", payload)
    end

    def parse_add_torrent_success_response(body)
      # qBittorrent < 5 returned "Ok." or an empty body. Newer versions return JSON
      # with added_torrent_ids, which is the most reliable external ID source.
      return {} if body.blank?
      return {} if body.is_a?(String) && body.strip == "Ok."

      data = parse_json_response_body(body)
      return nil unless data.is_a?(Hash)

      torrent_id = Array(data["added_torrent_ids"]).first.presence
      success_count = data["success_count"].to_i
      pending_count = data["pending_count"].to_i

      return { torrent_id: torrent_id } if torrent_id.present?
      return {} if success_count.positive? || pending_count.positive?

      nil
    end

    def parse_json_response_body(body)
      return body if body.is_a?(Hash)
      return nil unless body.is_a?(String)

      JSON.parse(body)
    rescue JSON::ParserError => error
      RemoteResult::Failed.new(error)
    end

    def new_dispatch_tag
      "shelfarr-#{SecureRandom.hex(8)}"
    end

    def schedule_abandoned_dispatch_tag_cleanup(tag)
      return if tag.blank? || config.id.nil?

      QbittorrentDispatchTagCleanupJob.schedule(config.id, tag)
    rescue StandardError => error
      Rails.logger.warn "[Qbittorrent] Failed to schedule dispatch tag cleanup: #{error.class}"
    end

    # qBittorrent keeps tags in a global registry after the torrent is removed.
    # A non-success means the tag may still exist, so the caller can schedule another delete.
    def delete_dispatch_tag(tag)
      return true if tag.blank?

      response = post_delete_dispatch_tag(tag)
      # A cached SID can outlive qBittorrent's session. One rejected call is not
      # proof the tag is gone, so drop that cookie and try a fresh login once.
      if rejected_session?(response) && api_key.blank?
        clear_session!
        response = post_delete_dispatch_tag(tag)
        clear_session! if rejected_session?(response)
      end
      return true if response.status == 200

      Rails.logger.warn "[Qbittorrent] Failed to delete dispatch tag #{tag}: HTTP #{response.status}"
      false
    rescue StandardError => error
      Rails.logger.warn "[Qbittorrent] Failed to delete dispatch tag #{tag}: #{error.class} - #{error.message}"
      RemoteResult::Failed.new(error)
    end

    def post_delete_dispatch_tag(tag)
      ensure_authenticated!
      connection.post("api/v2/torrents/deleteTags", { tags: tag })
    end

    def rejected_session?(response)
      response.status == 401 || response.status == 403
    end

    def dispatch_tag_deleted?(tag)
      RemoteResult.succeeded?(delete_dispatch_tag(tag))
    end

    def ensure_dispatch_tags_supported!
      return if dispatch_tags_supported?

      raise Base::ConfigurationError, unsupported_dispatch_tags_message
    end

    def dispatch_tags_supported?
      version = webapi_version
      version.present? && version >= DISPATCH_TAG_MIN_WEBAPI
    end

    def unsupported_dispatch_tags_message
      reported = " (reported WebAPI #{@reported_webapi_version})" if @reported_webapi_version.present?
      "qBittorrent cannot tag an unhashed torrent#{reported}. Tags on add require WebAPI 2.6.2 or newer"
    end

    def webapi_version
      response = connection.get("api/v2/app/webapiVersion")
      case response.status
      when 200
        parse_webapi_version(response.body)
      when 401, 403
        clear_session!
        raise Base::AuthenticationError, "qBittorrent authentication failed"
      else
        if transient_http_status?(response.status)
          raise Base::ConnectionError, "qBittorrent API error: #{response.status}"
        end

        @reported_webapi_version = nil
        nil
      end
    end

    def parse_webapi_version(body)
      raw = webapi_version_text(body)
      @reported_webapi_version = raw
      return nil unless raw&.match?(WEBAPI_VERSION_PATTERN)

      Gem::Version.new(raw)
    end

    def webapi_version_text(body)
      text = body.is_a?(Hash) ? body["webapiVersion"] : body
      text.to_s.strip.presence
    end

    def fetch_torrents(tag: nil, category: nil)
      params = {}
      params[:category] = category if category.present?
      params[:tag] = tag if tag.present?
      response = connection.get("api/v2/torrents/info", params)
      return [] unless response.status == 200

      Array(response.body).select { |torrent| torrent.is_a?(Hash) }
    end

    def find_torrent_hash_by_dispatch_tag(tag, category:)
      return nil if tag.blank?

      HASH_DETECTION_ATTEMPTS.times do |attempt|
        hash = hash_for_dispatch_tag(tag, category: category)
        if hash.present?
          Rails.logger.info "[Qbittorrent] Detected tagged torrent hash after #{attempt}s: #{hash}"
          return hash
        end

        sleep HASH_DETECTION_INTERVAL
      end

      Rails.logger.warn "[Qbittorrent] No torrent tagged #{tag} detected after #{HASH_DETECTION_ATTEMPTS} seconds"
      nil
    end

    def hash_for_dispatch_tag(tag, category:)
      fetch_torrents(tag: tag, category: category).each do |torrent|
        next unless torrent_has_dispatch_tag?(torrent, tag)

        hash = torrent["hash"].to_s.presence
        return hash if hash
      end
      nil
    end

    def torrent_has_dispatch_tag?(torrent, tag)
      raw_tags = torrent["tags"]
      return false unless raw_tags.is_a?(String)

      raw_tags.split(",").map(&:strip).include?(tag)
    end

    def handle_add_conflict(precomputed_hash)
      if precomputed_hash.present? && verify_torrent_added(precomputed_hash)
        Rails.logger.info "[Qbittorrent] Torrent #{precomputed_hash} already exists in #{config.name}; treating 409 as successful add"
        return precomputed_hash
      end

      Rails.logger.error "[Qbittorrent] Failed to add torrent: 409 - Conflict"
      nil
    end

    def ensure_authenticated!
      return if api_key.present?

      authenticate! unless session_valid?
    end

    def authenticate!
      login_url = "#{base_url.to_s.chomp("/")}/api/v2/auth/login"
      Rails.logger.info "[Qbittorrent] Authenticating to #{config.name} at #{login_url} (username: #{username})"

      auth_response = login_connection.post(
        login_url,
        { username: username, password: password }
      )

      if (auth_response.status == 200 && auth_response.body == "Ok.") ||
         (auth_response.status == 204 && auth_response.headers["set-cookie"].present?)
        session = extract_session_cookie(auth_response.headers["set-cookie"])
        if session
          session_key[:cookie_name] = session[:name]
          session_key[:cookie_value] = session[:value]
          Rails.logger.info "[Qbittorrent] Authenticated successfully to #{config.name}"
        else
          raise Base::AuthenticationError, "No session cookie received from qBittorrent at #{login_url}"
        end
      elsif auth_response.status == 403
        raise Base::AuthenticationError,
          "qBittorrent rejected login at #{login_url} with 403 Forbidden — " \
          "ensure the URL is reachable and CSRF protection allows this host"
      else
        raise Base::AuthenticationError,
          "qBittorrent login failed at #{login_url}: HTTP #{auth_response.status} — #{auth_response.body}"
      end
    rescue Faraday::Error => e
      raise Base::ConnectionError, "Failed to connect to qBittorrent at #{login_url}: #{e.message}"
    end

    def session_key
      # An unsaved probe has no id, so keep its login on this adapter instead of
      # sharing one nil-keyed session with every other probe on the thread.
      return @unsaved_session ||= {} if config.id.nil?

      # Use config.id to store session per client instance
      Thread.current[:qbittorrent_sessions] ||= {}
      Thread.current[:qbittorrent_sessions][config.id] ||= {}
    end

    def session_valid?
      session_key[:cookie_value].present?
    end

    def clear_session!
      session_key[:cookie_name] = nil
      session_key[:cookie_value] = nil
    end

    def username
      config.username
    end

    def password
      config.password
    end

    def api_key
      config.api_key if config.valid_qbittorrent_api_key?
    end

    def apply_authentication_headers(headers)
      if api_key.present?
        headers["Authorization"] = "Bearer #{api_key}"
      elsif session_valid?
        headers["Cookie"] = session_cookie_header
      end
    end

    def login_connection
      api_connection(timeout: 15, open_timeout: 5)
    end

    def connection
      api_connection(timeout: 15, open_timeout: 5, json: true, authenticate: true)
    end

    def api_connection(timeout:, open_timeout:, json: false, multipart: false, authenticate: false)
      Faraday.new(url: base_url) do |builder|
        builder.request :multipart if multipart
        builder.request :url_encoded
        builder.response :json, parser_options: { symbolize_names: false } if json
        install_reachable_address_adapter(builder, open_timeout)
        apply_authentication_headers(builder.headers) if authenticate
        builder.headers["Referer"] = base_url
        builder.headers["Origin"] = base_url
        builder.options.timeout = timeout
        builder.options.open_timeout = open_timeout
      end
    end

    # Net::HTTP uses one open timeout for every getaddrinfo result. A blackholed
    # first address — IPv6 localhost in Docker — expires before IPv4 is tried.
    # A proxy resolves the target itself. Pinning here also replaces the
    # HTTPS CONNECT hostname, which can break proxy DNS and host allowlists.
    def install_reachable_address_adapter(builder, open_timeout)
      if builder.proxy
        builder.adapter Faraday.default_adapter
        return
      end

      builder.adapter :net_http do |http|
        ReachableAddress.assign_reachable_address(http, base_url, http.open_timeout || open_timeout)
      end
    end

    def handle_response(response)
      case response.status
      when 200
        yield response.body
      when 401, 403
        clear_session!
        Rails.logger.error "[Qbittorrent] Authentication rejected (HTTP #{response.status}) for #{config.name} at #{base_url}"
        raise Base::AuthenticationError, "qBittorrent authentication failed (HTTP #{response.status}) at #{base_url}"
      else
        Rails.logger.error "[Qbittorrent] API error: HTTP #{response.status} from #{base_url} — #{response.body.to_s.truncate(200)}"
        raise_for_http_status!(response.status, "qBittorrent API error: #{response.status}")
      end
    rescue Faraday::ConnectionFailed, Faraday::TimeoutError, Faraday::SSLError => e
      raise Base::ConnectionError, "Failed to connect to qBittorrent at #{base_url}: #{e.message}"
    end

    def parse_torrent(data)
      # Prefer content_path (specific torrent directory) over save_path (category directory)
      # Fall back to save_path + name for older qBittorrent versions or when content_path is empty
      download_path = if data["content_path"].present?
        data["content_path"]
      elsif data["save_path"].present? && data["name"].present?
        File.join(data["save_path"], data["name"])
      else
        data["save_path"]
      end

      Base::TorrentInfo.new(
        hash: data["hash"],
        name: data["name"],
        progress: (data["progress"] * 100).round,
        state: normalize_state(data["state"]),
        size_bytes: data["size"],
        download_path: download_path
      )
    end

    def normalize_state(state)
      case state
      when "downloading", "forcedDL", "metaDL", "queuedDL", "allocating", "checkingDL"
        :downloading
      when "stalledDL", "pausedDL", "stoppedDL"
        :paused
      when "uploading", "forcedUP", "stalledUP", "queuedUP", "pausedUP", "stoppedUP", "checkingUP"
        :completed
      when "error", "missingFiles"
        :failed
      else
        :queued
      end
    end

    def build_add_torrent_params(urls: nil, options: {}, tag: nil)
      params = {}
      params[:urls] = urls if urls.present?
      params[:category] = config.category if config.category.present?
      params[:savepath] = options[:save_path] if options[:save_path].present?
      params[:paused] = options[:paused] ? "true" : "false" if options.key?(:paused)
      apply_seed_limits!(params, options)
      params.merge!(adapter_specific_add_torrent_params)
      params[:tags] = tag if tag.present?
      params
    end

    def apply_seed_limits!(params, options)
      ratio = Float(options[:seed_ratio], exception: false)
      params[:ratioLimit] = ratio if ratio&.finite? && (ratio >= 0 || [ -1, -2 ].include?(ratio))

      time = Integer(options[:seed_time], exception: false)
      params[:seedingTimeLimit] = time if time && time >= -2
    end

    def adapter_specific_add_torrent_params
      {}
    end

    def extract_session_cookie(cookie)
      match = cookie.to_s.match(session_cookie_pattern)
      return nil unless match

      {
        name: match[:name] || default_session_cookie_name,
        value: match[:value]
      }
    end

    def session_cookie_pattern
      /\b(?<name>(?:QBT_)?SID(?:_\d+)?)=(?<value>[^;]+)/
    end

    def default_session_cookie_name
      "SID"
    end

    def session_cookie_name
      session_key[:cookie_name].presence || default_session_cookie_name
    end

    def session_cookie_header
      "#{session_cookie_name}=#{session_key[:cookie_value]}"
    end
  end
end
