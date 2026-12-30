# frozen_string_literal: true

require "test_helper"

class LibrivoxClientTest < ActiveSupport::TestCase
  setup do
    SettingsService.set(:librivox_enabled, true)
    SettingsService.set(:librivox_url, "https://librivox.org")
    SettingsService.set(:librivox_search_limit, 10)
    LibrivoxClient.reset_connection!
  end

  teardown do
    SettingsService.set(:librivox_enabled, false)
    SettingsService.set(:librivox_url, "https://librivox.org")
    SettingsService.set(:librivox_search_limit, 20)
    LibrivoxClient.reset_connection!
  end

  test "search raises when disabled" do
    SettingsService.set(:librivox_enabled, false)

    assert_raises LibrivoxClient::NotConfiguredError do
      LibrivoxClient.search(title: "Pride and Prejudice")
    end
  end

  test "search returns audiobook results" do
    stub_request(:get, "https://librivox.org/api/feed/audiobooks/")
      .with(query: hash_including(
        "format" => "json",
        "extended" => "1",
        "coverart" => "1",
        "limit" => "10",
        "title" => "^Pride and Prejudice"
      ))
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: {
          books: [
            {
              id: "253",
              title: "Pride and Prejudice",
              language: "English",
              copyright_year: "1813",
              url_zip_file: "https://archive.org/compress/pride_and_prejudice_librivox/formats=64KBPS MP3",
              url_librivox: "https://librivox.org/pride-and-prejudice-by-jane-austen/",
              totaltime: "13:06:44",
              authors: [
                { first_name: "Jane", last_name: "Austen" }
              ]
            }
          ]
        }.to_json
      )

    results = LibrivoxClient.search(title: "Pride and Prejudice", author: "Jane Austen", language: "en")

    assert_equal 1, results.size
    result = results.first
    assert_equal "253", result.id
    assert_equal "Pride and Prejudice", result.title
    assert_equal "Jane Austen", result.author
    assert_equal "en", result.language
    assert_equal "audiobook zip", result.file_type
    assert_equal "https://archive.org/compress/pride_and_prejudice_librivox/formats=64KBPS%20MP3", result.download_url
    assert result.downloadable?
  end

  test "search filters mismatched languages" do
    stub_request(:get, "https://librivox.org/api/feed/audiobooks/")
      .with(query: hash_including(
        "format" => "json",
        "extended" => "1",
        "coverart" => "1",
        "limit" => "10",
        "title" => "^Le Livre"
      ))
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: {
          books: [
            {
              id: "1",
              title: "Le Livre",
              language: "French",
              url_zip_file: "https://archive.org/compress/le_livre/formats=64KBPS%20MP3"
            }
          ]
        }.to_json
      )

    stub_request(:get, "https://librivox.org/api/feed/audiobooks/")
      .with(query: hash_including(
        "format" => "json",
        "extended" => "1",
        "coverart" => "1",
        "limit" => "10",
        "title" => "^Livre"
      ))
      .to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: "{}")

    assert_empty LibrivoxClient.search(title: "Le Livre", language: "en")
  end

  test "test_connection returns false on connection failure" do
    stub_request(:get, "https://librivox.org/api/feed/audiobooks/")
      .with(query: hash_including(
        "format" => "json",
        "extended" => "1",
        "coverart" => "1",
        "limit" => "1"
      ))
      .to_raise(Faraday::ConnectionFailed.new("offline"))

    assert RemoteResult.failed?(LibrivoxClient.test_connection)
  end

  test "search returns empty array when LibriVox reports no audiobooks" do
    stub_request(:get, "https://librivox.org/api/feed/audiobooks/")
      .with(query: hash_including(
        "format" => "json",
        "extended" => "1",
        "coverart" => "1",
        "limit" => "10",
        "title" => "^Not A Real Book"
      ))
      .to_return(
        status: 404,
        headers: { "Content-Type" => "application/json" },
        body: { error: "Audiobooks could not be found" }.to_json
      )

    assert_empty LibrivoxClient.search(title: "Not A Real Book")
  end

  # The jobs process never sees the web process's reset_connection!.
  test "search uses the corrected LibriVox URL without resetting the connection" do
    SettingsService.set(:librivox_url, "https://old-librivox.example")
    LibrivoxClient.reset_connection!

    stub_request(:get, "https://old-librivox.example/api/feed/audiobooks/")
      .with(query: hash_including("title" => "^Pride"))
      .to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: "{}")
      .times(1)

    assert_empty LibrivoxClient.search(title: "Pride")

    SettingsService.set(:librivox_url, "https://new-librivox.example")

    corrected = stub_request(:get, "https://new-librivox.example/api/feed/audiobooks/")
      .with(query: hash_including("title" => "^Pride"))
      .to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: "{}")

    results = LibrivoxClient.search(title: "Pride")
    assert_requested corrected, times: 1
    assert_empty results
    assert_not_requested :get, %r{old-librivox\.example/api/feed/audiobooks/}, times: 2
  end

  # The jobs process never sees the web process's reset_connection!.
  test "search drops the cached connection after the LibriVox URL is removed" do
    SettingsService.set(:librivox_url, "https://old-librivox.example")
    LibrivoxClient.reset_connection!

    stub_request(:get, "https://old-librivox.example/api/feed/audiobooks/")
      .with(query: hash_including("title" => "^Pride"))
      .to_return(status: 404, headers: { "Content-Type" => "application/json" }, body: "{}")

    assert_empty LibrivoxClient.search(title: "Pride")

    SettingsService.set(:librivox_url, "")

    error = assert_raises LibrivoxClient::NotConfiguredError do
      LibrivoxClient.search(title: "Pride")
    end
    assert_equal "LibriVox is not enabled", error.message
    assert_raises LibrivoxClient::NotConfiguredError do
      LibrivoxClient.send(:connection)
    end
    assert_requested :get, %r{old-librivox\.example/api/feed/audiobooks/}, times: 1
    assert_not_requested :get, %r{https://librivox\.org/}
    assert_nil LibrivoxClient.instance_variable_get(:@connection)
    assert_nil LibrivoxClient.instance_variable_get(:@connection_settings_key)
  end

  test "configured URL must be an origin" do
    SettingsService.set(:librivox_url, "https://librivox.org/api/feed")

    assert_raises LibrivoxClient::ConfigurationError do
      LibrivoxClient.search(title: "test")
    end
  end

  test "search adds caret prefix without duplicating an existing caret" do
    stub_feed({ "title" => "^Metamorphosis" }, books: [ feed_book(id: "1", title: "Metamorphosis") ])

    results = LibrivoxClient.search(title: "^Metamorphosis")

    assert_equal [ "Metamorphosis" ], results.map(&:title)
    assert_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("title" => "^Metamorphosis"), times: 1
  end

  test "search falls back to stripped leading articles" do
    stub_feed({ "title" => "^The Metamorphosis" }, status: 404)
    stub_feed({ "title" => "^Metamorphosis" }, books: [ feed_book(id: "1", title: "Metamorphosis") ])
    stub_feed({ "title" => "^A Modest Proposal" }, status: 404)
    stub_feed({ "title" => "^Modest Proposal" }, books: [ feed_book(id: "2", title: "Modest Proposal") ])
    stub_feed({ "title" => "^L'Étranger" }, status: 404)
    stub_feed({ "title" => "^Étranger" }, books: [ feed_book(id: "3", title: "Étranger", language: "French") ])

    assert_equal [ "Metamorphosis" ], LibrivoxClient.search(title: "The Metamorphosis").map(&:title)
    assert_equal [ "Modest Proposal" ], LibrivoxClient.search(title: "A Modest Proposal").map(&:title)
    assert_equal [ "Étranger" ], LibrivoxClient.search(title: "L'Étranger").map(&:title)
  end

  test "search falls back to subtitle-stripped title" do
    stub_feed({ "title" => "^The Metamorphosis: A New Translation" }, status: 404)
    stub_feed({ "title" => "^Metamorphosis: A New Translation" }, status: 404)
    stub_feed({ "title" => "^The Metamorphosis" }, status: 404)
    stub_feed({ "title" => "^Metamorphosis" }, books: [ feed_book(id: "1", title: "Metamorphosis") ])

    results = LibrivoxClient.search(title: "The Metamorphosis: A New Translation")

    assert_equal [ "Metamorphosis" ], results.map(&:title)
  end

  test "search continues past unrelated title prefix hits" do
    stub_feed({ "title" => "^The Reunion: A Novel" }, status: 404)
    stub_feed({ "title" => "^Reunion: A Novel" }, status: 404)
    stub_feed(
      { "title" => "^The Reunion" },
      books: [ feed_book(id: "1", title: "The Reunion of Old Friends", first_name: "Other", last_name: "Author") ]
    )
    matching = stub_feed(
      { "title" => "^Reunion" },
      books: [ feed_book(id: "2", title: "Reunion", first_name: "Jane", last_name: "Doe") ]
    )

    results = LibrivoxClient.search(title: "The Reunion: A Novel", author: "Jane Doe")

    assert_requested matching, times: 1
    assert_equal [ "2" ], results.map(&:id)
    assert_equal [ "Reunion" ], results.map(&:title)
  end

  test "partial title hit is reserved while later title candidates are searched" do
    stub_feed({ "title" => "^The Time Machine: A Novel" }, status: 404)
    stub_feed({ "title" => "^Time Machine: A Novel" }, status: 404)
    stub_feed(
      { "title" => "^The Time Machine" },
      books: [ feed_book(id: "10", title: "The Time Machine and Other Stories", first_name: "Herbert George", last_name: "Wells") ]
    )
    exact = stub_feed(
      { "title" => "^Time Machine" },
      books: [ feed_book(id: "11", title: "Time Machine", first_name: "Herbert George", last_name: "Wells") ]
    )

    results = LibrivoxClient.search(title: "The Time Machine: A Novel", author: "H. G. Wells")

    assert_requested exact, times: 1
    assert_equal [ "11", "10" ], results.map(&:id)
    assert_equal [ "Time Machine", "The Time Machine and Other Stories" ], results.map(&:title)
  end

  test "reserved partial title hit is returned when exact candidates are missing" do
    stub_feed({ "title" => "^The Time Machine: A Novel" }, status: 404)
    stub_feed({ "title" => "^Time Machine: A Novel" }, status: 404)
    stub_feed(
      { "title" => "^The Time Machine" },
      books: [ feed_book(id: "10", title: "The Time Machine and Other Stories", first_name: "Herbert George", last_name: "Wells") ]
    )
    stub_feed({ "title" => "^Time Machine" }, status: 404)

    results = LibrivoxClient.search(title: "The Time Machine: A Novel", author: "H. G. Wells")

    assert_equal [ "10" ], results.map(&:id)
    assert_not_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("author" => "Wells")
  end

  test "exact subtitle-stripped hit stops before querying remaining title candidates" do
    stub_feed({ "title" => "^The Time Machine: A Novel" }, status: 404)
    stub_feed({ "title" => "^Time Machine: A Novel" }, status: 404)
    stub_feed(
      { "title" => "^The Time Machine" },
      books: [ feed_book(id: "12", title: "The Time Machine", first_name: "Herbert George", last_name: "Wells") ]
    )

    results = LibrivoxClient.search(title: "The Time Machine: A Novel", author: "H. G. Wells")

    assert_equal [ "12" ], results.map(&:id)
    assert_not_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("title" => "^Time Machine")
  end

  test "subtitle fallback queries four-character subtitle head" do
    stub_feed({ "title" => "^Emma: A Novel" }, status: 404)
    stub_feed({ "title" => "^Emma" }, books: [ feed_book(id: "1", title: "Emma") ])

    results = LibrivoxClient.search(title: "Emma: A Novel")

    assert_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("title" => "^Emma"), times: 1
    assert_equal [ "Emma" ], results.map(&:title)
  end

  test "subtitle fallback queries four-character stripped subtitle head" do
    stub_feed({ "title" => "^The Emma: A Novel" }, status: 404)
    stub_feed({ "title" => "^Emma: A Novel" }, status: 404)
    stub_feed({ "title" => "^The Emma" }, status: 404)
    stub_feed({ "title" => "^Emma" }, books: [ feed_book(id: "1", title: "Emma") ])

    results = LibrivoxClient.search(title: "The Emma: A Novel")

    assert_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("title" => "^Emma"), times: 1
    assert_equal [ "Emma" ], results.map(&:title)
  end

  test "subtitle fallback skips three-character stripped subtitle head" do
    stub_feed({ "title" => "^The War: A History" }, status: 404)
    stub_feed({ "title" => "^War: A History" }, status: 404)
    stub_feed({ "title" => "^The War" }, status: 404)

    results = LibrivoxClient.search(title: "The War: A History")

    assert_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("title" => "^The War"), times: 1
    assert_not_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("title" => "^War")
    assert_empty results
  end

  test "search falls back to author query and ranks matching titles" do
    stub_feed({ "title" => "^The Wonderful Wizard of Oz" }, status: 404)
    stub_feed({ "title" => "^Wonderful Wizard of Oz" }, status: 404)

    books = [
      feed_book(id: "216", title: "Dorothy and the Wizard in Oz"),
      feed_book(id: "202", title: "Wonderful Wizard of Oz (version 2)"),
      feed_book(id: "203", title: "The Complete Wonderful Wizard of Oz"),
      feed_book(id: "201", title: "The Wonderful Wizard of Oz"),
      feed_book(id: "204", title: "The Wonderful Wizard of Oz"),
      feed_book(id: "205", title: "Mother Goose in Prose")
    ]

    author_stub = stub_feed({ "author" => "Baum", "limit" => "50" }, books: books)

    results = LibrivoxClient.search(title: "The Wonderful Wizard of Oz", author: "L. Frank Baum")

    assert_requested author_stub, times: 1
    assert_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_excluding("title"), times: 1
    assert_equal [ "201", "204", "202", "203" ], results.map(&:id)

    limited = LibrivoxClient.search(title: "The Wonderful Wizard of Oz", author: "L. Frank Baum", limit: 2)

    assert_equal [ "201", "204" ], limited.map(&:id)
  end

  test "author fallback rejects different author with same last name" do
    stub_feed({ "title" => "^Dune" }, status: 404)
    stub_feed(
      { "author" => "Herbert" },
      books: [ feed_book(id: "1", title: "Dune", first_name: "George", last_name: "Herbert") ]
    )

    assert_empty LibrivoxClient.search(title: "Dune", author: "Frank Herbert")
  end

  test "author fallback accepts matching initials" do
    stub_feed({ "title" => "^The Time Machine" }, status: 404)
    stub_feed({ "title" => "^Time Machine" }, status: 404)
    stub_feed(
      { "author" => "Wells" },
      books: [ feed_book(id: "1", title: "The Time Machine", first_name: "Herbert George", last_name: "Wells") ]
    )

    results = LibrivoxClient.search(title: "The Time Machine", author: "H. G. Wells")

    assert_equal [ "1" ], results.map(&:id)
  end

  test "author matching rejects shared middle initial with conflicting first name" do
    stub_feed({ "title" => "^Dune Messiah" }, status: 404)
    stub_feed(
      { "author" => "Lowell" },
      books: [ feed_book(id: "1", title: "Dune Messiah", first_name: "John R.", last_name: "Lowell") ]
    )

    assert_empty LibrivoxClient.search(title: "Dune Messiah", author: "James R. Lowell")
  end

  test "author matching preserves given-name order without reusing matched tokens" do
    stub_feed({ "title" => "^Middle Name Order" }, status: 404)
    stub_feed(
      { "author" => "Tolkien" },
      books: [
        feed_book(id: "1", title: "Middle Name Order", first_name: "John R. S.", last_name: "Tolkien"),
        feed_book(id: "2", title: "Middle Name Order", first_name: "John R. R.", last_name: "Tolkien")
      ]
    )

    results = LibrivoxClient.search(title: "Middle Name Order", author: "John R. R. Tolkien")

    assert_equal [ "2" ], results.map(&:id)
  end

  test "author matching accepts a dropped leading initial before a full given name" do
    stub_feed({ "title" => "^The Emerald City" }, status: 404)
    stub_feed({ "title" => "^Emerald City" }, status: 404)
    stub_feed(
      { "author" => "Baum" },
      books: [ feed_book(id: "1", title: "The Emerald City", first_name: "Frank", last_name: "Baum") ]
    )

    results = LibrivoxClient.search(title: "The Emerald City", author: "L. Frank Baum")

    assert_equal [ "1" ], results.map(&:id)
  end

  test "author matching accepts compound surname with given name before surname" do
    stub_feed({ "title" => "^The Lost World" }, status: 404)
    stub_feed({ "title" => "^Lost World" }, status: 404)
    stub_feed(
      { "author" => "Doyle" },
      books: [ feed_book(id: "1", title: "The Lost World", first_name: "Arthur", last_name: "Conan Doyle") ]
    )

    results = LibrivoxClient.search(title: "The Lost World", author: "Conan Doyle, Arthur")

    assert_equal [ "1" ], results.map(&:id)
  end

  test "later title query error preserves already-collected partial hit" do
    stub_feed({ "title" => "^The Time Machine: A Novel" }, status: 404)
    stub_feed({ "title" => "^Time Machine: A Novel" }, status: 404)
    stub_feed(
      { "title" => "^The Time Machine" },
      books: [ feed_book(id: "10", title: "The Time Machine and Other Stories", first_name: "Herbert George", last_name: "Wells") ]
    )
    stub_feed({ "title" => "^Time Machine" }, status: 500)

    results = LibrivoxClient.search(title: "The Time Machine: A Novel", author: "H. G. Wells")

    assert_equal [ "10" ], results.map(&:id)
  end

  test "compound reversed surname matches exact title hit" do
    stub_feed(
      { "title" => "^The Lost World" },
      books: [
        feed_book(
          id: "1",
          title: "The Lost World",
          authors: [ { first_name: "Henry Jackson", last_name: "van Dyke" } ]
        )
      ]
    )

    results = LibrivoxClient.search(title: "The Lost World", author: "van Dyke, Henry Jackson")

    assert_equal [ "1" ], results.map(&:id)
  end

  test "compound reversed surname author fallback tries dyke then van dyke" do
    stub_feed({ "title" => "^The Lost World" }, status: 404)
    stub_feed({ "title" => "^Lost World" }, status: 404)
    stub_feed({ "author" => "Dyke" }, status: 404)
    van_dyke = stub_feed(
      { "author" => "van Dyke" },
      books: [
        feed_book(
          id: "1",
          title: "The Lost World",
          authors: [ { first_name: "Henry Jackson", last_name: "van Dyke" } ]
        )
      ]
    )

    results = LibrivoxClient.search(title: "The Lost World", author: "van Dyke, Henry Jackson")

    assert_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("author" => "Dyke"), times: 1
    assert_requested van_dyke, times: 1
    assert_equal [ "1" ], results.map(&:id)
  end

  test "comma-separated coauthor with single-name author matches exact title hit" do
    stub_feed({ "title" => "^Time Machine" }, status: 404)
    stub_feed(
      { "title" => "^The Time Machine" },
      books: [ feed_book(id: "1", title: "The Time Machine", first_name: "Herbert George", last_name: "Wells") ]
    )

    results = LibrivoxClient.search(title: "The Time Machine", author: "H. G. Wells, Saki")

    assert_equal [ "1" ], results.map(&:id)
  end

  test "comma-separated coauthor with single-name author queries surname first" do
    stub_feed({ "title" => "^The Time Machine" }, status: 404)
    stub_feed({ "title" => "^Time Machine" }, status: 404)
    wells = stub_feed(
      { "author" => "Wells" },
      books: [ feed_book(id: "1", title: "The Time Machine", first_name: "Herbert George", last_name: "Wells") ]
    )
    stub_feed({ "author" => "H. G. Wells" }, status: 404)
    stub_feed({ "author" => "Saki" }, status: 404)

    results = LibrivoxClient.search(title: "The Time Machine", author: "H. G. Wells, Saki")

    assert_requested wells, times: 1
    assert_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("author" => "H. G. Wells"), times: 1
    assert_equal [ "1" ], results.map(&:id)
  end

  test "comma-separated coauthor with single-name author falls back to single-name coauthor" do
    stub_feed({ "title" => "^The Time Machine" }, status: 404)
    stub_feed({ "title" => "^Time Machine" }, status: 404)
    stub_feed({ "author" => "Wells" }, status: 404)
    stub_feed({ "author" => "H. G. Wells" }, status: 404)
    saki = stub_feed(
      { "author" => "Saki" },
      books: [ feed_book(id: "1", title: "The Time Machine", authors: [ { first_name: "", last_name: "Saki" } ]) ]
    )

    results = LibrivoxClient.search(title: "The Time Machine", author: "H. G. Wells, Saki")

    assert_requested saki, times: 1
    assert_equal [ "1" ], results.map(&:id)
  end

  test "reversed single name rejects different author with same surname" do
    stub_feed(
      { "title" => "^Frankenstein" },
      books: [ feed_book(id: "1", title: "Frankenstein", first_name: "Percy Bysshe", last_name: "Shelley") ]
    )
    stub_feed(
      { "author" => "Shelley" },
      books: [ feed_book(id: "1", title: "Frankenstein", first_name: "Percy Bysshe", last_name: "Shelley") ]
    )

    assert_empty LibrivoxClient.search(title: "Frankenstein", author: "Shelley, Mary")
  end

  test "author fallback matches a short subtitle-stripped title exactly" do
    stub_feed({ "title" => "^Kim: A Novel" }, status: 404)
    author_stub = stub_feed(
      { "author" => "Kipling" },
      books: [
        feed_book(id: "1", title: "Kim", first_name: "Rudyard", last_name: "Kipling"),
        feed_book(id: "2", title: "Kimball", first_name: "Rudyard", last_name: "Kipling"),
        feed_book(id: "3", title: "Kim and Friends", first_name: "Rudyard", last_name: "Kipling")
      ]
    )

    results = LibrivoxClient.search(title: "Kim: A Novel", author: "Rudyard Kipling")

    assert_requested author_stub, times: 1
    assert_not_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("title" => "^Kim")
    assert_equal [ "1" ], results.map(&:id)
    assert_equal [ "Kim" ], results.map(&:title)
  end

  test "author fallback accepts matching co-author" do
    stub_feed({ "title" => "^Tales from Shakespeare" }, status: 404)
    stub_feed(
      { "author" => "Lamb" },
      books: [
        feed_book(
          id: "1",
          title: "Tales from Shakespeare",
          authors: [
            { first_name: "Charles", last_name: "Lamb" },
            { first_name: "Mary", last_name: "Lamb" }
          ]
        )
      ]
    )

    results = LibrivoxClient.search(title: "Tales from Shakespeare", author: "Mary Lamb")

    assert_equal [ "1" ], results.map(&:id)
  end

  test "comma-separated coauthor credits match exact title hits" do
    stub_feed({ "title" => "^Two Noble Kinsmen" }, status: 404)
    stub_feed(
      { "title" => "^The Two Noble Kinsmen" },
      books: [
        feed_book(
          id: "1",
          title: "The Two Noble Kinsmen",
          authors: [
            { first_name: "William", last_name: "Shakespeare" },
            { first_name: "John", last_name: "Fletcher" }
          ]
        )
      ]
    )

    results = LibrivoxClient.search(
      title: "The Two Noble Kinsmen",
      author: "William Shakespeare, John Fletcher"
    )

    assert_equal [ "1" ], results.map(&:id)
  end

  test "author fallback uses first coauthor surname for comma-separated credits" do
    stub_feed({ "title" => "^The Two Noble Kinsmen" }, status: 404)
    stub_feed({ "title" => "^Two Noble Kinsmen" }, status: 404)
    author_stub = stub_feed(
      { "author" => "Shakespeare" },
      books: [
        feed_book(
          id: "1",
          title: "The Two Noble Kinsmen",
          authors: [
            { first_name: "William", last_name: "Shakespeare" },
            { first_name: "John", last_name: "Fletcher" }
          ]
        )
      ]
    )
    stub_feed({ "author" => "William Shakespeare" }, status: 404)
    stub_feed({ "author" => "Fletcher" }, status: 404)

    results = LibrivoxClient.search(
      title: "The Two Noble Kinsmen",
      author: "William Shakespeare, John Fletcher"
    )

    assert_requested author_stub, times: 1
    assert_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("author" => "Shakespeare"), times: 1
    assert_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("author" => "William Shakespeare"), times: 1
    assert_equal [ "1" ], results.map(&:id)
  end

  test "comma-separated coauthor credits match any listed coauthor" do
    stub_feed(
      { "title" => "^The Collaborative Novel" },
      books: [
        feed_book(
          id: "1",
          title: "The Collaborative Novel",
          authors: [ { first_name: "Cara", last_name: "Gamma" } ]
        )
      ]
    )

    results = LibrivoxClient.search(
      title: "The Collaborative Novel",
      author: "Anne Alpha, Ben Beta, Cara Gamma"
    )

    assert_equal [ "1" ], results.map(&:id)
  end

  test "author fallback rejects sequence marker conflicts" do
    stub_feed({ "title" => "^Series Book 1" }, status: 404)
    stub_feed(
      { "author" => "Author" },
      books: [
        feed_book(id: "1", title: "Series Book 1", first_name: "Ann", last_name: "Author"),
        feed_book(id: "2", title: "Series Book 2", first_name: "Ann", last_name: "Author")
      ]
    )

    results = LibrivoxClient.search(title: "Series Book 1", author: "Ann Author")

    assert_equal [ "1" ], results.map(&:id)
  end

  test "author fallback returns empty when no title matches" do
    stub_feed({ "title" => "^Unknown Book" }, status: 404)
    stub_feed(
      { "author" => "Twain" },
      books: [ feed_book(id: "1", title: "The Adventures of Tom Sawyer", first_name: "Mark", last_name: "Twain") ]
    )

    assert_empty LibrivoxClient.search(title: "Unknown Book", author: "Mark Twain")
  end

  test "author-only search queries author directly" do
    stub_feed(
      { "author" => "Austen" },
      books: [
        feed_book(id: "1", title: "Pride and Prejudice", first_name: "Jane", last_name: "Austen")
      ]
    )

    assert_equal [ "Pride and Prejudice" ], LibrivoxClient.search(title: "", author: "Jane Austen").map(&:title)
    assert_equal [ "Pride and Prejudice" ], LibrivoxClient.search(title: "^", author: "Jane Austen").map(&:title)
    assert_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_excluding("title"), times: 2
  end

  test "author fallback raises on non-404 error responses" do
    stub_feed({ "title" => "^The Missing Book" }, status: 404)
    stub_feed({ "title" => "^Missing Book" }, status: 404)
    stub_feed({ "author" => "Author" }, status: 500)

    error = assert_raises LibrivoxClient::ConnectionError do
      LibrivoxClient.search(title: "The Missing Book", author: "Some Author")
    end

    assert_equal "LibriVox search failed with status 500", error.message
  end

  test "search falls back to stripped article when prefixed title returns only mismatched languages" do
    stub_feed({ "title" => "^The Metamorphosis" }, books: [ feed_book(id: "1", title: "The Metamorphosis", language: "German") ])
    stub_feed({ "title" => "^Metamorphosis" }, books: [ feed_book(id: "2", title: "Metamorphosis", language: "English") ])

    results = LibrivoxClient.search(title: "The Metamorphosis", language: "en")

    assert_equal [ "2" ], results.map(&:id)
  end

  test "author fallback handles reversed author format, shorter candidate titles, empty authors, and language filter" do
    stub_feed({ "title" => "^Frankenstein or The Modern Prometheus" }, status: 404)
    stub_feed(
      { "author" => "Shelley" },
      books: [
        feed_book(id: "1", title: "Frankenstein", first_name: "Mary", last_name: "Shelley", language: "French"),
        feed_book(id: "2", title: "Frankenstein", first_name: "Mary", last_name: "Shelley", language: "English"),
        feed_book(id: "3", title: "Frankenstein", authors: [], language: "English")
      ]
    )

    results = LibrivoxClient.search(
      title: "Frankenstein or The Modern Prometheus",
      author: "Shelley, Mary",
      language: "en"
    )

    assert_equal [ "2", "3" ], results.map(&:id)
  end

  test "author fallback does not partially match overly short titles" do
    stub_feed({ "title" => "^It" }, status: 404)
    stub_feed(
      { "author" => "Author" },
      books: [
        feed_book(id: "1", title: "It Happened One Night", first_name: "Some", last_name: "Author"),
        feed_book(id: "2", title: "It", first_name: "Some", last_name: "Author")
      ]
    )

    results = LibrivoxClient.search(title: "It", author: "Some Author")

    assert_equal [ "2" ], results.map(&:id)
  end

  test "malformed initial JSON response raises ConnectionError" do
    stub_request(:get, "https://librivox.org/api/feed/audiobooks/")
      .with(query: hash_including("title" => "^The Time Machine"))
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: "{\"books\":["
      )

    assert_raises LibrivoxClient::ConnectionError do
      LibrivoxClient.search(title: "The Time Machine")
    end
  end

  test "later malformed JSON response preserves already-collected partial hit" do
    stub_feed({ "title" => "^The Time Machine: A Novel" }, status: 404)
    stub_feed({ "title" => "^Time Machine: A Novel" }, status: 404)
    stub_feed(
      { "title" => "^The Time Machine" },
      books: [ feed_book(id: "10", title: "The Time Machine and Other Stories", first_name: "Herbert George", last_name: "Wells") ]
    )
    stub_request(:get, "https://librivox.org/api/feed/audiobooks/")
      .with(query: hash_including("title" => "^Time Machine"))
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: "{\"books\":["
      )

    results = LibrivoxClient.search(title: "The Time Machine: A Novel", author: "H. G. Wells")

    assert_equal [ "10" ], results.map(&:id)
  end

  test "ambiguous comma author rejects mononym surname collision" do
    stub_feed(
      { "title" => "^The Lost World" },
      books: [
        feed_book(id: "1", title: "The Lost World", first_name: "Timothy Shay", last_name: "Arthur"),
        feed_book(id: "2", title: "The Lost World", first_name: "Arthur", last_name: "Conan Doyle")
      ]
    )

    results = LibrivoxClient.search(title: "The Lost World", author: "Conan Doyle, Arthur")

    assert_equal [ "2" ], results.map(&:id)
  end

  test "reversed coauthor order matches second author exact title hit" do
    stub_feed({ "title" => "^Time Machine" }, status: 404)
    stub_feed(
      { "title" => "^The Time Machine" },
      books: [ feed_book(id: "1", title: "The Time Machine", first_name: "Herbert George", last_name: "Wells") ]
    )

    results = LibrivoxClient.search(title: "The Time Machine", author: "Saki, H. G. Wells")

    assert_equal [ "1" ], results.map(&:id)
  end

  test "reversed coauthor order queries single-name author then second author surname" do
    stub_feed({ "title" => "^The Time Machine" }, status: 404)
    stub_feed({ "title" => "^Time Machine" }, status: 404)
    stub_feed({ "author" => "Saki" }, status: 404)
    wells = stub_feed(
      { "author" => "Wells" },
      books: [ feed_book(id: "1", title: "The Time Machine", first_name: "Herbert George", last_name: "Wells") ]
    )

    results = LibrivoxClient.search(title: "The Time Machine", author: "Saki, H. G. Wells")

    assert_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("author" => "Saki"), times: 1
    assert_requested wells, times: 1
    assert_equal [ "1" ], results.map(&:id)
  end

  test "ambiguous comma author rejects different given name with same surname" do
    stub_feed(
      { "title" => "^Frankenstein" },
      books: [ feed_book(id: "1", title: "Frankenstein", first_name: "Percy Bysshe", last_name: "Shelley") ]
    )
    stub_feed(
      { "author" => "Shelley" },
      books: [ feed_book(id: "1", title: "Frankenstein", first_name: "Percy Bysshe", last_name: "Shelley") ]
    )
    stub_feed(
      { "author" => "Wollstonecraft" },
      books: [ feed_book(id: "1", title: "Frankenstein", first_name: "Percy Bysshe", last_name: "Shelley") ]
    )

    assert_empty LibrivoxClient.search(title: "Frankenstein", author: "Shelley, Mary Wollstonecraft")
  end

  test "reversed author prefers primary credit over ambiguous mononym coauthor" do
    stub_feed(
      { "title" => "^The Letters" },
      books: [
        feed_book(
          id: "1",
          title: "The Letters",
          authors: [ { first_name: "Mary", last_name: "Wollstonecraft" } ]
        ),
        feed_book(
          id: "2",
          title: "The Letters",
          authors: [ { first_name: "Mary Wollstonecraft", last_name: "Shelley" } ]
        )
      ]
    )

    results = LibrivoxClient.search(title: "The Letters", author: "Shelley, Mary Wollstonecraft")

    assert_not_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("title" => "^Letters")
    assert_equal [ "2" ], results.map(&:id)
  end

  test "author-only search preserves compound reversed surname" do
    author_stub = stub_feed(
      { "author" => "Conan Doyle" },
      books: [ feed_book(id: "1", title: "The Lost World", first_name: "Arthur", last_name: "Conan Doyle") ]
    )

    results = LibrivoxClient.search(title: nil, author: "Conan Doyle, Arthur")

    assert_requested author_stub, times: 1
    assert_not_requested :get, "https://librivox.org/api/feed/audiobooks/",
      query: hash_including("author" => "Doyle")
    assert_equal [ "1" ], results.map(&:id)
  end

  test "secondary-only reversed hit keeps searching remaining title candidates for a primary match" do
    stub_feed(
      { "title" => "^The Letters" },
      books: [
        feed_book(
          id: "1",
          title: "The Letters",
          authors: [ { first_name: "Mary", last_name: "Wollstonecraft" } ]
        )
      ]
    )
    stripped = stub_feed(
      { "title" => "^Letters" },
      books: [
        feed_book(
          id: "2",
          title: "Letters",
          authors: [ { first_name: "Mary Wollstonecraft", last_name: "Shelley" } ]
        )
      ]
    )

    results = LibrivoxClient.search(title: "The Letters", author: "Shelley, Mary Wollstonecraft")

    assert_requested stripped, times: 1
    assert_equal [ "2" ], results.map(&:id)
  end

  test "mononym without given-name evidence does not suppress exact title hit" do
    stub_feed(
      { "title" => "^The Time Machine" },
      books: [
        feed_book(id: "1", title: "The Time Machine", first_name: "Herbert George", last_name: "Wells"),
        feed_book(
          id: "2",
          title: "The Time Machine and Other Stories",
          authors: [ { first_name: "", last_name: "Saki" } ]
        )
      ]
    )
    stub_feed({ "title" => "^Time Machine" }, status: 404)

    results = LibrivoxClient.search(title: "The Time Machine", author: "Saki, H. G. Wells")

    assert_equal [ "1", "2" ], results.map(&:id)
  end

  test "primary match in one segment does not suppress valid coauthor hit" do
    stub_feed(
      { "title" => "^The Time Machine" },
      books: [
        feed_book(id: "1", title: "The Time Machine", first_name: "Herbert George", last_name: "Wells"),
        feed_book(id: "2", title: "The Time Machine", first_name: "Rudyard", last_name: "Kipling")
      ]
    )
    stub_feed({ "title" => "^Time Machine" }, status: 404)

    results = LibrivoxClient.search(
      title: "The Time Machine",
      author: "H. G. Wells, Saki; Rudyard Kipling"
    )

    assert_equal [ "1", "2" ], results.map(&:id)
  end

  test "exact match in another segment does not stop search while a secondary segment is unresolved" do
    stub_feed(
      { "title" => "^The Letters" },
      books: [
        feed_book(id: "1", title: "The Letters", first_name: "Mary", last_name: "Wollstonecraft"),
        feed_book(id: "2", title: "The Letters", first_name: "Jane", last_name: "Austen")
      ]
    )
    stripped = stub_feed(
      { "title" => "^Letters" },
      books: [
        feed_book(id: "3", title: "Letters", first_name: "Mary Wollstonecraft", last_name: "Shelley")
      ]
    )

    results = LibrivoxClient.search(title: "The Letters", author: "Shelley, Mary Wollstonecraft; Jane Austen")

    assert_requested stripped, times: 1
    assert_equal [ "2", "3" ], results.map(&:id)
  end

  test "reversed compound surname requires full surname prefix and does not match single-word surname collision" do
    stub_feed(
      { "title" => "^The Poems" },
      books: [
        feed_book(id: "1", title: "The Poems", first_name: "John", last_name: "Smith")
      ]
    )
    stub_feed(
      { "title" => "^Poems" },
      books: [
        feed_book(id: "2", title: "Poems", first_name: "Alice", last_name: "Smith")
      ]
    )

    results = LibrivoxClient.search(title: "The Poems", author: "John Smith, Alice")

    assert_equal [ "1" ], results.map(&:id)
  end

  test "stronger title match is preserved over weaker confirmed reversed match" do
    stub_feed(
      { "title" => "^Letters" },
      books: [
        feed_book(
          id: "1",
          title: "Letters",
          authors: [ { first_name: "Mary", last_name: "Wollstonecraft" } ]
        ),
        feed_book(
          id: "2",
          title: "Letters and Essays",
          authors: [ { first_name: "Mary Wollstonecraft", last_name: "Shelley" } ]
        )
      ]
    )

    results = LibrivoxClient.search(title: "Letters", author: "Shelley, Mary Wollstonecraft")

    assert_equal [ "1", "2" ], results.map(&:id)
  end

  test "mixed-credit recording does not stop search before matching exact recording" do
    stub_feed(
      { "title" => "^The Letters" },
      books: [
        feed_book(
          id: "1",
          title: "The Letters",
          authors: [
            { first_name: "Mary", last_name: "Wollstonecraft" },
            { first_name: "Jane", last_name: "Austen" }
          ]
        )
      ]
    )
    stripped = stub_feed(
      { "title" => "^Letters" },
      books: [
        feed_book(
          id: "2",
          title: "Letters",
          authors: [ { first_name: "Mary Wollstonecraft", last_name: "Shelley" } ]
        )
      ]
    )

    results = LibrivoxClient.search(title: "The Letters", author: "Shelley, Mary Wollstonecraft; Jane Austen")

    assert_requested stripped, times: 1
    assert_equal [ "1", "2" ], results.map(&:id)
  end

  test "weaker title match does not resolve secondary segment early" do
    stub_feed(
      { "title" => "^The Letters" },
      books: [
        feed_book(id: "1", title: "The Letters", first_name: "Mary", last_name: "Wollstonecraft"),
        feed_book(id: "2", title: "The Letters", first_name: "Jane", last_name: "Austen"),
        feed_book(id: "3", title: "The Letters and Essays", first_name: "Mary Wollstonecraft", last_name: "Shelley")
      ]
    )
    stripped = stub_feed(
      { "title" => "^Letters" },
      books: [
        feed_book(id: "4", title: "Letters", first_name: "Mary Wollstonecraft", last_name: "Shelley")
      ]
    )

    results = LibrivoxClient.search(title: "The Letters", author: "Shelley, Mary Wollstonecraft; Jane Austen")

    assert_requested stripped, times: 1
    assert_equal [ "2", "4", "3" ], results.map(&:id)
  end

  test "honorific-like compound surname token is preserved and does not match single surname" do
    stub_feed(
      { "title" => "^The Poems" },
      books: [
        feed_book(id: "1", title: "The Poems", first_name: "St.", last_name: "John")
      ]
    )
    stub_feed(
      { "title" => "^Poems" },
      books: [
        feed_book(id: "2", title: "Poems", first_name: "Alice", last_name: "John")
      ]
    )

    results = LibrivoxClient.search(title: "The Poems", author: "St. John, Alice")

    assert_equal [ "1" ], results.map(&:id)
  end

  test "compound surname verification checks structured last name field" do
    stub_feed(
      { "title" => "^The Poems" },
      books: [
        feed_book(id: "1", title: "The Poems", first_name: "John", last_name: "Smith")
      ]
    )
    stub_feed(
      { "title" => "^Poems" },
      books: [
        feed_book(id: "2", title: "Poems", first_name: "Alice John", last_name: "Smith")
      ]
    )

    results = LibrivoxClient.search(title: "The Poems", author: "John Smith, Alice")

    assert_equal [ "1" ], results.map(&:id)
  end

  test "official recording with full given-name compound surname matches reversed author" do
    stub_feed(
      { "title" => "^Lost World (version 2)" },
      books: [
        feed_book(
          id: "1512",
          title: "Lost World (version 2)",
          authors: [ { first_name: "Sir Arthur Conan", last_name: "Doyle" } ]
        )
      ]
    )

    results = LibrivoxClient.search(title: "Lost World (version 2)", author: "Conan Doyle, Arthur")

    assert_equal [ "1512" ], results.map(&:id)
  end

  test "blank last name does not confirm compound reversed surname or suppress coauthor" do
    stub_feed(
      { "title" => "^The Poems" },
      books: [
        feed_book(id: "1", title: "The Poems", first_name: "John", last_name: "Smith"),
        feed_book(id: "2", title: "The Poems", first_name: "Alice John Smith", last_name: "")
      ]
    )
    stub_feed({ "title" => "^Poems" }, status: 404)

    results = LibrivoxClient.search(title: "The Poems", author: "John Smith, Alice")

    assert_equal [ "1" ], results.map(&:id)
  end

  test "unstructured compound suppression does not drop a recording independently matched by another segment" do
    stub_feed(
      { "title" => "^The Poems" },
      books: [
        feed_book(id: "1", title: "The Poems", first_name: "John", last_name: "Smith"),
        feed_book(
          id: "2",
          title: "The Poems",
          authors: [
            { first_name: "Alice John Smith", last_name: "" },
            { first_name: "Herbert George", last_name: "Wells" }
          ]
        )
      ]
    )
    stub_feed({ "title" => "^Poems" }, status: 404)

    results = LibrivoxClient.search(title: "The Poems", author: "John Smith, Alice; Saki, H. G. Wells")

    assert_equal [ "1", "2" ], results.map(&:id)
  end

  test "split-field compound surname inference rejects an explicit different surname" do
    stub_feed(
      { "title" => "^The Spirit" },
      books: [
        feed_book(id: "1", title: "The Spirit", first_name: "Henry", last_name: "Smith Van Dyke")
      ]
    )
    stub_feed({ "title" => "^Spirit" }, status: 404)
    stub_feed({ "author" => "Dyke" }, status: 404)
    stub_feed({ "author" => "Van Dyke" }, status: 404)
    stub_feed({ "author" => "Henry" }, status: 404)

    results = LibrivoxClient.search(title: "The Spirit", author: "Van Dyke, Henry")

    assert_empty results
  end

  private

  def stub_feed(query, status: 200, books: [])
    body = status == 200 ? { books: books }.to_json : { error: "Audiobooks could not be found" }.to_json

    stub_request(:get, "https://librivox.org/api/feed/audiobooks/")
      .with(query: hash_including(query))
      .to_return(
        status: status,
        headers: { "Content-Type" => "application/json" },
        body: body
      )
  end

  def feed_book(id:, title:, first_name: "L.", last_name: "Baum", language: "English", authors: nil)
    {
      id: id,
      title: title,
      language: language,
      url_zip_file: "https://archive.org/compress/#{id}/formats=64KBPS%20MP3",
      authors: authors || [ { first_name: first_name, last_name: last_name } ]
    }
  end
end
