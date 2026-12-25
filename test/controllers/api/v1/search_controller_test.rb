# frozen_string_literal: true

require "test_helper"
require_relative "../../../test_helpers/dnb_test_helper"

class API::V1::SearchControllerTest < ActionDispatch::IntegrationTest
  include DnbTestHelper

  setup do
    SettingsService.set(:api_token, "apitoken")
  end

  test "returns metadata search results" do
    result = MetadataService::SearchResult.new(
      source: "openlibrary",
      source_id: "OL_API_SEARCH_123W",
      title: "API Search Book",
      author: "Search Author",
      description: nil,
      year: 2024,
      cover_url: nil,
      has_audiobook: nil,
      has_ebook: nil,
      series_name: nil,
      series_position: nil
    )

    MetadataService.stub(:search, [ result ]) do
      get api_v1_search_path,
        headers: { "Authorization" => "Bearer apitoken" },
        params: { q: "api search" }
    end

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal "openlibrary:OL_API_SEARCH_123W", body.dig("results", 0, "work_id")
    assert_equal "API Search Book", body.dig("results", 0, "title")
    assert_equal "Open Library", body.dig("results", 0, "source_name")
    assert_equal "https://openlibrary.org/works/OL_API_SEARCH_123W", body.dig("results", 0, "source_url")
  end

  test "reports dnb failures" do
    {
      DnbClient::ConnectionError => [ :service_unavailable, "Unable to connect to metadata service" ],
      DnbClient::RateLimitError => [ :bad_gateway, "dnb failed" ]
    }.each do |error, (status, message)|
      MetadataService.stub(:search, ->(*, **) { raise error, "dnb failed" }) do
        get api_v1_search_path, headers: { "Authorization" => "Bearer apitoken" }, params: { q: "tintenherz" }
      end

      assert_response status
      assert_equal [ message ], JSON.parse(response.body)["errors"]
    end
  end

  test "returns no results while dnb is rate limited" do
    SettingsService.set(:metadata_source, "dnb")

    VCR.turned_off do
      request = stub_dnb("", status: 429)

      get api_v1_search_path, headers: { "Authorization" => "Bearer apitoken" }, params: { q: "tintenherz" }

      assert_requested request
    end

    assert_response :success
    assert_equal({ "results" => [] }, JSON.parse(response.body))
    assert_equal "rate_limited", MetadataProviderStatus.for_provider("dnb").status
  end

  test "returns aggregated candidate fields" do
    candidate = MetadataSearch::Candidate.new(
      canonical_key: "isbn:9780547928227",
      title: "The Hobbit",
      author: "J.R.R. Tolkien",
      year: 1937,
      description: nil,
      cover_url: nil,
      series_name: nil,
      series_position: nil,
      has_ebook: true,
      has_audiobook: nil,
      confidence: 100,
      editions: [ { source: "google_books", source_id: "gb123", isbn_13: "9780547928227" } ],
      sources: [
        { source: "openlibrary", source_id: "OL123W", source_name: "Open Library", source_url: "https://openlibrary.org/works/OL123W", work_id: "openlibrary:OL123W" },
        { source: "google_books", source_id: "gb123", source_name: "Google Books", source_url: "https://books.google.com/books?id=gb123", work_id: "google_books:gb123" }
      ]
    )

    MetadataService.stub(:search, [ candidate ]) do
      get api_v1_search_path,
        headers: { "Authorization" => "Bearer apitoken" },
        params: { q: "hobbit" }
    end

    assert_response :success
    body = JSON.parse(response.body)
    payload = body.fetch("results").first
    assert_equal "isbn:9780547928227", payload["canonical_key"]
    assert_equal "openlibrary:OL123W", payload["work_id"]
    assert_equal "openlibrary", payload["source"]
    assert_equal [ "openlibrary", "google_books" ], payload.fetch("sources").map { |source| source["source"] }
    assert_equal 1, payload.fetch("editions").size
    assert_equal 100, payload["confidence"]
  end

  test "normalizes legacy graphic filters and result kinds" do
    result = MetadataSearch::Candidate.new(
      canonical_key: "comic_vine:4000-1",
      title: "Graphic Title",
      author: nil,
      description: nil,
      year: nil,
      cover_url: nil,
      has_audiobook: nil,
      has_ebook: nil,
      series_name: nil,
      series_position: nil,
      confidence: 100,
      editions: [],
      sources: [ {
        source: "comic_vine",
        source_id: "4000-1",
        source_name: "Comic Vine",
        source_url: nil,
        work_id: "comic_vine:4000-1"
      } ],
      content_kind: "manga"
    )

    MetadataService.stub(:search, ->(_query, limit:, content_kind:, **options) {
      assert_equal "graphic", content_kind
      assert_equal 10, limit
      assert_empty options
      [ result ]
    }) do
      get api_v1_search_path,
        headers: { "Authorization" => "Bearer apitoken" },
        params: { q: "akira", content_kind: "comic" }
    end

    assert_response :success
    payload = JSON.parse(response.body).fetch("results").first
    assert_equal "graphic", payload["content_kind"]
    assert_equal [ "comicbook" ], payload["available_book_types"]
  end

  test "requires a query" do
    get api_v1_search_path,
      headers: { "Authorization" => "Bearer apitoken" }

    assert_response :unprocessable_entity
  end
end
