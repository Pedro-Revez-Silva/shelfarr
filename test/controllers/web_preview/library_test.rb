# frozen_string_literal: true

require "test_helper"
require_relative "../../test_helpers/consumer_test_helper"
require_relative "../../test_helpers/web_preview_test_helper"

class WebPreview::LibraryControllerTest < ActionDispatch::IntegrationTest
  include ConsumerTestHelper
  include WebPreviewTestHelper

  setup do
    prepare_consumer_library
    @previous_enabled = ENV[WebPreview::Access::VARIABLE]
    ENV[WebPreview::Access::VARIABLE] = [ users(:one), users(:two) ].map { |user| user.id.to_s }.join(",")
    Book.where.not(id: [ @ebook.id, @audiobook.id ]).update_all(file_path: nil)
    sign_in_as(users(:one))
  end

  teardown do
    ENV[WebPreview::Access::VARIABLE] = @previous_enabled
    FileUtils.remove_entry(@root)
  end

  def library_item(book)
    preview_get web_preview_api_library_path(q: book.title)
    assert_response :success
    response.parsed_body.fetch("items").sole
  end

  def listen_to_audiobook
    Consumer::ProgressWriter.new(user: users(:one), book: @audiobook).call(audio_progress.stringify_keys)
  end

  test "the library lists the account's acquired books with the complete browser representation" do
    preview_get web_preview_api_library_path
    assert_response :success
    body = response.parsed_body
    assert_equal [ "account", "items", "next_cursor" ], body.keys.sort
    assert_equal users(:one).id.to_s, body.fetch("account")
    assert_nil body.fetch("next_cursor")
    assert_equal [ @audiobook.id.to_s, @ebook.id.to_s ], body.fetch("items").map { |item| item.fetch("id") }
    assert_equal({ "id" => @ebook.id.to_s, "title" => "The Quiet Library", "author" => "A. Reader", "book_type" => "ebook", "content_kind" => "book",
      "format_label" => "Ebook", "availability" => "available", "action" => "read",
      "cover" => { "url" => nil, "style" => helper_cover_style(@ebook) }, "reading_status" => "unread", "progress" => nil,
      "progress_label" => "Start reading", "reader_url" => consumer_publication_path(@ebook) }, library_item(@ebook))
    audiobook = library_item(@audiobook)
    assert_equal [ "listen", "audiobook", "Audiobook", "Start listening", "/read/#{@audiobook.id}" ],
      audiobook.values_at("action", "book_type", "format_label", "progress_label", "reader_url")
    assert_not_includes response.body, "content_url"
    assert_not_includes response.body, @root
  end

  def helper_cover_style(book)
    ApplicationController.helpers.consumer_cover_style(book)
  end

  test "a remote cover is passed through only when it is a plain https address" do
    @ebook.update!(cover_url: "https://covers.example.test/quiet.jpg")
    @audiobook.update!(cover_url: "http://covers.example.test/insecure.jpg")
    assert_equal "https://covers.example.test/quiet.jpg", library_item(@ebook).dig("cover", "url")
    assert_nil library_item(@audiobook).dig("cover", "url")
    @ebook.update!(cover_url: "https://user:secret@covers.example.test/quiet.jpg")
    assert_nil library_item(@ebook).dig("cover", "url")
  end

  test "filters and sorting use the shared catalogue rules" do
    listen_to_audiobook
    preview_get web_preview_api_library_path(type: "audiobook")
    assert_equal [ @audiobook.id.to_s ], response.parsed_body.fetch("items").map { |item| item.fetch("id") }
    preview_get web_preview_api_library_path(status: "in_progress")
    assert_equal [ @audiobook.id.to_s ], response.parsed_body.fetch("items").map { |item| item.fetch("id") }
    preview_get web_preview_api_library_path(status: "unread")
    assert_equal [ @ebook.id.to_s ], response.parsed_body.fetch("items").map { |item| item.fetch("id") }
    preview_get web_preview_api_library_path(q: "reader")
    assert_equal [ @ebook.id.to_s ], response.parsed_body.fetch("items").map { |item| item.fetch("id") }
    preview_get web_preview_api_library_path(sort: "title")
    assert_equal [ @audiobook.id.to_s, @ebook.id.to_s ], response.parsed_body.fetch("items").map { |item| item.fetch("id") }
    preview_get web_preview_api_library_path(q: "no such story")
    assert_equal [], response.parsed_body.fetch("items")
  end

  test "bad filters are refused without data" do
    [ { type: "film" }, { status: "done" }, { sort: "random" }, { cursor: "garbage" }, { q: "x" * 201 }, { "q" => [ "a" ] }, { "type" => [ "ebook" ] } ].each do |query|
      preview_get web_preview_api_library_path(query)
      assert_response :bad_request, query.inspect
      assert_equal "invalid_request", response.parsed_body.fetch("error")
      assert_not response.parsed_body.key?("items")
    end
  end

  test "load more follows the cursor without gaps or repeats for every sort" do
    35.times { |index| Book.create!(title: "Shelf book #{format('%02d', index)}", author: "A. Shelver", book_type: :ebook, file_path: @epub_path) }
    expected = Book.acquired.where(book_type: %w[ebook audiobook]).pluck(:id).map(&:to_s)
    { "recent" => ->(ids) { ids.sort_by { |id| -id.to_i } }, "title" => nil }.each do |sort, ordering|
      ids = []
      cursor = nil
      pages = 0
      loop do
        preview_get web_preview_api_library_path(sort: sort, limit: "12", cursor: cursor)
        assert_response :success
        page = response.parsed_body
        assert_operator page.fetch("items").size, :<=, 12
        ids.concat(page.fetch("items").map { |item| item.fetch("id") })
        pages += 1
        cursor = page.fetch("next_cursor")
        break unless cursor
      end
      assert_equal expected.sort, ids.sort, sort
      assert_equal ids.uniq, ids
      assert_equal ordering.call(ids), ids if ordering
      assert_equal 4, pages
    end
    preview_get web_preview_api_library_path
    assert_equal 30, response.parsed_body.fetch("items").size
    assert response.parsed_body.fetch("next_cursor")
  end

  test "a cursor belongs to its filters and account" do
    10.times { |index| Book.create!(title: "Cursor book #{index}", author: "A. Cursor", book_type: :ebook, file_path: @epub_path) }
    preview_get web_preview_api_library_path(limit: "3")
    cursor = response.parsed_body.fetch("next_cursor")
    preview_get web_preview_api_library_path(limit: "3", cursor: cursor, type: "ebook")
    assert_response :bad_request
    sign_out
    sign_in_as(users(:two))
    preview_get web_preview_api_library_path(limit: "3", cursor: cursor), user: users(:two)
    assert_response :bad_request
  end

  test "continue lists the places this account saved and nobody else's" do
    preview_get web_preview_api_continue_path
    assert_equal [], response.parsed_body.fetch("items")
    listen_to_audiobook
    preview_get web_preview_api_continue_path
    assert_response :success
    items = response.parsed_body.fetch("items")
    assert_equal [ @audiobook.id.to_s ], items.map { |item| item.fetch("id") }
    progress = items.sole.fetch("progress")
    saved = users(:one).consumer_progresses.find_by!(book: @audiobook)
    assert_equal({ "asset_id" => consumer_asset(@audiobook).id, "position_seconds" => 17.5, "fraction" => nil, "page" => nil, "version" => 1,
      "observed_at" => saved.observed_at&.utc&.iso8601(3), "updated_at" => saved.updated_at.utc.iso8601(3) }, progress)
    assert_equal "Resume at 0:17", items.sole.fetch("progress_label")
    assert_equal "in_progress", items.sole.fetch("reading_status")
    sign_out
    sign_in_as(users(:two))
    preview_get web_preview_api_continue_path, user: users(:two)
    assert_equal [], response.parsed_body.fetch("items")
    preview_get web_preview_api_library_path, user: users(:two)
    assert_nil response.parsed_body.fetch("items").find { |item| item.fetch("id") == @audiobook.id.to_s }.fetch("progress")
  end

  test "continue honours the type filter" do
    listen_to_audiobook
    preview_get web_preview_api_continue_path(type: "ebook")
    assert_equal [], response.parsed_body.fetch("items")
    preview_get web_preview_api_continue_path(type: "audiobook")
    assert_equal [ @audiobook.id.to_s ], response.parsed_body.fetch("items").map { |item| item.fetch("id") }
  end

  test "details carry plain text, exact asset identity and the files, and opening them writes nothing" do
    @ebook.update!(description: "<p>First <b>line</b> &amp; more</p><script>alert(1)</script><p>Second\nline</p>")
    assert_no_difference [ "ConsumerProgress.count", "ConsumerReadingState.count", "APIToken.count" ] do
      preview_get "#{web_preview_api_library_path}/#{@ebook.id}"
    end
    assert_response :success
    publication = response.parsed_body.fetch("publication")
    assert_equal users(:one).id.to_s, response.parsed_body.fetch("account")
    assert_equal "First line & more\n\nSecond\nline", publication.fetch("description")
    asset = Consumer::LibraryAssets.new(@ebook, formats: Consumer::ReaderFormats::SUPPORTED).list.sole
    assert_equal [ { "id" => asset.id, "filename" => "A Book.epub", "format" => "epub", "media_type" => "application/epub+zip",
      "size_bytes" => File.size(@epub_path), "position" => 0, "page_count" => nil } ], publication.fetch("files")
    assert_nil publication.fetch("book_page")
    assert_equal web_preview_library_download_path(@ebook), publication.fetch("download_url")
    assert_equal library_item(@ebook), publication.except("description", "files", "book_page", "download_url")
  end

  test "the Audible source lists only books linked to an active purchased Audible audiobook" do
    connection = OwnedLibraryConnection.create!(url: "https://libation.test", allow_private_network: false, bridge_token: "token", enabled: true)
    connection.owned_library_items.create!(external_id: "B0LINKED", title: "A Listening Life", media_type: "audiobook", ownership_type: "purchased", active: true, book: @audiobook)
    connection.owned_library_items.create!(external_id: "B0EBOOK", title: "The Quiet Library", media_type: "ebook", ownership_type: "purchased", active: true, book: @ebook)
    preview_get web_preview_api_library_path(source: "audible")
    assert_response :success
    assert_equal [ @audiobook.id.to_s ], response.parsed_body.fetch("items").map { |item| item.fetch("id") }

    connection.owned_library_items.find_by!(external_id: "B0LINKED").update!(active: false)
    preview_get web_preview_api_library_path(source: "audible")
    assert_equal [], response.parsed_body.fetch("items")

    preview_get web_preview_api_library_path(source: "kindle")
    assert_response :bad_request
    assert_equal({ "error" => "invalid_request", "message" => "Unknown library source" }, response.parsed_body)
  end

  test "an old Library search bookmark finds non-ASCII titles and authors in any letter case" do
    emile = Book.create!(title: "Émile, ou De l'éducation", author: "Jean-Jacques Rousseau", book_type: :ebook, file_path: @epub_path)
    decomposed = Book.create!(title: "Notes", author: "A\u0301lvaro Øberg".unicode_normalize(:nfd), book_type: :ebook, file_path: @epub_path)
    odyssey = Book.create!(title: "ΟΔΥΣΣΕΥΣ", author: "Ὅμηρος", book_type: :ebook, file_path: @epub_path)
    street = Book.create!(title: "Die Straße", author: "Ann Petry", book_type: :ebook, file_path: @epub_path)

    get library_index_path(q: "émile")
    assert_redirected_to web_preview_library_path(q: "émile")
    { "émile" => [ emile ], "ÉMILE" => [ emile ], "ÁLVARO" => [ decomposed ], "øberg" => [ decomposed ], "οδυσσευς" => [ odyssey ], "Οδυσσεύς" => [], "STRASSE" => [ street ], "100%" => [] }.each do |query, books|
      preview_get web_preview_api_library_path(q: query)
      assert_response :success
      assert_equal books.map { |book| book.id.to_s }, response.parsed_body.fetch("items").map { |item| item.fetch("id") }, query
    end
  end

  test "the Audible source keeps an acquired audiobook matched to an admin's purchase by ASIN and ISBN" do
    connection = OwnedLibraryConnection.create!(url: "https://libation.test", allow_private_network: false, bridge_token: "token", enabled: true)
    @audiobook.update!(isbn: "9781234567897")
    LibraryItem.create!(library_platform: SettingsService.active_library_platform, library_id: "library-1", audiobookshelf_id: "item-1", asin: "B-0123 45678!", isbn: "978-1-2345-6789-7")
    connection.owned_library_items.create!(external_id: "B012345678", title: "Audible metadata title", media_type: "audiobook", ownership_type: "purchased", active: true)

    sign_in_as(users(:two))
    preview_get web_preview_api_library_path(source: "audible"), user: users(:two)
    assert_response :success
    assert_equal [ @audiobook.id.to_s ], response.parsed_body.fetch("items").map { |item| item.fetch("id") }

    Book.create!(title: "Same ISBN", author: "Another", isbn: "978-1234567897", book_type: :audiobook, file_path: @audio_path)
    preview_get web_preview_api_library_path(source: "audible"), user: users(:two)
    assert_equal [], response.parsed_body.fetch("items"), "an identifier shared by two books matches neither"
  end

  test "the Audible identifier match follows the classic rules for other accounts and disabled connections" do
    connection = OwnedLibraryConnection.create!(url: "https://libation.test", allow_private_network: false, bridge_token: "token", enabled: true)
    @audiobook.update!(isbn: "9781234567897")
    LibraryItem.create!(library_platform: SettingsService.active_library_platform, library_id: "library-1", audiobookshelf_id: "item-1", asin: "B012345678", isbn: "9781234567897")
    connection.owned_library_items.create!(external_id: "B012345678", title: "Audible metadata title", media_type: "audiobook", ownership_type: "purchased", active: true)

    preview_get web_preview_api_library_path(source: "audible")
    assert_equal [], response.parsed_body.fetch("items"), "only an admin's Library applies the identifier match"

    connection.update!(enabled: false)
    sign_in_as(users(:two))
    preview_get web_preview_api_library_path(source: "audible"), user: users(:two)
    assert_equal [], response.parsed_body.fetch("items")
  end

  test "the unified download serves the book's file and returns a failure to the unified details page" do
    get web_preview_library_download_path(@ebook)
    assert_response :success
    assert_equal File.binread(@epub_path), response.body.b
    assert_equal "private, no-store", response.headers["Cache-Control"]

    File.delete(@epub_path)
    get web_preview_library_download_path(@ebook)
    assert_redirected_to web_preview_publication_path(@ebook, download: "failed")
    follow_redirect!
    assert_response :success
    assert_select "script#shelfarr-boot"
    assert_select "input[name='delete_files']", count: 0
  end

  test "the unified download refuses unknown books, accounts outside the preview and signed-out visitors" do
    unacquired = Book.create!(title: "Wanted only", author: "Nobody", book_type: :ebook)
    get web_preview_library_download_path(unacquired)
    assert_response :not_found
    get web_preview_library_download_path(id: 999_999_999)
    assert_response :not_found

    ENV[WebPreview::Access::VARIABLE] = users(:two).id.to_s
    get web_preview_library_download_path(@ebook)
    assert_response :not_found

    ENV[WebPreview::Access::VARIABLE] = users(:one).id.to_s
    sign_out
    get web_preview_library_download_path(@ebook)
    assert_redirected_to new_session_path
  end

  test "a cursor from the unfiltered library is refused once the Audible source is chosen" do
    preview_get web_preview_api_library_path(limit: "1")
    cursor = response.parsed_body.fetch("next_cursor")
    assert cursor
    preview_get web_preview_api_library_path(limit: "1", cursor: cursor)
    assert_response :success
    preview_get web_preview_api_library_path(limit: "1", cursor: cursor, source: "audible")
    assert_response :bad_request
  end

  test "a book that is gone, unacquired or not a number is not found" do
    unacquired = Book.create!(title: "Wanted only", author: "Nobody", book_type: :ebook)
    [ unacquired.id, 0, 999_999_999, "abc" ].each do |id|
      preview_get "#{web_preview_api_library_path}/#{id}"
      assert_response :not_found, id.to_s
      assert_equal({ "error" => "not_found" }, response.parsed_body)
    end
    @ebook.destroy!
    preview_get "#{web_preview_api_library_path}/#{@ebook.id}"
    assert_response :not_found
  end

  test "a book whose files disappeared is shown as unavailable" do
    File.delete(@epub_path)
    item = library_item(@ebook)
    assert_equal [ "unavailable", "Files unavailable" ], item.values_at("availability", "progress_label")
    preview_get "#{web_preview_api_library_path}/#{@ebook.id}"
    assert_equal [], response.parsed_body.dig("publication", "files")
  end

  test "reading status uses the shared semantics, keeps the saved place and returns the details" do
    listen_to_audiobook
    saved = users(:one).consumer_progresses.find_by!(book: @audiobook).attributes
    with_forgery_protection do
      token = csrf_token
      put "#{web_preview_api_library_path}/#{@audiobook.id}/reading_status", params: { status: "finished" }, headers: account_headers(users(:one)).merge("X-CSRF-Token" => token), as: :json
    end
    assert_response :success
    publication = response.parsed_body.fetch("publication")
    assert_equal [ "finished", "Finished" ], publication.values_at("reading_status", "progress_label")
    assert_equal 17.5, publication.dig("progress", "position_seconds")
    assert_equal "finished", users(:one).consumer_reading_states.find_by!(book: @audiobook).status
    assert_equal saved, users(:one).consumer_progresses.find_by!(book: @audiobook).attributes
    assert_equal "unread", ConsumerReadingState.statuses.key(0)
    assert_equal 0, users(:two).consumer_reading_states.count
  end

  test "reading status refuses bad values and a missing or wrong CSRF token without writing" do
    with_forgery_protection do
      token = csrf_token
      headers = account_headers(users(:one)).merge("X-CSRF-Token" => token)
      [ "", "done", nil ].each do |status|
        put "#{web_preview_api_library_path}/#{@ebook.id}/reading_status", params: { status: status }, headers: headers, as: :json
        assert_response :unprocessable_entity
        assert_equal "invalid_reading_status", response.parsed_body.fetch("error")
      end
      put "#{web_preview_api_library_path}/#{@ebook.id}/reading_status", params: { status: [ "finished" ] }, headers: headers, as: :json
      assert_response :unprocessable_entity
      [ account_headers(users(:one)), account_headers(users(:one)).merge("X-CSRF-Token" => "forged") ].each do |without|
        put "#{web_preview_api_library_path}/#{@ebook.id}/reading_status", params: { status: "finished" }, headers: without, as: :json
        assert_response :unprocessable_entity
        assert_equal({ "error" => "invalid_csrf" }, response.parsed_body)
      end
    end
    assert_equal 0, ConsumerReadingState.count
  end

  test "reading status on a missing book is not found" do
    with_forgery_protection do
      token = csrf_token
      put "#{web_preview_api_library_path}/999999/reading_status", params: { status: "finished" }, headers: account_headers(users(:one)).merge("X-CSRF-Token" => token), as: :json
    end
    assert_response :not_found
    assert_equal 0, ConsumerReadingState.count
  end

  test "the session names the account, the server, the classic pages and the account's unread notifications, and reveals admin only to admins" do
    Notification.create!(user: users(:one), title: "Ready", message: "Your book arrived", notification_type: "request_completed")
    preview_get web_preview_api_session_path
    assert_response :success
    assert_equal({ "account" => { "id" => users(:one).id.to_s, "name" => "User One" },
      "server" => { "name" => "www.example.com", "version" => Consumer::ServerInfo.server_version },
      "links" => { "legacy_library" => "/read", "discover" => "/search", "requests" => "/requests", "account" => "/profile" },
      "notifications" => { "url" => "/notifications", "unread" => users(:one).notifications.unread.count },
      "capabilities" => { "administrator" => false, "can_upload" => false, "single_sign_on" => false, "hardcover_personal_access" => false, "hardcover_browse" => true } }, response.parsed_body)
    assert_operator users(:one).notifications.unread.count, :>, 0
    sign_out
    sign_in_as(users(:two))
    preview_get web_preview_api_session_path, user: users(:two)
    assert_equal({ "url" => "/admin" }, response.parsed_body.fetch("admin"))
    assert_equal({ "administrator" => true, "can_upload" => true }, response.parsed_body.fetch("capabilities").slice("administrator", "can_upload"))
    assert_equal users(:two).id.to_s, response.parsed_body.dig("account", "id")
  end
end
