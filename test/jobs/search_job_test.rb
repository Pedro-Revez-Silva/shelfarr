# frozen_string_literal: true

require "test_helper"
require "ostruct"

class SearchJobTest < ActiveJob::TestCase
  # Prowlarr book searches are now shaped by what each indexer advertises, so
  # the client reads /api/v1/indexer before searching. Default to an indexer
  # that accepts the structured {title:}/{author:} query; the tests that care
  # about the free-text path stub their own capabilities.
  STRUCTURED_INDEXERS = [
    {
      "id" => 1,
      "name" => "StructuredIndexer",
      "capabilities" => { "bookSearchParams" => [ "q", "author", "title" ] }
    }
  ].freeze

  FREE_TEXT_INDEXERS = [
    {
      "id" => 2,
      "name" => "FreeTextIndexer",
      "capabilities" => { "bookSearchParams" => [ "q" ] }
    }
  ].freeze

  setup do
    @request = requests(:pending_request)
    @request.search_results.blocklisted.destroy_all
    stub_prowlarr_indexers
    SettingsService.set(:prowlarr_url, "http://localhost:9696")
    SettingsService.set(:prowlarr_api_key, "test-key")
    SettingsService.set(:zlibrary_enabled, false)
    SettingsService.set(:zlibrary_url, "https://z-library.sk")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:librivox_enabled, false)
    SettingsService.set(:librivox_url, "https://librivox.org")
    SettingsService.set(:gutenberg_enabled, false)
    SettingsService.set(:gutenberg_url, "https://www.gutenberg.org")
    SettingsService.set(:ebooks_com_enabled, false)
    SettingsService.set(:ebooks_com_country_code, "")
    SettingsService.set(:ebooks_com_search_limit, 5)
    SettingsService.set(:indexer_search_scope, "broad")
    SettingsService.set(:indexer_custom_audiobook_categories, "")
    SettingsService.set(:indexer_custom_ebook_categories, "")
    ZLibraryClient.reset_connection! if defined?(ZLibraryClient)
    LibrivoxClient.reset_connection! if defined?(LibrivoxClient)
    GutenbergClient.reset_connection! if defined?(GutenbergClient)
    EbooksComClient.reset_connection! if defined?(EbooksComClient)
    @request.store_offers.delete_all
  end

  teardown do
    SettingsService.set(:zlibrary_enabled, false)
    SettingsService.set(:zlibrary_url, "https://z-library.sk")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:librivox_enabled, false)
    SettingsService.set(:librivox_url, "https://librivox.org")
    SettingsService.set(:gutenberg_enabled, false)
    SettingsService.set(:gutenberg_url, "https://www.gutenberg.org")
    SettingsService.set(:ebooks_com_enabled, false)
    SettingsService.set(:ebooks_com_country_code, "")
    SettingsService.set(:ebooks_com_search_limit, 5)
    SettingsService.set(:indexer_search_scope, "broad")
    SettingsService.set(:indexer_custom_audiobook_categories, "")
    SettingsService.set(:indexer_custom_ebook_categories, "")
    ZLibraryClient.reset_connection! if defined?(ZLibraryClient)
    LibrivoxClient.reset_connection! if defined?(LibrivoxClient)
    GutenbergClient.reset_connection! if defined?(GutenbergClient)
    EbooksComClient.reset_connection! if defined?(EbooksComClient)
  end

  test "updates request status to searching" do
    VCR.turned_off do
      stub_prowlarr_search_with_results

      SearchJob.perform_now(@request.id)
      @request.reload

      assert @request.searching?
      assert_nil @request.search_claimed_at
    end
  end

  test "creates search results from Prowlarr response" do
    VCR.turned_off do
      stub_prowlarr_search_with_results

      SearchJob.perform_now(@request.id)
      @request.reload

      assert @request.searching?
      assert @request.search_results.any?
      assert_equal "Test Result Book", @request.search_results.first.title
      assert_equal 7, @request.search_results.first.indexer_id
    end
  end

  test "does not overwrite a manual NZB submitted while search results are in flight" do
    manual_url = "https://downloads.example/manual-book.nzb?token=secret"
    manual_submitted = false

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return do
          unless manual_submitted
            manual_submitted = true
            @request.reload.add_manual_nzb!(manual_url)
          end

          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [ prowlarr_result_payload ].to_json
          }
        end

      assert_enqueued_with(job: DownloadJob) do
        SearchJob.perform_now(@request.id)
      end
    end

    manual_result = @request.reload.search_results.find_by!(source: SearchResult::SOURCE_MANUAL_NZB)
    assert @request.downloading?
    assert manual_result.selected?
    assert_equal manual_url, manual_result.download_url
    assert_equal [ manual_result.id ], @request.downloads.pluck(:search_result_id)
    assert_not @request.search_results.exists?(guid: "test-guid-123")
    assert_nil @request.search_claimed_at
  end

  test "does not reclaim a request after a manual NZB selection" do
    stale_request = Request.find(@request.id)
    @request.add_manual_nzb!("https://downloads.example/manual-before-search.nzb")

    claimed = SearchJob.new.send(:claim_search!, stale_request)

    assert_not claimed
    assert @request.reload.downloading?
    assert @request.search_results.find_by!(source: SearchResult::SOURCE_MANUAL_NZB).selected?
  end

  test "only the exact claimed generation can publish search results" do
    stale_job = SearchJob.new
    current_job = SearchJob.new
    stale_generation = stale_job.send(:claim_search!, @request)

    @request.refresh_search!
    current_generation = current_job.send(:claim_search!, @request)

    current_result = tagged_indexer_result(guid: "current-generation", title: "Current Result")
    stale_result = tagged_indexer_result(guid: "stale-generation", title: "Stale Result")
    skip_auto_select = ->(*) { }

    current_job.stub(:attempt_auto_select, skip_auto_select) do
      assert current_job.send(
        :complete_search,
        @request,
        current_generation,
        results: [ current_result ],
        store_offers: [],
        indexer_error: nil
      )
    end

    stale_job.stub(:attempt_auto_select, skip_auto_select) do
      assert_not stale_job.send(
        :complete_search,
        @request,
        stale_generation,
        results: [ stale_result ],
        store_offers: [],
        indexer_error: nil
      )
    end

    @request.reload
    assert @request.searching?
    assert_equal current_generation, @request.search_generation
    assert @request.search_results.exists?(guid: "current-generation")
    assert_not @request.search_results.exists?(guid: "stale-generation")
  end

  test "an in-flight search cannot overwrite a replacement search that finishes first" do
    replacement_started = false
    replacement_running = false
    SettingsService.set(:auto_select_enabled, false)

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return do
          unless replacement_started
            replacement_started = true
            @request.reload.refresh_search!
            replacement_running = true
            SearchJob.perform_now(@request.id)
            replacement_running = false
          end

          generation = replacement_running ? "replacement" : "stale"
          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [
              prowlarr_result_payload.merge(
                "guid" => "#{generation}-result",
                "title" => "#{generation.titleize} Result"
              )
            ].to_json
          }
        end

      SearchJob.perform_now(@request.id)
    end

    @request.reload
    assert replacement_started
    assert @request.search_results.exists?(guid: "replacement-result")
    assert_not @request.search_results.exists?(guid: "stale-result")
  end

  test "stale no-source completion cannot flag a replacement search" do
    stale_job = SearchJob.new
    stale_generation = stale_job.send(:claim_search!, @request)

    @request.refresh_search!
    current_generation = SearchJob.new.send(:claim_search!, @request)

    assert_not stale_job.send(:handle_no_search_sources, @request, stale_generation)

    @request.reload
    assert @request.searching?
    assert_equal current_generation, @request.search_generation
    assert_not @request.attention_needed?
    assert_nil @request.issue_description
  end

  test "manual retry invalidates an in-flight search before it can complete" do
    @request.refresh_search!
    stale_job = SearchJob.new
    stale_generation = stale_job.send(:claim_search!, @request)

    @request.retry_now!

    assert @request.pending?
    assert_operator @request.search_generation, :>, stale_generation
    assert_not stale_job.send(
      :complete_search,
      @request,
      stale_generation,
      results: [ tagged_indexer_result(guid: "retry-stale", title: "Retry Stale") ],
      store_offers: [],
      indexer_error: nil
    )
    assert_not @request.search_results.exists?(guid: "retry-stale")
  end

  test "duplicate queued jobs cannot share a search generation" do
    first_generation = SearchJob.new.send(:claim_search!, @request)

    assert_nil SearchJob.new.send(:claim_search!, Request.find(@request.id))
    assert_equal first_generation, @request.reload.search_generation
  end

  test "completion safely discards a request deleted after claim" do
    job = SearchJob.new
    generation = job.send(:claim_search!, @request)
    @request.destroy!

    assert RemoteResult.failed?(job.send(
      :complete_search,
      @request,
      generation,
      results: [],
      store_offers: [],
      indexer_error: nil
    ))
  end

  test "does not schedule a retry when a manual NZB is submitted during an empty search" do
    manual_submitted = false
    original_retry_count = @request.retry_count

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return do
          unless manual_submitted
            manual_submitted = true
            @request.reload.add_manual_nzb!("https://downloads.example/manual-book.nzb")
          end

          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [].to_json
          }
        end

      assert_enqueued_with(job: DownloadJob) do
        SearchJob.perform_now(@request.id)
      end
    end

    @request.reload
    assert @request.downloading?
    assert_equal original_retry_count, @request.retry_count
    assert_nil @request.next_retry_at
    assert @request.search_results.find_by!(source: SearchResult::SOURCE_MANUAL_NZB).selected?
  end

  test "preserves manual download results when saving new results" do
    VCR.turned_off do
      stub_prowlarr_search_with_results

      manual_result = @request.search_results.create!(
        guid: "manual-magnet:#{'b' * 40}",
        title: "Manual magnet result",
        magnet_url: "magnet:?xt=urn:btih:#{'b' * 40}",
        source: SearchResult::SOURCE_MANUAL_MAGNET,
        indexer: "Manual Magnet",
        status: :selected
      )
      manual_nzb = @request.search_results.create!(
        guid: "manual-nzb:#{'c' * 64}",
        title: "Manual NZB result",
        download_url: "https://downloads.example/book.nzb",
        seeders: nil,
        source: SearchResult::SOURCE_MANUAL_NZB,
        indexer: "Manual NZB",
        status: :selected
      )

      SearchJob.perform_now(@request.id)
      @request.reload

      assert_includes @request.search_results, manual_result
      assert manual_result.reload.selected?
      assert_includes @request.search_results, manual_nzb
      assert manual_nzb.reload.selected?
    end
  end

  test "save_results preserves blocklist for guid absent from refreshed search" do
    blocklisted = @request.search_results.create!(
      guid: "persist-blocklist-guid",
      title: "Failed Release",
      indexer: "FailedIndexer",
      magnet_url: "magnet:?xt=urn:btih:persist",
      status: :rejected,
      blocklisted_at: 2.days.ago,
      blocklist_reason: "Bad release"
    )

    SearchJob.new.send(:save_results, @request, [])

    carried = @request.search_results.find_by!(guid: blocklisted.guid)
    assert carried.blocklisted?
    assert_equal "Bad release", carried.blocklist_reason
    assert carried.rejected?
  end

  test "save_results preserves selected result absent from refreshed search" do
    selected = @request.search_results.create!(
      guid: "persist-selected-guid",
      title: "Downloading Release",
      indexer: "TestIndexer",
      magnet_url: "magnet:?xt=urn:btih:selected",
      status: :selected
    )
    download = @request.downloads.create!(name: selected.title, search_result: selected, status: :downloading)

    SearchJob.new.send(:save_results, @request, [])

    assert selected.reload.selected?
    assert_equal selected.id, download.reload.search_result_id
  end

  test "save_results carries blocklist forward by guid" do
    blocklisted = @request.search_results.create!(
      guid: "carry-blocklist-guid",
      title: "Failed Release",
      indexer: "FailedIndexer",
      magnet_url: "magnet:?xt=urn:btih:carry",
      status: :rejected,
      blocklisted_at: 2.days.ago,
      blocklist_reason: "Bad release"
    )
    tagged_result = {
      source: SearchResult::SOURCE_PROWLARR,
      result: OpenStruct.new(
        guid: "carry-blocklist-guid",
        title: "The Pending Ebook Another Author EPUB",
        indexer: "TestIndexer",
        size_bytes: 123_456,
        seeders: 10,
        leechers: 1,
        download_url: nil,
        magnet_url: "magnet:?xt=urn:btih:carried",
        info_url: nil,
        published_at: nil
      )
    }

    SearchJob.new.send(:save_results, @request, [ tagged_result ])

    carried = @request.search_results.find_by!(guid: "carry-blocklist-guid")
    assert carried.blocklisted?
    assert_equal "Bad release", carried.blocklist_reason
    assert carried.rejected?
  end

  test "save_results persists the Prowlarr indexer id from the search result" do
    tagged_result = tagged_indexer_result(guid: "indexer-id-guid", title: "The Pending Ebook Another Author EPUB")
    tagged_result[:result] = IndexerClients::Result.new(
      guid: "indexer-id-guid",
      title: "The Pending Ebook Another Author EPUB",
      indexer: "PrivateTracker",
      indexer_id: 11,
      size_bytes: 1.megabyte,
      seeders: 10,
      leechers: 0,
      download_url: nil,
      magnet_url: "magnet:?xt=urn:btih:indexerid",
      info_url: nil,
      published_at: nil
    )

    SearchJob.new.send(:save_results, @request, [ tagged_result ])

    stored = @request.search_results.find_by!(guid: "indexer-id-guid")
    assert_equal 11, stored.indexer_id
    assert_equal "PrivateTracker", stored.indexer
  end

  test "schedules retry when no results found" do
    VCR.turned_off do
      stub_prowlarr_search_empty

      SearchJob.perform_now(@request.id)
      @request.reload

      assert @request.not_found?
      assert @request.next_retry_at.present?
    end
  end

  test "persists an eBooks.com offer without creating or selecting a download" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:anna_archive_enabled, false)
    SettingsService.set(:ebooks_com_enabled, true)
    SettingsService.set(:ebooks_com_country_code, "PT")
    @request.search_results.destroy_all

    stub_ebooks_offer_search

    VCR.turned_off do
      assert_no_enqueued_jobs only: DownloadJob do
        SearchJob.perform_now(@request.id)
      end
    end

    offer = @request.reload.store_offers.first
    assert @request.awaiting_purchase?
    assert_not @request.attention_needed?
    assert_nil @request.issue_description
    assert_equal 0, @request.retry_count
    assert_nil @request.next_retry_at
    assert_equal 1, @request.store_offers.count
    assert_equal "ebooks_com", offer.provider
    assert_equal "PT", offer.market
    assert_equal "9,99 €", offer.localized_price
    event = @request.request_events.find_by!(event_type: "store_offers_found", source: "store_provider")
    assert_equal "1 DRM-free store offer found", event.message
    assert_equal({ "offer_count" => 1 }, event.details)
    assert_empty @request.downloads
    assert_empty @request.search_results
  end

  test "refreshing the same store offer replaces its diagnostic event" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:anna_archive_enabled, false)
    SettingsService.set(:ebooks_com_enabled, true)
    SettingsService.set(:ebooks_com_country_code, "PT")
    @request.search_results.destroy_all
    stub_ebooks_offer_search

    VCR.turned_off { SearchJob.perform_now(@request.id) }
    original_event = @request.request_events.find_by!(event_type: "store_offers_found", source: "store_provider")

    travel 1.minute do
      @request.update!(status: :pending)
      VCR.turned_off { SearchJob.perform_now(@request.id) }
    end

    events = @request.request_events.where(event_type: "store_offers_found", source: "store_provider")
    assert_equal 1, events.count
    assert_equal original_event.id, events.sole.id
    assert_equal "1 DRM-free store offer found", events.sole.message
  end

  test "discards a store offer whose quote expired before the search completed" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:anna_archive_enabled, false)
    SettingsService.set(:ebooks_com_enabled, true)
    SettingsService.set(:ebooks_com_country_code, "PT")
    RequestEvent.record_latest!(
      request: @request,
      event_type: "store_offers_found",
      source: "store_provider",
      message: "1 DRM-free store offer found",
      details: { offer_count: 1 }
    )
    result = EbooksComClient::Result.new(
      id: "expired-in-flight",
      title: @request.book.title,
      author: @request.book.author,
      isbns: [],
      language: "en",
      formats: [ "epub" ],
      market: "PT",
      drm_type: "NoRestriction",
      price_amount: BigDecimal("9.99"),
      price_currency: "EUR",
      localized_price: "9,99 €",
      storefront_url: "https://www.ebooks.com/en-pt/book/expired-in-flight/",
      checkout_url: nil,
      cover_url: nil,
      quoted_at: StoreOffer::FRESHNESS_TTL.ago - 1.minute
    )

    EbooksComClient.stub(:search, [ result ]) do
      SearchJob.perform_now(@request.id)
    end

    assert @request.reload.not_found?
    assert_empty @request.store_offers
    assert_nil @request.request_events.find_by(event_type: "store_offers_found", source: "store_provider")
    assert @request.next_retry_at.present?
  end

  test "malformed eBooks.com results do not leave the request stuck searching" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:anna_archive_enabled, false)
    SettingsService.set(:ebooks_com_enabled, true)
    SettingsService.set(:ebooks_com_country_code, "PT")

    stub_request(:get, "https://api.ebooks.com/v2/PT/book/search")
      .with(query: hash_including(
        "title" => "The Pending Ebook",
        "author" => "Another Author",
        "drmFree" => "true"
      ))
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: {
          generatedAt: "2026-07-17T14:13:27Z",
          results: [
            {
              id: 123,
              title: "The Pending Ebook",
              storefrontUrl: "https://www.ebooks.com/en-pt/book/123/the-pending-ebook/",
              drm: "changed upstream",
              formats: { epub: true }
            }
          ]
        }.to_json
      )

    VCR.turned_off { SearchJob.perform_now(@request.id) }

    assert @request.reload.not_found?
    assert_empty @request.store_offers
    assert @request.next_retry_at.present?
  end

  test "discards a store response when the provider is disabled in flight" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:anna_archive_enabled, false)
    SettingsService.set(:ebooks_com_enabled, true)
    SettingsService.set(:ebooks_com_country_code, "PT")
    result = EbooksComClient::Result.new(
      id: "disabled-in-flight",
      title: @request.book.title,
      author: @request.book.author,
      isbns: [],
      language: "en",
      formats: [ "epub" ],
      market: "PT",
      drm_type: "NoRestriction",
      price_amount: BigDecimal("9.99"),
      price_currency: "EUR",
      localized_price: "9,99 €",
      storefront_url: "https://www.ebooks.com/en-pt/book/disabled-in-flight/",
      checkout_url: nil,
      cover_url: nil,
      quoted_at: Time.current
    )

    search = lambda do |**|
      SettingsService.set(:ebooks_com_enabled, false)
      [ result ]
    end

    EbooksComClient.stub(:search, search) do
      SearchJob.perform_now(@request.id)
    end

    assert @request.reload.not_found?
    assert_empty @request.store_offers
    assert @request.next_retry_at.present?
  end

  test "store search logs omit catalog interests and upstream error text" do
    title = "PRIVATE_TITLE_DO_NOT_LOG"
    author = "PRIVATE_AUTHOR_DO_NOT_LOG"
    upstream_text = "UPSTREAM_BODY_DO_NOT_LOG"
    @request.book.update!(title: title, author: author)
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:anna_archive_enabled, false)
    SettingsService.set(:ebooks_com_enabled, true)
    SettingsService.set(:ebooks_com_country_code, "PT")
    messages = []
    logger = Object.new
    %i[debug info warn error].each do |level|
      logger.define_singleton_method(level) { |message = nil, **| messages << message.to_s }
    end
    failing_search = ->(**) { raise EbooksComClient::ConnectionError, upstream_text }

    Rails.stub(:logger, logger) do
      EbooksComClient.stub(:search, failing_search) do
        SearchJob.perform_now(@request.id)
      end
    end

    output = messages.join("\n")
    assert_not_includes output, title
    assert_not_includes output, author
    assert_not_includes output, upstream_text
    assert_includes output, "EbooksComClient::ConnectionError"
    assert_includes output, "request ##{@request.id}"
  end

  test "search persistence suppresses database debug logging" do
    levels = []
    fake_logger = Object.new
    fake_logger.define_singleton_method(:silence) do |level, &block|
      levels << level
      block.call
    end

    result = ActiveRecord::Base.stub(:logger, fake_logger) do
      SearchJob.new.send(:suppress_database_debug_logging) { :persisted }
    end

    assert_equal :persisted, result
    assert_equal [ Logger::INFO ], levels
  end

  test "auto-selection downloads an acquisition result while preserving a store offer" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 50)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebooks_com_enabled, true)
    SettingsService.set(:ebooks_com_country_code, "PT")
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    stub_ebooks_offer_search

    acquisition_payload = prowlarr_result_payload.merge(
      "guid" => "mixed-acquisition-result",
      "title" => "The Pending Ebook Another Author English EPUB"
    )
    stub_request(:get, %r{localhost:9696/api/v1/search})
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: [ acquisition_payload ].to_json
      )

    VCR.turned_off do
      assert_enqueued_with(job: DownloadJob) { SearchJob.perform_now(@request.id) }
    end

    assert @request.reload.downloading?
    assert_equal 1, @request.downloads.count
    assert_equal 1, @request.store_offers.count
    assert_equal "mixed-acquisition-result", @request.downloads.sole.search_result.guid
  end

  test "marks for attention when no search sources configured" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:anna_archive_enabled, false)

    SearchJob.perform_now(@request.id)
    @request.reload

    assert @request.attention_needed?
    assert_includes @request.issue_description, "No search sources configured"
    assert_nil @request.search_claimed_at
  end

  test "auto-selects normalized exact matches through the search job" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:anna_archive_enabled, false)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])

    [
      [ "Spaß in der Küche", "Jürgen Weiß", "de", "Spass.in.der.Kuche.Jurgen.Weiss.German.EPUB" ],
      [ "Die Bücherdiebin".unicode_normalize(:nfd), "Jürgen Weiß".unicode_normalize(:nfd), "de", "Die.Bucherdiebin.Jurgen.Weiss.German.EPUB" ],
      [ "Ender’s Game", "O’Connor", "en", "Enders.Game.OConnor.English.EPUB" ],
      [ "Catch-22", "Joseph Heller", "en", "Catch22 Joseph Heller English EPUB" ],
      [ "R.U.R.", "Karel Capek", "en", "RUR Karel Capek English EPUB" ]
    ].each_with_index do |(title, author, language, release_title), index|
      book = Book.create!(title: title, author: author, book_type: :ebook)
      request = Request.create!(book: book, user: users(:one), status: :pending, language: language)
      guid = "normalized-exact-match-#{index}"
      payload = prowlarr_result_payload.merge("guid" => guid, "title" => release_title, "seeders" => 50)
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [ payload ].to_json)

      VCR.turned_off do
        assert_enqueued_with(job: DownloadJob) { SearchJob.perform_now(request.id) }
      end

      assert request.reload.downloading?
      result = request.search_results.find_by!(guid: guid)
      assert result.selected?
      assert_operator result.confidence_score, :>=, 90
      assert_equal result, request.downloads.sole.search_result
    end
  end

  test "keeps results for review when an author cannot be transliterated" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:anna_archive_enabled, false)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    @request.book.update!(title: "The Three Body Problem", author: "刘慈欣", book_type: :ebook)
    payload = prowlarr_result_payload.merge("title" => "The Three Body Problem English EPUB", "seeders" => 50)
    stub_request(:get, %r{localhost:9696/api/v1/search})
      .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [ payload ].to_json)

    VCR.turned_off do
      assert_no_enqueued_jobs(only: DownloadJob) { SearchJob.perform_now(@request.id) }
    end

    result = @request.search_results.sole
    assert_equal 100, result.score_breakdown["title"]
    assert_equal 0, result.score_breakdown["author"]
    assert @request.reload.searching?
    assert @request.attention_needed?
    assert_empty @request.downloads
  end

  test "auto-selects a dotted acronym inside a collection when the canonical title is not short" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 90)
    SettingsService.set(:anna_archive_enabled, false)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    @request.book.update!(title: "R.U.R.", author: "Karel Capek", book_type: :ebook)
    payload = prowlarr_result_payload.merge("title" => "Collected R.U.R. Karel Capek English EPUB", "seeders" => 50)
    stub_request(:get, %r{localhost:9696/api/v1/search})
      .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [ payload ].to_json)

    VCR.turned_off do
      assert_enqueued_with(job: DownloadJob) { SearchJob.perform_now(@request.id) }
    end

    result = @request.search_results.sole
    assert_equal 100, result.score_breakdown["title"]
    assert_not TitleKey.new("R.U.R.").short?
    assert @request.reload.downloading?
    assert_equal result, @request.downloads.sole.search_result
  end

  test "sends attention notification when no search sources configured" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:anna_archive_enabled, false)
    attention_requests = []

    NotificationService.stub :request_attention, ->(req) { attention_requests << req } do
      SearchJob.perform_now(@request.id)
    end

    assert_equal [ @request ], attention_requests
  end

  test "skips non-pending requests" do
    @request.update!(status: :searching)

    SearchJob.perform_now(@request.id)
    @request.reload

    assert @request.searching?
  end

  test "skips non-existent requests" do
    assert_nothing_raised do
      SearchJob.perform_now(999999)
    end
  end

  test "includes audiobook in search query for audiobook requests" do
    audiobook_book = books(:audiobook_acquired)
    request = Request.create!(book: audiobook_book, user: users(:one), status: :pending)

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search.*audiobook}i)
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      assert_nothing_raised do
        SearchJob.perform_now(request.id)
      end
    end
  end

  test "marks for attention when auto-select is disabled and results found" do
    SettingsService.set(:auto_select_enabled, false)

    VCR.turned_off do
      stub_prowlarr_search_with_results

      SearchJob.perform_now(@request.id)
      @request.reload

      assert @request.searching?
      assert @request.attention_needed?
      assert_includes @request.issue_description, "Please review and select a result"
      assert_nil @request.search_claimed_at
    end
  end

  test "sends attention notification when auto-select is disabled" do
    SettingsService.set(:auto_select_enabled, false)

    VCR.turned_off do
      stub_prowlarr_search_with_results
      attention_requests = []

      NotificationService.stub :request_attention, ->(req) { attention_requests << req } do
        SearchJob.perform_now(@request.id)
      end

      assert_equal [ @request ], attention_requests
    end
  end

  test "marks for attention when auto-select fails to find suitable result" do
    SettingsService.set(:auto_select_enabled, true)

    VCR.turned_off do
      stub_prowlarr_search_with_results

      AutoSelectService.stub :call, OpenStruct.new(success?: false) do
        SearchJob.perform_now(@request.id)
      end
      @request.reload

      assert @request.searching?
      assert @request.attention_needed?
      assert_includes @request.issue_description, "none matched auto-select criteria"
      assert_nil @request.search_claimed_at
    end
  end

  test "sends attention notification when auto-select fails" do
    SettingsService.set(:auto_select_enabled, true)

    VCR.turned_off do
      stub_prowlarr_search_with_results
      attention_requests = []

      NotificationService.stub :request_attention, ->(req) { attention_requests << req } do
        AutoSelectService.stub :call, OpenStruct.new(success?: false) do
          SearchJob.perform_now(@request.id)
        end
      end

      assert_equal [ @request ], attention_requests
    end
  end

  test "sends attention notification on indexer authentication failure" do
    VCR.turned_off do
      stub_request(:get, %r{localhost:9696}).to_raise(IndexerClients::Base::AuthenticationError.new("Invalid API key"))
      attention_requests = []

      NotificationService.stub :request_attention, ->(req) { attention_requests << req } do
        SearchJob.perform_now(@request.id)
      end

      assert_equal [ @request ], attention_requests
    end
  end

  test "sends attention notification on Anna's Archive bot protection" do
    SettingsService.set(:prowlarr_api_key, "")
    attention_requests = []

    AnnaArchiveClient.stub :configured?, true do
      AnnaArchiveClient.stub :search, ->(*, **) {
        raise AnnaArchiveClient::BotProtectionError, "Configure FlareSolverr"
      } do
        NotificationService.stub :request_attention, ->(req) { attention_requests << req } do
          SearchJob.perform_now(@request.id)
        end
      end
    end

    assert_equal [ @request ], attention_requests
  end

  test "does not mark for attention when auto-select succeeds" do
    SettingsService.set(:auto_select_enabled, true)

    VCR.turned_off do
      stub_prowlarr_search_with_results

      AutoSelectService.stub :call, OpenStruct.new(success?: true) do
        SearchJob.perform_now(@request.id)
      end
      @request.reload

      assert @request.searching?
      assert_not @request.attention_needed?
    end
  end

  test "uses scene language codes instead of English names for non-English requests" do
    @request.update!(language: "de")
    SettingsService.set(:indexer_search_scope, "strict")

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          query = req.uri.query_values["query"]
          req.uri.query_values["type"] == "book" &&
            query.include?("DE") &&
            !query.include?("German")
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ prowlarr_result_payload ].to_json
        )

      # Accept all generic attempts, then assert the two required query shapes below.
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "search" }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      SearchJob.perform_now(@request.id)

      assert_requested :get, %r{localhost:9696/api/v1/search}, at_least_times: 1 do |req|
        req.uri.query_values["type"] == "search" &&
          req.uri.query_values["query"].split.include?("DE")
      end
      assert_requested :get, %r{localhost:9696/api/v1/search}, at_least_times: 1 do |req|
        query_parts = req.uri.query_values["query"].split
        req.uri.query_values["type"] == "search" &&
          query_parts.exclude?("DE") && query_parts.exclude?("German")
      end
      assert_not_requested :get, %r{localhost:9696/api/v1/search} do |req|
        req.uri.query_values["query"].to_s.include?("German")
      end
    end
  end

  test "tries hint-free fallback when language-tagged query returns no results" do
    @request.update!(language: "de")
    SettingsService.set(:indexer_search_scope, "strict")
    hint_free_payload = prowlarr_result_payload.merge(
      "guid" => "hint-free-result",
      "title" => "#{@request.book.title} #{@request.book.author} EPUB"
    )

    VCR.turned_off do
      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      with_hint_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"].include?("DE")
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      hint_free_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == @request.book.title &&
            category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ hint_free_payload ].to_json
        )

      SearchJob.perform_now(@request.id)
      @request.reload

      assert_requested structured_stub
      assert_requested with_hint_stub, at_least_times: 1
      assert_requested hint_free_stub
      assert_equal hint_free_payload["title"], @request.search_results.first.title
    end
  end

  test "does not query indexers with only the language hint for a cyrillic title" do
    SettingsService.set(:indexer_search_scope, "broad")
    SettingsService.set(:anna_archive_enabled, false)
    book = Book.create!(
      title: "Рыцари Сорока Островов",
      author: "Сергей Лукьяненко",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "ru")

    queries = SearchJob.new.send(:generic_indexer_attempts, request).map(&:query)

    assert queries.any? { |query| query.include?("Рыцари") }, queries.inspect
    assert_not_includes queries, "RU"

    issued = []
    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search}).to_return do |req|
        issued << req.uri.query_values["query"]
        { status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json }
      end

      SearchJob.perform_now(request.id)
    end

    assert issued.any? { |query| query.to_s.include?("Рыцари") }, issued.inspect
    assert issued.none? { |query| query.to_s.casecmp?("RU") }, issued.inspect
  end

  test "does not search with only the language hint when the normalized title is blank" do
    book = Book.create!(title: "!!!", author: "Example Author", book_type: :audiobook)
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "ru")

    queries = SearchJob.new.send(:generic_indexer_attempts, request).map(&:query)

    assert queries.any? { |query| query.include?("!!!") }, queries.inspect
    assert_not_includes queries, "RU"
  end

  test "still searches a title that is only the language tag" do
    book = Book.create!(title: "RU", author: "Example Author", book_type: :ebook)
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "ru")

    queries = SearchJob.new.send(:generic_indexer_attempts, request).map(&:query)

    assert_includes queries, "RU"
    assert_includes queries, "RU Example Author"
  end

  test "adds language-tagged and hint-free attempts for non-English comic issues" do
    book = Book.create!(
      title: "Saga - #7 - The Chapter",
      author: "Brian K. Vaughan",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-language-issue",
      issue_number: "7",
      series: "Saga"
    )
    request = Request.create!(book: book, user: @request.user, status: :pending, language: "de")

    attempts = SearchJob.new.send(:generic_indexer_attempts, request)

    assert_equal(
      [ "Saga 7 DE", "Saga #7 DE", "Saga 007 DE", "Saga 7", "Saga #7", "Saga 007" ],
      attempts.map(&:query)
    )
  end

  test "does not add language to search query for English requests" do
    @request.update!(language: "en")

    VCR.turned_off do
      # Prowlarr book search should omit the English language hint
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          query = req.uri.query_values["query"]
          req.uri.query_values["type"] == "book" &&
            !query.include?("English") &&
            query.include?("{title:#{@request.book.title}}") &&
            query.include?("{author:#{@request.book.author}}")
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ prowlarr_result_payload ].to_json
        )
      stub_prowlarr_generic_search_empty

      assert_nothing_raised do
        SearchJob.perform_now(@request.id)
      end
    end
  end

  test "uses structured Prowlarr book search with title and author" do
    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          query = req.uri.query_values["query"]
          req.uri.query_values["type"] == "book" &&
            query.include?("{title:#{@request.book.title}}") &&
            query.include?("{author:#{@request.book.author}}")
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ prowlarr_result_payload ].to_json
        )
      stub_prowlarr_generic_search_empty

      assert_nothing_raised do
        SearchJob.perform_now(@request.id)
      end
    end
  end

  test "uses compact issue title without author for structured Prowlarr search" do
    SettingsService.set(:indexer_search_scope, "strict")
    book = Book.create!(
      title: "Saga - #7 - The Chapter",
      author: "Brian K. Vaughan",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-437",
      issue_number: "7",
      series: "Saga",
      series_position: "7"
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)
    searches = []
    search = lambda do |query, **options|
      searches << { query: query, options: options }
      []
    end

    IndexerClient.stub(:search, search) do
      SearchJob.new.send(:search_prowlarr, request)
    end

    structured = searches.first
    assert_equal "Saga #7", structured.dig(:options, :title)
    assert_nil structured.dig(:options, :author)
  end

  test "uses only compact issue variants for generic indexer searches" do
    book = Book.create!(
      title: "Saga - #7 - The Chapter",
      author: "Brian K. Vaughan",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-438",
      issue_number: "7",
      series: "Saga",
      series_position: "7"
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)

    attempts = SearchJob.new.send(:generic_indexer_attempts, request)

    assert_equal [ "Saga 7", "Saga #7", "Saga 007" ], attempts.map(&:query)
    assert attempts.none? { |attempt| attempt.query.include?(book.author) }
    assert_not_includes attempts.map(&:query), book.series

    broad_attempts = SearchJob.new.send(:broad_generic_indexer_attempts, request)
    assert_equal [ "Saga 7", "Saga #7", "Saga 007" ], broad_attempts.map(&:query)
  end

  test "falls back to series position only for confirmed Comic Vine issues" do
    issue = Book.create!(
      title: "Saga - The Chapter",
      author: "Brian K. Vaughan",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4000-441",
      issue_number: nil,
      series: "Saga",
      series_position: "9"
    )
    volume = Book.create!(
      title: "Saga Deluxe Volume",
      author: "Brian K. Vaughan",
      book_type: :comicbook,
      content_kind: :graphic,
      comic_vine_id: "4050-441",
      issue_number: nil,
      series: "Saga",
      series_position: "9"
    )

    issue_request = Request.create!(book: issue, user: users(:one), status: :pending)
    volume_request = Request.create!(book: volume, user: users(:one), status: :pending)
    job = SearchJob.new

    assert_equal [ "Saga 9", "Saga #9", "Saga 009" ], job.send(:generic_indexer_attempts, issue_request).map(&:query)
    assert_equal volume.title, job.send(:generic_indexer_attempts, volume_request).first.query
  end

  test "zero-pads alphanumeric comic issue labels" do
    book = Book.create!(
      title: "Saga - #7A",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "7A",
      series: "Saga"
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)

    attempts = SearchJob.new.send(:generic_indexer_attempts, request)

    assert_equal [ "Saga 7A", "Saga #7A", "Saga 007A" ], attempts.map(&:query)
  end

  test "zero-pads decimal comic issue labels" do
    book = Book.create!(
      title: "Saga - #7.5",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "7.5",
      series: "Saga"
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)

    attempts = SearchJob.new.send(:generic_indexer_attempts, request)

    assert_equal [ "Saga 7.5", "Saga #7.5", "Saga 007.5" ], attempts.map(&:query)
  end

  test "does not zero-pad comic issue labels without a numeric stem" do
    book = Book.create!(
      title: "Saga - Special",
      book_type: :comicbook,
      content_kind: :graphic,
      issue_number: "Special",
      series: "Saga"
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)

    attempts = SearchJob.new.send(:generic_indexer_attempts, request)

    assert_equal [ "Saga Special", "Saga #Special" ], attempts.map(&:query)
  end

  test "sends the author to Prowlarr indexers that only accept free text" do
    VCR.turned_off do
      stub_prowlarr_indexers(FREE_TEXT_INDEXERS)

      book_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          query = req.uri.query_values["query"]

          req.uri.query_values["type"] == "book" &&
            query.include?(@request.book.title) &&
            query.include?(@request.book.author) &&
            query.exclude?("{title:") &&
            query.exclude?("{author:")
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ prowlarr_result_payload ].to_json
        )
      stub_prowlarr_generic_search_empty

      SearchJob.perform_now(@request.id)

      assert_requested book_stub
    end
  end

  test "falls back to generic Prowlarr search when book search returns no results" do
    generic_payload = prowlarr_result_payload.merge(
      "guid" => "generic-strong-match",
      "title" => "#{@request.book.title} #{@request.book.author} EPUB"
    )

    VCR.turned_off do
      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          query = req.uri.query_values["query"]
          req.uri.query_values["type"] == "book" &&
            query.include?("{title:#{@request.book.title}}") &&
            query.include?("{author:#{@request.book.author}}")
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      fallback_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == @request.book.title &&
            category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ generic_payload ].to_json
        )

      broad_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == @request.book.title &&
            !category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      SearchJob.perform_now(@request.id)
      @request.reload

      assert_requested structured_stub
      assert_requested fallback_stub
      assert_requested broad_stub
      assert_equal generic_payload["title"], @request.search_results.first.title
    end
  end

  test "tries numeric title variants when Prowlarr exact title searches are empty" do
    SettingsService.set(:indexer_search_scope, "strict")
    book = Book.create!(
      title: "The Perfect Run III",
      author: "Maxime Durand",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)
    numeric_payload = prowlarr_result_payload.merge(
      "guid" => "perfect-run-3",
      "title" => "The Perfect Run 3 Maxime Durand Audiobook M4B",
      "categories" => [ { "id" => 3030, "name" => "Audio/Audiobook" } ]
    )

    VCR.turned_off do
      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      exact_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "The Perfect Run III" &&
            category_query_param?(req)
        end
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      title_author_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "The Perfect Run III Maxime Durand" &&
            category_query_param?(req)
        end
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      author_title_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "Maxime Durand The Perfect Run III" &&
            category_query_param?(req)
        end
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      numeric_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "The Perfect Run 3" &&
            category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ numeric_payload ].to_json
        )

      # The numeric result lands below the confidence threshold once its
      # attempt penalty is applied, so the search keeps broadening.
      numeric_author_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "The Perfect Run 3 Maxime Durand" &&
            category_query_param?(req)
        end
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      SearchJob.perform_now(request.id)
      request.reload

      assert_requested structured_stub
      assert_requested exact_stub
      assert_requested title_author_stub
      assert_requested author_title_stub
      assert_requested numeric_stub
      assert_requested numeric_author_stub
      assert_equal numeric_payload["title"], request.search_results.first.title
      assert_equal "number_variant", request.search_results.first.score_breakdown["search_attempt"]
      assert_equal 12, request.search_results.first.score_breakdown["search_penalty"]
    end
  end

  test "tries author title Prowlarr query when title first queries are empty" do
    SettingsService.set(:indexer_search_scope, "strict")
    book = Book.create!(
      title: "Awkward Indexer Title",
      author: "Specific Author",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)
    author_title_payload = prowlarr_result_payload.merge(
      "guid" => "author-title-match",
      "title" => "Specific Author Awkward Indexer Title Audiobook M4B",
      "categories" => [ { "id" => 3030, "name" => "Audio/Audiobook" } ]
    )

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            [ "Awkward Indexer Title", "Awkward Indexer Title Specific Author" ].include?(req.uri.query_values["query"]) &&
            category_query_param?(req)
        end
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      author_title_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "Specific Author Awkward Indexer Title" &&
            category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ author_title_payload ].to_json
        )

      SearchJob.perform_now(request.id)
      request.reload

      assert_requested author_title_stub
      assert_equal author_title_payload["title"], request.search_results.first.title
      assert_equal "author_title", request.search_results.first.score_breakdown["search_attempt"]
      assert_equal 8, request.search_results.first.score_breakdown["search_penalty"]
    end
  end

  test "saves an indexer info hash and keeps a hash learned from the download client" do
    book = Book.create!(title: "Stored Hash", author: "Indexer Author", book_type: :ebook)
    request = Request.create!(book: book, user: users(:one), status: :searching, language: "en")
    info_hash = "ef" * 20
    result = IndexerClients::Result.new(
      guid: "stored-hash",
      title: "Stored Hash Indexer Author EPUB",
      indexer: "ProwlarrIndexer",
      size_bytes: 2048,
      seeders: 3,
      leechers: 0,
      download_url: "http://prowlarr.example/1/download",
      magnet_url: nil,
      info_url: nil,
      published_at: nil,
      info_hash: info_hash
    )

    saved = SearchJob.new.send(:save_indexer_result, request, result, "prowlarr")

    assert_equal info_hash, saved.info_hash
    assert_nil saved.magnet_url

    saved.update!(blocklisted_at: Time.current, blocklist_reason: "failed", status: :rejected)
    refresh = IndexerClients::Result.new(
      guid: "stored-hash",
      title: result.title,
      indexer: result.indexer,
      size_bytes: result.size_bytes,
      seeders: result.seeders,
      leechers: 0,
      download_url: result.download_url,
      magnet_url: nil,
      info_url: nil,
      published_at: nil
    )

    refreshed = SearchJob.new.send(:save_indexer_result, request, refresh, "prowlarr")

    assert_equal info_hash, refreshed.info_hash
    assert refreshed.blocklisted?
  end

  test "a repeat search does not move a blocklisted release onto the torrent it now advertises" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 0)
    SettingsService.set(:auto_select_min_seeders, 0)
    book = Book.create!(title: "Moved Hash", author: "Indexer Author", book_type: :ebook)
    request = Request.create!(book: book, user: users(:one), status: :searching, language: "en")
    failed_hash = "b" * 40
    republished_hash = "a" * 40
    blocked = request.search_results.create!(
      guid: "republished-guid",
      title: "Moved Hash Indexer Author EPUB",
      indexer: "ProwlarrIndexer",
      magnet_url: "magnet:?xt=urn:btih:#{failed_hash}",
      status: :rejected,
      source: "prowlarr"
    )
    blocked.blocklist!("Download not found in client")
    request.downloads.create!(
      name: blocked.title,
      search_result: blocked,
      status: :failed,
      external_id: failed_hash,
      download_type: "torrent",
      blocklisted_info_hash: failed_hash,
      blocklisted_release_guid: blocked.guid
    )
    indexer_result = ->(guid, hash) do
      {
        source: "prowlarr",
        result: IndexerClients::Result.new(
          guid: guid,
          title: "Moved Hash Indexer Author EPUB",
          indexer: "ProwlarrIndexer",
          size_bytes: 2048,
          seeders: 30,
          leechers: 0,
          download_url: nil,
          magnet_url: "magnet:?xt=urn:btih:#{hash}",
          info_url: nil,
          published_at: nil
        )
      }
    end

    SearchJob.new.send(:save_results, request, [ indexer_result.call("republished-guid", republished_hash), indexer_result.call("other-guid", republished_hash) ])

    assert_equal [ failed_hash ], request.reload.blocked_torrent_info_hashes
    assert_equal failed_hash, blocked.reload.torrent_info_hash
    assert blocked.blocklisted?
    assert_not request.search_results.find_by!(guid: "other-guid").blocklisted?
  end

  test "a repeat search refreshes the opaque download link of a blocklisted release" do
    book = Book.create!(title: "Fresh Link", author: "Indexer Author", book_type: :ebook)
    request = Request.create!(book: book, user: users(:one), status: :searching, language: "en")
    blocked = request.search_results.create!(
      guid: "expiring-guid",
      title: "Fresh Link Indexer Author EPUB",
      indexer: "ProwlarrIndexer",
      download_url: "http://prowlarr.example/1/download?token=expired",
      info_hash: "b" * 40,
      status: :rejected,
      source: "prowlarr"
    )
    blocked.blocklist!("Download not found in client")
    refreshed = IndexerClients::Result.new(
      guid: "expiring-guid",
      title: blocked.title,
      indexer: "ProwlarrIndexer",
      size_bytes: 2048,
      seeders: 30,
      leechers: 0,
      download_url: "http://prowlarr.example/1/download?token=fresh",
      magnet_url: nil,
      info_url: nil,
      published_at: nil,
      info_hash: "a" * 40
    )

    SearchJob.new.send(:save_indexer_result, request, refreshed, "prowlarr")

    assert_equal "http://prowlarr.example/1/download?token=fresh", blocked.reload.download_url
    assert_equal "b" * 40, blocked.torrent_info_hash
    assert blocked.blocklisted?

    [
      "magnet:?xt=urn:btih:#{"a" * 40}",
      "magnet:?xt=urn:btih:#{"a" * 40}&xt=urn:btih:#{"b" * 40}"
    ].each_with_index do |magnet_url, index|
      fresh_url = "http://prowlarr.example/1/download?token=retry-#{index}"
      replacement = refreshed.with(download_url: fresh_url, magnet_url: magnet_url)

      SearchJob.new.send(:save_indexer_result, request, replacement, "prowlarr")

      assert_equal fresh_url, blocked.reload.download_link
      assert_nil blocked.magnet_url
      assert_equal "b" * 40, blocked.torrent_info_hash
      assert blocked.blocklisted?
    end
  end

  test "preliminary scoring uses a known file size before a result counts as a strong match" do
    SettingsService.set(:indexer_search_scope, "strict")
    SettingsService.set(:min_match_confidence, 80)
    SettingsService.set(:ebook_min_file_size, "")
    SettingsService.set(:ebook_max_file_size, "20 MB")
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])

    book = Book.create!(title: "The Name of the Rose", author: "Umberto Eco", book_type: :ebook)
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "en")
    result = IndexerClients::Result.new(
      guid: "oversized-rose",
      title: "The Name of the Rose - Umberto Eco English EPUB",
      indexer: "TestIndexer",
      size_bytes: 3.gigabytes,
      seeders: 20,
      leechers: 0,
      download_url: nil,
      magnet_url: "magnet:?xt=urn:btih:oversizedrose",
      info_url: nil,
      published_at: nil
    )
    job = SearchJob.new
    preliminary = ReleaseScorer.score(job.send(:search_result_for_scoring, result), request)
    persisted = request.search_results.create!(
      guid: result.guid,
      title: result.title,
      size_bytes: result.size_bytes,
      seeders: result.seeders,
      magnet_url: result.magnet_url,
      status: :pending
    )
    persisted.calculate_score!

    assert_equal "above_max", preliminary.breakdown[:file_size_status].to_s
    assert_equal persisted.confidence_score, preliminary.total
    assert_operator preliminary.total, :<, SettingsService.get(:min_match_confidence)
    refute job.send(:strong_indexer_match?, [ { result: result } ], request)
  end

  test "stops issuing generic queries once a strong match is found" do
    SettingsService.set(:indexer_search_scope, "strict")
    book = Book.create!(
      title: "Strong First Attempt",
      author: "Solid Author",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)
    strong_payload = prowlarr_result_payload.merge(
      "guid" => "strong-exact-title",
      "title" => "Strong First Attempt Solid Author English Audiobook M4B",
      "categories" => [ { "id" => 3030, "name" => "Audio/Audiobook" } ]
    )

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      exact_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "Strong First Attempt"
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ strong_payload ].to_json
        )

      later_attempts_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] != "Strong First Attempt"
        end
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      SearchJob.perform_now(request.id)
      request.reload

      assert_requested exact_stub
      assert_not_requested later_attempts_stub
      assert_equal strong_payload["title"], request.search_results.first.title
    end
  end

  test "keeps broadening when a penalized match falls below the confidence threshold" do
    SettingsService.set(:indexer_search_scope, "strict")
    book = Book.create!(
      title: "The Perfect Run III",
      author: "Maxime Durand",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)
    weak_payload = prowlarr_result_payload.merge(
      "guid" => "perfect-run-3-weak",
      "title" => "The Perfect Run 3",
      "seeders" => 0,
      "categories" => [ { "id" => 3030, "name" => "Audio/Audiobook" } ]
    )

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] != "The Perfect Run 3" &&
            req.uri.query_values["query"] != "The Perfect Run 3 Maxime Durand"
        end
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      weak_variant_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "The Perfect Run 3"
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ weak_payload ].to_json
        )

      variant_with_author_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "The Perfect Run 3 Maxime Durand"
        end
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      SearchJob.perform_now(request.id)
      request.reload

      threshold = SettingsService.get(:min_match_confidence)
      saved = request.search_results.find_by!(guid: weak_payload["guid"])
      raw_score = saved.confidence_score + saved.score_breakdown["search_penalty"]

      assert_operator raw_score, :>=, threshold
      assert_operator saved.confidence_score, :<, threshold

      assert_requested weak_variant_stub
      assert_requested variant_with_author_stub
    end
  end

  test "keeps results from later attempts when an earlier generic query fails" do
    SettingsService.set(:indexer_search_scope, "strict")
    book = Book.create!(
      title: "Flaky Indexer Book",
      author: "Retry Author",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)
    title_author_payload = prowlarr_result_payload.merge(
      "guid" => "title-author-after-failure",
      "title" => "Flaky Indexer Book Retry Author English Audiobook M4B",
      "categories" => [ { "id" => 3030, "name" => "Audio/Audiobook" } ]
    )

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      failing_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "Flaky Indexer Book"
        end
        .to_return(status: 500, headers: { "Content-Type" => "application/json" }, body: "")

      title_author_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "Flaky Indexer Book Retry Author"
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ title_author_payload ].to_json
        )

      SearchJob.perform_now(request.id)
      request.reload

      assert_requested failing_stub
      assert_requested title_author_stub
      assert_equal title_author_payload["title"], request.search_results.first.title
      assert_equal "title_author", request.search_results.first.score_breakdown["search_attempt"]
    end
  end

  test "marks for attention when generic queries fail authentication" do
    SettingsService.set(:indexer_search_scope, "strict")

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "search" }
        .to_return(status: 401, headers: { "Content-Type" => "application/json" }, body: "")

      SearchJob.perform_now(@request.id)
      @request.reload

      assert @request.attention_needed?
      assert_match(/authentication failed/i, @request.issue_description)
    end
  end

  test "does not generate numeric variants for standalone I in titles" do
    SettingsService.set(:indexer_search_scope, "strict")
    book = Book.create!(
      title: "I Am Legend",
      author: "Richard Matheson",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      SearchJob.perform_now(request.id)

      assert_not_requested(:get, %r{localhost:9696/api/v1/search}) do |req|
        req.uri.query_values["query"].to_s.include?("1 Am Legend")
      end
    end
  end

  test "tries subtitle-stripped query when full title searches are empty" do
    SettingsService.set(:indexer_search_scope, "strict")
    book = Book.create!(
      title: "Mistborn: The Final Empire",
      author: "Brandon Sanderson",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)
    short_title_payload = prowlarr_result_payload.merge(
      "guid" => "mistborn-short-title",
      "title" => "Mistborn The Final Empire Brandon Sanderson English Audiobook M4B",
      "categories" => [ { "id" => 3030, "name" => "Audio/Audiobook" } ]
    )

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] != "Mistborn Brandon Sanderson"
        end
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      short_title_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "Mistborn Brandon Sanderson"
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ short_title_payload ].to_json
        )

      SearchJob.perform_now(request.id)
      request.reload

      assert_requested short_title_stub
      assert_equal short_title_payload["title"], request.search_results.first.title
      assert_equal "short_title", request.search_results.first.score_breakdown["search_attempt"]
      assert_equal 6, request.search_results.first.score_breakdown["search_penalty"]
    end
  end

  test "generic indexer ladder searches the title tail for prefixed collection titles" do
    book = Book.create!(
      title: "The Works of A. Conan Doyle: The hound of the Baskervilles",
      author: "Arthur Conan Doyle",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "en")

    attempts = SearchJob.new.send(:generic_indexer_attempts, request)
    by_name = attempts.to_h { |attempt| [ attempt.name, attempt ] }

    tail_title = by_name[:tail_title]
    assert tail_title, "expected a tail_title search attempt for the novel title"
    assert_equal "The hound of the Baskervilles Arthur Conan Doyle", tail_title.query
    assert_equal 7, tail_title.score_penalty

    assert_equal "The Works of A. Conan Doyle Arthur Conan Doyle", by_name[:short_title].query
    assert_equal 6, by_name[:short_title].score_penalty
    assert_equal 8, by_name[:author_title].score_penalty
    assert_equal 0, by_name[:exact_title].score_penalty
    assert_equal 5, by_name[:title_author].score_penalty
    assert_equal 10, by_name[:normalized_title].score_penalty

    names = attempts.map(&:name)
    assert_operator names.index(:short_title), :<, names.index(:tail_title)
    assert_operator names.index(:tail_title), :<, names.index(:author_title)
  end

  test "tries title-tail query when prefixed collection title searches miss the novel" do
    SettingsService.set(:indexer_search_scope, "strict")
    book = Book.create!(
      title: "The Works of A. Conan Doyle: The hound of the Baskervilles",
      author: "Arthur Conan Doyle",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)
    tail_title_payload = prowlarr_result_payload.merge(
      "guid" => "hound-tail-title",
      "title" => "The Hound of the Baskervilles Arthur Conan Doyle English Audiobook M4B",
      "categories" => [ { "id" => 3030, "name" => "Audio/Audiobook" } ]
    )

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] != "The hound of the Baskervilles Arthur Conan Doyle"
        end
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      tail_title_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "The hound of the Baskervilles Arthur Conan Doyle"
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ tail_title_payload ].to_json
        )

      SearchJob.perform_now(request.id)
      request.reload

      assert_requested tail_title_stub
      assert_equal tail_title_payload["title"], request.search_results.first.title
      assert_equal "tail_title", request.search_results.first.score_breakdown["search_attempt"]
      assert_equal 7, request.search_results.first.score_breakdown["search_penalty"]
    end
  end

  %w[ebook audiobook].each do |book_type|
    test "tries title-tail query despite related structured #{book_type} results" do
      SettingsService.set(:indexer_search_scope, "strict")
      %w[approved rejected preferred].each do |preference|
        SettingsService.set("#{book_type}_#{preference}_formats", [])
      end
      book = Book.create!(
        title: "The Works of A. Conan Doyle: The hound of the Baskervilles",
        author: "Arthur Conan Doyle",
        book_type: book_type
      )
      request = Request.create!(book: book, user: users(:one), status: :pending, language: "en")
      extension = book.audiobook? ? "M4B" : "EPUB"
      related_payload = prowlarr_result_payload.merge(
        "guid" => "related-complete-works",
        "title" => "The Works of A. Conan Doyle: Complete Sherlock Holmes Arthur Conan Doyle English #{extension}"
      )
      tail_payload = related_payload.merge(
        "guid" => "actual-title",
        "title" => "The Hound of the Baskervilles Arthur Conan Doyle English #{extension}"
      )
      related_score = ReleaseScorer.score(SearchResult.new(title: related_payload["title"]), request)
      assert_operator related_score.total, :>=, SettingsService.get(:min_match_confidence), related_score.inspect
      assert_operator related_score.breakdown[:title], :<, 100

      VCR.turned_off do
        stub_request(:get, %r{localhost:9696/api/v1/search})
          .with { |req| req.uri.query_values["type"] == "book" }
          .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [ related_payload ].to_json)
        stub_request(:get, %r{localhost:9696/api/v1/search})
          .with { |req| req.uri.query_values["type"] == "search" }
          .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
        tail_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
          .with do |req|
            req.uri.query_values["type"] == "search" &&
              req.uri.query_values["query"] == "The hound of the Baskervilles Arthur Conan Doyle"
          end
          .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [ tail_payload ].to_json)

        SearchJob.perform_now(request.id)

        assert_requested tail_stub
        assert request.search_results.exists?(title: tail_payload["title"])
      end
    end
  end

  test "a generic subtitle tail does not stop a later full-title search" do
    SettingsService.set(:indexer_search_scope, "strict")
    %w[approved rejected preferred].each do |preference|
      SettingsService.set("audiobook_#{preference}_formats", [])
    end
    book = Book.create!(title: "Project Hail Mary: A Novel", author: "Andy Weir", book_type: :audiobook)
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "en")
    unrelated_payload = prowlarr_result_payload.merge(
      "guid" => "martian",
      "title" => "The Martian A Novel Andy Weir English Audiobook M4B",
      "downloadUrl" => "https://example.org/martian.nzb",
      "magnetUrl" => nil,
      "seeders" => nil
    )
    correct_payload = unrelated_payload.merge(
      "guid" => "hail-mary",
      "title" => "Andy Weir Project Hail Mary A Novel English Audiobook M4B",
      "downloadUrl" => "https://example.org/hail.nzb"
    )

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["query"] == "A Novel Andy Weir" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [ unrelated_payload ].to_json)
      full_title_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["query"] == "Andy Weir Project Hail Mary: A Novel" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [ correct_payload ].to_json)

      SearchJob.perform_now(request.id)

      assert_requested full_title_stub
      assert request.search_results.exists?(title: correct_payload["title"])
    end
  end

  test "does not search the title tail when it is only the book author" do
    book = Book.create!(
      title: "The Hound of the Baskervilles - Arthur Conan Doyle",
      author: "Arthur Conan Doyle",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)

    attempts = SearchJob.new.send(:generic_indexer_attempts, request)

    assert_nil attempts.find { |attempt| attempt.name == :tail_title }
    assert attempts.none? { |attempt| attempt.query.casecmp?("Arthur Conan Doyle Arthur Conan Doyle") }
    assert_equal "The Hound of the Baskervilles Arthur Conan Doyle",
      attempts.find { |attempt| attempt.name == :short_title }.query
  end

  test "tail_search_title mirrors short_search_title separator and guard rules" do
    job = SearchJob.new

    assert_equal "The hound of the Baskervilles",
      job.send(:tail_search_title, "The Works of A. Conan Doyle: The hound of the Baskervilles")
    assert_equal "The Final Empire", job.send(:tail_search_title, "Mistborn: The Final Empire")
    assert_equal "Volume Two", job.send(:tail_search_title, "The Series; Volume Two")
    assert_equal "Actual Title", job.send(:tail_search_title, "Collected Works – Actual Title")
    assert_equal "Actual Title", job.send(:tail_search_title, "Collected Works — Actual Title")
    assert_equal "Actual Title", job.send(:tail_search_title, "Collected Works - Actual Title")

    assert_nil job.send(:tail_search_title, "The Hound of the Baskervilles")
    assert_nil job.send(:tail_search_title, "")
    assert_nil job.send(:tail_search_title, "Foo: Bar")
    assert_nil job.send(:tail_search_title, "   ")
    assert_equal "Mistborn", job.send(:short_search_title, "Mistborn: The Final Empire")
  end

  test "keeps low-confidence broad results instead of returning an empty search" do
    book = Book.create!(
      title: "Signal Path",
      author: "Casey Vernon",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)
    weak_payload = prowlarr_result_payload.merge(
      "guid" => "signal-path-weak",
      "title" => "Signal Path [German]",
      "seeders" => 0
    )
    video_payload = prowlarr_result_payload.merge(
      "guid" => "signal-path-video",
      "title" => "Signal Path S01E03 1080p WEB-DL x264"
    )

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "search" && category_query_param?(req) }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "search" && !category_query_param?(req) }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ weak_payload, video_payload ].to_json
        )

      SearchJob.perform_now(request.id)
      request.reload

      threshold = SettingsService.get(:min_match_confidence)
      titles = request.search_results.pluck(:title)

      assert_includes titles, weak_payload["title"]
      assert_not_includes titles, video_payload["title"]
      assert_operator request.search_results.find_by!(guid: weak_payload["guid"]).confidence_score, :<, threshold
    end
  end

  test "video releases never count as strong matches" do
    SettingsService.set(:indexer_search_scope, "strict")
    book = Book.create!(
      title: "Signal Path",
      author: "Casey Vernon",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)
    video_payload = prowlarr_result_payload.merge(
      "guid" => "signal-path-video-strong",
      "title" => "Signal Path Casey Vernon S01E03 1080p WEB-DL x264"
    )

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      exact_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "Signal Path"
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ video_payload ].to_json
        )

      later_attempts_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] != "Signal Path"
        end
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      SearchJob.perform_now(request.id)

      assert_requested exact_stub
      assert_requested later_attempts_stub, at_least_times: 1
    end
  end

  test "uses categoryless Prowlarr fallback when categorized results are weak" do
    broad_payload = prowlarr_result_payload.merge(
      "guid" => "broad-strong-match",
      "title" => "#{@request.book.title} #{@request.book.author} EPUB",
      "categories" => [ { "id" => 7020, "name" => "Books/EBook" } ]
    )
    movie_payload = prowlarr_result_payload.merge(
      "guid" => "broad-movie-match",
      "title" => "#{@request.book.title} #{@request.book.author} Movie",
      "categories" => [ { "id" => 2000, "name" => "Movies" } ]
    )

    VCR.turned_off do
      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ prowlarr_result_payload ].to_json
        )

      categorized_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" && category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      broad_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == @request.book.title &&
            !category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ broad_payload, movie_payload ].to_json
        )

      SearchJob.perform_now(@request.id)
      @request.reload

      assert_requested structured_stub
      assert_requested categorized_stub, times: 3
      assert_requested broad_stub
      assert_includes @request.search_results.pluck(:title), broad_payload["title"]
      assert_not_includes @request.search_results.pluck(:title), movie_payload["title"]
    end
  end

  test "uses categoryless Prowlarr complement even when categorized audiobook result is strong" do
    book = Book.create!(
      title: "Strong Audio",
      author: "Narrator Author",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)
    payload = prowlarr_result_payload.merge(
      "guid" => "strong-audiobook-match",
      "title" => "Strong Audio Narrator Author Audiobook M4B"
    )
    broad_payload = prowlarr_result_payload.merge(
      "guid" => "broad-audiobook-match",
      "title" => "Strong Audio Narrator Author Audiobook Complete",
      "categories" => [ { "id" => 3010, "name" => "Audio/MP3" } ]
    )
    movie_payload = prowlarr_result_payload.merge(
      "guid" => "broad-audiobook-movie",
      "title" => "Strong Audio Narrator Author Movie",
      "categories" => [ { "id" => 2000, "name" => "Movies" } ]
    )

    VCR.turned_off do
      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ payload ].to_json
        )

      broad_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "Strong Audio" &&
            !category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ broad_payload, movie_payload ].to_json
        )

      SearchJob.perform_now(request.id)
      request.reload

      assert_requested structured_stub
      assert_requested broad_stub
      assert_equal [ broad_payload["title"], payload["title"] ].sort, request.search_results.pluck(:title).sort
      assert_not_includes request.search_results.pluck(:title), movie_payload["title"]
    end
  end

  test "keeps categorized results when categoryless Prowlarr complement fails" do
    payload = prowlarr_result_payload.merge(
      "guid" => "categorized-strong-match",
      "title" => "#{@request.book.title} #{@request.book.author} EPUB"
    )

    VCR.turned_off do
      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ payload ].to_json
        )

      categorized_generic_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == @request.book.title &&
            category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      broad_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == @request.book.title &&
            !category_query_param?(req)
        end
        .to_raise(Faraday::TimeoutError.new("timeout"))

      SearchJob.perform_now(@request.id)
      @request.reload

      assert_requested structured_stub
      assert_requested categorized_generic_stub
      assert_requested broad_stub, times: 2
      assert_equal [ payload["title"] ], @request.search_results.pluck(:title)
    end
  end

  test "does not use categoryless Prowlarr complement in strict scope" do
    SettingsService.set(:indexer_search_scope, "strict")
    payload = prowlarr_result_payload.merge(
      "guid" => "strict-categorized-match",
      "title" => "#{@request.book.title} #{@request.book.author} EPUB"
    )

    VCR.turned_off do
      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" && category_query_param?(req) }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ payload ].to_json
        )

      categorized_generic_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == @request.book.title &&
            category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      broad_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "search" && !category_query_param?(req) }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      SearchJob.perform_now(@request.id)
      @request.reload

      assert_requested structured_stub
      assert_requested categorized_generic_stub
      assert_not_requested broad_stub
      assert_equal [ payload["title"] ], @request.search_results.pluck(:title)
    end
  end

  test "uses custom category IDs for Prowlarr scope" do
    SettingsService.set(:indexer_search_scope, "custom")
    SettingsService.set(:indexer_custom_ebook_categories, "7050")

    VCR.turned_off do
      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "book" &&
            req.uri.query.to_s.include?("categories=7050")
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ prowlarr_result_payload ].to_json
        )

      stub_prowlarr_generic_search_empty

      SearchJob.perform_now(@request.id)
      @request.reload

      assert_requested structured_stub
      assert @request.search_results.any?
    end
  end

  test "uses no category parameter for unrestricted Prowlarr scope" do
    SettingsService.set(:indexer_search_scope, "unrestricted")
    ebook_payload = prowlarr_result_payload.merge(
      "guid" => "unrestricted-ebook",
      "title" => "#{@request.book.title} #{@request.book.author} EPUB",
      "categories" => [ { "id" => 7020, "name" => "Books/EBook" } ]
    )
    movie_payload = prowlarr_result_payload.merge(
      "guid" => "unrestricted-movie",
      "title" => "#{@request.book.title} #{@request.book.author} Movie",
      "categories" => [ { "id" => 2000, "name" => "Movies" } ]
    )

    VCR.turned_off do
      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "book" &&
            !category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ ebook_payload, movie_payload ].to_json
        )

      generic_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "search" && !category_query_param?(req) }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      SearchJob.perform_now(@request.id)
      @request.reload

      assert_requested structured_stub
      assert_requested generic_stub
      assert_equal [ ebook_payload["title"] ], @request.search_results.pluck(:title)
    end
  end

  test "unrestricted Prowlarr audiobook search falls back when strong structured results have incompatible categories" do
    SettingsService.set(:indexer_search_scope, "unrestricted")
    book = Book.create!(
      title: "Audio Scope",
      author: "Narrator Author",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)
    movie_payload = prowlarr_result_payload.merge(
      "guid" => "unrestricted-audio-movie",
      "title" => "Audio Scope Narrator Author Audiobook M4B",
      "categories" => [ { "id" => 2000, "name" => "Movies" } ]
    )
    audiobook_payload = prowlarr_result_payload.merge(
      "guid" => "unrestricted-audio-generic",
      "title" => "Audio Scope Narrator Author Audiobook M4B",
      "categories" => [ { "id" => 3010, "name" => "Audio/MP3" } ]
    )

    VCR.turned_off do
      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "book" &&
            !category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ movie_payload ].to_json
        )

      generic_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "Audio Scope" &&
            !category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ audiobook_payload ].to_json
        )

      SearchJob.perform_now(request.id)
      request.reload

      assert_requested structured_stub
      assert_requested generic_stub
      assert_equal [ audiobook_payload["title"] ], request.search_results.pluck(:title)
    end
  end

  test "supplements partial Prowlarr ebook results with generic title search" do
    book = Book.create!(
      title: "Frieren: Beyond Journey's End, Vol. 1",
      author: "Kanehito Yamada",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)
    structured_payload = prowlarr_result_payload.merge(
      "guid" => "mam-frieren-prelude",
      "title" => "Frieren: Beyond Journey's End -Prelude-, Vol. 1 by Mei Hachimoku [ENG / EPUB]",
      "indexer" => "MyAnonaMouse"
    )
    generic_payload = prowlarr_result_payload.merge(
      "guid" => "nyaa-frieren-v01",
      "title" => "Frieren - Beyond Journey's End v01 (2021) (Digital) (danke-Empire)",
      "indexer" => "Nyaa.si"
    )

    VCR.turned_off do
      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          query = req.uri.query_values["query"]
          req.uri.query_values["type"] == "book" &&
            query.include?("{title:Frieren: Beyond Journey's End, Vol. 1}") &&
            query.include?("{author:Kanehito Yamada}")
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ structured_payload ].to_json
        )

      generic_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "Frieren: Beyond Journey's End, Vol. 1" &&
            category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ generic_payload ].to_json
        )

      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] != "Frieren: Beyond Journey's End, Vol. 1" &&
            category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] == "Frieren: Beyond Journey's End, Vol. 1" &&
            !category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          req.uri.query_values["type"] == "search" &&
            req.uri.query_values["query"] != "Frieren: Beyond Journey's End, Vol. 1" &&
            !category_query_param?(req)
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      SearchJob.perform_now(request.id)
      request.reload

      assert_requested structured_stub
      assert_requested generic_stub
      assert_equal [
        "Frieren - Beyond Journey's End v01 (2021) (Digital) (danke-Empire)",
        "Frieren: Beyond Journey's End -Prelude-, Vol. 1 by Mei Hachimoku [ENG / EPUB]"
      ].sort,
        request.search_results.pluck(:title).sort
    end
  end

  test "sanitizes braces in structured Prowlarr query values" do
    book = Book.create!(
      title: "The {Brace} Book",
      author: "Author {Name}",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending)

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          query = req.uri.query_values["query"]
          req.uri.query_values["type"] == "book" &&
            query.include?("{title:The Brace Book}") &&
            query.include?("{author:Author Name}") &&
            !query.include?("{Brace}") &&
            !query.include?("{Name}")
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ prowlarr_result_payload ].to_json
        )
      stub_prowlarr_generic_search_empty

      SearchJob.perform_now(request.id)
      request.reload

      assert request.search_results.any?
    end
  end

  test "starts generic text search with title-only query for Jackett" do
    SettingsService.set(:indexer_provider, "jackett")
    SettingsService.set(:jackett_url, "http://localhost:9117")
    SettingsService.set(:jackett_api_key, "jackett-key")

    body = jackett_result_xml(
      title: "#{@request.book.title} #{@request.book.author} EPUB",
      guid: "jackett-title-first"
    )

    VCR.turned_off do
      stub_request(:get, %r{localhost:9117/api/v2\.0/indexers/all/results/torznab/api})
        .with do |req|
          query = req.uri.query_values["q"]
          req.uri.query_values["t"] == "search" &&
            query.include?(@request.book.title) &&
            !query.include?(@request.book.author)
        end
        .to_return(status: 200, body: body, headers: { "Content-Type" => "application/xml" })

      assert_nothing_raised do
        SearchJob.perform_now(@request.id)
      end
    end
  end

  test "uses categoryless Jackett fallback when categorized search is weak" do
    SettingsService.set(:indexer_provider, "jackett")
    SettingsService.set(:jackett_url, "http://localhost:9117")
    SettingsService.set(:jackett_api_key, "jackett-key")

    empty_body = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:torznab="http://torznab.com/schemas/2015/feed">
        <channel></channel>
      </rss>
    XML
    result_body = jackett_result_xml(
      title: "#{@request.book.title} #{@request.book.author} EPUB",
      guid: "jackett-broad-guid"
    )

    VCR.turned_off do
      categorized_stub = stub_request(:get, %r{localhost:9117/api/v2\.0/indexers/all/results/torznab/api})
        .with do |req|
          req.uri.query_values["t"] == "search" && category_query_param?(req)
        end
        .to_return(status: 200, body: empty_body, headers: { "Content-Type" => "application/xml" })

      broad_stub = stub_request(:get, %r{localhost:9117/api/v2\.0/indexers/all/results/torznab/api})
        .with do |req|
          req.uri.query_values["t"] == "search" &&
            req.uri.query_values["q"] == @request.book.title &&
            !category_query_param?(req)
        end
        .to_return(status: 200, body: result_body, headers: { "Content-Type" => "application/xml" })

      SearchJob.perform_now(@request.id)
      @request.reload

      assert_requested categorized_stub, times: 3
      assert_requested broad_stub
      assert_equal "#{@request.book.title} #{@request.book.author} EPUB", @request.search_results.first.title
    end
  end

  test "still appends author to Anna's Archive search query" do
    SettingsService.set(:prowlarr_api_key, "")
    result = AnnaArchiveClient::Result.new(
      md5: "0123456789abcdef0123456789abcdef",
      title: @request.book.title,
      author: @request.book.author,
      year: 2019,
      file_type: "epub",
      file_size: "5 MB",
      language: "en"
    )

    AnnaArchiveClient.stub :configured?, true do
      AnnaArchiveClient.stub :search, ->(query, file_types:, content_types:, **) {
        assert_includes query, @request.book.title
        assert_includes query, @request.book.author
        assert_equal AnnaArchiveClient::EBOOK_FILE_TYPES, file_types
        assert_equal AnnaArchiveClient::BOOK_CONTENT_TYPES, content_types
        [ result ]
      } do
        SearchJob.perform_now(@request.id)
        @request.reload

        assert_equal SearchResult::SOURCE_ANNA_ARCHIVE, @request.search_results.first.source
      end
    end
  end

  test "searches Anna's Archive for audiobooks using audio file types" do
    SettingsService.set(:prowlarr_api_key, "")
    book = Book.create!(
      title: "Anna's Audiobook",
      author: "Audio Author",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "en")
    result = AnnaArchiveClient::Result.new(
      md5: "11111111111111111111111111111111",
      title: book.title,
      author: book.author,
      year: 2024,
      file_type: "zip",
      file_size: "120 MB",
      language: "en"
    )

    AnnaArchiveClient.stub :configured?, true do
      AnnaArchiveClient.stub :search, ->(query, file_types:, content_types:, language:, **) {
        assert_includes query, book.title
        assert_includes query, book.author
        assert_includes query, "audiobook"
        assert_equal AnnaArchiveClient::AUDIOBOOK_FILE_TYPES, file_types
        assert_empty content_types
        assert_equal "en", language
        [ result ]
      } do
        SearchJob.perform_now(request.id)
      end
    end

    saved_result = request.reload.search_results.first
    assert_equal SearchResult::SOURCE_ANNA_ARCHIVE, saved_result.source
    assert_equal result.md5, saved_result.guid
    assert_includes saved_result.title, "[AUDIOBOOK ZIP]"
    assert_equal "en", saved_result.detected_language
    assert_operator saved_result.confidence_score, :>=, 90
  end

  test "handles unknown language code gracefully" do
    @request.update!(language: "xyz")

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| !req.uri.query_values["query"].include?("xyz") }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      assert_nothing_raised do
        SearchJob.perform_now(@request.id)
      end
    end
  end

  test "includes z-library results when enabled and anna is unavailable" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:zlibrary_enabled, true)
    SettingsService.set(:zlibrary_url, "https://z-library.sk")
    SettingsService.set(:zlibrary_email, "reader@example.com")
    SettingsService.set(:zlibrary_password, "secret")

    result = ZLibraryClient::Result.new(
      id: "999",
      hash: "deadbeef",
      title: "Z-Library Result",
      author: @request.book.author,
      year: 2024,
      file_type: "epub",
      file_size: 5_452_595,
      language: "en"
    )

    ZLibraryClient.stub :search, ->(query, language: nil, **) {
      assert_includes query, @request.book.title
      assert_equal "english", language
      [ result ]
    } do
      SearchJob.perform_now(@request.id)
    end

    @request.reload
    saved_result = @request.search_results.first
    assert_equal SearchResult::SOURCE_ZLIBRARY, saved_result.source
    assert_equal "999:deadbeef", saved_result.guid
    assert_equal "Z-Library", saved_result.indexer
  end

  test "continues to z-library when indexer URL is invalid" do
    SettingsService.set(:prowlarr_url, "localhost:9696")
    SettingsService.set(:prowlarr_api_key, "test-key")
    SettingsService.set(:anna_archive_enabled, false)
    SettingsService.set(:zlibrary_enabled, true)
    SettingsService.set(:zlibrary_url, "https://z-library.sk")
    SettingsService.set(:zlibrary_email, "reader@example.com")
    SettingsService.set(:zlibrary_password, "secret")

    result = ZLibraryClient::Result.new(
      id: "999",
      hash: "deadbeef",
      title: "Z-Library Result",
      author: @request.book.author,
      year: 2024,
      file_type: "epub",
      file_size: 5_452_595,
      language: "en"
    )

    ZLibraryClient.stub :search, [ result ] do
      assert_nothing_raised do
        SearchJob.perform_now(@request.id)
      end
    end

    @request.reload
    assert_equal SearchResult::SOURCE_ZLIBRARY, @request.search_results.first.source
    assert @request.attention_needed?
  end

  test "includes z-library results when anna archive returns no results" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:anna_archive_enabled, true)
    SettingsService.set(:anna_archive_api_key, "aa-key")
    SettingsService.set(:zlibrary_enabled, true)
    SettingsService.set(:zlibrary_url, "https://z-library.sk")
    SettingsService.set(:zlibrary_email, "reader@example.com")
    SettingsService.set(:zlibrary_password, "secret")

    result = ZLibraryClient::Result.new(
      id: "999",
      hash: "deadbeef",
      title: "Z-Library Result",
      author: @request.book.author,
      year: 2024,
      file_type: "epub",
      file_size: 5_452_595,
      language: "en"
    )

    AnnaArchiveClient.stub :search, [] do
      ZLibraryClient.stub :search, [ result ] do
        SearchJob.perform_now(@request.id)
      end
    end

    @request.reload
    saved_result = @request.search_results.first
    assert_equal SearchResult::SOURCE_ZLIBRARY, saved_result.source
    assert_equal "999:deadbeef", saved_result.guid
  end

  test "includes results from both anna archive and z-library" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:anna_archive_enabled, true)
    SettingsService.set(:anna_archive_api_key, "aa-key")
    SettingsService.set(:zlibrary_enabled, true)
    SettingsService.set(:zlibrary_url, "https://z-library.sk")
    SettingsService.set(:zlibrary_email, "reader@example.com")
    SettingsService.set(:zlibrary_password, "secret")

    anna_result = AnnaArchiveClient::Result.new(
      md5: "22222222222222222222222222222222",
      title: @request.book.title,
      author: @request.book.author,
      year: 2019,
      file_type: "epub",
      file_size: "5 MB",
      language: "en"
    )
    zlibrary_result = ZLibraryClient::Result.new(
      id: "999",
      hash: "deadbeef",
      title: "Z-Library Result",
      author: @request.book.author,
      year: 2024,
      file_type: "epub",
      file_size: 5_452_595,
      language: "en"
    )

    AnnaArchiveClient.stub :search, [ anna_result ] do
      ZLibraryClient.stub :search, [ zlibrary_result ] do
        SearchJob.perform_now(@request.id)
      end
    end

    @request.reload
    sources = @request.search_results.pluck(:source)
    assert_includes sources, SearchResult::SOURCE_ANNA_ARCHIVE
    assert_includes sources, SearchResult::SOURCE_ZLIBRARY
  end

  test "marks request not found when anna archive and z-library return no results" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:anna_archive_enabled, true)
    SettingsService.set(:anna_archive_api_key, "aa-key")
    SettingsService.set(:zlibrary_enabled, true)
    SettingsService.set(:zlibrary_url, "https://z-library.sk")
    SettingsService.set(:zlibrary_email, "reader@example.com")
    SettingsService.set(:zlibrary_password, "secret")

    AnnaArchiveClient.stub :search, [] do
      ZLibraryClient.stub :search, [] do
        SearchJob.perform_now(@request.id)
      end
    end

    @request.reload
    assert @request.not_found?
    direct_sources = [ SearchResult::SOURCE_ANNA_ARCHIVE, SearchResult::SOURCE_ZLIBRARY ]
    assert @request.search_results.none? { |result| direct_sources.include?(result.source) }
  end

  test "marks z-library as a valid configured source" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:zlibrary_enabled, true)
    SettingsService.set(:zlibrary_url, "https://z-library.sk")
    SettingsService.set(:zlibrary_email, "reader@example.com")
    SettingsService.set(:zlibrary_password, "secret")

    ZLibraryClient.stub :search, [] do
      SearchJob.perform_now(@request.id)
    end

    @request.reload
    assert @request.not_found?
    assert_not @request.attention_needed?
  end

  test "includes librivox results for audiobook requests" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:librivox_enabled, true)
    book = books(:audiobook_acquired)
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "en")
    result = LibrivoxClient::Result.new(
      id: "253",
      title: "Pride and Prejudice",
      author: "Jane Austen",
      language: "en",
      year: "1813",
      file_type: "audiobook zip",
      download_url: "https://archive.org/compress/pride_and_prejudice_librivox/formats=64KBPS%20MP3",
      info_url: "https://librivox.org/pride-and-prejudice-by-jane-austen/",
      duration: "13:06:44"
    )

    LibrivoxClient.stub :search, ->(title:, author:, language: nil, **) {
      assert_equal book.title, title
      assert_equal book.author, author
      assert_equal "en", language
      [ result ]
    } do
      SearchJob.perform_now(request.id)
    end

    request.reload
    saved_result = request.search_results.first
    assert_equal SearchResult::SOURCE_LIBRIVOX, saved_result.source
    assert_equal "librivox:253", saved_result.guid
    assert_equal "LibriVox", saved_result.indexer
    assert_equal result.download_url, saved_result.download_url
    assert_includes saved_result.title, "[AUDIOBOOK ZIP]"
  end

  test "includes Project Gutenberg results for ebook requests" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:gutenberg_enabled, true)
    result = GutenbergClient::Result.new(
      id: "1342",
      title: "Pride and Prejudice",
      author: "Austen, Jane",
      language: "en",
      year: nil,
      file_type: "epub",
      download_url: "https://www.gutenberg.org/ebooks/1342.epub3.images?download=1",
      info_url: "https://www.gutenberg.org/ebooks/1342"
    )

    GutenbergClient.stub :search, ->(title:, author:, language: nil, **) {
      assert_equal @request.book.title, title
      assert_equal @request.book.author, author
      assert_equal "en", language
      [ result ]
    } do
      SearchJob.perform_now(@request.id)
    end

    @request.reload
    saved_result = @request.search_results.first
    assert_equal SearchResult::SOURCE_GUTENBERG, saved_result.source
    assert_equal "gutenberg:1342", saved_result.guid
    assert_equal "Project Gutenberg", saved_result.indexer
    assert_equal result.download_url, saved_result.download_url
    assert_equal "en", saved_result.detected_language
    assert_includes saved_result.title, "[EPUB]"
  end

  test "includes custom acquisition provider results" do
    SettingsService.set(:prowlarr_api_key, "")
    provider = AcquisitionProvider.create!(
      name: "Local Provider",
      url: "http://provider.test",
      supports_ebooks: true,
      supports_audiobooks: false
    )

    VCR.turned_off do
      stub_request(:post, "http://provider.test/search")
        .with do |request|
          body = JSON.parse(request.body)
          body["book"]["title"] == @request.book.title &&
            body["book"]["book_type"] == "ebook"
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            results: [
              {
                id: "provider-1",
                title: "The Pending Ebook",
                author: "Another Author",
                format: "epub",
                language: "en",
                size_bytes: 1000,
                download_type: "direct",
                info_url: "https://provider.test/books/provider-1"
              }
            ]
          }.to_json
        )

      SearchJob.perform_now(@request.id)
    end

    @request.reload
    saved_result = @request.search_results.first
    assert_equal SearchResult::SOURCE_CUSTOM, saved_result.source
    assert_equal provider, saved_result.acquisition_provider
    assert_equal "provider-1", saved_result.provider_result_id
    assert_equal "custom:#{provider.id}:provider-1", saved_result.guid
    assert_equal "direct", saved_result.download_type
    assert saved_result.downloadable?
  end

  test "heartbeats a long provider sequence so the watchdog does not preempt healthy work" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:anna_archive_enabled, false)
    providers = 16.times.map { |index| OpenStruct.new(name: "Slow Provider #{index}") }
    provider_scope = Object.new
    provider_scope.define_singleton_method(:for_book_type) { |*| self }
    provider_scope.define_singleton_method(:by_priority) { self }
    provider_scope.define_singleton_method(:to_a) { providers }
    searched = []
    job = SearchJob.new
    slow_search = lambda do |_request, provider|
      travel 2.minutes
      RequestQueueJob.new.send(:recover_stale_searches)
      searched << provider.name
      []
    end

    AcquisitionProvider.stub(:enabled, provider_scope) do
      job.stub(:search_custom_provider, slow_search) do
        assert_no_enqueued_jobs only: SearchJob do
          job.send(:perform_search, @request.id)
        end
      end
    end

    assert_equal providers.map(&:name), searched
    assert @request.reload.not_found?
    assert_nil @request.search_claimed_at
  end

  test "heartbeats inside a mirror-rotating built-in search" do
    SettingsService.set(:prowlarr_api_key, "")
    mirror_attempts = 0
    slow_mirror_search = lambda do |_query, after_attempt:, **_kwargs|
      16.times do
        travel 2.minutes
        RequestQueueJob.new.send(:recover_stale_searches)
        mirror_attempts += 1
        assert after_attempt.call
      end
      []
    end

    AnnaArchiveClient.stub(:configured?, true) do
      AnnaArchiveClient.stub(:search, slow_mirror_search) do
        assert_no_enqueued_jobs only: SearchJob do
          SearchJob.perform_now(@request.id)
        end
      end
    end

    assert_equal 16, mirror_attempts
    assert @request.reload.not_found?
    assert_nil @request.search_claimed_at
  end

  test "heartbeat stops a superseded worker before the next provider" do
    job = SearchJob.new
    generation = job.send(:claim_search!, @request)
    original_claim = @request.reload.search_claimed_at

    travel 1.minute
    assert job.send(:heartbeat_search!, @request, generation)
    assert_operator @request.reload.search_claimed_at, :>, original_claim

    @request.refresh_search!

    assert_not job.send(:heartbeat_search!, @request, generation)
    assert @request.reload.pending?
  end

  test "skips unavailable custom acquisition provider results" do
    SettingsService.set(:prowlarr_api_key, "")
    provider = AcquisitionProvider.create!(
      name: "Availability Provider",
      url: "http://availability-provider.test",
      supports_ebooks: true,
      supports_audiobooks: false
    )

    VCR.turned_off do
      stub_request(:post, "http://availability-provider.test/search")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            results: [
              {
                id: "provider-available",
                title: "Available Provider Result",
                format: "epub",
                direct_url: "https://files.test/available.epub",
                availability: "available"
              },
              {
                id: "provider-unavailable",
                title: "Unavailable Provider Result",
                format: "epub",
                direct_url: "https://files.test/unavailable.epub",
                availability: "temporarily_unavailable"
              }
            ]
          }.to_json
        )

      SearchJob.perform_now(@request.id)
    end

    @request.reload
    assert_equal [ "provider-available" ], @request.search_results.pluck(:provider_result_id)
    saved_result = @request.search_results.first
    assert_equal provider, saved_result.acquisition_provider
    assert_equal "direct", saved_result.download_type
    assert saved_result.downloadable?
  end

  test "skips Project Gutenberg for audiobook requests" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:gutenberg_enabled, true)
    book = books(:audiobook_acquired)
    request = Request.create!(book: book, user: users(:one), status: :pending)

    GutenbergClient.stub :search, ->(*) { flunk "Project Gutenberg should only be searched for ebooks" } do
      SearchJob.perform_now(request.id)
    end

    request.reload
    assert request.attention_needed?
    assert_includes request.issue_description, "No search sources configured"
  end

  test "skips librivox for ebook requests" do
    SettingsService.set(:prowlarr_api_key, "")
    SettingsService.set(:librivox_enabled, true)

    LibrivoxClient.stub :search, ->(*) { flunk "LibriVox should only be searched for audiobooks" } do
      SearchJob.perform_now(@request.id)
    end

    @request.reload
    assert @request.attention_needed?
    assert_includes @request.issue_description, "No search sources configured"
  end

  test "uses jackett when explicitly selected as the indexer provider" do
    SettingsService.set(:indexer_provider, "jackett")
    SettingsService.set(:jackett_url, "http://localhost:9117")
    SettingsService.set(:jackett_api_key, "jackett-key")

    body = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:torznab="http://torznab.com/schemas/2015/feed">
        <channel>
          <item>
            <title>Jackett Search Result</title>
            <guid>jackett-guid-1</guid>
            <link>https://example.com/details/1</link>
            <jackettindexer>JackettBooks</jackettindexer>
            <enclosure url="magnet:?xt=urn:btih:jackett1" length="12345" type="application/x-bittorrent" />
            <torznab:attr name="seeders" value="12" />
          </item>
        </channel>
      </rss>
    XML

    VCR.turned_off do
      stub_request(:get, %r{localhost:9117/api/v2\.0/indexers/all/results/torznab/api})
        .with(query: hash_including("apikey" => "jackett-key", "t" => "search"))
        .to_return(status: 200, body: body, headers: { "Content-Type" => "application/xml" })

      SearchJob.perform_now(@request.id)
      @request.reload

      assert @request.search_results.any?
      assert_equal SearchResult::SOURCE_JACKETT, @request.search_results.first.source
      assert_equal "JackettBooks", @request.search_results.first.indexer
    end
  end

  test "uses newznab when explicitly selected as the indexer provider" do
    SettingsService.set(:indexer_provider, "newznab")
    SettingsService.set(:newznab_url, "http://localhost:5076")
    SettingsService.set(:newznab_api_key, "newznab-key")

    body = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:newznab="http://www.newznab.com/DTD/2010/feeds/attributes/">
        <channel>
          <item>
            <title>Newznab Search Result</title>
            <guid>newznab-guid-1</guid>
            <link>https://example.com/details/1</link>
            <enclosure url="http://localhost:5076/getnzb/api/1?apikey=newznab-key" length="12345" type="application/x-nzb" />
            <newznab:attr name="hydraIndexerName" value="NZBHydra Books" />
          </item>
        </channel>
      </rss>
    XML

    VCR.turned_off do
      stub_request(:get, "http://localhost:5076/api")
        .with(query: hash_including("apikey" => "newznab-key", "t" => "search"))
        .to_return(status: 200, body: body, headers: { "Content-Type" => "application/xml" })

      SearchJob.perform_now(@request.id)
      @request.reload

      assert @request.search_results.any?
      assert_equal SearchResult::SOURCE_NEWZNAB, @request.search_results.first.source
      assert_equal "NZBHydra Books", @request.search_results.first.indexer
      assert @request.search_results.first.usenet?
    end
  end

  test "keeps an oversized Newznab match visible when another release clears the broad filter" do
    SettingsService.set(:indexer_provider, "newznab")
    SettingsService.set(:newznab_url, "http://localhost:5076")
    SettingsService.set(:newznab_api_key, "newznab-key")
    SettingsService.set(:indexer_search_scope, "broad")
    SettingsService.set(:min_match_confidence, 50)
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 40)
    SettingsService.set(:ebook_min_file_size, "")
    SettingsService.set(:ebook_max_file_size, "20 MB")
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])

    book = Book.create!(title: "The Name of the Rose", author: "Umberto Eco", book_type: :ebook)
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "en")
    title = "The Name of the Rose - Umberto Eco EPUB"
    score_for = lambda do |size_bytes|
      ReleaseScorer.score(
        SearchResult.new(
          title: title,
          download_url: "http://localhost:5076/getnzb/preview",
          size_bytes: size_bytes
        ),
        request
      )
    end
    oversized_score = score_for.call(80.megabytes)
    within_score = score_for.call(5.megabytes)
    threshold = SettingsService.get(:min_match_confidence)

    assert_equal 88, within_score.total
    assert_equal 88, oversized_score.total - oversized_score.breakdown[:file_size_adjustment]
    assert_equal 48, oversized_score.total
    assert_operator oversized_score.total, :<, threshold
    assert_operator within_score.total, :>=, threshold
    refute oversized_score.breakdown[:auto_select_allowed]
    assert within_score.breakdown[:auto_select_allowed]

    empty_body = "<rss><channel></channel></rss>"
    matches = newznab_results_xml([
      { title: title, guid: "rose-80mb", size_bytes: 80.megabytes },
      { title: title, guid: "rose-5mb", size_bytes: 5.megabytes }
    ])

    VCR.turned_off do
      stub_request(:get, "http://localhost:5076/api")
        .with(query: hash_including("t" => "search"))
        .to_return do |req|
          body = if req.uri.query_values["q"] == book.title && !category_query_param?(req)
            matches
          else
            empty_body
          end
          { status: 200, body: body, headers: { "Content-Type" => "application/xml" } }
        end

      assert_enqueued_with(job: DownloadJob) do
        SearchJob.perform_now(request.id)
      end
      assert_requested(
        :get,
        "http://localhost:5076/api",
        times: 1,
        query: hash_including("q" => book.title, "t" => "search")
      ) do |req|
        !category_query_param?(req)
      end
    end

    request.reload
    oversized = request.search_results.find_by(guid: "rose-80mb")
    within = request.search_results.find_by(guid: "rose-5mb")

    assert oversized, "oversized release should stay available for manual review"
    assert within
    assert_equal oversized_score.total, oversized.confidence_score
    assert_equal within_score.total, within.confidence_score
    assert_equal "above_max", oversized.score_breakdown["file_size_status"]
    assert_equal ReleaseScorer::FILE_SIZE_OUT_OF_RANGE_PENALTY, oversized.file_size_adjustment
    assert_equal "Size -40 (too large)", oversized.file_size_adjustment_label
    refute oversized.auto_select_allowed_by_preferences?
    assert_equal "within", within.score_breakdown["file_size_status"]
    assert_equal 0, within.file_size_adjustment
    assert within.auto_select_allowed_by_preferences?
    assert_equal [ within, oversized ], request.search_results.best_first.to_a
    assert within.selected?
    assert oversized.rejected?
    assert oversized.downloadable?
  end

  test "normalized search title treats cross-language volume markers like english ones" do
    job = SearchJob.new
    expected = job.send(:normalized_search_title, "The Witcher Book 2")

    assert_equal "the witcher 2", expected
    [
      "The Witcher Tome 2",
      "The Witcher Partie 2",
      "The Witcher Livre 2",
      "The Witcher T2",
      "The Witcher T.2",
      "The Witcher T02",
      "The Witcher Band 2",
      "The Witcher Teil 2",
      "The Witcher Buch 2",
      "The Witcher Tomo 2",
      "The Witcher Parte 2",
      "The Witcher Libro 2",
      "The Witcher Livro 2",
      "The Witcher Volumen 2",
      "The Witcher Deel 2",
      "The Witcher Boek 2",
      "The Witcher Том 2",
      "The Witcher Часть 2",
      "The Witcher Книга 2",
      "The Witcher Выпуск 2",
      "The Witcher Tome II",
      "The Witcher Part. 2",
      "The Witcher Volume 2"
    ].each do |title|
      assert_equal expected, job.send(:normalized_search_title, title), title
    end
    assert_equal "3 1", job.send(:normalized_search_title, "Tome 3 Partie 1")
    assert_equal job.send(:normalized_search_title, "Book 3 Part 1"), job.send(:normalized_search_title, "Tome 3 Partie 1")
    assert_equal "3 2", job.send(:normalized_search_title, "Tome 3 Partie 2")
  end

  test "normalized search title leaves ordinary words that are not volume markers" do
    job = SearchJob.new

    assert_equal "band of brothers", job.send(:normalized_search_title, "Band of Brothers")
    assert_equal "la parte oscura del libro", job.send(:normalized_search_title, "La parte oscura del libro")
    assert_equal "the book thief", job.send(:normalized_search_title, "The Book Thief")
    assert_equal "dont i know you", job.send(:normalized_search_title, "Don't I Know You?")
    assert_equal "buchi neri", job.send(:normalized_search_title, "Buchi neri")
  end

  test "normalized search title folds punctuation before reading volume markers" do
    job = SearchJob.new

    assert_equal job.send(:normalized_search_title, "Bleach Volume 2"), job.send(:normalized_search_title, "Bleach Vol. #2")
    assert_equal job.send(:normalized_search_title, "Dune Part 2"), job.send(:normalized_search_title, "Dune Part-2")
    assert_equal job.send(:normalized_search_title, "Series Volume 2"), job.send(:normalized_search_title, "Series T2")
    assert_equal job.send(:normalized_search_title, "Series Volume 2"), job.send(:normalized_search_title, "Series T.2")
    assert_equal job.send(:normalized_search_title, "Series Volume 2"), job.send(:normalized_search_title, "Series T02")
  end

  test "normalized search title does not read author initials as a volume" do
    job = SearchJob.new

    assert_equal "t c boyle stories", job.send(:normalized_search_title, "T. C. Boyle Stories")
    assert_equal "series 2", job.send(:normalized_search_title, "Series T2")
    assert_equal "series 2", job.send(:normalized_search_title, "Series T.2")
    assert_equal "series 2", job.send(:normalized_search_title, "Series T02")
  end

  test "keeps the original words beside a stripped single-letter roman for jackett" do
    SettingsService.set(:indexer_provider, "jackett")
    SettingsService.set(:jackett_url, "http://localhost:9117")
    SettingsService.set(:jackett_api_key, "jackett-key")
    SettingsService.set(:indexer_search_scope, "strict")
    book = Book.create!(
      title: "The Book I Wish You Had Read (and Your Children Will Be Glad That You Did)",
      author: "Example Author",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "en")
    queries = SearchJob.new.send(:generic_indexer_attempts, request).map(&:query)
    release_title = "The Book I Wish You Had Read Example Author EPUB"

    assert_includes queries, "the book i wish you had read"
    assert_includes queries, "the 1 wish you had read"

    empty_body = <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:torznab="http://torznab.com/schemas/2015/feed">
        <channel></channel>
      </rss>
    XML

    VCR.turned_off do
      stub_request(:get, %r{localhost:9117/api/v2\.0/indexers/all/results/torznab/api})
        .to_return(status: 200, body: empty_body, headers: { "Content-Type" => "application/xml" })
      words_stub = stub_request(:get, %r{localhost:9117/api/v2\.0/indexers/all/results/torznab/api})
        .with { |req| req.uri.query_values["q"] == "the book i wish you had read" }
        .to_return(
          status: 200,
          body: jackett_result_xml(title: release_title, guid: "book-i-wish"),
          headers: { "Content-Type" => "application/xml" }
        )

      SearchJob.perform_now(request.id)
      request.reload

      assert_requested words_stub
      assert_includes request.search_results.pluck(:title), release_title
    end
  end

  test "strong_indexer_match? does not stop search on an ineligible derivative when auto-select is enabled" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:min_match_confidence, 70)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    book = Book.create!(title: "Pride and Prejudice", author: "Jane Austen", book_type: :ebook)
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "en")
    derivative = tagged_indexer_result(
      guid: "derivative-1",
      title: "Pride and Prejudice and Zombies - Jane Austen English EPUB"
    )
    original = tagged_indexer_result(
      guid: "original-1",
      title: "Pride and Prejudice - Jane Austen English EPUB"
    )
    job = SearchJob.new

    assert_not job.send(:strong_indexer_match?, [ derivative ], request)
    assert job.send(:strong_indexer_match?, [ original ], request)

    SettingsService.set(:auto_select_enabled, false)
    assert job.send(:strong_indexer_match?, [ derivative ], request)
  end

  test "generic indexer search preserves earlier results when a follow-up attempt raises authentication error" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:min_match_confidence, 70)
    SettingsService.set(:ebook_approved_formats, [ "epub" ])
    book = Book.create!(title: "Pride and Prejudice", author: "Jane Austen", book_type: :ebook)
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "en")
    pdf_result = IndexerClients::Result.new(
      guid: "pdf-1",
      title: "Pride and Prejudice - Jane Austen [PDF] [English]",
      indexer: "TestIndexer",
      size_bytes: 1.megabyte,
      seeders: 10,
      leechers: 0,
      download_url: "https://downloads.example/pdf-1",
      magnet_url: nil,
      info_url: "https://indexer.example/pdf-1",
      published_at: Time.current
    )
    attempts = [
      SearchJob::SearchAttempt.new(name: :primary, query: "Pride and Prejudice Jane Austen", score_penalty: 0),
      SearchJob::SearchAttempt.new(name: :fallback, query: "Pride and Prejudice", score_penalty: 0)
    ]
    calls = 0
    job = SearchJob.new

    results = IndexerClient.stub(:search, lambda { |_query, **_kwargs|
      calls += 1
      raise IndexerClients::Base::AuthenticationError, "HTTP 403" if calls > 1

      [ pdf_result ]
    }) do
      job.send(:search_generic_indexer_attempts, request, categories: [], attempts: attempts)
    end

    assert_equal 2, calls
    assert_equal [ "pdf-1" ], results.map { |entry| entry[:result].guid }

    SettingsService.set(:indexer_search_scope, "unrestricted")
    unrestricted_calls = 0
    unrestricted_results = IndexerClient.stub(:search, lambda { |_query, **_kwargs|
      unrestricted_calls += 1
      raise IndexerClients::Base::AuthenticationError, "HTTP 403" if unrestricted_calls > 1

      [ pdf_result ]
    }) do
      job.send(:search_generic_indexer_attempts, request, categories: [], attempts: attempts)
    end

    assert_equal 2, unrestricted_calls
    assert_equal [ "pdf-1" ], unrestricted_results.map { |entry| entry[:result].guid }
  end

  test "generic indexer search surfaces authentication error when unrestricted earlier results are all filtered out" do
    SettingsService.set(:indexer_search_scope, "unrestricted")
    SettingsService.set(:auto_select_enabled, true)
    book = Book.create!(title: "Pride and Prejudice", author: "Jane Austen", book_type: :ebook)
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "en")
    video_result = IndexerClients::Result.new(
      guid: "video-1",
      title: "Pride and Prejudice 2005 1080p BluRay",
      indexer: "TestIndexer",
      size_bytes: 2.gigabytes,
      seeders: 50,
      leechers: 0,
      download_url: "https://downloads.example/video-1",
      magnet_url: nil,
      info_url: "https://indexer.example/video-1",
      published_at: Time.current
    )
    attempts = [
      SearchJob::SearchAttempt.new(name: :primary, query: "Pride and Prejudice Jane Austen", score_penalty: 0),
      SearchJob::SearchAttempt.new(name: :fallback, query: "Pride and Prejudice", score_penalty: 0)
    ]
    calls = 0
    job = SearchJob.new

    assert_raises(IndexerClients::Base::AuthenticationError) do
      IndexerClient.stub(:search, lambda { |_query, **_kwargs|
        calls += 1
        raise IndexerClients::Base::AuthenticationError, "HTTP 403" if calls > 1

        [ video_result ]
      }) do
        job.send(:search_generic_indexer_attempts, request, categories: [], attempts: attempts)
      end
    end

    assert_equal 2, calls
  end

  private

  def tagged_indexer_result(guid:, title:)
    {
      source: SearchResult::SOURCE_PROWLARR,
      result: IndexerClients::Result.new(
        guid: guid,
        title: title,
        indexer: "TestIndexer",
        size_bytes: 1.megabyte,
        seeders: 10,
        leechers: 0,
        download_url: "https://downloads.example/#{guid}",
        magnet_url: nil,
        info_url: "https://indexer.example/#{guid}",
        published_at: Time.current
      )
    }
  end

  test "uses only localized title from combined title/original pattern in indexer search" do
    book = Book.new(title: "La Nena / The Girl")

    assert_equal "La Nena", SearchJob.new.send(:search_title, book)
  end

  test "preserves original title when no slash separator is present" do
    book = Book.new(title: "The Girl with the Dragon Tattoo")

    assert_equal "The Girl with the Dragon Tattoo", SearchJob.new.send(:search_title, book)
  end

  test "handles titles with slashes that are not combined title separators" do
    book = Book.new(title: "AC/DC: The Stories Behind the Songs")

    assert_equal "AC/DC: The Stories Behind the Songs", SearchJob.new.send(:search_title, book)
  end

  test "retains both components and the combined title in generic indexer fallback attempts" do
    book = Book.create!(title: "La Nena / The Girl", author: "Carmen Mola", book_type: :ebook)
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "en")

    queries = SearchJob.new.send(:generic_indexer_attempts, request).map(&:query)

    assert queries.any? { |query| query.include?("La Nena") && !query.include?(" / ") }
    assert queries.any? { |query| query.include?("The Girl") && !query.include?(" / ") }
    assert queries.any? { |query| query.include?("La Nena / The Girl") }
  end

  test "bounds combined-title indexer attempts and prioritizes exact aliases" do
    book = Book.create!(
      title: "Saga XII / Saga 12",
      author: "Example Author",
      book_type: :ebook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "de")

    attempts = SearchJob.new.send(:generic_indexer_attempts, request)

    assert_operator attempts.size, :<=, SearchJob::MAX_GENERIC_SEARCH_ATTEMPTS
    assert_equal(
      [
        "Saga XII DE",
        "Saga XII Example Author DE",
        "Saga 12 DE",
        "Saga 12 Example Author DE",
        "Saga XII / Saga 12 DE",
        "Saga XII / Saga 12 Example Author DE"
      ],
      attempts.first(6).map(&:query)
    )

    broad_attempts = SearchJob.new.send(:broad_generic_indexer_attempts, request)
    assert_operator broad_attempts.size, :<=, SearchJob::MAX_BROAD_SEARCH_ATTEMPTS
    assert_includes broad_attempts.map(&:query), "Saga 12"
  end

  test "tries the original title with single-query providers after an empty localized result" do
    book = Book.create!(
      title: "La Nena / The Girl",
      author: "Carmen Mola",
      book_type: :audiobook
    )
    request = Request.create!(book: book, user: users(:one), status: :pending, language: "en")
    result = LibrivoxClient::Result.new(
      id: "combined-title",
      title: "The Girl",
      author: book.author,
      language: "en",
      year: "2022",
      file_type: "audiobook zip",
      download_url: "https://example.com/the-girl.zip",
      info_url: "https://example.com/the-girl",
      duration: "01:00:00"
    )
    searched_titles = []
    search = lambda do |title:, **|
      searched_titles << title
      title == "The Girl" ? [ result ] : []
    end

    tagged = LibrivoxClient.stub(:search, search) do
      SearchJob.new.send(:search_librivox, request)
    end

    assert_equal [ "La Nena", "The Girl" ], searched_titles
    assert_equal [ result ], tagged.map { |entry| entry[:result] }
  end

  test "marks request for attention with indexer_backoff event instead of not_found when all Prowlarr indexers are in backoff" do
    retry_at = 2.hours.from_now

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "indexerId" => 1, "disabledTill" => retry_at.utc.iso8601 } ].to_json
        )
      search_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      SearchJob.perform_now(@request.id)
      assert_not_requested search_stub
    end

    @request.reload
    assert_not @request.not_found?
    assert @request.attention_needed?
    assert @request.next_retry_at.present?
    assert_in_delta retry_at, @request.next_retry_at, 1.second
    assert_equal 0, @request.retry_count
    event = @request.request_events.find_by!(event_type: "indexer_backoff", source: "prowlarr")
    assert_equal [ "StructuredIndexer" ], event.details["backed_off_indexers"]
    assert_equal retry_at.utc.iso8601, event.details["earliest_retry_at"]
  end

  test "requeues request deferred for indexer backoff once retry is due" do
    retry_at = 2.hours.from_now

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "indexerId" => 1, "disabledTill" => retry_at.utc.iso8601 } ].to_json
        )
      stub_prowlarr_search_empty

      SearchJob.perform_now(@request.id)
    end

    travel_to(retry_at + 1.minute) do
      assert_enqueued_with(job: SearchJob, args: [ @request.id ]) do
        RequestQueueJob.perform_now
      end
    end

    @request.reload
    assert @request.pending?
    assert_not @request.attention_needed?
    assert_nil @request.next_retry_at
  end

  test "clears indexer_backoff diagnostic event when a subsequent search succeeds without backoff" do
    RequestEvent.record_latest!(
      request: @request,
      event_type: "indexer_backoff",
      source: "prowlarr",
      level: :warn,
      message: "All 1 configured Prowlarr indexer in backoff",
      details: { backed_off_indexers: [ "StructuredIndexer" ], earliest_retry_at: 1.hour.from_now.utc.iso8601 }
    )

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
      stub_prowlarr_search_empty

      SearchJob.perform_now(@request.id)
    end

    assert_empty @request.reload.request_events.where(event_type: "indexer_backoff", source: "prowlarr")
  end

  test "stops generic Prowlarr attempts and marks for attention on HTTP 429" do
    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
      generic_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "search" }
        .to_return(status: 429, body: "", headers: { "Content-Type" => "application/json" })

      SearchJob.perform_now(@request.id)

      assert_requested generic_stub, times: 1
    end

    @request.reload
    assert @request.attention_needed?
    assert_includes @request.issue_description, "429"
    assert_not @request.not_found?
  end

  test "surfaces indexer_backoff instead of not_found when indexer enters backoff during search" do
    retry_at = 2.hours.from_now

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return(
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json },
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [ { "indexerId" => 1, "disabledTill" => retry_at.utc.iso8601 } ].to_json }
        )
      stub_prowlarr_search_empty

      SearchJob.perform_now(@request.id)
    end

    @request.reload
    assert_not @request.not_found?
    assert @request.attention_needed?
    assert @request.next_retry_at.present?
    assert @request.request_events.exists?(event_type: "indexer_backoff", source: "prowlarr")
  end

  test "surfaces indexer_backoff when indexer enters backoff during generic fallback search" do
    retry_at = 2.hours.from_now

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return(
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json },
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json },
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [ { "indexerId" => 1, "disabledTill" => retry_at.utc.iso8601 } ].to_json }
        )
      stub_prowlarr_search_empty

      SearchJob.perform_now(@request.id)
    end

    @request.reload
    assert_not @request.not_found?
    assert @request.attention_needed?
    assert @request.request_events.exists?(event_type: "indexer_backoff", source: "prowlarr")
  end

  test "surfaces HTTP 429 from indexerstatus instead of not_found" do
    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return(status: 429, body: "", headers: { "Content-Type" => "application/json" })
      stub_prowlarr_search_empty

      SearchJob.perform_now(@request.id)
    end

    @request.reload
    assert_not @request.not_found?
    assert @request.attention_needed?
    assert @request.next_retry_at.present?
    assert @request.request_events.exists?(event_type: "indexer_backoff", source: "prowlarr")
  end

  test "preserves Anna's Archive bot protection message while scheduling Prowlarr backoff retry" do
    retry_at = 2.hours.from_now

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "indexerId" => 1, "disabledTill" => retry_at.utc.iso8601 } ].to_json
        )
      stub_prowlarr_search_empty

      AnnaArchiveClient.stub :configured?, true do
        AnnaArchiveClient.stub :search, ->(*, **) { raise AnnaArchiveClient::BotProtectionError, "Configure FlareSolverr" } do
          SearchJob.perform_now(@request.id)
        end
      end
    end

    @request.reload
    assert_not @request.not_found?
    assert @request.attention_needed?
    assert_equal "Configure FlareSolverr", @request.issue_description
    assert_in_delta retry_at, @request.next_retry_at, 1.second
    assert @request.request_events.exists?(event_type: "indexer_backoff", source: "prowlarr")

    travel_to(retry_at + 1.minute) do
      assert_enqueued_with(job: SearchJob, args: [ @request.id ]) do
        RequestQueueJob.perform_now
      end
    end
  end

  test "surfaces indexer_backoff when broad categoryless search returns HTTP 429" do
    SettingsService.set(:indexer_search_scope, "broad")

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["categories"].present? }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["categories"].blank? }
        .to_return(status: 429, headers: { "Content-Type" => "application/json" }, body: "")

      SearchJob.perform_now(@request.id)
    end

    @request.reload
    assert_not @request.not_found?
    assert @request.attention_needed?
    assert_includes @request.issue_description, "429"
    assert @request.next_retry_at.present?
    assert @request.request_events.exists?(event_type: "indexer_backoff", source: "prowlarr")
  end

  test "surfaces indexer_backoff when indexer enters backoff during broad categoryless search" do
    SettingsService.set(:indexer_search_scope, "broad")
    retry_at = 2.hours.from_now
    broad_search_ran = false

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return do
          body = broad_search_ran ? [ { "indexerId" => 1, "disabledTill" => retry_at.utc.iso8601 } ] : []
          { status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json }
        end
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return do |req|
          broad_search_ran = true if req.uri.query_values["categories"].blank?
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json }
        end

      SearchJob.perform_now(@request.id)
    end

    @request.reload
    assert broad_search_ran
    assert_not @request.not_found?
    assert @request.attention_needed?
    assert_in_delta retry_at, @request.next_retry_at, 1.second
    assert @request.request_events.exists?(event_type: "indexer_backoff", source: "prowlarr")
  end

  test "surfaces indexer_backoff when broad search gets HTTP 429 after a filtered-out video result" do
    SettingsService.set(:indexer_search_scope, "broad")
    movie_payload = prowlarr_result_payload.merge(
      "guid" => "broad-movie-1",
      "title" => "The Pending Ebook 1080p BluRay x264",
      "categories" => [ { "id" => 2000, "name" => "Movies" } ]
    )

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["categories"].present? }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["categories"].blank? }
        .to_return(
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [ movie_payload ].to_json },
          { status: 429, headers: { "Content-Type" => "application/json" }, body: "" }
        )

      SearchJob.perform_now(@request.id)
    end

    @request.reload
    assert_not @request.not_found?
    assert @request.attention_needed?
    assert_includes @request.issue_description, "429"
    assert @request.next_retry_at.present?
    assert @request.request_events.exists?(event_type: "indexer_backoff", source: "prowlarr")
  end

  test "surfaces indexer_backoff when tagged generic fallback returns HTTP 400 after scoped indexer enters backoff" do
    SettingsService.set(:prowlarr_tags, "3")
    IndexerClients::Prowlarr.reset_connection!
    retry_at = 2.hours.from_now
    generic_started = false

    VCR.turned_off do
      stub_prowlarr_indexers([
        { "id" => 1, "name" => "UntaggedIndexer", "tags" => [ 1 ], "capabilities" => { "bookSearchParams" => [ "q", "author", "title" ] } },
        { "id" => 2, "name" => "TaggedIndexer", "tags" => [ 3 ], "capabilities" => { "bookSearchParams" => [ "q" ] } }
      ])
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return do
          body = generic_started ? [ { "indexerId" => 2, "disabledTill" => retry_at.utc.iso8601 } ] : []
          { status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json }
        end
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "search" }
        .to_return do
          generic_started = true
          { status: 400, headers: { "Content-Type" => "application/json" }, body: "" }
        end

      SearchJob.perform_now(@request.id)
    end

    @request.reload
    assert generic_started
    assert_not @request.not_found?
    assert @request.attention_needed?
    assert_includes @request.issue_description, "TaggedIndexer"
    assert_in_delta retry_at, @request.next_retry_at, 1.second
    assert @request.request_events.exists?(event_type: "indexer_backoff", source: "prowlarr")
  end

  test "surfaces indexer_backoff in unrestricted scope when duplicate GUID discards generic ebook copy before HTTP 429" do
    SettingsService.set(:indexer_search_scope, "unrestricted")
    structured_movie = prowlarr_result_payload.merge(
      "guid" => "dup-guid-429",
      "title" => "The Pending Ebook",
      "categories" => [ { "id" => 2000, "name" => "Movies" } ]
    )
    generic_ebook = prowlarr_result_payload.merge(
      "guid" => "dup-guid-429",
      "title" => "The Pending Ebook EPUB",
      "categories" => [ { "id" => 7020, "name" => "Books/EBook" } ]
    )

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "book" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [ structured_movie ].to_json)
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["type"] == "search" }
        .to_return(
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [ generic_ebook ].to_json },
          { status: 429, headers: { "Content-Type" => "application/json" }, body: "" }
        )

      SearchJob.perform_now(@request.id)
    end

    @request.reload
    assert_not @request.not_found?
    assert @request.attention_needed?
    assert_equal 0, @request.retry_count
    assert_includes @request.issue_description, "429"
    assert @request.request_events.exists?(event_type: "indexer_backoff", source: "prowlarr")
  end

  def stub_prowlarr_indexers(indexers = STRUCTURED_INDEXERS)
    stub_request(:get, %r{localhost:9696/api/v1/indexer})
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: indexers.to_json
      )
  end

  def stub_prowlarr_search_with_results
    stub_request(:get, %r{localhost:9696/api/v1/search})
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: [ prowlarr_result_payload ].to_json
      )
  end

  def stub_prowlarr_search_empty
    stub_request(:get, %r{localhost:9696/api/v1/search})
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: [].to_json
      )
  end

  def stub_prowlarr_generic_search_empty
    stub_request(:get, %r{localhost:9696/api/v1/search})
      .with { |req| req.uri.query_values["type"] == "search" }
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: [].to_json
      )
  end

  def stub_ebooks_offer_search
    stub_request(:get, "https://api.ebooks.com/v2/PT/book/search")
      .with(query: hash_including(
        "title" => "The Pending Ebook",
        "author" => "Another Author",
        "drmFree" => "true"
      ))
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: {
          generatedAt: "2026-07-17T14:13:27Z",
          totalResults: 1,
          results: [
            {
              id: 123,
              title: "The Pending Ebook",
              storefrontUrl: "https://www.ebooks.com/en-pt/book/123/the-pending-ebook/another-author/",
              addToCartUrl: "https://www.ebooks.com/en-pt/cart/add/123/",
              isbns: [ "9781234567890" ],
              authors: [ { name: "Another Author", type: "Author" } ],
              price: { currency: "EUR", countryCode: "PT", value: 9.99, localisedValue: "9,99 €" },
              drm: { drmFreeAvailable: true, drmFreeType: "Watermarked" },
              formats: { epub: true, pdf: false, onlineReader: true },
              language: { code: "eng", name: "English" }
            }
          ]
        }.to_json
      )
  end

  def prowlarr_result_payload
    {
      "guid" => "test-guid-123",
      "title" => "Test Result Book",
      "indexer" => "TestIndexer",
      "indexerId" => 7,
      "size" => 52_428_800,
      "seeders" => 25,
      "leechers" => 5,
      "downloadUrl" => "http://example.com/download",
      "magnetUrl" => "magnet:?xt=urn:btih:test123",
      "infoUrl" => "http://example.com/info",
      "publishDate" => "2024-01-15T10:00:00Z"
    }
  end

  def category_query_param?(request)
    request.uri.query.to_s.match?(/(?:^|&)(?:categories(?:%5B%5D)?|cat)=/)
  end

  def newznab_results_xml(items)
    entries = items.map do |item|
      <<~ITEM
        <item>
          <title>#{item[:title]}</title>
          <guid>#{item[:guid]}</guid>
          <link>https://example.com/details/#{item[:guid]}</link>
          <enclosure url="http://localhost:5076/getnzb/#{item[:guid]}?apikey=newznab-key" length="#{item[:size_bytes]}" type="application/x-nzb" />
          <newznab:attr name="hydraIndexerName" value="NZBHydra Books" />
          <newznab:attr name="category" value="7020" />
        </item>
      ITEM
    end.join

    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:newznab="http://www.newznab.com/DTD/2010/feeds/attributes/">
        <channel>
          #{entries}
        </channel>
      </rss>
    XML
  end

  def jackett_result_xml(title:, guid:)
    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <rss version="2.0" xmlns:torznab="http://torznab.com/schemas/2015/feed">
        <channel>
          <item>
            <title>#{title}</title>
            <guid>#{guid}</guid>
            <link>https://example.com/details/#{guid}</link>
            <jackettindexer>JackettBooks</jackettindexer>
            <enclosure url="magnet:?xt=urn:btih:#{guid}" length="12345" type="application/x-bittorrent" />
            <torznab:attr name="seeders" value="12" />
          </item>
        </channel>
      </rss>
    XML
  end
end
