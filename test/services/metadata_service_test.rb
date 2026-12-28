# frozen_string_literal: true

require "test_helper"
require_relative "../test_helpers/dnb_test_helper"

class MetadataServiceTest < ActiveSupport::TestCase
  include DnbTestHelper

  DNB_SETTINGS = %w[dnb_enabled dnb_search_limit metadata_prefer_default_language default_language].freeze

  setup do
    Setting.where(key: DNB_SETTINGS).delete_all
    @original_source = SettingsService.get(:metadata_source)
    @original_token = SettingsService.get(:hardcover_api_token)
    @original_hardcover_search_limit = SettingsService.get(:hardcover_search_limit)
    @original_open_library_search_limit = SettingsService.get(:open_library_search_limit)
    @original_google_books_search_limit = SettingsService.get(:google_books_search_limit)
    @original_google_books_enabled = SettingsService.get(:google_books_enabled)
    @original_open_library_enabled = SettingsService.get(:open_library_enabled)
    @original_hardcover_enabled = SettingsService.get(:hardcover_enabled)
    @original_provider_priority = SettingsService.get(:metadata_provider_priority)
    @original_min_match_confidence = SettingsService.get(:min_match_confidence)
    MetadataProviderStatus.delete_all
    HardcoverClient.reset_connection!
    GoogleBooksClient.reset_connection!
  end

  teardown do
    Setting.where(key: DNB_SETTINGS).delete_all
    SettingsService.set(:metadata_source, @original_source || "auto")
    SettingsService.set(:hardcover_api_token, @original_token || "")
    SettingsService.set(:hardcover_search_limit, @original_hardcover_search_limit || 10)
    SettingsService.set(:open_library_search_limit, @original_open_library_search_limit || 20)
    SettingsService.set(:google_books_search_limit, @original_google_books_search_limit || 20)
    SettingsService.set(:google_books_enabled, @original_google_books_enabled.nil? ? true : @original_google_books_enabled)
    SettingsService.set(:open_library_enabled, @original_open_library_enabled.nil? ? true : @original_open_library_enabled)
    SettingsService.set(:hardcover_enabled, @original_hardcover_enabled.nil? ? true : @original_hardcover_enabled)
    SettingsService.set(:metadata_provider_priority, @original_provider_priority || "hardcover,openlibrary,google_books")
    SettingsService.set(:min_match_confidence, @original_min_match_confidence || 50)
    MetadataProviderStatus.delete_all
    HardcoverClient.reset_connection!
    GoogleBooksClient.reset_connection!
  end

  test "search uses openlibrary when source is openlibrary" do
    SettingsService.set(:metadata_source, "openlibrary")

    with_cassette("open_library/search_harry_potter") do
      results = MetadataService.search("harry potter")

      assert results.any?
      assert_equal "openlibrary", results.first.source
    end
  end

  test "search uses hardcover when source is hardcover and configured" do
    SettingsService.set(:metadata_source, "hardcover")
    SettingsService.set(:hardcover_api_token, "test_token")

    VCR.turned_off do
      stub_hardcover_search([
        { "id" => 456, "title" => "Harry Potter", "author_names" => [ "J.K. Rowling" ],
          "release_year" => 1997, "cached_image" => nil, "has_audiobook" => true, "has_ebook" => true }
      ])

      results = MetadataService.search("harry potter")

      assert results.any?
      assert_equal "hardcover", results.first.source
    end
  end

  test "search uses google books when source is google_books" do
    SettingsService.set(:metadata_source, "google_books")

    VCR.turned_off do
      stub_google_books_search([
        google_books_item("abc123", "Harry Potter", "J.K. Rowling")
      ])

      results = MetadataService.search("harry potter")

      assert results.any?
      assert_equal "google_books", results.first.source
      assert_equal "abc123", results.first.source_id
      assert_equal 1997, results.first.year
    end
  end

  test "search uses configured hardcover limit when no limit is provided" do
    SettingsService.set(:metadata_source, "hardcover")
    SettingsService.set(:hardcover_api_token, "test_token")
    SettingsService.set(:hardcover_search_limit, 37)

    VCR.turned_off do
      stub_hardcover_search([
        { "id" => 456, "title" => "Harry Potter", "author_names" => [ "J.K. Rowling" ],
          "release_year" => 1997, "cached_image" => nil, "has_audiobook" => true, "has_ebook" => true }
      ], expected_per_page: 37)

      results = MetadataService.search("harry potter")

      assert_equal "hardcover", results.first.source
    end
  end

  test "search uses configured openlibrary limit when no limit is provided" do
    SettingsService.set(:metadata_source, "openlibrary")
    SettingsService.set(:open_library_search_limit, 43)

    VCR.turned_off do
      stub_request(:get, "#{OpenLibraryClient::BASE_URL}/search.json")
        .with(query: hash_including("q" => "harry potter", "limit" => "43"))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            "docs" => [
              {
                "key" => "/works/OL82563W",
                "title" => "Harry Potter",
                "author_name" => [ "J.K. Rowling" ],
                "first_publish_year" => 1997
              }
            ]
          }.to_json
        )

      results = MetadataService.search("harry potter")

      assert_equal "openlibrary", results.first.source
    end
  end

  test "search uses configured google books limit when no limit is provided" do
    SettingsService.set(:metadata_source, "google_books")
    SettingsService.set(:google_books_search_limit, 17)

    VCR.turned_off do
      stub_google_books_search([
        google_books_item("abc123", "Harry Potter", "J.K. Rowling")
      ], expected_max_results: 17)

      results = MetadataService.search("harry potter")

      assert_equal "google_books", results.first.source
    end
  end

  test "search falls back to openlibrary when hardcover returns no results in auto mode" do
    SettingsService.set(:metadata_source, "auto")
    SettingsService.set(:hardcover_api_token, "test_token")

    VCR.turned_off do
      stub_hardcover_search([])
    end

    with_cassette("open_library/search_harry_potter") do
      results = MetadataService.search("harry potter")

      assert results.any?
      assert_equal "openlibrary", results.first.source
    end
  end

  test "search falls back to google books when openlibrary returns no results in auto mode" do
    SettingsService.set(:metadata_source, "auto")
    SettingsService.set(:hardcover_api_token, "test_token")

    VCR.turned_off do
      stub_hardcover_search([])
      stub_openlibrary_search([])
      stub_google_books_search([
        google_books_item("abc123", "Harry Potter", "J.K. Rowling")
      ])
      results = MetadataService.search("harry potter")

      assert results.any?
      assert_equal "google_books", results.first.source
    end
  end

  test "search uses openlibrary when hardcover not configured in auto mode" do
    SettingsService.set(:metadata_source, "auto")
    SettingsService.set(:hardcover_api_token, "")

    with_cassette("open_library/search_harry_potter") do
      results = MetadataService.search("harry potter")

      assert results.any?
      assert_equal "openlibrary", results.first.source
    end
  end

  test "search aggregates matching openlibrary and google books results" do
    SettingsService.set(:metadata_source, "auto")
    SettingsService.set(:hardcover_api_token, "")

    VCR.turned_off do
      stub_openlibrary_search([
        {
          "key" => "/works/OL_AGGREGATE_W",
          "title" => "The Hobbit",
          "author_name" => [ "J.R.R. Tolkien" ],
          "first_publish_year" => 1937
        }
      ])
      stub_google_books_search([
        google_books_item("gb-aggregate", "The Hobbit", "J.R.R. Tolkien", isbn_13: "9780547928227", published_date: "1937-09-21")
      ])

      results = MetadataService.search("harry potter")

      assert_equal 1, results.size
      assert_equal "openlibrary", results.first.source
      assert_equal "isbn:9780547928227", results.first.canonical_key
      assert_equal [ "openlibrary", "google_books" ], results.first.sources.map { |source| source[:source] }
      assert results.first.google_books?
    end
  end

  test "search keeps meaningful editions separate when isbns conflict" do
    SettingsService.set(:metadata_source, "google_books")

    VCR.turned_off do
      stub_google_books_search([
        google_books_item("gb-paperback", "Dune", "Frank Herbert", isbn_13: "9780441172719"),
        google_books_item("gb-hardcover", "Dune", "Frank Herbert", isbn_13: "9780593099322")
      ])

      results = MetadataService.search("harry potter")

      assert_equal 2, results.size
      assert_equal [ "gb-paperback", "gb-hardcover" ], results.map(&:source_id)
    end
  end

  test "search returns healthy provider candidates when google books is rate limited" do
    SettingsService.set(:metadata_source, "auto")
    SettingsService.set(:hardcover_api_token, "")

    VCR.turned_off do
      stub_openlibrary_search([
        {
          "key" => "/works/OL_HEALTHY_W",
          "title" => "Healthy Result",
          "author_name" => [ "Author" ],
          "first_publish_year" => 2024
        }
      ])
      stub_google_books_search([], expected_status: 429)

      results = MetadataService.search("harry potter")

      assert_equal 1, results.size
      assert_equal "openlibrary", results.first.source
      assert_equal "rate_limited", MetadataProviderStatus.find_by(provider: "google_books").status
    end
  end

  test "search skips provider while rate limited" do
    SettingsService.set(:metadata_source, "auto")
    SettingsService.set(:hardcover_api_token, "")
    MetadataProviderStatus.create!(provider: "google_books", status: "rate_limited", rate_limited_until: 10.minutes.from_now)

    VCR.turned_off do
      stub_openlibrary_search([
        {
          "key" => "/works/OL_SKIP_W",
          "title" => "Skip Result",
          "author_name" => [ "Author" ],
          "first_publish_year" => 2024
        }
      ])
      google_request = stub_request(:get, "#{GoogleBooksClient::BASE_URL}/books/v1/volumes")

      results = MetadataService.search("harry potter")

      assert_equal 1, results.size
      assert_equal "openlibrary", results.first.source
      assert_not_requested google_request
    end
  end

  test "a too-short open library query does not degrade the provider or skip a later search" do
    SettingsService.set(:metadata_source, "auto")
    SettingsService.set(:hardcover_enabled, false)
    SettingsService.set(:google_books_enabled, false)
    SettingsService.set(:open_library_enabled, true)

    VCR.turned_off do
      short_search = stub_openlibrary_query("Du", status: 422)
      later_search = stub_openlibrary_query("Dune", docs: [
        {
          "key" => "/works/OL893415W",
          "title" => "Dune",
          "author_name" => [ "Frank Herbert" ],
          "first_publish_year" => 1965
        }
      ])

      reported_failure = false
      MetadataService.each_provider_search("Du") do |_provider, results, failed|
        reported_failure = failed
        assert_empty results
      end

      status = MetadataProviderStatus.find_by!(provider: "openlibrary")
      assert status.available?, "short query left Open Library #{status.status}: #{status.last_error}"
      assert_not_equal "degraded", status.status
      assert_not reported_failure
      assert_not_requested short_search
      assert_equal "unknown", status.status
      assert_equal 0, status.failure_count
      assert_nil status.rate_limited_until

      results = MetadataService.search("Dune")

      assert_requested later_search
      assert_equal "openlibrary", results.first.source
      assert_equal "Dune", results.first.title
      assert_equal "healthy", status.reload.status
      assert status.available?
    end
  end

  test "an open library query rejection does not degrade the provider" do
    SettingsService.set(:metadata_source, "auto")
    SettingsService.set(:hardcover_enabled, false)
    SettingsService.set(:google_books_enabled, false)
    SettingsService.set(:open_library_enabled, true)

    VCR.turned_off do
      rejected = stub_openlibrary_query("Dune", status: 422)
      later_search = stub_openlibrary_query("Dune Messiah", docs: [
        {
          "key" => "/works/OL893415W",
          "title" => "Dune Messiah",
          "author_name" => [ "Frank Herbert" ],
          "first_publish_year" => 1969
        }
      ])

      reported_failure = false
      MetadataService.each_provider_search("Dune") do |_provider, results, failed|
        reported_failure = failed
        assert_empty results
      end

      status = MetadataProviderStatus.find_by!(provider: "openlibrary")
      assert status.available?, "query rejection left Open Library #{status.status}: #{status.last_error}"
      assert_not reported_failure
      assert_equal 0, status.failure_count
      assert_nil status.rate_limited_until
      assert_requested rejected

      results = MetadataService.search("Dune Messiah")

      assert_requested later_search
      assert_equal "Dune Messiah", results.first.title
      assert_equal "healthy", status.reload.status
    end
  end

  test "an open library server error still degrades the provider and skips the next search" do
    SettingsService.set(:metadata_source, "auto")
    SettingsService.set(:hardcover_enabled, false)
    SettingsService.set(:google_books_enabled, false)
    SettingsService.set(:open_library_enabled, true)

    VCR.turned_off do
      stub_openlibrary_query("Dune", status: 500)
      later_search = stub_openlibrary_query("Dune Messiah", docs: [
        {
          "key" => "/works/OL893415W",
          "title" => "Dune Messiah",
          "author_name" => [ "Frank Herbert" ],
          "first_publish_year" => 1969
        }
      ])

      MetadataService.search("Dune")

      status = MetadataProviderStatus.find_by!(provider: "openlibrary")
      assert_equal "degraded", status.status
      assert_not status.available?
      assert_equal 1, status.failure_count
      assert_match "500", status.last_error

      results = MetadataService.search("Dune Messiah")

      assert_empty results
      assert_not_requested later_search
      assert_not status.reload.available?
    end
  end

  test "search_provider keeps array callers while exposing skipped outcomes" do
    SettingsService.set(:metadata_source, "google_books")
    MetadataProviderStatus.create!(
      provider: "google_books",
      status: "rate_limited",
      rate_limited_until: 10.minutes.from_now
    )

    assert_equal [], MetadataService.search_provider("google_books", "dune")

    outcome = MetadataService.search_provider("google_books", "dune", with_outcome: true)
    assert_instance_of MetadataService::ProviderSearchOutcome, outcome
    assert_empty outcome.results
    assert outcome.failed
    assert outcome.skipped
  end

  test "concurrent searches use their invocation-local provider outcomes" do
    started = Queue.new
    releases = { "successful" => Queue.new, "failed" => Queue.new }
    outcomes = Queue.new
    provider_search = lambda do |_provider, query, **_options|
      started << query
      releases.fetch(query).pop
      MetadataService::ProviderSearchOutcome.new(
        results: query == "successful" ? [ query ] : [],
        failed: query == "failed",
        skipped: false
      )
    end

    SettingsService.stub(:enabled_metadata_providers, %w[openlibrary]) do
      MetadataService.stub(:search_provider, provider_search) do
        threads = %w[successful failed].map do |query|
          Thread.new do
            MetadataService.each_provider_search(query) do |_provider, results, failed|
              outcomes << [ query, results, failed ]
            end
          end
        end

        assert_equal %w[failed successful], 2.times.map { started.pop }.sort
        releases["failed"] << true
        releases["successful"] << true
        threads.each(&:join)
      end
    end

    assert_equal(
      [ [ "failed", [], true ], [ "successful", [ "successful" ], false ] ],
      2.times.map { outcomes.pop }.sort_by(&:first)
    )
  end

  test "aggregate-only limits do not change configured provider request limits" do
    searched = nil
    aggregate = nil
    concurrent_search = lambda do |providers, query, limit:, content_kind:|
      searched = { providers: providers, query: query, limit: limit, content_kind: content_kind }
      []
    end
    aggregate_results = lambda do |results, limit:, content_kind:|
      aggregate = { results: results, limit: limit, content_kind: content_kind }
      []
    end

    MetadataService.stub(:search_providers_concurrently, concurrent_search) do
      MetadataService.stub(:aggregate_provider_results, aggregate_results) do
        MetadataService.search("dune", aggregate_limit: SearchResultSnapshot::MAX_RESULTS)
      end
    end

    assert_nil searched[:limit]
    assert_equal SearchResultSnapshot::MAX_RESULTS, aggregate[:limit]
  end

  test "book_details handles hardcover work_id" do
    SettingsService.set(:hardcover_api_token, "test_token")

    VCR.turned_off do
      stub_hardcover_book({
        "id" => 12345,
        "title" => "Test Book",
        "description" => "Description",
        "release_year" => 2020,
        "cached_image" => "https://example.com/cover.jpg",
        "contributions" => [ { "author" => { "name" => "Test Author" } } ],
        "default_physical_edition" => nil,
        "book_series" => []
      })

      result = MetadataService.book_details("hardcover:12345")

      assert_equal "hardcover", result.source
      assert_equal "https://hardcover.app/id/book/12345", result.source_url
      assert_equal "Test Book", result.title
      assert_nil result.series_position
    end
  end

  test "book_details preserves primary author over narrator for hardcover work_id" do
    SettingsService.set(:hardcover_api_token, "test_token")

    VCR.turned_off do
      stub_hardcover_book({
        "id" => 12345,
        "title" => "Pandemic",
        "description" => "Description",
        "release_year" => 2018,
        "cached_image" => "https://example.com/cover.jpg",
        "contributions" => [
          { "contribution" => "Narrator", "author" => { "name" => "George Guidall" } },
          { "contribution" => "Author", "author" => { "name" => "Robin Cook" } }
        ],
        "default_physical_edition" => nil,
        "book_series" => []
      })

      result = MetadataService.book_details("hardcover:12345")

      assert_equal "Robin Cook", result.author
    end
  end

  test "book_details handles openlibrary work_id" do
    with_cassette("open_library/work_details") do
      result = MetadataService.book_details("openlibrary:OL45804W")

      assert_equal "openlibrary", result.source
      assert result.title.present?
    end
  end

  test "book_details handles google books work_id" do
    VCR.turned_off do
      stub_google_books_book("abc123", google_books_item("abc123", "Test Book", "Test Author"))

      result = MetadataService.book_details("google_books:abc123")

      assert_equal "google_books", result.source
      assert_equal "Test Book", result.title
      assert_equal "Test Author", result.author
    end
  end

  test "book_details handles comic vine work_id" do
    comic_result = ComicVineClient::Result.new(
      id: "123",
      resource_type: "issue",
      resource_key: "4000-123",
      title: "Saga - #1",
      description: "Issue description",
      cover_url: nil,
      publisher: "Image",
      creators: "Writer One",
      series_name: "Saga",
      issue_number: "1",
      release_date: "2012-03-14",
      series_start_year: 2012,
      content_kind: "graphic",
      collection_id: "4050-99",
      collection_title: "Saga",
      web_url: nil,
      raw_payload: {}
    )

    ComicVineClient.stub(:details, comic_result) do
      result = MetadataService.book_details("comic_vine:4000-123")

      assert_equal "Saga - #1", result.title
      assert_equal "Writer One", result.author
      assert_equal "graphic", result.content_kind
      assert_equal 2012, result.series_start_year
    end
  end

  test "book_details handles legacy work_id without prefix" do
    with_cassette("open_library/work_details") do
      result = MetadataService.book_details("OL45804W")

      assert_equal "openlibrary", result.source
    end
  end

  test "SearchResult has unified interface" do
    result = MetadataService::SearchResult.new(
      source: "hardcover",
      source_id: "123",
      title: "Test Book",
      author: "Test Author",
      description: "Description",
      year: 2020,
      cover_url: "https://example.com/cover.jpg",
      has_audiobook: true,
      has_ebook: true,
      series_name: "Test Series",
      series_position: "1"
    )

    assert_equal "hardcover:123", result.work_id
    assert_equal 2020, result.first_publish_year
    assert_nil result.cover_id
    assert_equal "1", result.series_position
    assert_equal "Hardcover", result.source_name
    assert_equal "https://hardcover.app/id/book/123", result.source_url
    assert_equal "Metadata from Hardcover", result.source_attribution
    assert_nil result.with(source_id: nil).source_url
    assert_nil result.with(source_id: "123/unsafe").source_url
  end

  test "SearchResult exposes source metadata for each provider" do
    open_library = MetadataService::SearchResult.new(
      source: "openlibrary",
      source_id: "OL123W",
      title: "Open Book",
      author: nil,
      description: nil,
      year: nil,
      cover_url: nil,
      has_audiobook: nil,
      has_ebook: nil,
      series_name: nil,
      series_position: nil
    )
    google_books = MetadataService::SearchResult.new(
      source: "google_books",
      source_id: "abc123",
      title: "Google Book",
      author: nil,
      description: nil,
      year: nil,
      cover_url: nil,
      has_audiobook: nil,
      has_ebook: nil,
      series_name: nil,
      series_position: nil
    )

    assert_equal "Open Library", open_library.source_name
    assert_equal "https://openlibrary.org/works/OL123W", open_library.source_url
    assert_equal "Google Books", google_books.source_name
    assert_equal "https://books.google.com/books?id=abc123", google_books.source_url
    assert google_books.google_books?
  end

  test "metadata_source returns configured value" do
    SettingsService.set(:metadata_source, "hardcover")
    assert_equal "hardcover", MetadataService.metadata_source

    SettingsService.set(:metadata_source, "openlibrary")
    assert_equal "openlibrary", MetadataService.metadata_source

    SettingsService.set(:metadata_source, "google_books")
    assert_equal "google_books", MetadataService.metadata_source

    SettingsService.set(:metadata_source, "auto")
    assert_equal "auto", MetadataService.metadata_source
  end

  test "available? returns true when openlibrary source" do
    SettingsService.set(:metadata_source, "openlibrary")
    assert MetadataService.available?
  end

  test "available? returns true when google books source" do
    SettingsService.set(:metadata_source, "google_books")
    assert MetadataService.available?
  end

  test "available? returns true when auto source" do
    SettingsService.set(:metadata_source, "auto")
    assert MetadataService.available?
  end

  test "available? returns true when hardcover configured" do
    SettingsService.set(:metadata_source, "hardcover")
    SettingsService.set(:hardcover_api_token, "test_token")
    assert MetadataService.available?
  end

  test "available? returns false when hardcover not configured" do
    SettingsService.set(:metadata_source, "hardcover")
    SettingsService.set(:hardcover_api_token, "")
    assert_not MetadataService.available?
  end

  test "aggregate_provider_results orders candidates by provider priority" do
    SettingsService.set(:metadata_provider_priority, "hardcover,openlibrary,google_books")

    provider_results = [
      metadata_provider_result(source: "google_books", source_id: "gb1", title: "Google Result"),
      metadata_provider_result(source: "hardcover", source_id: "hc1", title: "Hardcover Result"),
      metadata_provider_result(source: "openlibrary", source_id: "ol1", title: "Open Library Result")
    ]

    results = MetadataService.aggregate_provider_results(provider_results)

    assert_equal %w[hardcover openlibrary google_books], results.map(&:source)
  end

  test "aggregate_provider_results preserves provider response order when confidence ties" do
    SettingsService.set(:metadata_provider_priority, "openlibrary,google_books")

    provider_results = [
      metadata_provider_result(source: "openlibrary", source_id: "ol-1", title: "The Hobbit", author: "J.R.R. Tolkien", year: 1937),
      metadata_provider_result(source: "openlibrary", source_id: "ol-2", title: "A Guide to The Hobbit", author: "Study Guide", year: 2012),
      metadata_provider_result(source: "openlibrary", source_id: "ol-3", title: "Annotated Hobbit", author: "Douglas Anderson", year: 2002)
    ]

    results = MetadataService.aggregate_provider_results(provider_results)

    assert_equal [ "The Hobbit", "A Guide to The Hobbit", "Annotated Hobbit" ], results.map(&:title)
    assert_equal [ "The Hobbit", "A Guide to The Hobbit" ], MetadataService.aggregate_provider_results(provider_results, limit: 2).map(&:title)
  end

  test "aggregate_provider_results preserves provider response order for tied merged candidates" do
    SettingsService.set(:metadata_provider_priority, "openlibrary,google_books")

    provider_results = [
      metadata_provider_result(source: "openlibrary", source_id: "ol-1", title: "The Hobbit", author: "J.R.R. Tolkien", year: 1937),
      metadata_provider_result(source: "openlibrary", source_id: "ol-2", title: "A Guide to The Hobbit", author: "Study Guide", year: 2012),
      metadata_provider_result(source: "google_books", source_id: "gb-1", title: "The Hobbit", author: "J.R.R. Tolkien", year: 1937),
      metadata_provider_result(source: "google_books", source_id: "gb-2", title: "A Guide to The Hobbit", author: "Study Guide", year: 2012)
    ]

    results = MetadataService.aggregate_provider_results(provider_results)

    assert_equal [ "The Hobbit", "A Guide to The Hobbit" ], results.map(&:title)
    assert_equal [ 90, 90 ], results.map(&:confidence)
  end

  test "aggregate_provider_results follows primary provider rank when preferred language promotes secondary source" do
    SettingsService.set(:metadata_provider_priority, "hardcover,dnb")
    SettingsService.set(:metadata_prefer_default_language, true)
    SettingsService.set(:default_language, "de")

    provider_results = [
      metadata_provider_result(source: "hardcover", source_id: "hc-1", title: "Alpha Edition", author: "Author A", year: 2020, language: "en"),
      metadata_provider_result(source: "hardcover", source_id: "hc-2", title: "Zeta Edition", author: "Author Z", year: 2020, language: "en"),
      metadata_provider_result(source: "dnb", source_id: "dnb-1", title: "Zeta Edition", author: "Author Z", year: 2020, language: "de"),
      metadata_provider_result(source: "dnb", source_id: "dnb-2", title: "Alpha Edition", author: "Author A", year: 2020, language: "de")
    ]

    results = MetadataService.aggregate_provider_results(provider_results)

    assert_equal %w[dnb:dnb-1 dnb:dnb-2], results.map(&:work_id)
  end

  test "aggregate_provider_results preserves order when distinct candidates share or omit provider IDs" do
    SettingsService.set(:metadata_provider_priority, "openlibrary")

    repeated_id_results = [
      metadata_provider_result(source: "openlibrary", source_id: "OL1W", title: "Alpha Novel", author: "Author A", year: 2001),
      metadata_provider_result(source: "openlibrary", source_id: "OL2W", title: "Middle Novel", author: "Author B", year: 2002),
      metadata_provider_result(source: "openlibrary", source_id: "OL1W", title: "Zulu Novel", author: "Author C", year: 2003)
    ]

    assert_equal [ "Alpha Novel", "Middle Novel", "Zulu Novel" ],
      MetadataService.aggregate_provider_results(repeated_id_results).map(&:title)

    missing_id_results = [
      metadata_provider_result(source: "openlibrary", source_id: nil, title: "Alpha Novel", author: "Author A", year: 2001),
      metadata_provider_result(source: "openlibrary", source_id: "OL2W", title: "Middle Novel", author: "Author B", year: 2002),
      metadata_provider_result(source: "openlibrary", source_id: nil, title: "Zulu Novel", author: "Author C", year: 2003)
    ]

    assert_equal [ "Alpha Novel", "Middle Novel", "Zulu Novel" ],
      MetadataService.aggregate_provider_results(missing_id_results).map(&:title)
  end

  test "aggregate_provider_results ignores nil entries in provider results" do
    SettingsService.set(:metadata_provider_priority, "openlibrary")

    assert_equal [], MetadataService.aggregate_provider_results([ nil ])

    sparse_results = [
      nil,
      metadata_provider_result(source: "openlibrary", source_id: "ol-1", title: "The Hobbit", author: "J.R.R. Tolkien", year: 1937),
      nil,
      metadata_provider_result(source: "openlibrary", source_id: "ol-2", title: "A Guide to The Hobbit", author: "Study Guide", year: 2012)
    ]

    assert_equal [ "The Hobbit", "A Guide to The Hobbit" ],
      MetadataService.aggregate_provider_results(sparse_results).map(&:title)
  end

  test "aggregate_provider_results preserves primary edition work_id in mixed ISBN and title clusters" do
    SettingsService.set(:metadata_provider_priority, "dnb,google_books")
    SettingsService.set(:metadata_prefer_default_language, true)
    SettingsService.set(:default_language, "de")

    provider_results = [
      metadata_provider_result(source: "dnb", source_id: "dnb-1", title: "Der Hobbit", author: "J.R.R. Tolkien", year: 2012, language: "en", isbn_13: "9780547928227"),
      metadata_provider_result(source: "google_books", source_id: "no-isbn", title: "Der Hobbit", author: "J.R.R. Tolkien", year: 2012, language: "de"),
      metadata_provider_result(source: "google_books", source_id: "isbn-match", title: "Der Hobbit", author: "J.R.R. Tolkien", year: 2012, language: "de", isbn_13: "9780547928227")
    ]

    results = MetadataService.aggregate_provider_results(provider_results)

    assert_equal 1, results.size
    assert_equal "isbn:9780547928227", results.first.canonical_key
    assert_equal "google_books:isbn-match", results.first.work_id
  end

  test "aggregate_provider_results preserves single-provider metadata results regardless of min_match_confidence" do
    SettingsService.set(:min_match_confidence, 80)

    provider_results = [
      metadata_provider_result(source: "hardcover", source_id: "HC_ONLY", title: "Hardcover Only Result"),
      metadata_provider_result(source: "openlibrary", source_id: "OL_HIGH_A", title: "High Confidence", year: 1965),
      metadata_provider_result(source: "google_books", source_id: "GB_HIGH_B", title: "High Confidence", year: 1966)
    ]

    results = MetadataService.aggregate_provider_results(provider_results)

    assert_equal 2, results.size
    hardcover_result = results.find { |r| r.title == "Hardcover Only Result" }
    multi_provider_result = results.find { |r| r.title == "High Confidence" }

    assert_not_nil hardcover_result, "Hardcover-only result should not be filtered"
    assert_equal "hardcover", hardcover_result.source
    assert_equal 70, hardcover_result.confidence

    assert_not_nil multi_provider_result
    assert_equal 90, multi_provider_result.confidence
  end

  test "bounded web aggregation remains untruncated until pagination after deduplication" do
    SettingsService.set(:metadata_provider_priority, "openlibrary,google_books")
    provider_results = 22.times.map do |index|
      metadata_provider_result(
        source: "openlibrary",
        source_id: "ol-#{index}",
        title: "Result #{index}",
        year: 2000 + index
      )
    end
    provider_results << metadata_provider_result(
      source: "google_books",
      source_id: "gb-0",
      title: "Result 0",
      year: 2000
    )

    results = MetadataService.aggregate_provider_results(
      provider_results,
      limit: SearchResultSnapshot::MAX_RESULTS
    )

    assert_equal 22, results.size
    assert_equal 2, results.find { |result| result.title == "Result 0" }.sources.size
    assert_equal 20, results.first(SearchResultSnapshot::PAGE_SIZE).size
    assert_equal 2, results.drop(SearchResultSnapshot::PAGE_SIZE).size
  end

  test "requested content kind does not prune enabled metadata providers" do
    providers = %w[hardcover openlibrary google_books comic_vine]
    searched = nil

    SettingsService.stub(:enabled_metadata_providers, providers) do
      assert_equal providers, MetadataService.enabled_metadata_providers(content_kind: "book")
      assert_equal providers, MetadataService.enabled_metadata_providers(content_kind: "comic")
      assert_equal providers, MetadataService.enabled_metadata_providers(content_kind: "manga")

      concurrent_search = lambda do |actual_providers, query, limit:, content_kind:|
        searched = { providers: actual_providers, query: query, limit: limit, content_kind: content_kind }
        []
      end
      MetadataService.stub(:search_providers_concurrently, concurrent_search) do
        assert_equal [], MetadataService.search("saga", limit: 12, content_kind: "manga")
      end
    end

    assert_equal providers, searched[:providers]
    assert_equal "saga", searched[:query]
    assert_equal 12, searched[:limit]
    assert_equal "graphic", searched[:content_kind]
  end

  test "requested content kind filters strong conflicts after aggregation" do
    provider_results = [
      metadata_provider_result(
        source: "google_books",
        source_id: "graphic",
        title: "Graphic Result",
        content_kind: "graphic",
        classification_confidence: 90
      ),
      metadata_provider_result(
        source: "hardcover",
        source_id: "book",
        title: "Book Result",
        content_kind: "book",
        classification_confidence: 90
      ),
      metadata_provider_result(
        source: "openlibrary",
        source_id: "unknown",
        title: "Unknown Result",
        content_kind: "book",
        classification_confidence: 10
      )
    ]

    results = MetadataService.aggregate_provider_results(provider_results, content_kind: "manga")

    assert_equal [ "Graphic Result", "Unknown Result" ], results.map(&:title).sort
    assert results.all? { |result| result.content_kind == "graphic" }
  end

  test "strong graphic results remain when a slower provider fills the result limit with fallbacks" do
    SettingsService.set(:metadata_provider_priority, "openlibrary,comic_vine")
    comic_results = 10.times.map do |index|
      metadata_provider_result(
        source: "comic_vine",
        source_id: "comic-#{index}",
        title: "Low Comic #{index}",
        content_kind: "graphic",
        classification_confidence: 100
      )
    end
    fallback_results = 20.times.map do |index|
      metadata_provider_result(
        source: "openlibrary",
        source_id: "fallback-#{index}",
        title: "Low Fallback #{index}",
        content_kind: "graphic",
        classification_confidence: 20
      )
    end

    partial_results = MetadataService.aggregate_provider_results(comic_results, content_kind: "graphic")
    final_results = MetadataService.aggregate_provider_results(
      fallback_results + comic_results,
      content_kind: "graphic"
    )

    assert_equal 20, final_results.size
    assert_empty partial_results.map(&:work_id) - final_results.map(&:work_id)
    assert_equal Array.new(10, "comic_vine"), final_results.first(10).map(&:source)
  end

  test "provider priority orders strong requested-kind matches regardless of raw classification confidence" do
    SettingsService.set(:metadata_provider_priority, "google_books,comic_vine")
    provider_results = [
      metadata_provider_result(
        source: "comic_vine",
        source_id: "definitive-graphic",
        title: "Definitive Graphic",
        content_kind: "graphic",
        classification_confidence: 100
      ),
      metadata_provider_result(
        source: "google_books",
        source_id: "strong-graphic",
        title: "Strong Graphic",
        content_kind: "graphic",
        classification_confidence: 90
      )
    ]

    results = MetadataService.aggregate_provider_results(provider_results, content_kind: "graphic")

    assert_equal %w[google_books comic_vine], results.map(&:source)
  end

  test "search uses only DNB when it is the selected source" do
    SettingsService.set(:metadata_source, "dnb")

    VCR.turned_off do
      request = stub_dnb(dnb_fixture("print_book"), query: { "maximumRecords" => "20" })

      result = MetadataService.search("Harry Potter").sole

      assert_equal "dnb", result.source
      assert_equal "dnb:958577617", result.work_id
      assert_equal "https://d-nb.info/958577617", result.source_url
      assert_equal "de", result.language
      assert_requested request
    end
    assert_equal "healthy", MetadataProviderStatus.for_provider("dnb").status
  end

  test "automatic search sends nothing to DNB until it is enabled" do
    SettingsService.set(:metadata_source, "auto")
    assert_not_includes MetadataService.enabled_metadata_providers, "dnb"

    DnbClient.stub(:search, ->(*, **) { flunk "DNB should not be searched" }) do
      assert_equal [], MetadataService.search_provider("dnb", "quest")
    end

    SettingsService.set(:dnb_enabled, true)
    assert_includes MetadataService.enabled_metadata_providers, "dnb"
  end

  test "search uses the configured DNB limit" do
    SettingsService.set(:dnb_enabled, true)
    SettingsService.set(:dnb_search_limit, 7)

    VCR.turned_off do
      request = stub_dnb(dnb_response, query: { "maximumRecords" => "7" })

      assert_equal [], MetadataService.search_provider("dnb", "quest")
      assert_requested request
    end
  end

  test "a query DNB rejects does not degrade the provider" do
    SettingsService.set(:dnb_enabled, true)

    VCR.turned_off do
      stub_dnb(dnb_diagnostic(10, "Query syntax error"))
      outcome = MetadataService.search_provider("dnb", "quest", with_outcome: true)

      assert_not outcome.failed
      assert MetadataProviderStatus.for_provider("dnb").available?
    end
  end

  test "a DNB outage degrades the provider without failing the search" do
    SettingsService.set(:dnb_enabled, true)

    VCR.turned_off do
      stub_dnb("", status: 429)
      outcome = MetadataService.search_provider("dnb", "quest", with_outcome: true)

      assert outcome.failed
      assert_equal [], outcome.results
      assert_equal "rate_limited", MetadataProviderStatus.for_provider("dnb").status
    end
  end

  test "search merges a DNB edition with the Hardcover book that lists its ISBN" do
    SettingsService.set(:metadata_source, "auto")
    SettingsService.set(:metadata_provider_priority, "hardcover,dnb")
    SettingsService.set(:hardcover_api_token, "test_token")
    SettingsService.set(:open_library_enabled, false)
    SettingsService.set(:google_books_enabled, false)
    SettingsService.set(:dnb_enabled, true)

    VCR.turned_off do
      stub_dnb(dnb_fixture("print_book"))
      stub_hardcover_search([
        { "id" => 328491, "title" => "Harry Potter and the Philosopher's Stone", "author_names" => [ "J.K. Rowling" ],
          "release_year" => 1997, "isbns" => [ "9780747532699", "9783551551672" ] }
      ])

      result = MetadataService.search("Harry Potter").sole
      assert_equal %w[hardcover dnb], result.sources.map { |source| source[:source] }
      assert_equal "Harry Potter and the Philosopher's Stone", result.title

      SettingsService.set(:metadata_provider_priority, "dnb,hardcover")
      result = MetadataService.search("Harry Potter").sole
      assert_equal %w[dnb hardcover], result.sources.map { |source| source[:source] }
      assert_equal "Harry Potter und der Stein der Weisen", result.title
    end
  end

  test "searching an ISBN merges the DNB edition with the Open Library work that lists it" do
    SettingsService.set(:metadata_source, "auto")
    SettingsService.set(:metadata_provider_priority, "openlibrary,dnb")
    SettingsService.set(:hardcover_enabled, false)
    SettingsService.set(:google_books_enabled, false)
    SettingsService.set(:open_library_enabled, true)
    SettingsService.set(:dnb_enabled, true)

    VCR.turned_off do
      stub_dnb(dnb_fixture("print_book"), query: { "query" => "num=9783551551672" })
      stub_request(:get, "#{OpenLibraryClient::BASE_URL}/search.json")
        .with(query: hash_including("q" => "9783551551672", "fields" => /\bisbn\b/))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "docs" => [ {
            "key" => "/works/OL82563W", "title" => "Harry Potter and the Philosopher's Stone",
            "author_name" => [ "J. K. Rowling" ], "first_publish_year" => 1997,
            "isbn" => [ "9788884516107", "9783551551672" ]
          } ] }.to_json
        )

      result = MetadataService.search("9783551551672").sole

      assert_equal %w[openlibrary:OL82563W dnb:958577617], result.sources.pluck(:work_id)
    end
  end

  test "an Open Library work merges with the DNB edition it lists in either provider order" do
    SettingsService.set(:metadata_source, "auto")
    SettingsService.set(:hardcover_enabled, false)
    SettingsService.set(:google_books_enabled, false)
    SettingsService.set(:open_library_enabled, true)
    SettingsService.set(:dnb_enabled, true)

    VCR.turned_off do
      stub_dnb(dnb_response(
        dnb_book_record(idn: "958577617", title: "Der Stein der Weisen", author: "Rowling, J. K.", year: 1998, isbn: "9783551551672"),
        dnb_book_record(idn: "1111111111", title: "Der Stein der Weisen", author: "Rowling, J. K.", year: 1999, isbn: "9783551318688")
      ))
      stub_openlibrary_search([ {
        "key" => "/works/OL82563W", "title" => "Der Stein der Weisen", "author_name" => [ "J. K. Rowling" ],
        "first_publish_year" => 1998, "isbn" => [ "9783551318688" ]
      } ])

      [ "openlibrary,dnb", "dnb,openlibrary" ].each do |priority|
        SettingsService.set(:metadata_provider_priority, priority)

        groups = MetadataService.search("harry potter").map { |result| result.sources.pluck(:work_id).sort }

        assert_equal [ %w[dnb:1111111111 openlibrary:OL82563W], %w[dnb:958577617] ], groups.sort, priority
      end
    end
  end

  test "search groups a German edition with both providers it matches in every provider order" do
    SettingsService.set(:metadata_source, "auto")
    SettingsService.set(:hardcover_api_token, "test_token")
    SettingsService.set(:open_library_enabled, false)
    SettingsService.set(:dnb_enabled, true)

    VCR.turned_off do
      stub_dnb(dnb_response(
        dnb_book_record(idn: "958577617", title: "Der Stein der Weisen", author: "Rowling, J. K.", year: 1998, isbn: "9783551551672")
      ))
      stub_google_books_search([ google_books_item("gb-de", "Der Stein der Weisen", "J. K. Rowling", published_date: "1998") ])
      stub_hardcover_search([
        { "id" => 328491, "title" => "The Philosopher's Stone", "author_names" => [ "J. K. Rowling" ],
          "release_year" => 1997, "isbns" => [ "9783551551672" ] }
      ])

      %w[google_books hardcover dnb].permutation.each do |priority|
        SettingsService.set(:metadata_provider_priority, priority.join(","))

        result = MetadataService.search("harry potter").sole

        assert_equal priority, result.sources.pluck(:source)
        assert_equal "isbn:9783551551672", result.canonical_key
      end
    end
  end

  test "a Hardcover work keeps the Google Books edition sharing its title while DNB is off" do
    SettingsService.set(:metadata_source, "auto")
    SettingsService.set(:metadata_prefer_default_language, false)
    SettingsService.set(:metadata_provider_priority, "hardcover,google_books")
    SettingsService.set(:hardcover_api_token, "test_token")
    SettingsService.set(:open_library_enabled, false)
    assert_not DnbClient.configured?

    title = "Harry Potter und der Stein der Weisen"
    hardcover = HardcoverClient::SearchResult.new(
      id: "328491", title: title, author: "J.K. Rowling", description: nil, release_year: 1998, cover_url: nil,
      has_audiobook: nil, has_ebook: nil, series_name: nil, series_position: nil, isbns: []
    )

    VCR.turned_off do
      stub_google_books_search([
        google_books_item("gb-long", "#{title}: Roman", "J.K. Rowling", isbn_13: "9783551551672", published_date: "1998"),
        google_books_item("gb-short", title, "J.K. Rowling", isbn_13: "9783551551672", published_date: "1998")
      ])

      results = HardcoverClient.stub(:search, ->(*, **) { [ hardcover ] }) { MetadataService.search("harry potter") }

      assert_equal [ %w[hardcover:328491 google_books:gb-short], %w[google_books:gb-long] ],
        results.map { |result| result.sources.pluck(:work_id) }
      assert_equal "isbn:9783551551672", results.first.canonical_key
      assert_equal true, results.first.has_ebook
    end
  end

  test "a Hardcover work never hides a translation it lists while DNB and language ranking are off" do
    SettingsService.set(:metadata_prefer_default_language, false)
    assert_not DnbClient.configured?
    SettingsService.set(:metadata_provider_priority, "hardcover,google_books")

    hardcover = HardcoverClient::SearchResult.new(
      id: "328491", title: "Harry Potter and the Philosopher's Stone", author: "J.K. Rowling", description: nil,
      release_year: 1997, cover_url: nil, has_audiobook: true, has_ebook: true, series_name: nil, series_position: nil,
      isbns: [ "9783551551672" ]
    )
    google = GoogleBooksClient::SearchResult.new(
      id: "gb-de", title: "Harry Potter und der Stein der Weisen", author: "J.K. Rowling", description: nil,
      published_date: "1998", cover_url: nil, has_ebook: false, language: "de", isbn_13: "9783551551672"
    )
    results = [
      MetadataSearch::ResultNormalizer.call("hardcover", hardcover),
      MetadataSearch::ResultNormalizer.call("google_books", google)
    ]

    assert_equal [ hardcover.title, google.title ], MetadataService.aggregate_provider_results(results).map(&:title)
  end

  test "book_details asks DNB only when it is enabled or selected" do
    SettingsService.set(:metadata_source, "auto")

    VCR.turned_off do
      request = stub_dnb(dnb_fixture("print_book"))

      assert_nil MetadataService.book_details("dnb:958577617")
      assert_not_requested request

      SettingsService.set(:metadata_source, "dnb")
      assert_equal "Harry Potter und der Stein der Weisen", MetadataService.book_details("dnb:958577617").title
      assert_requested request

      SettingsService.set(:metadata_source, "auto")
      SettingsService.set(:dnb_enabled, true)
      assert_equal "Carlsen", MetadataService.book_details("dnb:958577617").publisher
    end
  end

  test "book_details handles dnb work_id" do
    SettingsService.set(:dnb_enabled, true)

    VCR.turned_off do
      stub_dnb(dnb_fixture("audiobook"), query: { "query" => "idn=1379107830" })

      result = MetadataService.book_details("dnb:1379107830")

      assert_kind_of MetadataService::SearchResult, result
      assert_equal "dnb:1379107830", result.work_id
      assert_equal "Die Känguru-Rebellion", result.title
      assert_equal "Marc-Uwe Kling", result.author
      assert_equal 2026, result.year
      assert_equal true, result.has_audiobook
      assert_nil result.has_ebook
      assert_equal "Deutsche Nationalbibliothek", result.source_name
      assert_equal "https://d-nb.info/1379107830", result.source_url
    end
  end

  test "test_connections includes DNB only when enabled" do
    SettingsService.set(:hardcover_enabled, false)
    SettingsService.set(:google_books_enabled, false)
    SettingsService.set(:open_library_enabled, false)
    assert_not MetadataService.test_connections.key?(:dnb)

    SettingsService.set(:dnb_enabled, true)
    VCR.turned_off do
      stub_dnb(dnb_fixture("print_book"))
      assert RemoteResult.succeeded?(MetadataService.test_connections.fetch(:dnb))
    end
  end

  test "the default language does not affect ranking unless preferred" do
    SettingsService.set(:metadata_provider_priority, "hardcover,google_books,dnb")
    SettingsService.set(:default_language, "de")

    assert_equal %w[hardcover google_books dnb], MetadataService.aggregate_provider_results(mixed_language_results).map(&:source)
  end

  test "the preferred language ranks first and keeps provider priority within each group" do
    SettingsService.set(:metadata_provider_priority, "hardcover,google_books,dnb")
    SettingsService.set(:metadata_prefer_default_language, true)
    SettingsService.set(:default_language, "de")

    results = mixed_language_results + [
      metadata_provider_result(source: "google_books", source_id: "gb-de", title: "Zweite deutsche Ausgabe", language: "de")
    ]

    assert_equal %w[google_books:gb-de dnb:d1 hardcover:hc1 google_books:gb1],
      MetadataService.aggregate_provider_results(results).map(&:work_id)
    assert_equal [ "google_books:gb-de" ], MetadataService.aggregate_provider_results(results, limit: 1).map(&:work_id)
  end

  test "a regional default language matches its base language" do
    SettingsService.set(:metadata_prefer_default_language, true)
    SettingsService.set(:default_language, "pt-BR")

    results = [
      metadata_provider_result(source: "hardcover", source_id: "hc1", title: "Original"),
      metadata_provider_result(source: "google_books", source_id: "gb1", title: "Tradução", language: "pt")
    ]

    assert_equal %w[google_books hardcover], MetadataService.aggregate_provider_results(results).map(&:source)
  end

  test "a blank default language leaves ranking unchanged" do
    SettingsService.set(:metadata_provider_priority, "hardcover,google_books,dnb")
    SettingsService.set(:metadata_prefer_default_language, true)
    SettingsService.set(:default_language, "")

    assert_equal %w[hardcover google_books dnb], MetadataService.aggregate_provider_results(mixed_language_results).map(&:source)
  end

  test "the preferred language never outranks the requested content kind" do
    SettingsService.set(:metadata_prefer_default_language, true)
    SettingsService.set(:default_language, "de")

    results = [
      metadata_provider_result(source: "dnb", source_id: "d1", title: "Deutscher Roman", language: "de"),
      metadata_provider_result(source: "google_books", source_id: "gb1", title: "English Comic", language: "en",
        content_kind: "graphic", classification_confidence: 90)
    ]

    assert_equal %w[google_books dnb], MetadataService.aggregate_provider_results(results, content_kind: "graphic").map(&:source)
  end

  test "search_google_books returns empty array when provider disabled" do
    SettingsService.set(:google_books_enabled, false)

    GoogleBooksClient.stub(:search, ->(*) { raise "should not be called" }) do
      assert_equal [], MetadataService.send(:search_google_books, "fiction", 10)
    end
  end

  test "search_openlibrary returns empty array when provider disabled" do
    SettingsService.set(:open_library_enabled, false)

    OpenLibraryClient.stub(:search, ->(*) { raise "should not be called" }) do
      assert_equal [], MetadataService.send(:search_openlibrary, "fiction", 10)
    end
  end

  private

  def mixed_language_results
    [
      metadata_provider_result(source: "hardcover", source_id: "hc1", title: "English Original"),
      metadata_provider_result(source: "google_books", source_id: "gb1", title: "English Reprint", language: "en"),
      metadata_provider_result(source: "dnb", source_id: "d1", title: "Deutsche Ausgabe", language: "de")
    ]
  end

  def metadata_provider_result(source:, source_id:, title:, author: "Author", year: 1937,
    content_kind: "book", classification_confidence: 10, language: nil, isbn_13: nil)
    MetadataSearch::ProviderResult.new(
      source: source,
      source_id: source_id,
      title: title,
      author: author,
      year: year,
      description: nil,
      cover_url: nil,
      isbn_10: nil,
      isbn_13: isbn_13,
      publisher: nil,
      page_count: nil,
      language: language,
      series_name: nil,
      series_position: nil,
      has_ebook: nil,
      has_audiobook: nil,
      source_url: "https://example.test/#{source_id}",
      raw_payload: nil,
      content_kind: content_kind,
      classification_confidence: classification_confidence
    )
  end

  def stub_hardcover_search(results, expected_per_page: nil)
    typesense_response = {
      "facet_counts" => [],
      "found" => results.size,
      "hits" => results.map { |r| { "document" => r } },
      "request_params" => {},
      "search_cutoff" => false,
      "search_time_ms" => 5
    }

    stub = stub_request(:post, HardcoverClient::BASE_URL)
    if expected_per_page
      stub = stub.with do |request|
        JSON.parse(request.body).dig("variables", "perPage") == expected_per_page
      end
    end

    stub.to_return(
      status: 200,
      headers: { "Content-Type" => "application/json" },
      body: { "data" => { "search" => { "results" => typesense_response } } }.to_json
    )
  end

  def stub_hardcover_book(book_data)
    stub_request(:post, HardcoverClient::BASE_URL)
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: { "data" => { "books" => [ book_data ] } }.to_json
      )
  end

  def stub_openlibrary_search(docs)
    stub_openlibrary_query("harry potter", docs: docs)
  end

  def stub_openlibrary_query(query, status: 200, docs: [])
    stub_request(:get, "#{OpenLibraryClient::BASE_URL}/search.json")
      .with(query: hash_including("q" => query))
      .to_return(
        status: status,
        headers: { "Content-Type" => "application/json" },
        body: { "docs" => docs }.to_json
      )
  end

  def google_books_item(id, title, author, isbn_13: nil, published_date: "1997-06-26")
    identifiers = []
    identifiers << { "type" => "ISBN_13", "identifier" => isbn_13 } if isbn_13.present?

    {
      "id" => id,
      "volumeInfo" => {
        "title" => title,
        "authors" => [ author ],
        "description" => "Description",
        "publishedDate" => published_date,
        "industryIdentifiers" => identifiers,
        "imageLinks" => { "thumbnail" => "https://books.google.com/cover.jpg" }
      },
      "saleInfo" => { "isEbook" => true }
    }
  end

  def stub_google_books_search(items, expected_max_results: nil, expected_status: 200)
    stub = stub_request(:get, "#{GoogleBooksClient::BASE_URL}/books/v1/volumes")
      .with(query: hash_including("q" => "harry potter"))

    if expected_max_results
      stub = stub.with(query: hash_including("q" => "harry potter", "maxResults" => expected_max_results.to_s))
    end

    stub.to_return(
      status: expected_status,
      headers: { "Content-Type" => "application/json" },
      body: { "items" => items }.to_json
    )
  end

  def stub_google_books_book(id, item)
    stub_request(:get, "#{GoogleBooksClient::BASE_URL}/books/v1/volumes/#{id}")
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: item.to_json
      )
  end
end
