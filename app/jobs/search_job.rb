# frozen_string_literal: true

class SearchJob < ApplicationJob
  queue_as :default

  SearchAttempt = Data.define(:name, :query, :score_penalty)

  GENERIC_SEARCH_ATTEMPT_PENALTIES = {
    exact_title: 0,
    title_author: 5,
    short_title: 6,
    tail_title: 7,
    author_title: 8,
    normalized_title: 10,
    number_variant: 12
  }.freeze

  # How many below-threshold broad results to keep when a search would
  # otherwise come back empty, so users see low-confidence candidates
  # instead of no results at all.
  LOW_CONFIDENCE_FALLBACK_LIMIT = 5
  MAX_GENERIC_SEARCH_ATTEMPTS = 18
  MAX_BROAD_SEARCH_ATTEMPTS = 6

  ROMAN_NUMERALS = {
    "I" => "1",
    "II" => "2",
    "III" => "3",
    "IV" => "4",
    "V" => "5",
    "VI" => "6",
    "VII" => "7",
    "VIII" => "8",
    "IX" => "9",
    "X" => "10",
    "XI" => "11",
    "XII" => "12",
    "XIII" => "13",
    "XIV" => "14",
    "XV" => "15"
  }.freeze
  ARABIC_NUMERALS = ROMAN_NUMERALS.invert.freeze
  # Standalone "I" is almost always the pronoun ("I, Robot"), not a series number,
  # so it is excluded when generating roman -> arabic query variants.
  ROMAN_VARIANT_NUMERALS = ROMAN_NUMERALS.except("I").freeze

  def perform(request_id)
    suppress_database_debug_logging { perform_search(request_id) }
  end

  private

  def perform_search(request_id)
    request = Request.find_by(id: request_id)
    return unless request
    search_generation = claim_search!(request)
    return if RemoteResult.failed?(search_generation) || !search_generation

    Rails.logger.info "[SearchJob] Starting search for request ##{request.id}"

    indexer_available = IndexerClient.configured?
    anna_available = AnnaArchiveClient.configured? && (request.book.ebook? || request.book.audiobook?)
    zlibrary_available = ZLibraryClient.configured? && request.book.ebook?
    gutenberg_available = GutenbergClient.configured? && request.book.ebook?
    librivox_available = LibrivoxClient.configured? && request.book.audiobook?
    custom_providers = AcquisitionProvider.enabled.for_book_type(request.book.book_type).by_priority.to_a
    store_providers = StoreProviderRegistry.enabled_for(request.book.book_type)

    unless indexer_available || anna_available || zlibrary_available || gutenberg_available || librivox_available || custom_providers.any? || store_providers.any?
      Rails.logger.error "[SearchJob] No search sources configured"
      handle_no_search_sources(request, search_generation)
      return
    end

    all_results = []
    all_store_offers = []
    indexer_error = nil
    @source_failures = []
    @saw_successful_source = false

    if indexer_available
      indexer_results, indexer_error = search_indexer_safely(request)
      return unless heartbeat_search!(request, search_generation)

      all_results.concat(indexer_results)
      @saw_successful_source = true
      Rails.logger.info "[SearchJob] Found #{indexer_results.count} #{IndexerClient.display_name} results"
    end

    if anna_available
      anna_results = search_anna_archive(request, search_generation)
      return unless heartbeat_search!(request, search_generation)

      collect_source_results(all_results, anna_results, "Anna's Archive")
    end

    if zlibrary_available
      zlibrary_results = search_zlibrary(request, search_generation)
      return unless heartbeat_search!(request, search_generation)

      collect_source_results(all_results, zlibrary_results, "Z-Library")
    end

    if gutenberg_available
      gutenberg_results = search_gutenberg(request)
      return unless heartbeat_search!(request, search_generation)

      collect_source_results(all_results, gutenberg_results, "Project Gutenberg")
    end

    if librivox_available
      librivox_results = search_librivox(request)
      return unless heartbeat_search!(request, search_generation)

      collect_source_results(all_results, librivox_results, "LibriVox")
    end

    custom_providers.each do |provider|
      provider_results = search_custom_provider(request, provider)
      return unless heartbeat_search!(request, search_generation)

      collect_source_results(all_results, provider_results, "custom provider results from #{provider.name}")
    end

    store_providers.each do |provider|
      provider_offers = search_store_provider(request, provider)
      return unless heartbeat_search!(request, search_generation)

      collect_source_results(all_store_offers, provider_offers, "DRM-free store offers from #{provider.name}")
    end

    if !@saw_successful_source && @source_failures.any?
      fail_search_without_results(request, search_generation)
    else
      complete_search(
        request,
        search_generation,
        results: all_results,
        store_offers: all_store_offers,
        indexer_error: indexer_error,
        indexer_checked: indexer_available
      )
    end
  end

  def collect_source_results(bucket, results, label)
    if RemoteResult.failed?(results)
      @source_failures << results
      return
    end

    @saw_successful_source = true
    bucket.concat(results)
    Rails.logger.info "[SearchJob] Found #{results.count} #{label}"
  end

  def fail_search_without_results(request, search_generation)
    request.with_search_transition_lock do
      unless owns_search_attempt?(request, search_generation)
        log_stale_search(request)
        next false
      end

      if @anna_archive_bot_protection_error
        request.mark_for_attention!(@anna_archive_bot_protection_error)
      else
        request.mark_for_attention!("Search failed before any source returned results.")
      end
      clear_search_claim!(request)
      true
    end
  rescue ActiveRecord::RecordNotFound => error
    RemoteResult::Failed.new(error)
  end

  def claim_search!(request)
    claimed_at = Time.current
    generation = request.class.transaction do
      claimed = request.class
        .where(id: request.id, status: :pending)
        .where.not(book_id: nil)
        .update_all(
          status: Request.statuses.fetch("searching"),
          search_generation: Arel.sql("search_generation + 1"),
          search_claimed_at: claimed_at,
          attention_needed: false,
          issue_description: nil,
          next_retry_at: nil,
          updated_at: claimed_at
        )
      next unless claimed == 1

      request.reload.search_generation
    end
    request.broadcast_show_refresh_later if generation
    generation
  rescue ActiveRecord::RecordNotFound => error
    RemoteResult::Failed.new(error)
  end

  def handle_no_search_sources(request, search_generation)
    request.with_search_transition_lock do
      unless owns_search_attempt?(request, search_generation)
        log_stale_search(request)
        next false
      end

      save_store_offers(request, [])
      request.mark_for_attention!("No search sources configured. Please configure an indexer, Anna's Archive, Z-Library, Project Gutenberg, LibriVox, a DRM-free store, or a custom acquisition provider.")
      clear_search_claim!(request)
      true
    end
  rescue ActiveRecord::RecordNotFound => error
    RemoteResult::Failed.new(error)
  end

  def complete_search(request, search_generation, results:, store_offers:, indexer_error:, indexer_checked: false)
    request.with_search_transition_lock do
      unless owns_search_attempt?(request, search_generation)
        log_stale_search(request)
        next false
      end

      # A provider can be disabled or switch market while its network request
      # is in flight. Revalidate the captured results after acquiring the
      # request lock so that race cannot create an awaiting state whose offers
      # are already hidden by the current configuration.
      store_offers = currently_eligible_store_offers(request, store_offers)
      save_store_offers(request, store_offers)
      record_indexer_backoff_diagnostic(request, indexer_error, indexer_checked: indexer_checked)

      if results.any?
        save_results(request, results)
        Rails.logger.info "[SearchJob] Total #{results.count} results for request ##{request.id}"
        attempt_auto_select(request)
      elsif store_offers.any?
        Rails.logger.info "[SearchJob] Store offers found for request ##{request.id}; awaiting purchase or import"
        handle_store_offers(request, store_offers.count)
      else
        Rails.logger.info "[SearchJob] No results found for request ##{request.id}"
        handle_no_results(request, indexer_error)
      end

      clear_search_claim!(request)
      true
    end
  rescue ActiveRecord::RecordNotFound => error
    RemoteResult::Failed.new(error)
  end

  def owns_search_attempt?(request, search_generation)
    request.persisted? && request.searching? && request.search_generation == search_generation
  end

  # Each individual remote call is bounded well below the watchdog lease, but
  # a configured provider list can make the aggregate search longer. Renew the
  # exact generation's durable claim between calls. The compare-and-swap also
  # tells a superseded worker to stop before contacting another provider.
  def heartbeat_search!(request, search_generation)
    heartbeat_at = Time.current
    renewed = request.class
      .where(
        id: request.id,
        status: Request.statuses.fetch("searching"),
        search_generation: search_generation
      )
      .where.not(search_claimed_at: nil)
      .update_all(search_claimed_at: heartbeat_at)
    return true if renewed == 1

    log_stale_search(request)
    false
  end

  def clear_search_claim!(request)
    request.update_column(:search_claimed_at, nil)
  end

  def log_stale_search(request)
    Rails.logger.info "[SearchJob] Request ##{request.id} search ownership changed; discarding stale search results"
  end

  def search_indexer_safely(request)
    results = search_indexer(request)
    [ results, nil ]
  rescue IndexerClients::Base::AuthenticationError => e
    Rails.logger.error "[SearchJob] #{IndexerClient.display_name} authentication failed (#{e.class})"
    [ [], e ]
  rescue IndexerClients::Base::ConnectionError => e
    Rails.logger.error "[SearchJob] #{IndexerClient.display_name} connection error for request ##{request.id} (#{e.class})"
    [ [], e ]
  rescue IndexerClients::Base::Error => e
    Rails.logger.error "[SearchJob] #{IndexerClient.display_name} error for request ##{request.id} (#{e.class})"
    [ [], e ]
  end

  def record_indexer_backoff_diagnostic(request, indexer_error, indexer_checked:)
    if indexer_error.is_a?(IndexerClients::Base::IndexerBackoffError)
      RequestEvent.record_latest!(
        request: request,
        event_type: "indexer_backoff",
        source: IndexerClient.provider,
        level: :warn,
        message: indexer_error.message,
        details: {
          backed_off_indexers: indexer_error.backed_off_indexers.presence,
          earliest_retry_at: indexer_error.earliest_retry_at&.utc&.iso8601
        }
      )
    elsif indexer_checked
      RequestEvent.clear_latest!(
        request: request,
        event_type: "indexer_backoff",
        source: IndexerClient.provider
      )
    end
  end

  def handle_no_results(request, indexer_error)
    if @anna_archive_bot_protection_error
      if indexer_error.is_a?(IndexerClients::Base::IndexerBackoffError)
        request.defer_for_indexer_backoff!(
          @anna_archive_bot_protection_error,
          retry_at: indexer_error.earliest_retry_at
        )
      else
        request.mark_for_attention!(@anna_archive_bot_protection_error)
      end
    elsif indexer_error.is_a?(IndexerClients::Base::AuthenticationError)
      request.mark_for_attention!("#{IndexerClient.display_name} authentication failed. Please check your API key.")
    elsif indexer_error.is_a?(IndexerClients::Base::IndexerBackoffError)
      request.defer_for_indexer_backoff!(
        indexer_error.message,
        retry_at: indexer_error.earliest_retry_at
      )
    else
      request.schedule_retry!
    end
  end

  def handle_store_offers(request, count)
    request.update!(
      status: :awaiting_purchase,
      attention_needed: false,
      issue_description: nil,
      next_retry_at: nil
    )
    RequestEvent.record_latest!(
      request: request,
      event_type: "store_offers_found",
      source: "store_provider",
      message: "#{count} DRM-free store #{'offer'.pluralize(count)} found",
      details: { offer_count: count }
    )
  end

  def search_indexer(request)
    if IndexerClient.provider == SearchResult::SOURCE_PROWLARR
      tagged_results = search_prowlarr(request)
    else
      tagged_results = search_generic_indexer(request)
    end

    tagged_results.map do |tagged|
      tagged.merge(source: IndexerClient.provider)
    end
  end

  def search_prowlarr(request)
    book = request.book
    query = indexer_language_hint(request)
    categories = primary_indexer_categories(request)
    issue_queries = comic_issue_search_queries(book)
    structured_title = issue_queries.second || search_title(book)
    structured_author = issue_queries.any? ? nil : book.author

    Rails.logger.debug "[SearchJob] Searching #{IndexerClient.display_name} for request ##{request.id} (type: #{book.book_type})"

    structured_results = tag_indexer_results(
      IndexerClient.search(
        query,
        book_type: book.book_type,
        categories: categories,
        title: structured_title,
        author: structured_author
      ),
      attempt: SearchAttempt.new(name: :structured_book, query: query, score_penalty: 0)
    )

    results = structured_results
    generic_attempts = generic_indexer_attempts(request)
    tail_pending = generic_attempts.any? { |attempt| attempt.name == :tail_title }

    if structured_results.empty?
      Rails.logger.info "[SearchJob] #{IndexerClient.display_name} book search returned no results for request ##{request.id}; retrying with a generic query"
      results = merge_indexer_results(results, search_generic_indexer_attempts(request, categories: categories, starting_results: results, attempts: generic_attempts))
    elsif book.ebook?
      Rails.logger.info "[SearchJob] #{IndexerClient.display_name} ebook search found #{structured_results.count} structured results for request ##{request.id}; supplementing with a generic query"
      results = merge_indexer_results(results, search_generic_indexer_attempts(request, categories: categories, starting_results: results, attempts: generic_attempts))
    elsif !strong_indexer_match?(results, request, require_complete_title: tail_pending)
      Rails.logger.info "[SearchJob] #{IndexerClient.display_name} book search found no strong match for request ##{request.id}; supplementing with a generic query"
      results = merge_indexer_results(results, search_generic_indexer_attempts(request, categories: categories, starting_results: results, attempts: generic_attempts))
    end

    finalized = finalize_indexer_results(request, results)
    IndexerClients::Prowlarr.check_all_indexers_backed_off! if finalized.empty?
    finalized
  rescue IndexerClients::Base::AuthenticationError, IndexerClients::Base::IndexerBackoffError
    raise
  rescue IndexerClients::Base::Error
    IndexerClients::Prowlarr.check_all_indexers_backed_off!
    raise
  end

  def search_generic_indexer(request)
    book = request.book
    categories = primary_indexer_categories(request)
    Rails.logger.debug "[SearchJob] Searching #{IndexerClient.display_name} for request ##{request.id} (type: #{book.book_type})"

    results = search_generic_indexer_attempts(request, categories: categories)
    finalize_indexer_results(request, results)
  end

  def generic_indexer_query(request)
    [ search_title(request.book), indexer_language_hint(request) ].reject(&:blank?).join(" ")
  end

  def indexer_language_hint(request)
    return nil unless should_add_language_to_search?(request)

    language_search_term(request)
  end

  # Prefer the localized component for providers that accept only one title.
  # Generic indexer attempts retain every alias as a fallback.
  def search_title(book)
    search_titles(book).first.to_s
  end

  def search_titles(book)
    SearchTitleVariantService.call(book.title)
  end

  def search_anna_archive(request, search_generation)
    book = request.book
    language = request.effective_language
    Rails.logger.debug "[SearchJob] Searching Anna's Archive for request ##{request.id}"

    results = first_title_variant_results(book) do |title|
      query_parts = [ title ]
      query_parts << book.author if book.author.present?
      query_parts << "audiobook" if book.audiobook?
      AnnaArchiveClient.search(
        query_parts.join(" "),
        file_types: book.audiobook? ? AnnaArchiveClient::AUDIOBOOK_FILE_TYPES : AnnaArchiveClient::EBOOK_FILE_TYPES,
        content_types: book.audiobook? ? [] : AnnaArchiveClient::BOOK_CONTENT_TYPES,
        language: language,
        after_attempt: -> { heartbeat_search!(request, search_generation) }
      )
    end

    results.map do |r|
      { result: r, source: SearchResult::SOURCE_ANNA_ARCHIVE }
    end
  rescue AnnaArchiveClient::BotProtectionError => e
    Rails.logger.warn "[SearchJob] Anna's Archive bot protection for request ##{request.id} (#{e.class})"
    # Store the error message to show user if no other results
    @anna_archive_bot_protection_error = e.message
    RemoteResult::Failed.new(e)
  rescue AnnaArchiveClient::SearchCancelled => error
    RemoteResult::Failed.new(error)
  rescue AnnaArchiveClient::Error => e
    Rails.logger.warn "[SearchJob] Anna's Archive search failed for request ##{request.id} (#{e.class})"
    RemoteResult::Failed.new(e)
  end

  def search_zlibrary(request, search_generation)
    book = request.book
    language = zlibrary_language_filter(request)
    Rails.logger.debug "[SearchJob] Searching Z-Library for request ##{request.id}"

    first_title_variant_results(book) do |title|
      ZLibraryClient.search(
        [ title, book.author ].compact.join(" "),
        language: language,
        after_attempt: -> { heartbeat_search!(request, search_generation) }
      )
    end.map do |result|
      { result: result, source: SearchResult::SOURCE_ZLIBRARY }
    end
  rescue ZLibraryClient::SearchCancelled => error
    RemoteResult::Failed.new(error)
  rescue ZLibraryClient::Error => e
    Rails.logger.warn "[SearchJob] Z-Library search failed for request ##{request.id} (#{e.class})"
    RemoteResult::Failed.new(e)
  end

  def search_librivox(request)
    book = request.book
    language = request.effective_language
    Rails.logger.debug "[SearchJob] Searching LibriVox for request ##{request.id}"

    first_title_variant_results(book) do |title|
      LibrivoxClient.search(title: title, author: book.author, language: language)
    end.map do |result|
      { result: result, source: SearchResult::SOURCE_LIBRIVOX }
    end
  rescue LibrivoxClient::Error => e
    Rails.logger.warn "[SearchJob] LibriVox search failed for request ##{request.id} (#{e.class})"
    RemoteResult::Failed.new(e)
  end

  def search_gutenberg(request)
    book = request.book
    language = request.effective_language
    Rails.logger.debug "[SearchJob] Searching Project Gutenberg for request ##{request.id}"

    first_title_variant_results(book) do |title|
      GutenbergClient.search(title: title, author: book.author, language: language)
    end.map do |result|
      { result: result, source: SearchResult::SOURCE_GUTENBERG }
    end
  rescue GutenbergClient::Error => e
    Rails.logger.warn "[SearchJob] Project Gutenberg search failed for request ##{request.id} (#{e.class})"
    RemoteResult::Failed.new(e)
  end

  def search_custom_provider(request, provider)
    provider.client.search(request).select(&:downloadable?).map do |result|
      { result: result, source: SearchResult::SOURCE_CUSTOM, provider: provider }
    end
  rescue CustomAcquisitionProviderClient::Error => e
    Rails.logger.warn "[SearchJob] Custom provider #{provider.name} search failed for request ##{request.id} (#{e.class})"
    RemoteResult::Failed.new(e)
  end

  def search_store_provider(request, provider)
    book = request.book
    first_title_variant_results(book) do |title|
      provider.client.search(
        title: title,
        author: book.author,
        isbn: book.isbn,
        language: request.effective_language
      )
    end.map do |result|
      { result: result, provider: provider }
    end
  rescue StoreProviderError => e
    Rails.logger.warn "[SearchJob] Store provider #{provider.name} search failed for request ##{request.id} (#{e.class})"
    RemoteResult::Failed.new(e)
  end

  def currently_eligible_store_offers(request, tagged_offers)
    current_providers = StoreProviderRegistry.enabled_for(request.book.book_type).index_by(&:key)

    tagged_offers.select do |tagged|
      current_provider = current_providers[tagged[:provider].key]
      next false unless current_provider
      next false unless StoreOffer.fresh_quote?(tagged[:result].quoted_at)

      current_market = current_provider.market
      current_market.blank? || tagged[:result].market.to_s.strip.upcase == current_market
    end
  end

  def save_store_offers(request, tagged_offers)
    request.store_offers.delete_all
    if tagged_offers.empty?
      RequestEvent.clear_latest!(
        request: request,
        event_type: "store_offers_found",
        source: "store_provider"
      )
      return
    end

    tagged_offers.each do |tagged|
      result = tagged[:result]
      provider = tagged[:provider]

      request.store_offers.create!(
        provider: provider.key,
        external_id: result.id,
        title: result.title,
        author: result.author,
        isbns: result.isbns,
        language: result.language,
        formats: result.formats,
        market: result.market,
        drm_free: true,
        drm_type: result.drm_type,
        price_amount: result.price_amount,
        price_currency: result.price_currency,
        localized_price: result.localized_price,
        storefront_url: result.storefront_url,
        checkout_url: result.checkout_url,
        cover_url: result.cover_url,
        quoted_at: result.quoted_at
      )
    end
  end

  def save_results(request, tagged_results)
    blocklisted_by_guid = request.search_results
      .where.not(source: SearchResult::MANUAL_SOURCES)
      .blocklisted
      .pluck(:guid, :blocklisted_at, :blocklist_reason)
      .to_h { |guid, blocklisted_at, blocklist_reason| [ guid, { blocklisted_at: blocklisted_at, blocklist_reason: blocklist_reason } ] }

    active_download_result_ids = request.downloads
      .where(status: [ :queued, :downloading, :paused ])
      .where.not(search_result_id: nil)
      .distinct
      .pluck(:search_result_id)

    request.search_results
      .where.not(source: SearchResult::MANUAL_SOURCES)
      .where.not(id: active_download_result_ids)
      .not_blocklisted
      .destroy_all

    tagged_results.each do |tagged|
      result = tagged[:result]
      source = tagged[:source]

      search_result = case source
      when SearchResult::SOURCE_ANNA_ARCHIVE
        save_anna_archive_result(request, result)
      when SearchResult::SOURCE_ZLIBRARY
        save_zlibrary_result(request, result)
      when SearchResult::SOURCE_GUTENBERG
        save_gutenberg_result(request, result)
      when SearchResult::SOURCE_LIBRIVOX
        save_librivox_result(request, result)
      when SearchResult::SOURCE_CUSTOM
        save_custom_provider_result(request, result, tagged[:provider])
      else
        save_indexer_result(request, result, source)
      end

      if search_result
        if (blocklist_attrs = blocklisted_by_guid[search_result.guid])
          search_result.update!(blocklist_attrs.merge(status: :rejected))
        end
        search_result.calculate_score!
        apply_search_attempt_penalty!(search_result, tagged)
      end
    end
  end

  def save_indexer_result(request, result, source)
    search_result = request.search_results.find_or_initialize_by(guid: result.guid)
    search_result.assign_attributes(
      title: result.title,
      indexer: result.indexer,
      indexer_id: result.try(:indexer_id),
      size_bytes: result.size_bytes,
      seeders: result.seeders,
      leechers: result.leechers,
      info_url: result.info_url,
      published_at: result.published_at,
      source: source
    )
    if search_result.blocklisted?
      refresh_blocklisted_indexer_link(search_result, result)
    else
      search_result.assign_attributes(
        download_url: result.download_url,
        magnet_url: result.magnet_url,
        info_hash: result.info_hash.presence || search_result.info_hash
      )
    end
    search_result.status = :pending unless search_result.blocklisted? || search_result.selected?
    search_result.save!
    search_result
  end

  def refresh_blocklisted_indexer_link(search_result, result)
    link = result.download_link.to_s
    magnet_hash = MagnetLink.info_hash(link) if link.start_with?("magnet:")

    if magnet_hash && magnet_hash == search_result.torrent_info_hash
      search_result.assign_attributes(download_url: result.download_url, magnet_url: result.magnet_url)
    elsif result.download_url.present? &&
        [ result.download_url, search_result.download_link ].none? { |url| url.to_s.start_with?("magnet:") }
      search_result.download_url = result.download_url
    end
  end

  def save_anna_archive_result(request, result)
    size_bytes = parse_size_to_bytes(result.file_size)

    # Use find_or_create_by to handle duplicate MD5s in Anna's Archive results
    request.search_results.find_or_create_by!(guid: result.md5) do |sr|
      sr.title = build_direct_source_title(result, audiobook: request.book.audiobook?)
      sr.indexer = "Anna's Archive"
      sr.size_bytes = size_bytes
      sr.seeders = nil  # N/A for Anna's Archive
      sr.leechers = nil
      sr.download_url = nil  # Will be fetched via API when downloading
      sr.magnet_url = nil
      sr.info_url = AnnaArchiveClient.info_url(result.md5)
      sr.published_at = nil
      sr.source = SearchResult::SOURCE_ANNA_ARCHIVE
      sr.detected_language = result.language
    end
  end

  def save_zlibrary_result(request, result)
    request.search_results.find_or_create_by!(guid: "#{result.id}:#{result.hash}") do |sr|
      sr.title = build_direct_source_title(result)
      sr.indexer = "Z-Library"
      sr.size_bytes = result.file_size
      sr.seeders = nil
      sr.leechers = nil
      sr.download_url = nil
      sr.magnet_url = nil
      sr.info_url = nil
      sr.published_at = nil
      sr.source = SearchResult::SOURCE_ZLIBRARY
      sr.detected_language = result.language
    end
  end

  def save_librivox_result(request, result)
    request.search_results.find_or_create_by!(guid: "librivox:#{result.id}") do |sr|
      sr.title = build_librivox_title(result)
      sr.indexer = "LibriVox"
      sr.size_bytes = nil
      sr.seeders = nil
      sr.leechers = nil
      sr.download_url = result.download_url
      sr.magnet_url = nil
      sr.info_url = result.info_url
      sr.published_at = nil
      sr.source = SearchResult::SOURCE_LIBRIVOX
      sr.detected_language = result.language
    end
  end

  def save_gutenberg_result(request, result)
    request.search_results.find_or_create_by!(guid: "gutenberg:#{result.id}") do |sr|
      sr.title = build_direct_source_title(result)
      sr.indexer = "Project Gutenberg"
      sr.size_bytes = nil
      sr.seeders = nil
      sr.leechers = nil
      sr.download_url = result.download_url
      sr.magnet_url = nil
      sr.info_url = result.info_url
      sr.published_at = nil
      sr.source = SearchResult::SOURCE_GUTENBERG
      sr.detected_language = result.language
    end
  end

  def save_custom_provider_result(request, result, provider)
    request.search_results.find_or_create_by!(
      acquisition_provider: provider,
      provider_result_id: result.provider_result_id
    ) do |sr|
      sr.guid = "custom:#{provider.id}:#{result.provider_result_id}"
      sr.title = build_custom_provider_title(result)
      sr.indexer = provider.name
      sr.size_bytes = result.size_bytes
      sr.seeders = nil
      sr.leechers = nil
      sr.download_url = result.download_url
      sr.magnet_url = result.magnet_url
      sr.info_url = result.info_url
      sr.published_at = result.published_at
      sr.source = SearchResult::SOURCE_CUSTOM
      sr.detected_language = result.language
      sr.provider_payload = result.payload
    end
  end

  def build_custom_provider_title(result)
    parts = []
    parts << result.title if result.title.present?
    parts << "- #{result.author}" if result.author.present?
    parts << "[#{result.file_type.to_s.upcase}]" if result.file_type.present?
    parts << "[#{result.language}]" if result.language.present?
    parts.join(" ")
  end

  def build_librivox_title(result)
    parts = []
    parts << result.title if result.title.present?
    parts << "- #{result.author}" if result.author.present?
    parts << "[AUDIOBOOK ZIP]"
    parts << "[#{result.language_display_name}]" if result.respond_to?(:language_display_name) && result.language_display_name.present?
    parts << "(#{result.year})" if result.year.present?
    parts.join(" ")
  end

  def build_direct_source_title(result, audiobook: false)
    parts = []
    parts << result.title if result.title.present?
    parts << "- #{result.author}" if result.author.present?
    if audiobook && result.file_type == "zip"
      parts << "[AUDIOBOOK ZIP]"
    elsif result.file_type.present?
      parts << "[#{result.file_type.upcase}]"
    end
    parts << "[#{result.language_display_name}]" if result.respond_to?(:language_display_name) && result.language_display_name.present?
    parts << "(#{result.year})" if result.year.present?
    parts.join(" ")
  end

  def parse_size_to_bytes(size_string)
    return nil if size_string.blank?

    match = size_string.match(/(\d+(?:\.\d+)?)\s*(KB|MB|GB)/i)
    return nil unless match

    value = match[1].to_f
    unit = match[2].upcase

    case unit
    when "KB" then (value * 1024).to_i
    when "MB" then (value * 1024 * 1024).to_i
    when "GB" then (value * 1024 * 1024 * 1024).to_i
    else nil
    end
  end

  def zlibrary_language_filter(request)
    info = ReleaseParserService.language_info(request.effective_language)
    info&.dig(:name)&.downcase
  end

  def attempt_auto_select(request)
    unless SettingsService.get(:auto_select_enabled, default: false)
      # Auto-select disabled, flag for manual selection
      request.mark_for_attention!("Search results found. Please review and select a result to download.")
      Rails.logger.info "[SearchJob] Auto-select disabled, flagged for manual selection for request ##{request.id}"
      return
    end

    result = AutoSelectService.call(
      request,
      replace_library_file: request.library_replacement_consent?
    )

    if result.success?
      Rails.logger.info "[SearchJob] Auto-selected result for request ##{request.id}"
    else
      # Auto-select failed to find a suitable result, flag for manual selection
      request.mark_for_attention!("Search results found but none matched auto-select criteria. Please review and select a result manually.")
      Rails.logger.info "[SearchJob] Auto-select failed, flagged for manual selection for request ##{request.id}"
    end
  end

  def should_add_language_to_search?(request)
    language = request.effective_language
    return false if language.blank? || language == "en"

    # Only add if we have a known language flag
    info = ReleaseParserService.language_info(language)
    info.present?
  end

  # Prefer the short tokens commonly used in release names (for example DE,
  # FR, and ES) over English display names such as "German" or "French".
  def language_search_term(request)
    language = request.effective_language
    info = ReleaseParserService.language_info(language)
    info[:flag]
  end

  def merge_indexer_results(*result_groups)
    seen = {}

    result_groups.flatten.compact.each_with_object([]) do |tagged_result, merged|
      result = indexer_result_from(tagged_result)
      key = result.guid.presence || [ result.indexer, result.title, result.download_link ].join("|")
      next if seen[key]

      seen[key] = true
      merged << normalize_tagged_indexer_result(tagged_result)
    end
  end

  def finalize_indexer_results(request, results)
    if SettingsService.unrestricted_indexer_search_scope?
      filtered = filter_broad_results(results, request)
      results = filtered.any? ? filtered : low_confidence_fallback_results(results, request)
    end
    supplement_with_broad_search(request, results)
  end

  def supplement_with_broad_search(request, results)
    return results unless SettingsService.broad_indexer_search_scope?

    attempts = broad_generic_indexer_attempts(request)
    return results if attempts.empty?

    Rails.logger.info "[SearchJob] Supplementing #{IndexerClient.display_name} search for request ##{request.id} without category restrictions"

    broad_results = search_generic_indexer_attempts(request, categories: [], starting_results: results, attempts: attempts)
    merged = merge_indexer_results(results, filter_broad_results(broad_results, request))
    return merged if merged.any?

    low_confidence_fallback_results(broad_results, request)
  rescue IndexerClients::Base::IndexerBackoffError
    raise if results.empty?

    Rails.logger.warn "[SearchJob] #{IndexerClient.display_name} broad search hit backoff for request ##{request.id}"
    results
  rescue IndexerClients::Base::Error => e
    Rails.logger.warn "[SearchJob] #{IndexerClient.display_name} broad search failed for request ##{request.id} (#{e.class})"
    results
  end

  def primary_indexer_categories(request)
    SettingsService.indexer_category_ids_for(request.book.book_type)
  end

  def strong_indexer_match?(results, request, require_complete_title: false)
    threshold = SettingsService.get(:min_match_confidence)
    auto_select_enabled = SettingsService.get(:auto_select_enabled)

    Array(results).any? do |tagged_result|
      result = indexer_result_from(tagged_result)
      next false if ReleaseParserService.video_release?(result.title)
      next false if SettingsService.unrestricted_indexer_search_scope? &&
        !compatible_result_categories?(result, request.book.book_type)

      score = ReleaseScorer.score(search_result_for_scoring(result), request)
      tail_result = tagged_result.is_a?(Hash) && tagged_result[:search_attempt] == "tail_title"
      # Generic subtitles ("A Novel") can find another book by the same
      # author. Keep those candidates, but do not let them stop later queries.
      next false if (require_complete_title || tail_result) && score.breakdown[:title] != 100
      next false if auto_select_enabled && score.breakdown[:auto_select_allowed] == false

      penalized_indexer_score(tagged_result, request, raw_score: score) >= threshold
    end
  end

  def penalized_indexer_score(tagged_result, request, raw_score: nil)
    result = indexer_result_from(tagged_result)
    score = (raw_score || ReleaseScorer.score(search_result_for_scoring(result), request)).total
    penalty = tagged_result.is_a?(Hash) ? tagged_result[:score_penalty].to_i : 0
    [ score - penalty, 0 ].max
  end

  def search_result_for_scoring(result)
    SearchResult.new(
      title: result.title,
      seeders: result.seeders,
      download_url: result.download_url,
      magnet_url: result.magnet_url,
      size_bytes: result.size_bytes
    )
  end

  def filter_broad_results(results, request)
    threshold = SettingsService.get(:min_match_confidence)

    Array(results).select do |tagged_result|
      broad_result_candidate?(tagged_result, request) &&
        retention_indexer_score(tagged_result, request) >= threshold
    end
  end

  # The size penalty still lowers the stored score used for rank, display,
  # and auto-select. Retention uses the score from before that penalty so an
  # oversized match stays visible for manual review.
  def retention_indexer_score(tagged_result, request)
    result = indexer_result_from(tagged_result)
    score = ReleaseScorer.score(search_result_for_scoring(result), request)
    penalty = tagged_result.is_a?(Hash) ? tagged_result[:score_penalty].to_i : 0
    [ score.total_before_file_size - penalty, 0 ].max
  end

  # Baseline sanity check for results found without category restrictions:
  # category tags (when present) must be compatible with the book type, and
  # the release name must not look like video content.
  def broad_result_candidate?(tagged_result, request)
    result = indexer_result_from(tagged_result)
    compatible_result_categories?(result, request.book.book_type) &&
      !ReleaseParserService.video_release?(result.title)
  end

  # When every result was filtered out, an empty list hides that the broad
  # search did retrieve plausible candidates. Keep the best few below the
  # confidence threshold — clearly penalized and ranked last — so users can
  # judge them instead of resorting to manual searches.
  def low_confidence_fallback_results(results, request)
    candidates = Array(results).select { |tagged_result| broad_result_candidate?(tagged_result, request) }
    return [] if candidates.empty?

    kept = candidates
      .sort_by { |tagged_result| -penalized_indexer_score(tagged_result, request) }
      .first(LOW_CONFIDENCE_FALLBACK_LIMIT)
    Rails.logger.info "[SearchJob] No results met the confidence threshold for request ##{request.id}; keeping #{kept.count} low-confidence candidates"
    kept
  end

  def compatible_result_categories?(result, book_type)
    category_ids = Array(result.category_ids).map(&:to_i)
    standard_category_ids = category_ids.select { |id| id.between?(1000, 7999) }
    return true if standard_category_ids.empty?

    case book_type&.to_sym
    when :audiobook
      standard_category_ids.any? { |id| id.between?(3000, 3999) }
    when :ebook
      standard_category_ids.any? { |id| id.between?(7000, 7999) }
    when :comicbook
      standard_category_ids.any? { |id| id.between?(7030, 7039) }
    else
      true
    end
  end

  def search_generic_indexer_attempts(request, categories:, starting_results: [], attempts: nil)
    attempts ||= generic_indexer_attempts(request)
    results = []
    last_error = nil
    tail_pending = attempts.any? { |attempt| attempt.name == :tail_title }

    attempts.each do |attempt|
      Rails.logger.debug "[SearchJob] Searching #{IndexerClient.display_name} for request ##{request.id} (attempt: #{attempt.name})"

      begin
        attempt_results = tag_indexer_results(
          IndexerClient.search(attempt.query, book_type: request.book.book_type, categories: categories),
          attempt: attempt
        )
        results = merge_indexer_results(results, attempt_results)
      rescue IndexerClients::Base::AuthenticationError, IndexerClients::Base::IndexerBackoffError
        # Every remaining attempt would fail the same way; let the caller surface it.
        break if retained_generic_attempt_candidates?(starting_results, results, request, categories: categories)

        raise
      rescue IndexerClients::Base::Error => e
        Rails.logger.warn "[SearchJob] #{IndexerClient.display_name} generic attempt failed for request ##{request.id} (attempt: #{attempt.name}, error: #{e.class})"
        last_error = e
      end

      tail_pending = false if attempt.name == :tail_title
      break if strong_indexer_match?(merge_indexer_results(starting_results, results), request, require_complete_title: tail_pending)
    end

    # If nothing was found anywhere and at least one attempt errored, propagate
    # so the caller treats this as an indexer failure rather than an empty search.
    raise last_error if last_error && results.empty? && Array(starting_results).empty?

    results
  end

  def retained_generic_attempt_candidates?(starting_results, results, request, categories:)
    if SettingsService.unrestricted_indexer_search_scope?
      retained_indexer_candidates?(merge_indexer_results(starting_results, results), request)
    elsif categories.empty?
      Array(starting_results).any? || retained_indexer_candidates?(results, request, broad_filtered: true)
    else
      Array(starting_results).any? || results.any?
    end
  end

  def retained_indexer_candidates?(results, request, broad_filtered: false)
    return false if results.empty?
    return true unless broad_filtered || SettingsService.unrestricted_indexer_search_scope?

    results.any? { |tagged_result| broad_result_candidate?(tagged_result, request) }
  end

  def generic_indexer_attempts(request)
    book = request.book
    language_hint = indexer_language_hint(request)
    issue_queries = comic_issue_search_queries(book)
    if issue_queries.any?
      attempts = issue_queries.map do |query|
        build_search_attempt(:comic_issue, [ query, language_hint ])
      end
      if language_hint.present?
        attempts.concat(issue_queries.map { |query| build_search_attempt(:comic_issue, [ query ]) })
      end
      return deduplicate_search_attempts(attempts)
    end

    titles = search_titles(book)
    preferred_title = titles.first
    attempts = titles.flat_map do |title|
      [
        build_search_attempt(:exact_title, [ title, language_hint ]),
        build_search_attempt(:title_author, [ title, book.author, language_hint ])
      ]
    end

    # Untagged releases are common, so try every exact alias without the
    # language hint before broadening or rewriting any one title.
    if language_hint.present?
      titles.each do |title|
        attempts << build_search_attempt(:exact_title, [ title ])
        attempts << build_search_attempt(:title_author, [ title, book.author ])
      end
    end

    if preferred_title.present?
      short_title = short_search_title(preferred_title)
      if short_title.present?
        attempts << build_search_attempt(:short_title, [ short_title, book.author, language_hint ])
      end

      tail_title = tail_search_title(preferred_title)
      if tail_title.present? && !tail_title.casecmp?(book.author.to_s.squish)
        attempts << build_search_attempt(:tail_title, [ tail_title, book.author, language_hint ])
      end

      attempts << build_search_attempt(:author_title, [ book.author, preferred_title, language_hint ])
      normalized_search_queries(preferred_title).each do |normalized|
        next if normalized.blank?

        attempts << build_search_attempt(:normalized_title, [ normalized, language_hint ])
      end

      numeric_title_variants(preferred_title).each do |title_variant|
        attempts << build_search_attempt(:number_variant, [ title_variant, language_hint ])
        if book.author.present?
          attempts << build_search_attempt(:number_variant, [ title_variant, book.author, language_hint ])
        end
      end
    end

    deduplicate_search_attempts(attempts).first(MAX_GENERIC_SEARCH_ATTEMPTS)
  end

  def broad_generic_indexer_attempts(request)
    book = request.book
    language_hint = indexer_language_hint(request)
    issue_queries = comic_issue_search_queries(book)
    if issue_queries.any?
      attempts = issue_queries.flat_map do |query|
        values = [ build_search_attempt(:comic_issue, [ query, language_hint ]) ]
        values << build_search_attempt(:comic_issue, [ query ]) if language_hint.present?
        values
      end
      return deduplicate_search_attempts(attempts).first(MAX_BROAD_SEARCH_ATTEMPTS)
    end

    titles = search_titles(book)
    attempts = []

    # Category-free search is the last recall fallback. Interleave tagged and
    # untagged exact aliases before applying the small cap so an untagged
    # original-language release is never crowded out by expanded queries.
    titles.each do |title|
      attempts << build_search_attempt(:exact_title, [ title, language_hint ])
      attempts << build_search_attempt(:exact_title, [ title ]) if language_hint.present?
    end
    titles.each do |title|
      attempts << build_search_attempt(:title_author, [ title, book.author, language_hint ])
      if language_hint.present?
        attempts << build_search_attempt(:title_author, [ title, book.author ])
      end
    end

    deduplicate_search_attempts(attempts).first(MAX_BROAD_SEARCH_ATTEMPTS)
  end

  def first_title_variant_results(book)
    search_titles(book).each do |title|
      results = Array(yield(title))
      return results if results.any?
    end

    []
  end

  def comic_issue_search_queries(book)
    issue_number = book.issue_number_for_matching.to_s.delete_prefix("#").squish
    series = book.series.to_s.squish
    return [] if issue_number.blank? || series.blank?

    numeric_match = issue_number.match(/\A0*(\d+)((?:\.\d+)?[a-z]?)\z/i)
    display_number = if numeric_match
      "#{numeric_match[1].to_i}#{numeric_match[2]}"
    else
      issue_number
    end
    queries = [ "#{series} #{display_number}", "#{series} ##{display_number}" ]
    if numeric_match
      padded_number = "#{numeric_match[1].to_i.to_s.rjust(3, '0')}#{numeric_match[2]}"
      queries << "#{series} #{padded_number}"
    end
    queries.uniq
  end

  def suppress_database_debug_logging(&block)
    logger = ActiveRecord::Base.logger
    return yield unless logger&.respond_to?(:silence)

    logger.silence(Logger::INFO, &block)
  end

  def build_search_attempt(name, parts)
    query = parts.compact_blank.join(" ").squish
    SearchAttempt.new(
      name: name,
      query: query,
      score_penalty: GENERIC_SEARCH_ATTEMPT_PENALTIES.fetch(name, 0)
    )
  end

  def deduplicate_search_attempts(attempts)
    seen = {}
    attempts.select do |attempt|
      normalized_query = attempt.query.downcase
      next false if attempt.query.blank? || seen[normalized_query]

      seen[normalized_query] = true
    end
  end

  # Book metadata often carries subtitles that release names omit
  # ("Mistborn: The Final Empire", "Project Hail Mary: A Novel").
  # Returns the title up to the first subtitle separator, or nil when the
  # title has no subtitle or the remainder is too short to search safely.
  def short_search_title(title)
    short = title.to_s.split(/\s*(?::|;|–|—|\s-\s)\s*/, 2).first.to_s.squish
    return nil if short.blank? || short.casecmp?(title.to_s.squish)
    return nil if short.length < 4

    short
  end

  # Collection and series prefixes are the inverse of a subtitle: the head is
  # the edition label and the tail is the title indexers actually carry
  # ("The Works of A. Conan Doyle: The hound of the Baskervilles").
  # Returns the text after the first subtitle separator, or nil when the
  # title has no suffix or the remainder is too short to search safely.
  def tail_search_title(title)
    tail = title.to_s.split(/\s*(?::|;|–|—|\s-\s)\s*/, 2).last.to_s.squish
    return nil if tail.blank? || tail.casecmp?(title.to_s.squish)
    return nil if tail.length < 4

    tail
  end

  def normalized_search_title(title)
    normalized_search_queries(title).last.to_s
  end

  # Punctuation-normalized words stay searchable when stripping a marker would
  # also delete an ordinary word ("Book I Wish" -> "1 Wish").
  def normalized_search_queries(title)
    prepared = title.to_s.gsub(/\([^)]*\)|\[[^\]]*\]/, " ")
    stripped = TitleKey.new(SequenceMarker.strip(prepared)).spaced
    words = TitleKey.new(prepared).spaced
    [ words, stripped ].compact_blank.uniq
  end

  def numeric_title_variants(title)
    values = Set.new
    text = title.to_s

    ROMAN_VARIANT_NUMERALS.each do |roman, number|
      values << text.gsub(/\b#{Regexp.escape(roman)}\b/i, number) if text.match?(/\b#{Regexp.escape(roman)}\b/i)
    end

    ARABIC_NUMERALS.each do |number, roman|
      values << text.gsub(/\b#{Regexp.escape(number)}\b/, roman) if text.match?(/\b#{Regexp.escape(number)}\b/)
    end

    values.delete(text)
    values.first(6)
  end

  def tag_indexer_results(results, attempt:)
    Array(results).map do |result|
      {
        result: result,
        score_penalty: attempt.score_penalty,
        search_attempt: attempt.name.to_s,
        search_query: attempt.query
      }
    end
  end

  def normalize_tagged_indexer_result(tagged_result)
    return tagged_result if tagged_result.is_a?(Hash) && tagged_result.key?(:result)

    {
      result: tagged_result,
      score_penalty: 0,
      search_attempt: "unknown",
      search_query: nil
    }
  end

  def indexer_result_from(tagged_result)
    tagged_result.is_a?(Hash) && tagged_result.key?(:result) ? tagged_result[:result] : tagged_result
  end

  def apply_search_attempt_penalty!(search_result, tagged)
    penalty = tagged[:score_penalty].to_i
    attempt = tagged[:search_attempt]
    query = tagged[:search_query]
    return if penalty <= 0 && attempt.blank? && query.blank?

    breakdown = search_result.score_breakdown || {}
    breakdown["search_attempt"] = attempt
    breakdown["search_query"] = query
    breakdown["search_penalty"] = penalty

    search_result.update!(
      confidence_score: [ search_result.confidence_score.to_i - penalty, 0 ].max,
      score_breakdown: breakdown
    )
  end
end
