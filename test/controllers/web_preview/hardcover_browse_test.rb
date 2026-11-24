# frozen_string_literal: true

require "test_helper"
require_relative "../../test_helpers/web_preview_test_helper"

class WebPreview::HardcoverBrowseTest < ActionDispatch::IntegrationTest
  include WebPreviewTestHelper

  PRIVATE_LIST = { "id" => 77, "name" => "Owner's secret shelf", "slug" => "secret", "description" => "Only for the owner", "books_count" => 1,
    "likes_count" => 0, "privacy_setting_id" => 3, "public" => false, "user_id" => 1_001, "user" => { "username" => "owner" } }.freeze
  PUBLIC_LIST = { "id" => 88, "name" => "Everyone's picks", "slug" => "picks", "description" => "Shared", "books_count" => 2,
    "likes_count" => 5, "privacy_setting_id" => 1, "public" => true, "user_id" => 1_001, "user" => { "username" => "owner" } }.freeze

  setup do
    @previous_enabled = ENV[WebPreview::Access::VARIABLE]
    @member = users(:one)
    @other = users(:two)
    ENV[WebPreview::Access::VARIABLE] = [ @member, @other ].map { |user| user.id.to_s }.join(",")
    configure_hardcover_instance_token
    sign_in_as(@member)
  end

  teardown do
    ENV[WebPreview::Access::VARIABLE] = @previous_enabled
    HardcoverClient.send(:local_rate_limit_deadlines).clear
  end

  def browse(path, user: @member)
    preview_get path, user: user
    response.parsed_body
  end

  test "a shelf answers each book with its formats on this server, a Book page handoff and the request options" do
    owned = Book.create!(title: "Owned", hardcover_id: "101", book_type: :ebook, file_path: "/ebooks/owned.epub")
    asked = Book.create!(title: "Asked by someone", hardcover_id: "102", book_type: :ebook)
    Request.create!(user: @other, book: asked)
    stub_hardcover_graphql(
      "ShelfarrTrending" => { "books_trending" => { "ids" => [ 101, 102, 103 ], "error" => nil } },
      "ShelfarrBooksByIds" => { "books" => [ hardcover_book(id: 101, title: "Owned"), hardcover_book(id: 102, title: "Asked by someone"),
        hardcover_book(id: 103, title: "Fresh", series: "Fresh Saga", position: 1) ] }
    )

    body = handoff = nil
    with_hardcover_memory_cache do
      body = browse(web_preview_api_find_shelves_path(view: "trending", period: "week"))
      fresh = body["items"].last
      handoff = WebPreview::BookHandoff.fetch(user: @member, token: fresh["book"]["metadata"], work_id: "hardcover:103")
    end

    assert_response :success
    assert_equal "private, no-store", response.headers["Cache-Control"]
    assert_equal [ "trending", "week", 1, false ], body.values_at("view", "period", "page", "has_more")
    assert_equal [ "Owned", "Asked by someone", "Fresh" ], body["items"].map { |item| item["title"] }
    states = body["items"].map { |item| item["formats"].to_h { |format| [ format["book_type"], format["state"] ] } }
    assert_equal [ "in_library", "requested_by_someone", "requestable" ], states.map { |state| state["ebook"] }
    fresh = body["items"].last
    assert_equal({ "source" => "hardcover", "id" => "103" }, fresh["book"].except("metadata"))
    assert_match(/\A[A-Za-z0-9_-]{32}\z/, fresh["book"]["metadata"])
    assert_equal "Fresh Saga", fresh["series"]
    assert_equal [ "Fresh", "hardcover", "900" ], handoff.values_at(:title, :collection_source, :collection_id)
    assert_equal WebPreview::RequestOptions.new.representation.deep_stringify_keys, body["request_options"]
    assert_equal Hardcover::Discovery::GENRES, body["genres"]
    assert owned.persisted?
  end

  test "an unknown shelf, period or page falls back to the classic defaults" do
    stub_hardcover_graphql("ShelfarrTrending" => { "books_trending" => { "ids" => [], "error" => nil } }, "ShelfarrBooksByIds" => { "books" => [] })

    body = browse(web_preview_api_find_shelves_path(view: "everything", period: "forever", page: "999"))

    assert_equal [ "trending", "month", Hardcover::Discovery::MAX_PAGE, [] ], body.values_at("view", "period", "page", "items")
  end

  test "a genre shelf without a genre asks Hardcover nothing" do
    stub_hardcover_graphql({})

    body = browse(web_preview_api_find_shelves_path(view: "genre", genre: " \t "))

    assert_equal [ "genre", nil, [] ], body.values_at("view", "genre", "items")
    assert_empty hardcover_requests
  end

  test "lists and authors are searched by name" do
    stub_hardcover_graphql("ShelfarrSearch" => ->(variables) do
      documents = variables["queryType"] == "List" ? [ { "id" => "88", "name" => "Stale name from the index" } ] : [ { "id" => 501, "name" => "Ada Writer", "books_count" => 3, "books" => [ "First" ] } ]
      { "search" => { "results" => { "hits" => documents.map { |document| { "document" => document } } } } }
    end, "ShelfarrPublicListsByIds" => { "lists" => [ PUBLIC_LIST ] })

    lists = browse(web_preview_api_find_lists_path(q: "picks"))
    authors = browse(web_preview_api_find_authors_path(q: "ada"))

    assert_equal [ [ "88", "Everyone's picks", "owner", 2, true, "https://hardcover.app/@owner/lists/picks" ] ],
      lists["lists"].map { |list| list.values_at("id", "name", "owner", "books", "public", "hardcover_url") }
    assert_equal "picks", lists["query"]
    assert_equal [ [ "501", "Ada Writer", 3, [ "First" ] ] ], authors["authors"].map { |author| author.values_at("id", "name", "books", "top_titles") }
  end

  test "a list search shows only lists Hardcover confirms are public now, and is not shared between readers" do
    with_hardcover_memory_cache do
      unknown = { "id" => "79", "name" => "Owner's secret shelf", "description" => "Only for the owner" }
      stub_hardcover_graphql(
        "ShelfarrSearch" => { "search" => { "results" => { "hits" => [ PRIVATE_LIST, unknown, PUBLIC_LIST ].map { |document| { "document" => document } } } } },
        "ShelfarrPublicListsByIds" => ->(variables) { { "lists" => [ PUBLIC_LIST, PRIVATE_LIST.merge("id" => 79) ].select { |list| variables["ids"].include?(list["id"]) } } }
      )

      first = browse(web_preview_api_find_lists_path(q: "picks"))
      second = browse(web_preview_api_find_lists_path(q: "picks"))

      assert_equal [ "88" ], first["lists"].map { |list| list["id"] }
      assert_equal first["lists"], second["lists"]
      assert_equal [ [ 77, 79, 88 ] ], hardcover_requests.select { |request| request[:operation] == "ShelfarrPublicListsByIds" }.map { |request| request[:variables]["ids"] }.uniq
      assert_equal 4, hardcover_requests.size, "each reader's search asks Hardcover"
      assert_not_includes response.body, "secret shelf"
    end
  end

  test "a list made private after it was cached is refused to the next reader" do
    with_hardcover_memory_cache do
      visible = PUBLIC_LIST.merge("id" => 77)
      stub_hardcover_graphql(
        "ShelfarrPublicList" => ->(_variables) { { "lists" => [ visible ] } },
        "ShelfarrPublicListBooks" => { "list_books" => [ hardcover_list_book_row(hardcover_book(id: 9_001, title: "Once public book"), id: 1) ] }
      )
      assert_equal [ "Once public book" ], browse(web_preview_api_find_list_path(77))["items"].map { |item| item["title"] }

      visible = PRIVATE_LIST
      body = browse(web_preview_api_find_list_path(77))

      assert_equal [ 404, "hardcover_not_found" ], [ response.status, body["error"] ]
      assert_not_includes response.body, "Once public book"
    end
  end

  test "a book with a release date Hardcover sent malformed keeps its shelf" do
    stub_hardcover_graphql(
      "ShelfarrTrending" => { "books_trending" => { "ids" => [ 1, 2 ], "error" => nil } },
      "ShelfarrBooksByIds" => { "books" => [ hardcover_book(id: 1, title: "Good"), hardcover_book(id: 2, title: "Odd date", release_date: "unknown") ] }
    )

    body = browse(web_preview_api_find_shelves_path)

    assert_response :success
    assert_equal [ [ "Good", "2021-04-06" ], [ "Odd date", nil ] ], body["items"].map { |item| item.values_at("title", "released") }
  end

  test "an author's catalogue keeps its books when one release date is malformed" do
    stub_hardcover_graphql(
      "ShelfarrAuthor" => { "authors" => [ { "id" => 501, "name" => "Ada Writer", "slug" => "ada-writer", "books_count" => 2 } ] },
      "ShelfarrAuthorRecentContributions" => { "contributions" => [
        hardcover_contribution_row(hardcover_book(id: 1, title: "Dated"), id: 1),
        hardcover_contribution_row(hardcover_book(id: 2, title: "Odd date", release_date: "unknown"), id: 2)
      ] }
    )

    body = browse(web_preview_api_find_author_path(501))

    assert_response :success
    assert_equal [ [ "Dated", "2021-04-06" ], [ "Odd date", nil ] ], body["items"].map { |item| item.values_at("title", "released") }
  end

  test "a page that is not a number is read as the first, and the last supported page offers no next one" do
    stub_hardcover_graphql("ShelfarrPopularLists" => { "lists" => Array.new(Hardcover::Discovery::PER_PAGE) { |index| PUBLIC_LIST.merge("id" => 100 + index) } })

    get web_preview_api_find_lists_path, params: { page: { "a" => "b" } }, headers: account_headers(@member)
    assert_equal [ 200, 1, true ], [ response.status, response.parsed_body["page"], response.parsed_body["has_more"] ]

    last = browse(web_preview_api_find_lists_path(page: Hardcover::Discovery::MAX_PAGE.to_s))
    assert_equal [ Hardcover::Discovery::MAX_PAGE, false ], last.values_at("page", "has_more")
  end

  test "an author search without a name asks Hardcover nothing" do
    stub_hardcover_graphql({})

    body = browse(web_preview_api_find_authors_path(q: ""))

    assert_equal [ nil, [] ], body.values_at("query", "authors")
    assert_empty hardcover_requests
  end

  test "a public list shows its books and only the viewer's own follow" do
    other_follow = create_hardcover_subscription(@other, kind: "list", target_id: 88)
    stub_hardcover_graphql(
      "ShelfarrPublicList" => { "lists" => [ PUBLIC_LIST ] },
      "ShelfarrPublicListBooks" => { "list_books" => [ hardcover_list_book_row(hardcover_book(id: 9_002, title: "Shared book"), id: 2) ] }
    )

    body = browse(web_preview_api_find_list_path(88))

    assert_response :success
    assert_equal [ "88", "Everyone's picks" ], body["list"].values_at("id", "name")
    assert_equal [ "Shared book" ], body["items"].map { |item| item["title"] }
    assert_nil body["following"], "another member's follow is not shown"

    mine = create_hardcover_subscription(@member, kind: "list", target_id: 88, status: "draft")
    assert_equal({ "id" => mine.id.to_s, "status" => "draft" }, browse(web_preview_api_find_list_path(88))["following"])
    assert other_follow.persisted?
  end

  test "a private list is refused without anything from it in the answer" do
    stub_hardcover_graphql(
      "ShelfarrPublicList" => { "lists" => [ PRIVATE_LIST ] },
      "ShelfarrPublicListBooks" => { "list_books" => [ hardcover_list_book_row(hardcover_book(id: 9_001, title: "Secret owner book"), id: 1) ] }
    )

    body = browse(web_preview_api_find_list_path(77))

    assert_response :not_found
    assert_equal "hardcover_not_found", body["error"]
    [ "secret shelf", "Only for the owner", "Secret owner book" ].each { |secret| assert_not_includes response.body, secret }
  end

  test "an author page lists written books, says what was hidden and points a duplicate author at the real one" do
    stub_hardcover_graphql(
      "ShelfarrAuthor" => ->(variables) do
        if variables["id"] == 900
          { "authors" => [ { "id" => 900, "name" => "Dup Author", "canonical_id" => 501 } ] }
        else
          { "authors" => [ { "id" => 501, "name" => "Ada Writer", "slug" => "ada-writer", "books_count" => 3 } ] }
        end
      end,
      "ShelfarrAuthorRecentContributions" => { "contributions" => [
        hardcover_contribution_row(hardcover_book(id: 1, title: "Her Novel"), id: 1),
        hardcover_contribution_row(hardcover_book(id: 2, title: "Anthology She Edited"), id: 2, contribution: "Editor")
      ] }
    )
    follow = create_hardcover_subscription(@member, kind: "author", target_id: 501)

    moved = browse(web_preview_api_find_author_path(900))
    body = browse(web_preview_api_find_author_path(501))

    assert_equal "501", moved["moved_to"]
    assert_nil moved["author"]
    assert_equal [ "501", "Ada Writer", "https://hardcover.app/authors/ada-writer" ], body["author"].values_at("id", "name", "hardcover_url")
    assert_equal [ "Her Novel" ], body["items"].map { |item| item["title"] }
    assert_equal [ { "reason" => Hardcover::AuthorCatalog::REASONS[:role], "count" => 1 } ], body["hidden"]
    assert_equal({ "id" => follow.id.to_s, "status" => "active" }, body["following"])
  end

  test "without any Hardcover credential the answer says access is needed and Hardcover is not asked" do
    SettingsService.set(:hardcover_api_token, "")
    HardcoverClient.reset_connection!

    body = browse(web_preview_api_find_shelves_path)

    assert_response :conflict
    assert_equal "hardcover_needs_access", body["error"]
    assert_not_requested :post, HardcoverClient::BASE_URL
  end

  test "a member's own connection reads the catalogue when the server has no token" do
    SettingsService.set(:hardcover_api_token, "")
    HardcoverClient.reset_connection!
    create_hardcover_connection(@member, access_token: "member_token")
    stub_hardcover_graphql("ShelfarrTrending" => { "books_trending" => { "ids" => [], "error" => nil } }, "ShelfarrBooksByIds" => { "books" => [] })

    browse(web_preview_api_find_shelves_path)

    assert_response :success
    assert_equal [ "Bearer member_token" ], hardcover_requests.map { |request| request[:authorization] }.uniq
  end

  test "switched off, every browse answer refuses before reading Hardcover" do
    SettingsService.set(:hardcover_enabled, false)

    [ web_preview_api_find_shelves_path, web_preview_api_find_lists_path, web_preview_api_find_list_path(88), web_preview_api_find_authors_path(q: "a"),
      web_preview_api_find_author_path(501) ].each do |path|
      assert_equal "hardcover_off", browse(path)["error"], path
      assert_response :conflict
    end
    assert_not_requested :post, HardcoverClient::BASE_URL
  end

  test "Hardcover's rate limit and outages become their own answers" do
    stub_request(:post, HardcoverClient::BASE_URL).to_return(status: 429, headers: { "Retry-After" => "120" }, body: "{}")
    assert_equal "hardcover_rate_limited", browse(web_preview_api_find_lists_path)["error"]
    assert_response :too_many_requests
    assert_operator response.headers["Retry-After"].to_i, :positive?

    HardcoverClient.send(:local_rate_limit_deadlines).clear
    stub_request(:post, HardcoverClient::BASE_URL).to_return(status: 500, body: "{}")
    body = browse(web_preview_api_find_lists_path(q: "outage"))
    assert_equal "hardcover_unreachable", body["error"]
    assert_response :service_unavailable
    assert_not_includes response.body, "instance_test_token"
  end

  test "an answer for another account or a member outside the preview is refused" do
    preview_get web_preview_api_find_shelves_path, user: @other
    assert_response :unauthorized
    assert_equal "account_changed", response.parsed_body["error"]

    ENV[WebPreview::Access::VARIABLE] = @other.id.to_s
    preview_get web_preview_api_find_shelves_path
    assert_response :not_found
  end
end
