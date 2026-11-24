# frozen_string_literal: true

require "test_helper"
require_relative "../../test_helpers/consumer_test_helper"
require_relative "../../test_helpers/web_preview_test_helper"

class WebPreview::BookCollectionsTest < ActionDispatch::IntegrationTest
  include ConsumerTestHelper
  include WebPreviewTestHelper
  include ActiveJob::TestHelper

  DETAILS = { title: "Saga #1", author: "Brian K. Vaughan" }.freeze

  setup do
    prepare_consumer_library
    @previous_enabled = ENV[WebPreview::Access::VARIABLE]
    ENV[WebPreview::Access::VARIABLE] = [ users(:one), users(:two) ].map { |user| user.id.to_s }.join(",")
    SettingsService.set(:auto_select_enabled, false)
    @member = users(:one)
    @admin = users(:two)
    @previous_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @request_ids_before = Request.ids
  end

  teardown do
    Rails.cache = @previous_cache
    ENV[WebPreview::Access::VARIABLE] = @previous_enabled
    FileUtils.remove_entry(@root)
  end

  def comic_result(id: "77", type: "issue", title: "Saga - #1", volume_id: "9", volume_title: "Saga")
    ComicVineClient::Result.new(id: id, resource_type: type, resource_key: "#{type == 'issue' ? '4000' : '4050'}-#{id}", title: title, description: "Space opera.",
      cover_url: "https://comicvine.example.test/#{id}.jpg", publisher: "Image", creators: "Brian K. Vaughan", series_name: volume_title,
      issue_number: type == "issue" ? "1" : nil, release_date: "2012-03-14", series_start_year: 2012, content_kind: ContentKinds::GRAPHIC,
      collection_id: "4050-#{volume_id}", collection_title: volume_title, web_url: nil, raw_payload: {})
  end

  def normalized(source, result)
    MetadataSearch::ResultNormalizer.call(source, result, requested_content_kind: nil)
  end

  def book_result
    found = OpenLibraryClient::SearchResult.new(work_id: "OL900W", title: "Middlemarch", author: "George Eliot", first_publish_year: 1871, cover_id: nil, edition_count: 3)
    normalized("openlibrary", found)
  end

  def with_catalogue(answers, &block)
    search = lambda do |*_args, **_options, &each|
      answers.each { |provider, results| each.call(provider, results, false) }
    end
    MetadataService.stub(:enabled_metadata_providers, answers.keys) { MetadataService.stub(:each_provider_search, search, &block) }
  end

  def discover(**params)
    preview_get web_preview_api_discover_path(**params), user: @member
    response.parsed_body
  end

  def issue(number, title: "Saga - ##{number}")
    work_id = "comic_vine:4000-#{number}"
    MetadataCollectionService::Item.new(work_id: work_id, source_work_ids: [ work_id ], metadata_attrs: {
      title: title, cover_url: "https://comicvine.example.test/#{number}.jpg", issue_number: number.to_s, release_date: "2012-0#{number}-01",
      content_kind: ContentKinds::GRAPHIC, request_scope: "collection", collection_source: "comic_vine", collection_id: "4050-9", collection_title: "Saga"
    })
  end

  def comic_book(number, **attributes)
    Book.create!(title: "Saga - ##{number}", book_type: :comicbook, content_kind: :graphic, comic_vine_id: "4000-#{number}", **attributes)
  end

  def handoff_token
    with_catalogue("comic_vine" => [ normalized("comic_vine", comic_result) ]) { discover(q: "saga", kind: "graphic") }.dig("items", 0, "book", "metadata")
  end

  def collection_json(source: "comic_vine", id: "4000-77", **params)
    BookMetadataLookupService.stub(:call, DETAILS) do
      preview_get web_preview_api_book_collection_path(source: source, source_id: id, **params), user: @member
    end
    response.parsed_body
  end

  def request_collection(body, source: "comic_vine", id: "4000-77", user: @member, **params)
    BookMetadataLookupService.stub(:call, DETAILS) do
      post web_preview_api_book_collection_requests_path(source: source, source_id: id, **params), params: body, headers: account_headers(user), as: :json
    end
    response.parsed_body
  end

  def expanding(items, &block)
    calls = []
    expand = ->(**arguments) { calls << arguments; items }
    ComicVineClient.stub(:configured?, true) { MetadataCollectionService.stub(:expand, expand, &block) }
    calls
  end

  test "Find searches comics when asked, answers each comic's single format and series, and keeps book search as it was" do
    sign_in_as(@member)
    answers = { "openlibrary" => [ book_result ], "comic_vine" => [ normalized("comic_vine", comic_result) ] }

    comics = with_catalogue(answers) { discover(q: "saga", kind: "graphic") }
    assert_response :success
    assert_equal [ "account", "graphic_request_options", "items", "providers", "query", "request_options", "unavailable" ], comics.keys.sort
    assert_equal WebPreview::RequestOptions.new(content_kind: ContentKinds::GRAPHIC).representation.deep_stringify_keys, comics.fetch("graphic_request_options")
    assert_equal [ "comicbook" ], comics.dig("graphic_request_options", "formats")
    assert_equal [ [ "Saga - #1", "graphic" ], [ "Middlemarch", "graphic" ] ], comics.fetch("items").map { |item| item.values_at("title", "content_kind") }
    comic = comics.fetch("items").first
    assert_equal [ { "source" => "comic_vine", "id" => "4000-77" }, "Saga - #1", "graphic", "Saga", [ { "book_type" => "comicbook", "state" => "requestable" } ] ],
      [ comic.fetch("book").except("metadata"), comic.fetch("title"), comic.fetch("content_kind"), comic.fetch("series"), comic.fetch("formats") ]

    everything = with_catalogue(answers) { discover(q: "saga", kind: "all") }
    assert_equal [ [ "book", "Middlemarch" ], [ "graphic", "Saga - #1" ] ], everything.fetch("items").map { |item| item.values_at("content_kind", "title") }.sort

    books = with_catalogue(answers) { discover(q: "saga") }
    assert_equal [ [ "book", "Middlemarch" ] ], books.fetch("items").map { |item| item.values_at("content_kind", "title") }
    assert_not books.key?("graphic_request_options")
    without_tokens = ->(body) { body.merge("items" => body.fetch("items").map { |item| item.merge("book" => item.fetch("book").except("metadata")) }) }
    assert_equal without_tokens.call(books), without_tokens.call(with_catalogue(answers) { discover(q: "saga", kind: "book") })

    [ "comics", "", "Graphic" ].each do |kind|
      preview_get web_preview_api_discover_path(q: "saga", kind: kind), user: @member
      assert_equal [ 422, { "error" => "invalid_query" } ], [ response.status, response.parsed_body ], kind.inspect
    end
  end

  test "a comic's series lists every issue from the search hand-off with each issue's state for this account" do
    comic_book(2, file_path: @epub_path)
    Request.create!(book: comic_book(3), user: @member, status: :pending)
    Request.create!(book: comic_book(4), user: @admin, status: :searching)
    Request.create!(book: comic_book(5), user: @member, status: :not_found)
    sign_in_as(@member)
    token = handoff_token
    body = nil
    no_lookup = ->(*, **) { flunk "the search hand-off already names the series" }
    calls = ComicVineClient.stub(:details, no_lookup) { expanding((1..5).map { |number| issue(number) }) { body = collection_json(metadata: token) } }

    assert_response :success
    assert_equal [ { source: "comic_vine", collection_id: "4050-9", collection_title: "Saga", content_kind: "graphic", limit: 10_001 } ], calls
    states = { 1 => "requestable", 2 => "in_library", 3 => "requested", 4 => "requested_by_someone", 5 => "requestable" }
    assert_equal({ "account" => @member.id.to_s, "collection" => {
      "source" => "comic_vine", "id" => "4050-9", "title" => "Saga", "content_kind" => "graphic", "formats" => [ "comicbook" ], "truncated" => false,
      "items" => states.map do |number, state|
        { "book" => { "source" => "comic_vine", "id" => "4000-#{number}" }, "title" => "Saga - ##{number}",
          "cover" => { "url" => "https://comicvine.example.test/#{number}.jpg", "style" => WebPreview::BookPage.cover_style("comic_vine:4000-#{number}") },
          "position" => number.to_s, "released" => "2012-0#{number}-01", "formats" => [ { "book_type" => "comicbook", "state" => state } ] }
      end,
      "request_options" => WebPreview::RequestOptions.new(content_kind: ContentKinds::GRAPHIC).representation.deep_stringify_keys
    } }, body)

    sign_in_as(@admin)
    admin_view = expanding([ issue(4) ]) do
      ComicVineClient.stub(:details, comic_result) do
        BookMetadataLookupService.stub(:call, DETAILS) { preview_get web_preview_api_book_collection_path(source: "comic_vine", source_id: "4000-77"), user: @admin }
      end
    end
    assert_not_empty admin_view
    assert_equal "requested", response.parsed_body.dig("collection", "items", 0, "formats", 0, "state")
  end

  test "without a hand-off an issue finds its volume, a volume is its own series, and a Hardcover book finds its series" do
    sign_in_as(@member)
    looked_up = []
    details = ->(key, **) { looked_up << key; comic_result }
    ComicVineClient.stub(:details, details) do
      assert_equal [ "4050-9", "Saga" ], expanding([ issue(1) ]) { collection_json }.then { response.parsed_body.fetch("collection").values_at("id", "title") }
      assert_equal [ "4050-9", "Saga #1" ], expanding([ issue(1) ]) { collection_json(id: "4050-9") }.then { response.parsed_body.fetch("collection").values_at("id", "title") }
    end
    assert_equal [ "4000-77" ], looked_up

    series = HardcoverClient::BookDetails.new(id: 12, title: "Leviathan Wakes", author: "James S. A. Corey", description: nil, release_year: 2011, cover_url: nil,
      has_audiobook: true, has_ebook: true, pages: 592, genres: [], series_id: "33", series_name: "The Expanse", series_position: 1.0)
    books = [ MetadataCollectionService::Item.new(work_id: "hardcover:12", source_work_ids: [ "hardcover:12" ], metadata_attrs: { title: "Leviathan Wakes", series_position: 1.0 }),
      MetadataCollectionService::Item.new(work_id: "hardcover:13", source_work_ids: [ "hardcover:13" ], metadata_attrs: { title: "Caliban's War", series_position: 2.5 }) ]
    Book.create!(title: "Leviathan Wakes", book_type: :ebook, hardcover_id: "12", file_path: @epub_path)
    body = HardcoverClient.stub(:configured?, true) do
      HardcoverClient.stub(:book, ->(id) { id.to_s == "12" ? series : raise(HardcoverClient::NotFoundError, "missing") }) do
        MetadataCollectionService.stub(:expand, books) { collection_json(source: "hardcover", id: "12") }
      end
    end
    found = body.fetch("collection")
    assert_equal [ "hardcover", "33", "The Expanse", "book", [ "ebook", "audiobook" ] ], found.values_at("source", "id", "title", "content_kind", "formats")
    assert_equal [ [ "1", [ "in_library", "requestable" ] ], [ "2.5", [ "requestable", "requestable" ] ] ],
      found.fetch("items").map { |item| [ item.fetch("position"), item.fetch("formats").map { |format| format.fetch("state") } ] }
    assert_equal %w[audiobook ebook], found.dig("request_options", "formats")
  end

  test "a work with no series answers no collection, and a catalogue that fails says so without failing the Book page" do
    sign_in_as(@member)
    MetadataCollectionService.stub(:expand, ->(**) { raise "must not expand" }) do
      assert_equal({ "account" => @member.id.to_s, "collection" => nil }, collection_json(source: "openlibrary", id: "OL900W"))
      ComicVineClient.stub(:configured?, false) { assert_equal({ "account" => @member.id.to_s, "collection" => nil }, collection_json) }
      HardcoverClient.stub(:configured?, true) do
        HardcoverClient.stub(:book, ->(_id) { raise HardcoverClient::NotFoundError, "missing" }) do
          assert_nil collection_json(source: "hardcover", id: "12").fetch("collection")
        end
      end
    end

    token = handoff_token
    ComicVineClient.stub(:configured?, true) do
      MetadataCollectionService.stub(:expand, ->(**) { raise MetadataCollectionService::Error, "Could not load collection metadata: timeout" }) do
        assert_equal({ "error" => "collection_unavailable" }, collection_json(metadata: token))
        assert_response :service_unavailable
      end
      ComicVineClient.stub(:details, ->(*, **) { raise ComicVineClient::ConnectionError, "down" }) do
        assert_equal({ "error" => "collection_unavailable" }, collection_json)
      end
    end
    BookMetadataLookupService.stub(:call, DETAILS) { preview_get web_preview_api_book_path(source: "comic_vine", source_id: "4000-77", metadata: token), user: @member }
    assert_response :success
  end

  test "a long series says it was cut short, a row without a title is left out, and a series with nothing listed is no series" do
    sign_in_as(@member)
    token = handoff_token
    body = nil
    calls = expanding((1..10_001).map { |number| issue(number) }) { body = collection_json(metadata: token) }
    assert_equal [ 10_001, true, 10_000 ], [ calls.sole.fetch(:limit), body.dig("collection", "truncated"), body.dig("collection", "items").size ]

    expanding([ issue(1, title: nil), issue(2) ]) { body = collection_json(metadata: token) }
    assert_equal [ "4000-2" ], body.dig("collection", "items").map { |item| item.dig("book", "id") }
    expanding([ issue(1, title: "") ]) { body = collection_json(metadata: token) }
    assert_equal({ "account" => @member.id.to_s, "collection" => nil }, body)
    expanding([]) { body = collection_json(metadata: token) }
    assert_equal({ "account" => @member.id.to_s, "collection" => nil }, body)
  end

  test "a graphic work from a book catalogue is found, shown and requested as a comic through its search hand-off" do
    sign_in_as(@member)
    found = GoogleBooksClient::SearchResult.new(id: "gN0vel1", title: "Night Harbour", author: "A. Artist", description: "A graphic novel.", published_date: "2019",
      cover_url: nil, has_ebook: true, language: "en", isbn_10: nil, isbn_13: nil, publisher: "Panel House", page_count: 180, source_url: nil, categories: [ "Comics & Graphic Novels" ])
    answers = { "google_books" => [ MetadataSearch::ResultNormalizer.call("google_books", found, requested_content_kind: nil) ] }
    assert_equal [], with_catalogue(answers) { discover(q: "night harbour") }.fetch("items")
    item = with_catalogue(answers) { discover(q: "night harbour", kind: "graphic") }.fetch("items").sole
    assert_equal [ "graphic", [ { "book_type" => "comicbook", "state" => "requestable" } ] ], item.values_at("content_kind", "formats")
    token = item.dig("book", "metadata")

    BookMetadataLookupService.stub(:call, {}) { preview_get web_preview_api_book_path(source: "google_books", source_id: "gN0vel1", metadata: token), user: @member }
    assert_equal [ [ "comicbook" ], [ "comicbook" ] ], [ response.parsed_body.dig("book", "formats").map { |format| format.fetch("book_type") }, response.parsed_body.dig("book", "request_options", "formats") ]
    BookMetadataLookupService.stub(:call, {}) do
      post web_preview_api_book_requests_path(source: "google_books", source_id: "gN0vel1", metadata: token), params: { book_type: "comicbook" }, headers: account_headers(@member), as: :json
    end
    assert_response :created
    assert_equal [ [ "Night Harbour", "comicbook", "graphic", "gN0vel1" ] ], Request.where.not(id: @request_ids_before).map { |request| request.book.values_at(:title, :book_type, :content_kind, :google_books_id) }

    BookMetadataLookupService.stub(:call, { title: "Night Harbour" }) { preview_get web_preview_api_book_path(source: "google_books", source_id: "gN0vel2"), user: @member }
    assert_equal %w[ebook audiobook], response.parsed_body.dig("book", "formats").map { |format| format.fetch("book_type") }
  end

  test "a search result keeps the classification of its link, as classic does, even when a stored copy disagrees" do
    sign_in_as(@member)
    found = GoogleBooksClient::SearchResult.new(id: "gN0vel1", title: "Night Harbour", author: "A. Artist", description: "A graphic novel.", published_date: "2019",
      cover_url: nil, has_ebook: true, language: "en", isbn_10: nil, isbn_13: nil, publisher: "Panel House", page_count: 180, source_url: nil, categories: [ "Comics & Graphic Novels" ])
    Book.create!(title: "Night Harbour", book_type: :ebook, google_books_id: "gN0vel1")
    Book.create!(title: "Middlemarch", book_type: :comicbook, content_kind: :graphic, open_library_work_id: "OL900W", file_path: @epub_path)
    answers = { "google_books" => [ MetadataSearch::ResultNormalizer.call("google_books", found, requested_content_kind: nil) ], "openlibrary" => [ book_result ] }
    shown = ->(kind) { with_catalogue(answers) { discover(q: "harbour", **kind) }.fetch("items").map { |item| [ item.fetch("title"), item.fetch("content_kind"), item.fetch("formats") ] }.sort }
    requestable = ->(*types) { types.map { |type| { "book_type" => type, "state" => "requestable" } } }
    assert_equal [ [ "Middlemarch", "book", requestable.call("ebook", "audiobook") ], [ "Night Harbour", "graphic", requestable.call("comicbook") ] ], shown.call(kind: "all")
    assert_equal [ [ "Middlemarch", "book", requestable.call("ebook", "audiobook") ] ], shown.call({})
    assert_equal [ [ "Middlemarch", "graphic", [ { "book_type" => "comicbook", "state" => "in_library" } ] ], [ "Night Harbour", "graphic", requestable.call("comicbook") ] ], shown.call(kind: "graphic")

    formats = lambda do |**params|
      BookMetadataLookupService.stub(:call, { title: "Night Harbour" }) { preview_get web_preview_api_book_path(source: "google_books", source_id: "gN0vel1", **params), user: @member }
      response.parsed_body.dig("book", "formats").map { |format| [ format.fetch("book_type"), format.fetch("state") ] }
    end
    assert_equal [ [ "ebook", "requestable" ], [ "audiobook", "requestable" ] ], formats.call
    assert_equal [ [ "comicbook", "requestable" ] ], formats.call(content_kind: "graphic")
    assert_equal formats.call, formats.call(content_kind: "manga-ish")
    BookMetadataLookupService.stub(:call, { title: "Night Harbour" }) do
      post web_preview_api_book_requests_path(source: "google_books", source_id: "gN0vel1", content_kind: "graphic"), params: { book_type: "comicbook" }, headers: account_headers(@member), as: :json
    end
    assert_response :created
    assert_equal [ %w[comicbook graphic] ], Request.where.not(id: @request_ids_before).map { |request| [ request.book.book_type, request.book.content_kind ] }
    BookMetadataLookupService.stub(:call, DETAILS) { preview_get web_preview_api_book_path(source: "comic_vine", source_id: "4000-77", content_kind: "book"), user: @member }
    assert_equal [ "comicbook" ], response.parsed_body.dig("book", "formats").map { |format| format.fetch("book_type") }
  end

  test "requesting chosen issues queues one collection request for exactly those issues, and the queue skips issues already requested" do
    Request.create!(book: comic_book(3), user: @member, status: :pending)
    sign_in_as(@member)
    token = handoff_token
    answer = nil
    assert_no_difference("Request.count") do
      assert_enqueued_jobs(1, only: CollectionRequestExpansionJob) do
        ComicVineClient.stub(:configured?, true) do
          answer = request_collection({ book_type: "comicbook", items: [ "comic_vine:4000-1", "comic_vine:4000-3", "comic_vine:4000-1" ], language: "en", notes: "Trade paperbacks" }, metadata: token)
        end
      end
    end
    assert_response :accepted
    assert_equal({ "account" => @member.id.to_s, "outcome" => "queued", "book_types" => [ "comicbook" ], "count" => 2 }, answer)
    queued = enqueued_jobs.find { |job| job[:job] == CollectionRequestExpansionJob }
    arguments = ActiveJob::Arguments.deserialize(queued[:args]).sole.symbolize_keys
    assert_equal [ @member.id, "comic_vine:4000-77", [ "comicbook" ], [ "comic_vine:4000-1", "comic_vine:4000-3" ], "en", "Trade paperbacks", { created_via: "web" } ],
      arguments.values_at(:user_id, :work_id, :book_types, :collection_item_ids, :language, :notes, :origin)
    assert_equal({ "title" => "Saga - #1", "author" => "Brian K. Vaughan", "cover_url" => "https://comicvine.example.test/77.jpg", "content_kind" => "graphic", "series" => "Saga",
      "request_scope" => "collection", "collection_source" => "comic_vine", "collection_id" => "4050-9", "collection_title" => "Saga" }, arguments.fetch(:metadata_attrs).stringify_keys)

    expanding((1..4).map { |number| issue(number) }) { perform_enqueued_jobs(only: CollectionRequestExpansionJob) }
    created = Request.where.not(id: @request_ids_before).includes(:book).order(:id).map do |request|
      [ request.book.comic_vine_id, request.book.book_type, request.request_scope, request.collection_id, request.notes, request.user_id ]
    end
    assert_equal [ [ "4000-3", "comicbook", "single", nil, nil, @member.id ], [ "4000-1", "comicbook", "collection", "4050-9", "Trade paperbacks", @member.id ] ], created
  end

  test "a collection request needs chosen titles of the series' own formats, a series, and a configured catalogue" do
    sign_in_as(@member)
    token = handoff_token
    ComicVineClient.stub(:configured?, true) do
      [ {}, { book_type: "comicbook" }, { book_type: "comicbook", items: [] }, { book_type: "comicbook", items: "comic_vine:4000-1" }, { book_type: "comicbook", items: [ "4000-1" ] },
        { book_type: "comicbook", items: [ { id: "comic_vine:4000-1" } ] }, { book_type: "ebook", items: [ "comic_vine:4000-1" ] }, { book_type: "both", items: [ "comic_vine:4000-1" ] },
        { book_type: "comicbook", items: (1..10_001).map { |number| "comic_vine:4000-#{number}" } } ].each do |body|
        assert_equal({ "error" => "invalid_request" }, request_collection(body, metadata: token), body.inspect.first(120))
        assert_response :unprocessable_entity
      end
    end
    assert_equal({ "error" => "not_found" }, request_collection({ book_type: "ebook", items: [ "openlibrary:OL1W" ] }, source: "openlibrary", id: "OL900W"))
    assert_response :not_found
    ComicVineClient.stub(:configured?, false) do
      assert_equal({ "error" => "request_rejected", "message" => "Comic Vine is not configured" }, request_collection({ book_type: "comicbook", items: [ "comic_vine:4000-1" ] }, metadata: token))
    end
    assert_enqueued_jobs 0, only: CollectionRequestExpansionJob
  end

  test "a session ended or an account refused while the series is looked up queues nothing" do
    sign_in_as(@member)
    session = Current.session
    ending = ->(*, **) { session.destroy!; comic_result }
    ComicVineClient.stub(:configured?, true) do
      ComicVineClient.stub(:details, ending) { request_collection({ book_type: "comicbook", items: [ "comic_vine:4000-1" ] }) }
    end
    assert_equal [ 401, { "error" => "signed_out" } ], [ response.status, response.parsed_body ]

    sign_in_as(@member)
    refusing = ->(*, **) { ENV[WebPreview::Access::VARIABLE] = @admin.id.to_s; comic_result }
    ComicVineClient.stub(:configured?, true) do
      ComicVineClient.stub(:details, refusing) { request_collection({ book_type: "comicbook", items: [ "comic_vine:4000-1" ] }) }
    end
    assert_equal [ 404, { "error" => "not_found" } ], [ response.status, response.parsed_body ]

    ENV[WebPreview::Access::VARIABLE] = [ @member, @admin ].map(&:id).join(",")
    sign_in_as(@member)
    token = WebPreview::BookHandoff.store(user: @member, details: { work_id: "comic_vine:4000-77", title: "Saga - #1", content_kind: "graphic",
      collection_source: "comic_vine", collection_id: "4050-9", collection_title: "Saga" })
    later = Current.session
    ending_late = ->(*) { later.destroy!; DETAILS }
    ComicVineClient.stub(:configured?, true) do
      BookMetadataLookupService.stub(:call, ending_late) do
        post web_preview_api_book_collection_requests_path(source: "comic_vine", source_id: "4000-77", metadata: token), params: { book_type: "comicbook", items: [ "comic_vine:4000-1" ] },
          headers: account_headers(@member), as: :json
      end
    end
    assert_equal [ 401, { "error" => "signed_out" } ], [ response.status, response.parsed_body ]
    assert_enqueued_jobs 0, only: CollectionRequestExpansionJob
  end

  test "a collection request still needs the page's account, a session and the CSRF token" do
    sign_in_as(@member)
    token = handoff_token
    body = { book_type: "comicbook", items: [ "comic_vine:4000-1" ] }
    ComicVineClient.stub(:configured?, true) do
      assert_equal({ "error" => "account_changed" }, request_collection(body, user: @admin, metadata: token))
      with_forgery_protection { assert_equal({ "error" => "invalid_csrf" }, request_collection(body, metadata: token)) }
      sign_out
      assert_equal({ "error" => "signed_out" }, request_collection(body, metadata: token))
    end
    assert_enqueued_jobs 0, only: CollectionRequestExpansionJob
  end
end
