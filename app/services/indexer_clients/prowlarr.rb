# frozen_string_literal: true

module IndexerClients
  class Prowlarr < Base
    Result = IndexerClients::Result

    # Prowlarr's own default when a definition carries no priority, so de-duplication always has something to order by.
    DEFAULT_INDEXER_PRIORITY = 25

    class << self
      def search(query, categories: nil, book_type: nil, limit: 100, title: nil, author: nil)
        ensure_configured!

        cats = categories || categories_for_type(book_type)

        if search_type_for(title: title, author: author) == "search"
          indexer_ids = filtered_indexer_ids
          raise indexer_ids.error if RemoteResult.failed?(indexer_ids)

          items = execute_search(query, type: "search", categories: cats, limit: limit, indexer_ids: indexer_ids)
          return items.map { |item| parse_result(item) }
        end

        # Resolve the configured tag scope once and carry it through. Reading it
        # a second time while planning lets a transient /api/v1/tag failure read
        # as "no tags configured" and widen the search past the user's scope.
        tags = tag_scope_ids(indexer_filter_tags)
        scoped = scoped_indexers(tags: tags)
        raise scoped.error if RemoteResult.failed?(scoped)

        backoffs = scoped.any? ? active_indexer_backoffs : {}
        plans = book_search_plans(query, title: title, author: author, tags: tags, indexers: scoped, backoffs: backoffs)
        items = begin
          execute_book_search_plans(plans, categories: cats, limit: limit)
        rescue IndexerClients::Base::AuthenticationError, IndexerClients::Base::IndexerBackoffError
          raise
        rescue IndexerClients::Base::Error
          raise_if_all_enabled_backed_off!(scoped, backoffs: active_indexer_backoffs) if scoped.any?
          raise
        end

        if items.empty? && scoped.any?
          raise_if_all_enabled_backed_off!(scoped, backoffs: active_indexer_backoffs)
        end

        deduplicate_by_guid(items, indexer_priorities(scoped)).map { |item| parse_result(item) }
      end

      def indexers
        ensure_configured!

        response = request(idempotent: true) { connection.get("api/v1/indexer") }
        handle_response(response) { |data| Array(data) }
      end

      def indexer_statuses
        ensure_configured!

        response = request(idempotent: true) { connection.get("api/v1/indexerstatus") }
        handle_response(response) { |data| Array(data) }
      end

      def health_check
        all_indexers = indexers
        scoped = filter_indexers_for_health(all_indexers)
        enabled = scoped.select { |indexer| indexer.is_a?(Hash) && indexer["enable"] != false }
        return { status: :healthy, message: "Connection successful" } if enabled.empty?

        backoffs = active_indexer_backoffs
        backed_off = enabled.select { |indexer| indexer_disabled_till(indexer, backoffs: backoffs).present? }
        return { status: :healthy, message: "Connection successful" } if backed_off.empty?

        {
          status: :degraded,
          message: backoff_summary_message(backed_off, total_enabled: enabled.size, backoffs: backoffs)
        }
      rescue IndexerClients::Base::Error => e
        ConnectionErrorClassifier.reraise!(
          e,
          connection_error: IndexerClients::Base::ConnectionError,
          authentication_error: IndexerClients::Base::AuthenticationError
        )
      end

      # Seed ratio / seed time live on the indexer definition, not on search
      # results. Look them up by the result's indexerId. Missing values leave
      # the client on global limits; zero and qBittorrent's -1/-2 sentinels
      # are explicit settings and must survive dispatch.
      def seed_criteria(indexer_id)
        return {} unless configured?

        id = Integer(indexer_id, exception: false)
        return {} if id.blank? || id <= 0

        indexer = indexers.find { |item| item.is_a?(Hash) && Integer(item["id"], exception: false) == id }
        return {} unless indexer.is_a?(Hash)

        extract_seed_criteria(indexer)
      rescue Base::Error, Faraday::Error => e
        Rails.logger.warn "[IndexerClients::Prowlarr] Failed to look up seed criteria for indexer #{id} (#{e.class})"
        {}
      end

      # Indexers Prowlarr would search on our behalf: every configured indexer,
      # or only the tagged subset when prowlarr_tags is set. Returns nil when
      # Prowlarr's indexer list cannot be read.
      def scoped_indexers(tags: indexer_filter_tags)
        tags = tag_scope_ids(tags)
        normalized_tags = tags.map(&:to_s).map(&:downcase)
        all = indexers
        return all if normalized_tags.empty?

        all.select { |indexer| (normalized_indexer_tags(indexer["tags"]) & normalized_tags).any? }
      rescue IndexerClients::Base::Error => e
        raise e if tags.is_a?(RemoteResult::Failed)

        Rails.logger.warn "[IndexerClients::Prowlarr] Failed to fetch indexers: #{e.message}"
        RemoteResult::Failed.new(e)
      end

      def filtered_indexer_ids
        tags = indexer_filter_tags
        return nil if tags.is_a?(RemoteResult::Empty)
        tags = tag_scope_ids(tags)
        return nil if tags.empty?

        indexers = scoped_indexers(tags: tags)
        return indexers if RemoteResult.failed?(indexers)

        indexers&.map { |indexer| indexer["id"] }
      end

      def configured_tags
        tags_setting = SettingsService.get(:prowlarr_tags).to_s.strip
        return [] if tags_setting.blank?

        tags_setting.split(",").map { |tag| tag.strip.to_i }.reject(&:zero?)
      end

      def configured_tag_names
        tags_setting = SettingsService.get(:prowlarr_tags).to_s.strip
        return [] if tags_setting.blank?

        tags_setting.split(",").map(&:strip).reject do |tag|
          tag.blank? || tag.match?(/\A\d+\z/)
        end
      end

      def indexer_filter_tags
        numeric = configured_tags
        resolved = configured_tag_ids_for_names(configured_tag_names)
        case resolved
        when RemoteResult::Failed
          resolved
        when RemoteResult::Ok
          numeric.concat(resolved.value).uniq
        when RemoteResult::Empty
          numeric.empty? ? resolved : numeric
        else
          numeric.concat(resolved).uniq
        end
      end

      def configured?
        SettingsService.prowlarr_configured?
      end

      def test_connection(url: nil, api_key: nil)
        response = request(idempotent: true) do
          probe_connection(url, api_key).get("api/v1/indexer")
        end
        handle_response(response) { true }
      rescue IndexerClients::Base::Error => e
        ConnectionErrorClassifier.reraise!(
          e,
          connection_error: IndexerClients::Base::ConnectionError,
          authentication_error: IndexerClients::Base::AuthenticationError
        )
      end

      def display_name
        "Prowlarr"
      end

      def check_all_indexers_backed_off!
        ensure_configured!

        tags = tag_scope_ids(indexer_filter_tags)
        scoped = scoped_indexers(tags: tags)
        return if RemoteResult.failed?(scoped) || scoped.blank?

        raise_if_all_enabled_backed_off!(scoped, backoffs: active_indexer_backoffs)
      rescue IndexerClients::Base::IndexerBackoffError
        raise
      rescue IndexerClients::Base::Error => e
        Rails.logger.warn "[IndexerClients::Prowlarr] Failed to recheck indexer backoff (#{e.class})"
        RemoteResult::Failed.new(e)
      end

      private

      def configured_tag_ids_for_names(tag_names)
        return [] if tag_names.empty?

        response = request(idempotent: true) { connection.get("api/v1/tag") }
        handle_response(response) do |tags|
          tag_lookup = {}

          Array(tags).each do |tag|
            next unless tag.is_a?(Hash)

            label = tag["label"] || tag["name"] || tag["tag"]
            tag_id = tag["id"] || tag["tagId"]
            next if label.blank? || tag_id.blank?

            tag_lookup[label.to_s.strip.downcase] = tag_id.to_i
          end

          ids = tag_names.filter_map { |name| tag_lookup[name.to_s.downcase] }
          ids.empty? ? RemoteResult::Empty.new : RemoteResult::Ok.new(ids)
        end
      rescue IndexerClients::Base::Error => e
        Rails.logger.warn "[IndexerClients::Prowlarr] Failed to resolve tag names for filtering: #{e.message}"
        RemoteResult::Failed.new(e)
      end

      def tag_scope_ids(tags)
        case tags
        when RemoteResult::Failed
          raise tags.error
        when RemoteResult::Empty
          []
        else
          tags
        end
      end

      def normalized_indexer_tags(tags)
        tags.to_a.flat_map do |tag|
          case tag
          when Hash
            [ tag["id"], tag["label"], tag["name"] ]
          else
            tag
          end
        end.compact.map(&:to_s).map(&:downcase)
      end

      def connection_settings_key
        [ SettingsService.get(:prowlarr_url).to_s, SettingsService.get(:prowlarr_api_key).to_s ]
      end

      def build_connection
        Faraday.new(url: base_url) do |f|
          f.options.params_encoder = Faraday::FlatParamsEncoder
          f.request :url_encoded
          f.response :json, parser_options: { symbolize_names: false }
          f.headers["X-Api-Key"] = api_key
          f.options.timeout = 30
          f.options.open_timeout = 10
          ReachableNetHttp.install(f, base_url, open_timeout: f.options.open_timeout)
        end
      end

      # A probe must not replace the memoized client searches keep using.
      def probe_connection(url, api_key_override)
        if url.nil? && api_key_override.nil?
          ensure_configured!
          return connection
        end

        key = api_key_override.nil? ? api_key : api_key_override
        raise Base::NotConfiguredError, "#{display_name} is not configured" if url.blank? || key.blank?

        open_connection(normalize_base_url(url), key)
      end

      def open_connection(normalized_url, key)
        Faraday.new(url: normalized_url) do |f|
          f.options.params_encoder = Faraday::FlatParamsEncoder
          f.request :url_encoded
          f.response :json, parser_options: { symbolize_names: false }
          f.headers["X-Api-Key"] = key
          f.options.timeout = 30
          f.options.open_timeout = 10
          ReachableNetHttp.install(f, normalized_url, open_timeout: f.options.open_timeout)
        end
      end

      def base_url
        normalize_base_url(SettingsService.get(:prowlarr_url))
      end

      def api_key
        SettingsService.get(:prowlarr_api_key)
      end

      def handle_response(response)
        case response.status
        when 200
          yield response.body
        when 401, 403
          raise Base::AuthenticationError, "Invalid Prowlarr API key"
        when 404
          raise Base::Error, "Prowlarr endpoint not found"
        when 429
          raise Base::IndexerBackoffError, "Prowlarr rate-limited the request (HTTP 429)"
        else
          raise Base::Error, "Prowlarr API error: #{response.status}"
        end
      end

      def parse_result(item)
        Result.new(
          guid: item["guid"],
          title: item["title"],
          indexer: item["indexer"],
          indexer_id: item["indexerId"],
          size_bytes: item["size"],
          seeders: item["seeders"],
          leechers: item["leechers"],
          download_url: extract_download_url(item),
          magnet_url: extract_magnet_url(item),
          info_hash: release_info_hash(item),
          info_url: item["infoUrl"],
          published_at: published_at_for(item["publishDate"]),
          category_ids: extract_category_ids(item)
        )
      end

      def extract_seed_criteria(indexer)
        criteria = {}

        ratio = seed_limit(seed_field_value(indexer, "seedRatio"))
        criteria[:seed_ratio] = ratio if ratio

        time = seed_limit(seed_field_value(indexer, "seedTime"))
        criteria[:seed_time] = time.to_i if time

        criteria
      end

      def seed_field_value(indexer, field)
        field_name = "torrentBaseSettings.#{field}"
        fields = indexer["fields"]
        return unless fields.is_a?(Array)

        fields.find { |item| item.is_a?(Hash) && item["name"] == field_name }&.fetch("value", nil)
      end

      def seed_limit(value)
        number = Float(value, exception: false)
        number if number&.finite? && (number >= 0 || [ -1, -2 ].include?(number))
      end

      def extract_category_ids(item)
        Array(item["categories"]).filter_map do |category|
          value = category.is_a?(Hash) ? category["id"] || category["Id"] || category["ID"] : category
          Integer(value, exception: false)
        end.uniq
      end

      def extract_download_url(item)
        url = item["downloadUrl"]
        return nil if url.blank? || url.start_with?("magnet:")

        Rails.logger.debug "[IndexerClients::Prowlarr] Received download URL from indexer '#{item['indexer']}' (#{url.length} chars): #{UrlRedactor.redact(url).truncate(100)}"
        url
      end

      def release_info_hash(item)
        [ item["infoHash"], item["magnetUrl"], item["downloadUrl"] ].each do |raw|
          hash = MagnetLink.normalize_info_hash(raw)
          return hash if hash.is_a?(String)
        end

        nil
      end

      def extract_magnet_url(item)
        magnet = item["magnetUrl"]
        return magnet if magnet.present?

        url = item["downloadUrl"]
        url if url.present? && url.start_with?("magnet:")
      end

      def published_at_for(date_string)
        parsed = parse_date(date_string)
        return if RemoteResult.failed?(parsed)

        parsed
      end

      def parse_date(date_string)
        return nil if date_string.blank?

        Time.parse(date_string)
      rescue ArgumentError => error
        RemoteResult::Failed.new(error)
      end

      def execute_search(query, type:, categories:, limit:, indexer_ids:)
        params = { query: query, type: type, limit: limit }
        params[:categories] = Array(categories) if categories.present?
        params[:indexerIds] = indexer_ids if indexer_ids.present?

        response = request(idempotent: true) { connection.get("api/v1/search", params) }

        handle_response(response) { |data| Array(data) }
      end

      # A plan can name indexers Prowlarr will not search: it drops disabled
      # definitions and indexers it has temporarily blocked after repeated
      # failures from an explicit indexerIds selection, then fails the whole
      # search ("Search failed due to all selected indexers being unavailable",
      # HTTP 400) when nothing is left. That must not throw away what the other
      # plan already returned, so an error is only propagated when every plan
      # fails.
      def execute_book_search_plans(plans, categories:, limit:)
        items = []
        errors = []

        plans.each do |plan|
          items.concat(
            execute_search(plan[:query], type: "book", categories: categories, limit: limit, indexer_ids: plan[:indexer_ids])
          )
        rescue IndexerClients::Base::Error => e
          selection = plan[:indexer_ids] ? plan[:indexer_ids].join(", ") : "all indexers"
          Rails.logger.warn "[IndexerClients::Prowlarr] Book search plan failed (#{selection}): #{e.message}"
          errors << e
        end

        backoff_error = errors.find { |error| error.is_a?(IndexerClients::Base::IndexerBackoffError) }
        raise backoff_error if items.empty? && backoff_error
        raise errors.first if errors.any? && errors.size == plans.size

        items
      end

      # Prowlarr de-duplicates by GUID within a single search and keeps the copy
      # from the highest-priority indexer (DeDupeReleases orders by ascending
      # IndexerPriority). Splitting the search across plans moves that job here,
      # since the same release can legitimately come back from both plans.
      def deduplicate_by_guid(items, priorities)
        best = {}

        items.each do |item|
          # Nothing to de-duplicate a GUID-less result against; key it on
          # identity so it is kept rather than merged with another.
          key = item["guid"].presence || item.object_id
          incumbent = best[key]
          next if incumbent && indexer_priority(incumbent, priorities) <= indexer_priority(item, priorities)

          best[key] = item
        end

        best.values
      end

      def indexer_priorities(indexers)
        Array(indexers).each_with_object({}) do |indexer, priorities|
          next unless indexer.is_a?(Hash)

          id = indexer["id"]
          priority = Integer(indexer["priority"], exception: false)
          priorities[id] = priority if id.present? && priority
        end
      end

      def indexer_priority(item, priorities)
        priorities.fetch(item["indexerId"], DEFAULT_INDEXER_PRIORITY)
      end

      # Prowlarr does not degrade a book search gracefully: when the query
      # carries a {title:} or {author:} token that an indexer does not
      # advertise in its bookSearchParams, that indexer is skipped outright
      # ("Book search skipped due to unsupported capabilities used") and
      # contributes nothing, rather than being queried on the free text.
      # Most torrent trackers advertise `q` only, so a structured query
      # retrieves literally zero results there while looking healthy.
      #
      # Group the indexers we are about to search by what they can actually
      # accept and give each group the richest query it supports. A token is
      # only ever emitted when the indexer is known to support it; everything
      def book_search_plans(query, title:, author:, tags: indexer_filter_tags, indexers: scoped_indexers(tags: tags), backoffs: {})
        free_text_query = build_free_text_query(query, title: title, author: author)

        # Indexer list unavailable, or nothing matched the configured tags: keep
        # letting Prowlarr pick the indexers, with the query shape none of them
        # can reject.
        raise indexers.error if RemoteResult.failed?(indexers)

        return [ search_plan(free_text_query, nil) ] if indexers.blank?

        enabled = indexers.select { |indexer| indexer.is_a?(Hash) && indexer["enable"] != false }
        return [] if enabled.empty?

        available = enabled.select { |indexer| searchable?(indexer, backoffs: backoffs) }
        if available.empty?
          raise_if_all_enabled_backed_off!(enabled, backoffs: backoffs)

          return []
        end

        structured, free_text = available.partition do |indexer|
          supports_structured_book_search?(indexer, title: title, author: author)
        end

        plans = []
        plans << search_plan(build_query(query, title: title, author: author), indexer_ids(structured)) if structured.any?
        plans << search_plan(free_text_query, indexer_ids(free_text)) if free_text.any?

        # One plan covers every indexer Prowlarr would have searched anyway, so
        # drop the selection and leave the choice to Prowlarr exactly as before
        # this split existed. An indexer blocked since the list was read then
        # costs nothing. Only safe without a tag scope: with one, "every indexer
        # Prowlarr would search" is the whole enabled set, not the tagged subset.
        plans.first[:indexer_ids] = nil if plans.one? && tags.empty?

        plans
      end

      def raise_if_all_enabled_backed_off!(indexers, backoffs:)
        enabled = Array(indexers).select { |indexer| indexer.is_a?(Hash) && indexer["enable"] != false }
        return if enabled.empty?

        available = enabled.select { |indexer| searchable?(indexer, backoffs: backoffs) }
        return if available.any?

        backed_off = enabled.select { |indexer| indexer_disabled_till(indexer, backoffs: backoffs).present? }
        return if backed_off.empty?

        raise Base::IndexerBackoffError.new(
          backoff_summary_message(backed_off, total_enabled: enabled.size, backoffs: backoffs),
          backed_off_indexers: backed_off_indexer_names(backed_off),
          earliest_retry_at: earliest_backoff_retry_at(backed_off, backoffs: backoffs)
        )
      end

      # Prowlarr searches neither a disabled indexer nor one it has temporarily
      # blocked after repeated failures, and rejects a selection containing only
      # those, so they must not shape a plan.
      def searchable?(indexer, backoffs: {})
        return false unless indexer.is_a?(Hash)
        return false if indexer["enable"] == false

        backoff = backoffs[Integer(indexer["id"], exception: false)]
        return false if backoff.is_a?(Time) && backoff > Time.current

        disabled_till = indexer.dig("status", "disabledTill")
        return false if disabled_till.present? && Time.parse(disabled_till.to_s) > Time.current

        true
      rescue ArgumentError => error
        RemoteResult::Failed.new(error)
      end

      def active_indexer_backoffs
        statuses = fetch_indexer_statuses_safely
        return {} if RemoteResult.failed?(statuses)

        now = Time.current
        statuses.each_with_object({}) do |entry, backoffs|
          next unless entry.is_a?(Hash)

          indexer_id = Integer(entry["indexerId"], exception: false)
          next if indexer_id.blank?

          disabled_till = parse_future_time(entry["disabledTill"], now: now)
          next unless disabled_till

          existing = backoffs[indexer_id]
          backoffs[indexer_id] = [ existing, disabled_till ].compact.max
        end
      end

      def fetch_indexer_statuses_safely
        indexer_statuses
      rescue IndexerClients::Base::IndexerBackoffError
        raise
      rescue IndexerClients::Base::Error => e
        Rails.logger.warn "[IndexerClients::Prowlarr] Failed to fetch indexer status (#{e.class})"
        RemoteResult::Failed.new(e)
      end

      def indexer_disabled_till(indexer, backoffs: {})
        return nil unless indexer.is_a?(Hash)

        now = Time.current
        from_backoff = backoffs[Integer(indexer["id"], exception: false)]
        from_backoff = nil unless from_backoff.is_a?(Time) && from_backoff > now
        from_status = parse_future_time(indexer.dig("status", "disabledTill"), now: now)
        [ from_backoff, from_status ].compact.max
      end

      def parse_future_time(value, now: Time.current)
        return nil if value.blank?

        parsed = parse_date(value.to_s)
        return nil unless parsed.is_a?(Time)

        parsed > now ? parsed : nil
      end

      def filter_indexers_for_health(all_indexers)
        return all_indexers if SettingsService.get(:prowlarr_tags).to_s.strip.blank?

        tags = indexer_filter_tags
        return all_indexers if RemoteResult.failed?(tags) || tags.is_a?(RemoteResult::Empty)

        normalized_tags = tags.map(&:to_s).map(&:downcase)
        return all_indexers if normalized_tags.empty?

        all_indexers.select do |indexer|
          indexer.is_a?(Hash) && (normalized_indexer_tags(indexer["tags"]) & normalized_tags).any?
        end
      end

      def backed_off_indexer_names(backed_off)
        backed_off.filter_map { |indexer| indexer["name"].presence }.uniq
      end

      def earliest_backoff_retry_at(backed_off, backoffs:)
        backed_off.filter_map { |indexer| indexer_disabled_till(indexer, backoffs: backoffs) }.min
      end

      def backoff_summary_message(backed_off, total_enabled:, backoffs:)
        names = backed_off_indexer_names(backed_off)
        shown = names.first(3)
        extra = names.size - shown.size
        name_list = extra.positive? ? "#{shown.join(', ')} and #{extra} more" : shown.join(", ")
        earliest = earliest_backoff_retry_at(backed_off, backoffs: backoffs)
        until_part = earliest ? "until #{earliest.utc.strftime('%Y-%m-%d %H:%M UTC')}" : nil
        detail_parts = [ name_list.presence, until_part ].compact
        detail = detail_parts.any? ? " (#{detail_parts.join(' ')})" : ""
        if backed_off.size == total_enabled
          "All #{total_enabled} configured Prowlarr #{'indexer'.pluralize(total_enabled)} in backoff#{detail}".truncate(500)
        else
          "#{backed_off.size}/#{total_enabled} Prowlarr indexers in backoff#{detail}".truncate(500)
        end
      end

      def indexer_ids(indexers)
        indexers.filter_map { |indexer| indexer["id"] }.presence
      end

      def search_plan(query, indexer_ids)
        { query: query, indexer_ids: indexer_ids }
      end

      def supports_structured_book_search?(indexer, title:, author:)
        params = book_search_params(indexer)
        return false if params.nil?
        return false if sanitized_book_value(title).present? && !params.include?("title")
        return false if sanitized_book_value(author).present? && !params.include?("author")

        true
      end

      def book_search_params(indexer)
        return nil unless indexer.is_a?(Hash)

        capabilities = indexer["capabilities"]
        return nil unless capabilities.is_a?(Hash)

        params = capabilities["bookSearchParams"]
        return nil unless params.is_a?(Array)

        params.map { |param| param.to_s.downcase }
      end

      def search_type_for(title:, author:)
        sanitized_book_value(title).present? || sanitized_book_value(author).present? ? "book" : "search"
      end

      def build_query(query, title:, author:)
        return query if search_type_for(title: title, author: author) == "search"

        parts = []
        sanitized_title = sanitized_book_value(title)
        sanitized_author = sanitized_book_value(author)

        parts << "{title:#{sanitized_title}}" if sanitized_title.present?
        parts << "{author:#{sanitized_author}}" if sanitized_author.present?
        parts << query if query.present?
        parts.join(" ")
      end

      def build_free_text_query(query, title:, author:)
        [ sanitized_book_value(title), sanitized_book_value(author), query ]
          .compact_blank
          .join(" ")
          .squish
      end

      def sanitized_book_value(value)
        value.to_s.tr("{}", "  ").squish.presence
      end
    end
  end
end
