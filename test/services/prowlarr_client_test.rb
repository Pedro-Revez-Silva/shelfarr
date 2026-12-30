# frozen_string_literal: true

require "test_helper"

class ProwlarrClientTest < ActiveSupport::TestCase
  # Indexer advertising the structured book search params Prowlarr needs before
  # it will accept a {title:}/{author:} query.
  STRUCTURED_INDEXER = {
    "id" => 1,
    "name" => "StructuredIndexer",
    "capabilities" => { "bookSearchParams" => [ "q", "author", "title" ] }
  }.freeze

  # The common case: a tracker that only accepts free text.
  FREE_TEXT_INDEXER = {
    "id" => 2,
    "name" => "FreeTextIndexer",
    "capabilities" => { "bookSearchParams" => [ "q" ] }
  }.freeze

  setup do
    SettingsService.set(:prowlarr_url, "http://localhost:9696")
    SettingsService.set(:prowlarr_api_key, "test-api-key-12345")
  end

  teardown do
    ProwlarrClient.instance_variable_set(:@connection, nil)
  end

  test "configured? returns true when both url and api_key are set" do
    assert ProwlarrClient.configured?
  end

  test "configured? returns false when url is missing" do
    SettingsService.set(:prowlarr_url, "")
    assert_not ProwlarrClient.configured?
  end

  test "configured? returns false when api_key is missing" do
    SettingsService.set(:prowlarr_api_key, "")
    assert_not ProwlarrClient.configured?
  end

  test "search raises NotConfiguredError when not configured" do
    SettingsService.set(:prowlarr_api_key, "")

    assert_raises ProwlarrClient::NotConfiguredError do
      ProwlarrClient.search("test query")
    end
  end

  test "search returns array of Result objects" do
    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search.*harry.*potter}i)
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            {
              "guid" => "abc123",
              "title" => "Harry Potter Audiobook Collection",
              "indexer" => "TestIndexer",
              "indexerId" => 11,
              "size" => 1073741824,
              "seeders" => 50,
              "leechers" => 10,
              "downloadUrl" => "http://example.com/download/abc123",
              "magnetUrl" => "magnet:?xt=urn:btih:abc123",
              "infoUrl" => "http://example.com/info/abc123",
              "publishDate" => "2024-01-15T10:00:00Z",
              "categories" => [ { "id" => 7020, "name" => "Books/EBook" } ]
            }
          ].to_json
        )

      results = ProwlarrClient.search("harry potter audiobook")

      assert_kind_of Array, results
      assert_equal 1, results.size

      result = results.first
      assert_kind_of ProwlarrClient::Result, result
      assert_equal "abc123", result.guid
      assert_equal "Harry Potter Audiobook Collection", result.title
      assert_equal "TestIndexer", result.indexer
      assert_equal 11, result.indexer_id
      assert_equal 50, result.seeders
      assert_equal "magnet:?xt=urn:btih:abc123", result.download_link
      assert_equal [ 7020 ], result.category_ids
    end
  end

  test "search stores an info hash when the download url is not a magnet" do
    info_hash = "cd" * 20

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            {
              "guid" => "prowlarr-hash",
              "title" => "Same Book EPUB",
              "indexer" => "OtherIndexer",
              "indexerId" => 12,
              "size" => 4096,
              "seeders" => 3,
              "leechers" => 0,
              "downloadUrl" => "http://prowlarr.example/2/download",
              "infoHash" => info_hash.upcase,
              "publishDate" => "2024-01-15T10:00:00Z"
            }
          ].to_json
        )

      result = ProwlarrClient.search("same book").first

      assert_equal "http://prowlarr.example/2/download", result.download_url
      assert_nil result.magnet_url
      assert_equal info_hash, result.info_hash
    end
  end

  test "search uses Prowlarr book search when title or author are provided" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER)

      search_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          query = req.uri.query_values
          query["type"] == "book" &&
            query["query"].include?("{title:Harry Potter and the Goblet of Fire}") &&
            query["query"].include?("{author:J.K. Rowling}") &&
            query["query"].include?("French")
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      results = ProwlarrClient.search(
        "French",
        book_type: :ebook,
        title: "Harry Potter and the Goblet of Fire",
        author: "J.K. Rowling"
      )

      assert_equal [], results
      assert_requested search_stub
    end
  end

  test "search sanitizes braces in structured book query values" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER)

      search_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          query = req.uri.query_values
          query["type"] == "book" &&
            query["query"].include?("{title:The Example Title}") &&
            query["query"].include?("{author:Ada Lovelace}") &&
            !query["query"].include?("{Title}") &&
            !query["query"].include?("{Ada}")
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      results = ProwlarrClient.search(
        "",
        book_type: :ebook,
        title: "The {Example} Title",
        author: "{Ada} Lovelace"
      )

      assert_equal [], results
      assert_requested search_stub
    end
  end

  test "search sends a free-text book query to indexers that only support q" do
    VCR.turned_off do
      stub_indexers(FREE_TEXT_INDEXER)

      search_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          query = req.uri.query_values

          query["type"] == "book" &&
            query["query"] == "Inferno Dan Brown" &&
            # A single plan covers every indexer Prowlarr would search anyway,
            # so it is left unrestricted rather than pinned to a selection.
            query["indexerIds"].nil?
        end
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      assert_equal [], ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")
      assert_requested search_stub
    end
  end

  test "search splits a book search by what each indexer can accept" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER, FREE_TEXT_INDEXER)

      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          query = req.uri.query_values

          query["indexerIds"] == "1" &&
            query["query"] == "{title:Inferno} {author:Dan Brown}"
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "guid" => "structured-1", "title" => "Inferno", "indexer" => "StructuredIndexer" } ].to_json
        )

      free_text_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          query = req.uri.query_values

          query["indexerIds"] == "2" && query["query"] == "Inferno Dan Brown"
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "guid" => "free-text-1", "title" => "Inferno", "indexer" => "FreeTextIndexer" } ].to_json
        )

      results = ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")

      assert_equal [ "structured-1", "free-text-1" ], results.map(&:guid)
      assert_requested structured_stub
      assert_requested free_text_stub
    end
  end

  test "search does not widen to every indexer when the indexer list is unavailable" do
    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexer}).to_return(status: 500, body: "")

      search_stub = stub_request(:get, %r{localhost:9696/api/v1/search})

      error = assert_raises(IndexerClients::Base::Error) do
        ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")
      end
      assert_match(/500/, error.message)
      assert_not_requested search_stub
    end
  end

  test "search does not plan around a disabled indexer" do
    VCR.turned_off do
      # /api/v1/indexer returns every configured definition, disabled ones
      # included, but Prowlarr will not search them: a selection naming only
      # disabled indexers fails the search outright.
      stub_indexers(STRUCTURED_INDEXER, FREE_TEXT_INDEXER.merge("enable" => false))

      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with do |req|
          query = req.uri.query_values

          query["query"] == "{title:Inferno} {author:Dan Brown}" && query["indexerIds"].nil?
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "guid" => "structured-1", "title" => "Inferno", "indexer" => "StructuredIndexer" } ].to_json
        )

      results = ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")

      assert_equal [ "structured-1" ], results.map(&:guid)
      assert_requested structured_stub
      assert_not_requested :get, %r{localhost:9696/api/v1/search}, query: hash_including("indexerIds" => "2")
    end
  end

  test "search does not plan around an indexer Prowlarr has temporarily blocked" do
    VCR.turned_off do
      blocked = FREE_TEXT_INDEXER.merge("status" => { "disabledTill" => 1.hour.from_now.utc.iso8601 })
      stub_indexers(STRUCTURED_INDEXER, blocked)

      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["query"] == "{title:Inferno} {author:Dan Brown}" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      assert_equal [], ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")
      assert_requested structured_stub
      assert_not_requested :get, %r{localhost:9696/api/v1/search}, query: hash_including("query" => "Inferno Dan Brown")
    end
  end

  test "search returns nothing when every indexer in scope is unavailable" do
    VCR.turned_off do
      stub_indexers(
        STRUCTURED_INDEXER.merge("enable" => false),
        FREE_TEXT_INDEXER.merge("enable" => false)
      )

      assert_equal [], ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")
      assert_not_requested :get, %r{localhost:9696/api/v1/search}
    end
  end

  test "search keeps the results of a plan that succeeded when another plan fails" do
    VCR.turned_off do
      # An indexer can be disabled or blocked between reading the list and
      # running the search; Prowlarr then answers 400 for that selection.
      stub_indexers(STRUCTURED_INDEXER, FREE_TEXT_INDEXER)

      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["indexerIds"] == "1" }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "guid" => "structured-1", "title" => "Inferno", "indexer" => "StructuredIndexer" } ].to_json
        )

      free_text_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["indexerIds"] == "2" }
        .to_return(status: 400, body: "")

      results = ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")

      assert_equal [ "structured-1" ], results.map(&:guid)
      assert_requested structured_stub
      assert_requested free_text_stub
    end
  end

  test "search raises when every book search plan fails" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER, FREE_TEXT_INDEXER)
      stub_request(:get, %r{localhost:9696/api/v1/search}).to_return(status: 400, body: "")

      assert_raises IndexerClients::Base::Error do
        ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")
      end
    end
  end

  test "search de-duplicates plan results by guid, keeping the higher-priority indexer" do
    VCR.turned_off do
      # Prowlarr de-duplicates by GUID within one search and keeps the copy from
      # the indexer with the lowest priority number. Splitting the search across
      # plans makes that this client's job.
      stub_indexers(
        STRUCTURED_INDEXER.merge("priority" => 50),
        FREE_TEXT_INDEXER.merge("priority" => 1)
      )

      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["indexerIds"] == "1" }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "guid" => "shared", "title" => "Inferno", "indexer" => "StructuredIndexer", "indexerId" => 1 } ].to_json
        )

      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["indexerIds"] == "2" }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            { "guid" => "shared", "title" => "Inferno", "indexer" => "FreeTextIndexer", "indexerId" => 2 },
            { "guid" => "free-text-only", "title" => "Inferno", "indexer" => "FreeTextIndexer", "indexerId" => 2 }
          ].to_json
        )

      results = ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")

      assert_equal [ "shared", "free-text-only" ], results.map(&:guid)
      assert_equal "FreeTextIndexer", results.first.indexer
    end
  end

  test "search handles empty results" do
    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      results = ProwlarrClient.search("xyznonexistent123456789")
      assert_equal [], results
    end
  end

  test "Result.downloadable? returns true with magnet_url" do
    result = ProwlarrClient::Result.new(
      guid: "test", title: "Test", indexer: "Test", size_bytes: 100,
      seeders: 10, leechers: 5, download_url: nil, magnet_url: "magnet:?xt=test",
      info_url: nil, published_at: nil
    )
    assert result.downloadable?
  end

  test "Result.downloadable? returns true with download_url" do
    result = ProwlarrClient::Result.new(
      guid: "test", title: "Test", indexer: "Test", size_bytes: 100,
      seeders: 10, leechers: 5, download_url: "http://example.com/download",
      magnet_url: nil, info_url: nil, published_at: nil
    )
    assert result.downloadable?
  end

  test "Result.downloadable? returns false without links" do
    result = ProwlarrClient::Result.new(
      guid: "test", title: "Test", indexer: "Test", size_bytes: 100,
      seeders: 10, leechers: 5, download_url: nil, magnet_url: nil,
      info_url: nil, published_at: nil
    )
    assert_not result.downloadable?
  end

  test "Result.download_link prefers magnet over download_url" do
    result = ProwlarrClient::Result.new(
      guid: "test", title: "Test", indexer: "Test", size_bytes: 100,
      seeders: 10, leechers: 5, download_url: "http://example.com/download",
      magnet_url: "magnet:?xt=test", info_url: nil, published_at: nil
    )
    assert_equal "magnet:?xt=test", result.download_link
  end

  test "extract_download_url redacts sensitive query params in logs" do
    logger = Struct.new(:messages) do
      def debug(message)
        messages << message
      end
    end.new([])

    item = {
      "indexer" => "TestIndexer",
      "downloadUrl" => "http://prowlarr:9696/11/download?apikey=secret&file=Atomic+Habits"
    }

    url = Rails.stub(:logger, logger) do
      ProwlarrClient.send(:extract_download_url, item)
    end

    assert_equal item["downloadUrl"], url
    assert_includes logger.messages.first, "apikey=[REDACTED]"
    assert_includes logger.messages.first, "file=Atomic+Habits"
    assert_not_includes logger.messages.first, "apikey=secret"
  end

  test "Result.size_human returns formatted size" do
    result = ProwlarrClient::Result.new(
      guid: "test", title: "Test", indexer: "Test", size_bytes: 1073741824,
      seeders: 10, leechers: 5, download_url: nil, magnet_url: nil,
      info_url: nil, published_at: nil
    )
    assert_equal "1 GB", result.size_human
  end

  test "handles URLs with base path like /prowlarr" do
    SettingsService.set(:prowlarr_url, "http://localhost:9696/prowlarr")
    ProwlarrClient.instance_variable_set(:@connection, nil)

    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/prowlarr/api/v1/indexer")
        .to_return(status: 200, body: "[]")

      assert ProwlarrClient.test_connection
    end
  end

  test "handles URLs with trailing slash" do
    SettingsService.set(:prowlarr_url, "http://localhost:9696/prowlarr/")
    ProwlarrClient.instance_variable_set(:@connection, nil)

    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/prowlarr/api/v1/indexer")
        .to_return(status: 200, body: "[]")

      assert ProwlarrClient.test_connection
    end
  end

  test "configured_tags returns empty array when not set" do
    SettingsService.set(:prowlarr_tags, "")
    assert_equal [], ProwlarrClient.configured_tags
  end

  test "configured_tags parses comma-separated tag IDs" do
    SettingsService.set(:prowlarr_tags, "1, 5, 10")
    assert_equal [ 1, 5, 10 ], ProwlarrClient.configured_tags
  end

  test "configured_tags ignores invalid values" do
    SettingsService.set(:prowlarr_tags, "1, abc, 5")
    assert_equal [ 1, 5 ], ProwlarrClient.configured_tags
  end

  test "configured_tag_names parses non-numeric tag values" do
    SettingsService.set(:prowlarr_tags, "1, books, 5,  bookshelf ")
    assert_equal [ "books", "bookshelf" ], ProwlarrClient.send(:configured_tag_names)
  end

  test "filtered_indexer_ids returns nil when no tags configured" do
    SettingsService.set(:prowlarr_tags, "")
    assert_nil ProwlarrClient.filtered_indexer_ids
  end

  test "filtered_indexer_ids filters indexers by tag" do
    SettingsService.set(:prowlarr_tags, "3")
    ProwlarrClient.instance_variable_set(:@connection, nil)

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexer})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            { "id" => 1, "name" => "Indexer1", "tags" => [ 1, 2 ] },
            { "id" => 2, "name" => "Indexer2", "tags" => [ 3 ] },
            { "id" => 3, "name" => "Indexer3", "tags" => [ 2, 3 ] }
          ].to_json
        )

      result = ProwlarrClient.filtered_indexer_ids
      assert_equal [ 2, 3 ], result
    end
  end

  test "filtered_indexer_ids resolves tag names to IDs" do
    SettingsService.set(:prowlarr_tags, "books")
    ProwlarrClient.instance_variable_set(:@connection, nil)

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/tag})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            { "id" => 7, "label" => "other" },
            { "id" => 42, "label" => "books" }
          ].to_json
        )

      stub_request(:get, %r{localhost:9696/api/v1/indexer})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            { "id" => 1, "name" => "Indexer1", "tags" => [ 7 ] },
            { "id" => 2, "name" => "Indexer2", "tags" => [ 42 ] }
          ].to_json
        )

      assert_equal [ 2 ], ProwlarrClient.filtered_indexer_ids
    end
  end

  test "search passes indexerIds when tags configured" do
    SettingsService.set(:prowlarr_tags, "3")
    ProwlarrClient.instance_variable_set(:@connection, nil)

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexer})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            { "id" => 1, "name" => "Indexer1", "tags" => [ 1 ] },
            { "id" => 2, "name" => "Indexer2", "tags" => [ 3 ] }
          ].to_json
        )

      search_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with(query: hash_including("indexerIds" => "2"))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      ProwlarrClient.search("test query")
      assert_requested search_stub
    end
  end

  test "search passes indexerIds when tags configured by name" do
    SettingsService.set(:prowlarr_tags, "books")
    ProwlarrClient.instance_variable_set(:@connection, nil)

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/tag})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            { "id" => 7, "label" => "other" },
            { "id" => 42, "label" => "books" }
          ].to_json
        )

      stub_request(:get, %r{localhost:9696/api/v1/indexer})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            { "id" => 1, "name" => "Indexer1", "tags" => [ 7 ] },
            { "id" => 2, "name" => "Indexer2", "tags" => [ 42 ] }
          ].to_json
        )

      search_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with(query: hash_including("indexerIds" => "2"))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      ProwlarrClient.search("test query")
      assert_requested search_stub
    end
  end

  test "a tag endpoint 500 does not clear the tag scope" do
    SettingsService.set(:prowlarr_tags, "books")
    ProwlarrClient.instance_variable_set(:@connection, nil)

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/tag})
        .to_return(
          status: 500,
          headers: { "Content-Type" => "application/json" },
          body: { "error" => "boom" }.to_json
        )
      stub_indexers(
        { "id" => 1, "name" => "Untagged", "tags" => [ 7 ],
          "capabilities" => { "bookSearchParams" => [ "q" ] } },
        { "id" => 2, "name" => "Tagged", "tags" => [ 42 ],
          "capabilities" => { "bookSearchParams" => [ "q" ] } }
      )
      search_stub = stub_request(:get, %r{localhost:9696/api/v1/search})

      error = assert_raises(IndexerClients::Base::Error) do
        ProwlarrClient.search("", title: "Frankenstein", author: "Mary Shelley")
      end

      assert_match(/500/, error.message)
      assert_not_requested search_stub
    end
  end

  test "book search keeps a name-resolved tag scope when the tag endpoint fails again" do
    SettingsService.set(:prowlarr_tags, "books")
    ProwlarrClient.instance_variable_set(:@connection, nil)

    VCR.turned_off do
      # The tag names resolve once, then the endpoint starts failing. The scope
      # was already resolved, so the book search must still be restricted to it.
      stub_request(:get, %r{localhost:9696/api/v1/tag})
        .to_return(
          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [ { "id" => 42, "label" => "books" } ].to_json
          },
          {
            status: 500,
            headers: { "Content-Type" => "application/json" },
            body: { "error" => "boom" }.to_json
          }
        )

      # Both are free-text only, so the split leaves a single plan — the path
      # that drops indexerIds when nothing is scoping the search.
      stub_indexers(
        { "id" => 1, "name" => "Untagged", "tags" => [ 7 ],
          "capabilities" => { "bookSearchParams" => [ "q" ] } },
        { "id" => 2, "name" => "Tagged", "tags" => [ 42 ],
          "capabilities" => { "bookSearchParams" => [ "q" ] } }
      )

      search_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with(query: hash_including("type" => "book", "indexerIds" => "2"))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      ProwlarrClient.search("", title: "Frankenstein", author: "Mary Shelley")
      assert_requested search_stub
    end
  end

  test "test_connection uses a supplied url and api key without replacing the saved connection" do
    VCR.turned_off do
      saved = stub_request(:get, "http://localhost:9696/api/v1/indexer")
        .with(headers: { "X-Api-Key" => "test-api-key-12345" })
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })
      unsaved = stub_request(:get, "http://prowlarr.example:9696/api/v1/indexer")
        .with(headers: { "X-Api-Key" => "fresh-key" })
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      assert ProwlarrClient.test_connection(url: "http://prowlarr.example:9696", api_key: "fresh-key")
      assert_requested unsaved
      assert_not_requested saved
      assert_equal "http://localhost:9696", SettingsService.get(:prowlarr_url)
      assert_equal "test-api-key-12345", SettingsService.get(:prowlarr_api_key)

      assert ProwlarrClient.test_connection
      assert_requested saved
    end
  end

  test "test_connection raises unauthorized when the API key is rejected" do
    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/api/v1/indexer").to_return(status: 401)

      error = assert_raises(IndexerClients::Base::AuthenticationError) do
        ProwlarrClient.test_connection
      end

      assert_equal "Unauthorized", error.message
    end
  end

  test "test_connection raises a timeout instead of returning false" do
    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/api/v1/indexer").to_timeout

      error = assert_raises(IndexerClients::Base::ConnectionError) do
        ProwlarrClient.test_connection
      end

      assert_equal "Connection timed out", error.message
    end
  end

  test "test_connection raises connection refused" do
    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/api/v1/indexer")
        .to_raise(Errno::ECONNREFUSED.new("Connection refused - connect(2)"))

      error = assert_raises(IndexerClients::Base::ConnectionError) do
        ProwlarrClient.test_connection
      end

      assert_equal "Connection refused", error.message
    end
  end

  test "test_connection raises DNS failures" do
    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/api/v1/indexer").to_raise(
        SocketError.new("Failed to open TCP connection to prowlarr:9696 (getaddrinfo: Name or service not known)")
      )

      error = assert_raises(IndexerClients::Base::ConnectionError) do
        ProwlarrClient.test_connection
      end

      assert_equal "Could not resolve host", error.message
    end
  end

  test "test_connection raises TLS failures" do
    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/api/v1/indexer")
        .to_raise(Faraday::SSLError.new("SSL certificate verify failed"))

      error = assert_raises(IndexerClients::Base::ConnectionError) do
        ProwlarrClient.test_connection
      end

      assert_equal "TLS connection failed", error.message
    end
  end

  test "test_connection still raises unclassified API errors" do
    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/api/v1/indexer").to_return(status: 500, body: "")

      error = assert_raises(IndexerClients::Base::Error) do
        ProwlarrClient.test_connection
      end

      assert_match "500", error.message
    end
  end

  test "test_connection does not retry TLS failures" do
    VCR.turned_off do
      request = stub_request(:get, "http://localhost:9696/api/v1/indexer")
        .to_raise(Faraday::SSLError.new("SSL certificate verify failed"))

      error = assert_raises(IndexerClients::Base::ConnectionError) do
        ProwlarrClient.test_connection
      end

      assert_equal "TLS connection failed", error.message
      assert_requested request, times: 1
    end
  end

  test "search raises ConnectionError on SSL error" do
    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_raise(Faraday::SSLError.new("SSL certificate verify failed"))

      assert_raises ProwlarrClient::ConnectionError do
        ProwlarrClient.search("test query")
      end
    end
  end

  test "test_connection retries one transient connection failure" do
    VCR.turned_off do
      request = stub_request(:get, "http://localhost:9696/api/v1/indexer")
        .to_raise(Faraday::ConnectionFailed.new("Connection refused"))
        .then
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      assert ProwlarrClient.test_connection
      assert_requested request, times: 2
    end
  end

  test "search retries one transient timeout" do
    VCR.turned_off do
      request = stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_raise(Faraday::TimeoutError.new("execution expired"))
        .then
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      assert_equal [], ProwlarrClient.search("test")
      assert_requested request, times: 2
    end
  end

  test "search stops after one retry when connection failures persist" do
    VCR.turned_off do
      request = stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_raise(Faraday::ConnectionFailed.new("Connection reset by peer"))

      assert_raises ProwlarrClient::ConnectionError do
        ProwlarrClient.search("test")
      end
      assert_requested request, times: 2
    end
  end

  test "search does not retry API responses" do
    VCR.turned_off do
      request = stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return(status: 503, body: { error: "unavailable" }.to_json,
          headers: { "Content-Type" => "application/json" })

      assert_raises ProwlarrClient::Error do
        ProwlarrClient.search("test")
      end
      assert_requested request, times: 1
    end
  end

  # The jobs process never sees the web process's reset_all_connections!.
  test "search sends the corrected Prowlarr API key without resetting the connection" do
    SettingsService.set(:prowlarr_url, "http://prowlarr.example:9696")
    SettingsService.set(:prowlarr_api_key, "old-key")
    ProwlarrClient.reset_connection!

    VCR.turned_off do
      stub_request(:get, "http://prowlarr.example:9696/api/v1/indexer")
        .with(headers: { "X-Api-Key" => "old-key" })
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      assert ProwlarrClient.test_connection

      SettingsService.set(:prowlarr_api_key, "new-key")

      corrected = stub_request(:get, %r{\Ahttp://prowlarr\.example:9696/api/v1/search})
        .with(headers: { "X-Api-Key" => "new-key" })
        .to_raise(Faraday::ConnectionFailed.new("connection reset by peer"))
        .then
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      assert_empty ProwlarrClient.search("atomic habits")
      assert_requested corrected, times: 2
    end
  end

  # The jobs process never sees the web process's reset_all_connections!.
  test "search drops the cached connection after Prowlarr settings are removed" do
    ProwlarrClient.reset_connection!

    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/api/v1/indexer")
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      assert ProwlarrClient.test_connection

      SettingsService.set(:prowlarr_url, "")
      SettingsService.set(:prowlarr_api_key, "")

      error = assert_raises ProwlarrClient::NotConfiguredError do
        ProwlarrClient.search("atomic habits")
      end
      assert_equal "Prowlarr is not configured", error.message
      assert_requested :get, "http://localhost:9696/api/v1/indexer", times: 1
      assert_nil ProwlarrClient.instance_variable_get(:@connection)
      assert_nil ProwlarrClient.instance_variable_get(:@connection_settings_key)
    end
  end

  test "#504 failed idempotent Prowlarr GET retries with the key stored at the retry" do
    SettingsService.set(:prowlarr_url, "http://prowlarr.example:9696")
    SettingsService.set(:prowlarr_api_key, "baked-key")
    ProwlarrClient.reset_connection!
    baked = ProwlarrClient.send(:connection)
    assert_equal "baked-key", baked.headers["X-Api-Key"]

    VCR.turned_off do
      stub_request(:get, %r{\Ahttp://prowlarr\.example:9696/api/v1/search})
        .with(headers: { "X-Api-Key" => "baked-key" })
        .to_raise(Faraday::ConnectionFailed.new("connection reset by peer"))
      retry_request = stub_request(:get, %r{\Ahttp://prowlarr\.example:9696/api/v1/search})
        .with(headers: { "X-Api-Key" => "retry-key" })
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      with_second_prowlarr_connection_key("retry-key") do
        assert_empty ProwlarrClient.search("issue 504")
      end

      assert_not_same baked, ProwlarrClient.instance_variable_get(:@connection)
      assert_equal "retry-key", ProwlarrClient.instance_variable_get(:@connection).headers["X-Api-Key"]
      assert_requested :get, %r{api/v1/search}, headers: { "X-Api-Key" => "baked-key" }, times: 1
      assert_requested retry_request, times: 1
    end
  end

  test "#504 failed idempotent Prowlarr GET does not reuse the client that failed" do
    SettingsService.set(:prowlarr_url, "http://prowlarr.example:9696")
    SettingsService.set(:prowlarr_api_key, "stored-key")
    ProwlarrClient.reset_connection!
    baked = ProwlarrClient.send(:connection)

    VCR.turned_off do
      stub_request(:get, %r{\Ahttp://prowlarr\.example:9696/api/v1/search})
        .with(headers: { "X-Api-Key" => "stored-key" })
        .to_raise(Faraday::TimeoutError.new("execution expired"))
        .then
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      assert_empty ProwlarrClient.search("issue 504")
      assert_not_same baked, ProwlarrClient.instance_variable_get(:@connection)
      assert_equal "stored-key", ProwlarrClient.instance_variable_get(:@connection).headers["X-Api-Key"]
      assert_requested :get, %r{api/v1/search}, headers: { "X-Api-Key" => "stored-key" }, times: 2
    end
  end

  test "#358 search uses the saved Prowlarr URL without reset_all_connections!" do
    SettingsService.set(:prowlarr_url, "http://old-prowlarr.example:9696")
    SettingsService.set(:prowlarr_api_key, "same-key")
    ProwlarrClient.reset_connection!

    VCR.turned_off do
      stub_request(:get, "http://old-prowlarr.example:9696/api/v1/indexer")
        .with(headers: { "X-Api-Key" => "same-key" })
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      assert ProwlarrClient.test_connection
      memo = ProwlarrClient.instance_variable_get(:@connection)
      assert_not_nil memo

      SettingsService.set(:prowlarr_url, "http://new-prowlarr.example:9696")
      assert_same memo, ProwlarrClient.instance_variable_get(:@connection)

      search = stub_request(:get, %r{\Ahttp://new-prowlarr\.example:9696/api/v1/search})
        .with(headers: { "X-Api-Key" => "same-key" })
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      assert_empty ProwlarrClient.search("atomic habits")
      assert_requested search, times: 1
      assert_not_requested :get, %r{old-prowlarr\.example:9696/api/v1/search}
    end
  end

  test "search uses the corrected Prowlarr URL and API key without resetting the connection" do
    SettingsService.set(:prowlarr_url, "http://old-prowlarr.example:9696")
    SettingsService.set(:prowlarr_api_key, "old-key")
    ProwlarrClient.reset_connection!

    VCR.turned_off do
      stub_request(:get, "http://old-prowlarr.example:9696/api/v1/indexer")
        .with(headers: { "X-Api-Key" => "old-key" })
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      assert ProwlarrClient.test_connection

      SettingsService.set(:prowlarr_url, "http://new-prowlarr.example:9696")
      SettingsService.set(:prowlarr_api_key, "new-key")

      corrected_indexer = stub_request(:get, "http://new-prowlarr.example:9696/api/v1/indexer")
        .with(headers: { "X-Api-Key" => "new-key" })
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })
      corrected_search = stub_request(:get, %r{\Ahttp://new-prowlarr\.example:9696/api/v1/search})
        .with(headers: { "X-Api-Key" => "new-key" })
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      assert ProwlarrClient.test_connection
      assert_empty ProwlarrClient.search("atomic habits")
      assert_requested corrected_indexer, times: 1
      assert_requested corrected_search, times: 1
      assert_requested :get, %r{old-prowlarr\.example}, times: 1
    end
  end

  test "search uses the corrected Prowlarr URL after the worker health check hit an unreachable host" do
    SettingsService.set(:indexer_provider, "prowlarr")
    SettingsService.set(:prowlarr_url, "http://old-prowlarr.example:9696")
    SettingsService.set(:prowlarr_api_key, "old-key")
    ProwlarrClient.reset_connection!

    VCR.turned_off do
      stub_request(:get, "http://old-prowlarr.example:9696/api/v1/indexer")
        .with(headers: { "X-Api-Key" => "old-key" })
        .to_raise(Faraday::ConnectionFailed.new("Failed to open TCP connection to old-prowlarr.example:9696"))

      HealthCheckJob.perform_now(service: "indexer")
      assert SystemHealth.for_service("indexer").down?

      SettingsService.set(:prowlarr_url, "http://new-prowlarr.example:9696")
      SettingsService.set(:prowlarr_api_key, "new-key")

      corrected_search = stub_request(:get, %r{\Ahttp://new-prowlarr\.example:9696/api/v1/search})
        .with(headers: { "X-Api-Key" => "new-key" })
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      assert_empty ProwlarrClient.search("atomic habits")
      assert_requested corrected_search, times: 1
      assert_requested :get, "http://old-prowlarr.example:9696/api/v1/indexer", times: 2
    end
  end

  # curl to 127.0.0.1 succeeds in this layout. Net::HTTP spends the whole open
  # timeout on blackholed ::1 and never tries IPv4, so the saved key still
  # looks like a connection failure.
  test "test_connection reaches an IPv4 Prowlarr when IPv6 localhost is blackholed" do
    server = Ipv4OnlyProwlarr.start
    addresses = Addrinfo.getaddrinfo("localhost", server.port, nil, :STREAM).map(&:ip_address)
    assert_includes addresses, "::1"
    assert_includes addresses, "127.0.0.1"

    SettingsService.set(:prowlarr_url, "http://localhost:#{server.port}")
    SettingsService.set(:prowlarr_api_key, "blackhole-key")
    ProwlarrClient.reset_connection!
    WebMock.allow_net_connect!

    with_env("http_proxy" => nil, "HTTP_PROXY" => nil, "https_proxy" => nil, "HTTPS_PROXY" => nil,
      "all_proxy" => nil, "ALL_PROXY" => nil, "no_proxy" => nil, "NO_PROXY" => nil) do
      with_blackholed_ipv6_localhost(server.port) do
        assert ProwlarrClient.test_connection
        assert ProwlarrClient.test_connection(url: "http://localhost:#{server.port}", api_key: "blackhole-key")
      end
    end

    assert_equal [ "blackhole-key", "blackhole-key" ], server.api_keys
  ensure
    WebMock.disable_net_connect!
    server&.stop
    ProwlarrClient.reset_connection!
  end

  test "proxied Prowlarr connections do not pin a direct address" do
    SettingsService.set(:prowlarr_url, "https://prowlarr.example.test")
    SettingsService.set(:prowlarr_api_key, "proxy-key")
    ProwlarrClient.reset_connection!
    connections = []
    probes = []
    new_http = Net::HTTP.method(:new)

    with_env("https_proxy" => "http://127.0.0.1:8888", "HTTPS_PROXY" => nil,
      "http_proxy" => nil, "HTTP_PROXY" => nil, "no_proxy" => nil, "NO_PROXY" => nil) do
      VCR.turned_off do
        stub_request(:get, "https://prowlarr.example.test/api/v1/indexer")
          .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

        Net::HTTP.stub(:new, ->(*args) { new_http.call(*args).tap { |http| connections << http } }) do
          ReachableAddress.stub(:reachable_ipaddr, ->(*) { probes << true; "203.0.113.10" }) do
            assert ProwlarrClient.test_connection
          end
        end
      end
    end

    assert_not_empty connections
    connections.each do |http|
      assert http.proxy?
      assert_nil http.ipaddr
      assert_equal "prowlarr.example.test", http.address
    end
    assert_empty probes
  end

  test "a tag rescue is a failure that is not a list" do
    SettingsService.set(:prowlarr_tags, "books")
    ProwlarrClient.instance_variable_set(:@connection, nil)

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/tag})
        .to_return(
          status: 500,
          headers: { "Content-Type" => "application/json" },
          body: { "error" => "boom" }.to_json
        )

      failure = ProwlarrClient.send(:configured_tag_ids_for_names, [ "books" ])

      assert_instance_of RemoteResult::Failed, failure
      assert_raises(NoMethodError) { failure.empty? }
      assert_raises(TypeError) { "tags #{failure}" }
      assert_raises(TypeError) { "tags " + failure }
      assert_raises(TypeError) { failure.to_a }
      assert_raises(TypeError) { Array(failure) }
      assert_not RemoteResult.succeeded?([])
      assert_raises(NoMethodError) { RemoteResult::Ok.new([]).empty? }
      assert_equal true, RemoteResult::Empty.new.empty?

      decision = case failure
      when RemoteResult::Failed
        :do_not_widen
      else
        :widen
      end
      assert_equal :do_not_widen, decision

      error = assert_raises(IndexerClients::Base::Error) do
        ProwlarrClient.send(
          :book_search_plans,
          "Frankenstein Mary Shelley",
          title: "Frankenstein",
          author: "Mary Shelley",
          tags: failure,
          indexers: failure
        )
      end
      assert_same failure.error, error
    end
  end

  test "search raises IndexerBackoffError when all enabled indexers are in backoff via indexerstatus" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER)
      retry_at = 1.hour.from_now
      stub_indexer_statuses([ { "indexerId" => 1, "disabledTill" => retry_at.utc.iso8601 } ])
      search_stub = stub_request(:get, %r{localhost:9696/api/v1/search})

      error = assert_raises(IndexerClients::Base::IndexerBackoffError) do
        ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")
      end

      assert_includes error.message, "All 1 configured Prowlarr indexer in backoff"
      assert_includes error.message, "StructuredIndexer"
      assert_equal [ "StructuredIndexer" ], error.backed_off_indexers
      assert_in_delta retry_at, error.earliest_retry_at, 1.second
      assert_not_requested search_stub
    end
  end

  test "search skips an indexer backed off via indexerstatus when another enabled indexer is available" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER, FREE_TEXT_INDEXER)
      stub_indexer_statuses([ { "indexerId" => 2, "disabledTill" => 1.hour.from_now.utc.iso8601 } ])
      structured_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["query"] == "{title:Inferno} {author:Dan Brown}" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      assert_equal [], ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")
      assert_requested structured_stub
      assert_not_requested :get, %r{localhost:9696/api/v1/search}, query: hash_including("query" => "Inferno Dan Brown")
    end
  end

  test "search ignores expired disabledTill entries from indexerstatus" do
    VCR.turned_off do
      stub_indexers(FREE_TEXT_INDEXER)
      stub_indexer_statuses([ { "indexerId" => 2, "disabledTill" => 1.hour.ago.utc.iso8601 } ])
      search_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      assert_equal [], ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")
      assert_requested search_stub
    end
  end

  test "search raises IndexerBackoffError on HTTP 429 from search endpoint" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER)
      stub_indexer_statuses([])
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return(status: 429, body: "", headers: { "Content-Type" => "application/json" })

      error = assert_raises(IndexerClients::Base::IndexerBackoffError) do
        ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")
      end

      assert_includes error.message, "HTTP 429"
    end
  end

  test "search raises IndexerBackoffError when one split plan returns empty and another returns HTTP 429" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER, FREE_TEXT_INDEXER)
      stub_indexer_statuses([])
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["indexerIds"] == "1" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["indexerIds"] == "2" }
        .to_return(status: 429, body: "", headers: { "Content-Type" => "application/json" })

      assert_raises(IndexerClients::Base::IndexerBackoffError) do
        ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")
      end
    end
  end

  test "search keeps results from a split plan that succeeded when another returns HTTP 429" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER, FREE_TEXT_INDEXER)
      stub_indexer_statuses([])
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["indexerIds"] == "1" }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "guid" => "structured-1", "title" => "Inferno", "indexer" => "StructuredIndexer" } ].to_json
        )
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["indexerIds"] == "2" }
        .to_return(status: 429, body: "", headers: { "Content-Type" => "application/json" })

      results = ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")

      assert_equal [ "structured-1" ], results.map(&:guid)
    end
  end

  test "search propagates HTTP 429 from indexerstatus" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER)
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return(status: 429, body: "", headers: { "Content-Type" => "application/json" })

      error = assert_raises(IndexerClients::Base::IndexerBackoffError) do
        ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")
      end

      assert_includes error.message, "429"
    end
  end

  test "search raises IndexerBackoffError when all indexers enter backoff during an empty book search" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER)
      retry_at = 1.hour.from_now
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return(
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json },
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [ { "indexerId" => 1, "disabledTill" => retry_at.utc.iso8601 } ].to_json }
        )
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      error = assert_raises(IndexerClients::Base::IndexerBackoffError) do
        ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")
      end

      assert_in_delta retry_at, error.earliest_retry_at, 1.second
    end
  end

  test "search raises IndexerBackoffError when a tagged search returns HTTP 400 after the scoped indexer enters backoff" do
    SettingsService.set(:prowlarr_tags, "3")
    ProwlarrClient.instance_variable_set(:@connection, nil)
    retry_at = 1.hour.from_now

    VCR.turned_off do
      stub_indexers(
        STRUCTURED_INDEXER.merge("tags" => [ 1 ]),
        FREE_TEXT_INDEXER.merge("tags" => [ 3 ])
      )
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
        .to_return(
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json },
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [ { "indexerId" => 2, "disabledTill" => retry_at.utc.iso8601 } ].to_json }
        )
      stub_request(:get, %r{localhost:9696/api/v1/search})
        .with { |req| req.uri.query_values["indexerIds"] == "2" }
        .to_return(status: 400, body: "")

      error = assert_raises(IndexerClients::Base::IndexerBackoffError) do
        ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")
      end

      assert_equal [ "FreeTextIndexer" ], error.backed_off_indexers
      assert_in_delta retry_at, error.earliest_retry_at, 1.second
    end
  end

  test "search continues normally when indexerstatus endpoint fails" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER)
      stub_request(:get, %r{localhost:9696/api/v1/indexerstatus}).to_return(status: 500, body: "")
      search_stub = stub_request(:get, %r{localhost:9696/api/v1/search})
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json)

      assert_equal [], ProwlarrClient.search("", book_type: :ebook, title: "Inferno", author: "Dan Brown")
      assert_requested search_stub
    end
  end

  test "health_check reports degraded when Prowlarr indexers are in backoff via indexerstatus" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER)
      stub_indexer_statuses([ { "indexerId" => 1, "disabledTill" => 1.hour.from_now.utc.iso8601 } ])

      result = ProwlarrClient.health_check

      assert_equal :degraded, result[:status]
      assert_includes result[:message], "All 1 configured Prowlarr indexer in backoff"
      assert_includes result[:message], "StructuredIndexer"
      assert_includes result[:message], "UTC"
    end
  end

  test "health_check reports partial Prowlarr indexer backoff" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER, FREE_TEXT_INDEXER)
      stub_indexer_statuses([ { "indexerId" => 1, "disabledTill" => 1.hour.from_now.utc.iso8601 } ])

      result = ProwlarrClient.health_check

      assert_equal :degraded, result[:status]
      assert_includes result[:message], "1/2 Prowlarr indexers in backoff"
      assert_includes result[:message], "StructuredIndexer"
    end
  end

  test "health_check reports healthy when no Prowlarr indexers are backed off" do
    VCR.turned_off do
      stub_indexers(STRUCTURED_INDEXER)
      stub_indexer_statuses([ { "indexerId" => 1, "disabledTill" => 1.hour.ago.utc.iso8601 } ])

      result = ProwlarrClient.health_check

      assert_equal :healthy, result[:status]
      assert_equal "Connection successful", result[:message]
    end
  end

  private

  def stub_indexer_statuses(entries)
    stub_request(:get, %r{localhost:9696/api/v1/indexerstatus})
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: entries.to_json
      )
  end

  def with_blackholed_ipv6_localhost(port)
    rule = [ "-p", "tcp", "-d", "::1", "--dport", port.to_s, "-j", "DROP" ]
    installed = system("sudo", "-n", "ip6tables", "-I", "INPUT", *rule, out: File::NULL, err: File::NULL)
    raise "ip6tables could not blackhole ::1:#{port}" unless installed

    yield
  ensure
    system("sudo", "-n", "ip6tables", "-D", "INPUT", *rule, out: File::NULL, err: File::NULL) if installed
  end

  # Prowlarr bound to IPv4 loopback only. curl reaches it when ::1 is
  # blackholed; Net::HTTP's single open timeout does not.
  class Ipv4OnlyProwlarr
    attr_reader :port, :api_keys

    def self.start
      server = new
      server.start
      server
    end

    def initialize
      @tcp = TCPServer.new("127.0.0.1", 0)
      @port = @tcp.addr[1]
      @api_keys = []
      @mutex = Mutex.new
    end

    def start
      @thread = Thread.new do
        loop do
          client = @tcp.accept
          serve(client)
        rescue IOError, Errno::EBADF
          break
        rescue StandardError
          client&.close
        end
      end
    end

    def stop
      @tcp.close
      @thread&.join(1)
    end

    private

    def serve(client)
      head = +""
      while (line = client.gets)
        head << line
        break if line == "\r\n"
      end
      return if head.empty?

      key = head[/^X-Api-Key:\s*(\S+)/i, 1]
      @mutex.synchronize { @api_keys << key }
      body = "[]"
      status = key == "blackhole-key" ? "200 OK" : "401 Unauthorized"
      client.write "HTTP/1.1 #{status}\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
    ensure
      client&.close
    end
  end

  def with_second_prowlarr_connection_key(key)
    singleton = ProwlarrClient.singleton_class
    original = singleton.instance_method(:connection)
    calls = 0
    singleton.define_method(:connection) do
      calls += 1
      SettingsService.set(:prowlarr_api_key, key) if calls > 1
      original.bind_call(self)
    end
    yield
  ensure
    singleton.define_method(:connection, original)
    singleton.send(:private, :connection)
  end

  def stub_indexers(*indexers)
    stub_request(:get, %r{localhost:9696/api/v1/indexer})
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: indexers.to_json
      )
  end
end
