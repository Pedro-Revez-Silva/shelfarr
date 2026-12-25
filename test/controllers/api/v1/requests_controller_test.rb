# frozen_string_literal: true

require "test_helper"
require_relative "../../../test_helpers/dnb_test_helper"

class API::V1::RequestsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include DnbTestHelper

  setup do
    SettingsService.set(:api_token, "apitoken")
    @user = users(:one)
    clear_enqueued_jobs
  end

  test "creates a request for an existing Shelfarr user" do
    assert_difference [ "Book.count", "Request.count" ], 1 do
      post api_v1_requests_path,
        headers: {
          "Authorization" => "Bearer apitoken",
          "HTTP_REFERER" => "https://attacker.example/phishing"
        },
        params: {
          username: @user.username,
          work_id: "openlibrary:OL_API_REQUEST_123W",
          book_type: "ebook",
          title: "API Request Book",
          author: "API Author"
        }
    end

    assert_response :created
    body = JSON.parse(response.body)
    assert_equal @user.username, body.dig("requests", 0, "user", "username")
    assert_equal "API Request Book", body.dig("requests", 0, "book", "title")
    assert_equal "api", body.dig("requests", 0, "request", "created_via")
    assert_equal "api", body.dig("requests", 0, "request", "external_source")
  end

  test "does not contact DNB for a request while it is disabled" do
    VCR.turned_off do
      request = stub_dnb(dnb_fixture("print_book"))

      post api_v1_requests_path,
        headers: { "Authorization" => "Bearer apitoken" },
        params: {
          username: @user.username,
          work_id: "dnb:958577617",
          book_type: "ebook",
          title: "Supplied Title",
          author: "Supplied Author"
        }

      assert_not_requested request
    end

    assert_response :created
    book = Book.find_by!(dnb_id: "958577617")
    assert_equal "Supplied Title", book.title
    assert_nil book.publisher
  end

  test "fills a requested book from DNB when it is the selected source" do
    SettingsService.set(:metadata_source, "dnb")

    VCR.turned_off do
      stub_dnb(dnb_fixture("print_book"), query: { "query" => "idn=958577617" })

      post api_v1_requests_path,
        headers: { "Authorization" => "Bearer apitoken" },
        params: { username: @user.username, work_id: "dnb:958577617", book_type: "ebook" }
    end

    assert_response :created
    book = Book.find_by!(dnb_id: "958577617")
    assert_equal "Harry Potter und der Stein der Weisen", book.title
    assert_equal "J. K. Rowling", book.author
    assert_equal "Carlsen", book.publisher
  end

  test "normalizes legacy graphic content kinds from API requests" do
    assert_difference [ "Book.count", "Request.count" ], 1 do
      post api_v1_requests_path,
        headers: { "Authorization" => "Bearer apitoken" },
        params: {
          username: @user.username,
          work_id: "comic_vine:4000-api-legacy-comic",
          book_type: "comicbook",
          content_kind: "comic",
          title: "API Legacy Comic"
        }
    end

    assert_response :created
    assert_equal "graphic", JSON.parse(response.body).dig("requests", 0, "book", "content_kind")
  end

  test "rejects incompatible formats from API requests" do
    assert_no_difference [ "Book.count", "Request.count" ] do
      post api_v1_requests_path,
        headers: { "Authorization" => "Bearer apitoken" },
        params: {
          username: @user.username,
          work_id: "comic_vine:4000-api-invalid-format",
          book_type: "ebook",
          content_kind: "manga",
          title: "API Invalid Graphic Format"
        }
    end

    assert_response :unprocessable_entity
    assert_equal [ "Ebook cannot be requested for Comics & Manga content" ], JSON.parse(response.body)["errors"]
  end

  test "rejects book formats for Comic Vine requests that omit content kind" do
    assert_no_difference [ "Book.count", "Request.count" ] do
      post api_v1_requests_path,
        headers: { "Authorization" => "Bearer apitoken" },
        params: {
          username: @user.username,
          work_id: "comic_vine:4000-api-source-policy",
          book_type: "audiobook",
          title: "API Source Policy"
        }
    end

    assert_response :unprocessable_entity
    assert_equal [ "Audiobook cannot be requested for Comics & Manga content" ], JSON.parse(response.body)["errors"]
  end

  test "queues collection requests for background expansion" do
    ComicVineClient.stub(:configured?, true) do
      assert_no_difference [ "Book.count", "Request.count" ] do
        assert_enqueued_with(job: CollectionRequestExpansionJob) do
          post api_v1_requests_path,
            headers: { "Authorization" => "Bearer apitoken" },
            params: {
              username: @user.username,
              work_id: "comic_vine:4050-99",
              book_type: "comicbook",
              title: "Saga",
              content_kind: "comic",
              request_scope: "collection",
              collection_source: "comic_vine",
              collection_id: "4050-99",
              collection_title: "Saga"
            }
        end
      end
    end

    assert_response :accepted
    body = JSON.parse(response.body)
    assert body["queued"]
    assert_empty body["requests"]
    assert_empty body["errors"]
  end

  test "creates request with all candidate source work ids" do
    assert_difference [ "Book.count", "Request.count" ], 1 do
      post api_v1_requests_path,
        headers: { "Authorization" => "Bearer apitoken" },
        params: {
          username: @user.username,
          work_id: "openlibrary:OL_API_MULTI_SOURCE_W",
          source_work_ids: [ "openlibrary:OL_API_MULTI_SOURCE_W", "google_books:gb-api-source" ],
          book_type: "ebook",
          title: "API Multi Source Book"
        }
    end

    assert_response :created
    book = Request.last.book
    assert_equal "OL_API_MULTI_SOURCE_W", book.open_library_work_id
    assert_equal "gb-api-source", book.google_books_id
  end

  test "blocks API request when alternate candidate source has active request" do
    book = Book.create!(title: "Existing Google API Book", book_type: :ebook, google_books_id: "gb-api-existing")
    Request.create!(book: book, user: @user, status: :pending)

    post api_v1_requests_path,
      headers: { "Authorization" => "Bearer apitoken" },
      params: {
        username: @user.username,
        work_id: "openlibrary:OL_API_NEW_SOURCE_W",
        source_work_ids: [ "google_books:gb-api-existing" ],
        book_type: "ebook",
        title: "Existing Google API Book"
      }

    assert_response :unprocessable_entity
    assert_includes JSON.parse(response.body)["errors"].join, "already has an active request"
  end

  test "creates a request for the scoped token user when no user is supplied" do
    _token, raw = APIToken.issue!(
      name: "Requester",
      user: @user,
      scopes: %w[requests:write]
    )

    assert_difference [ "Book.count", "Request.count" ], 1 do
      post api_v1_requests_path,
        headers: { "Authorization" => "Bearer #{raw}" },
        params: {
          work_id: "openlibrary:OL_SCOPED_API_REQUEST_123W",
          book_type: "ebook",
          title: "Scoped API Request Book"
        }
    end

    assert_response :created
    assert_equal @user, Request.last.user
  end

  test "scoped user token cannot create requests for another user" do
    _token, raw = APIToken.issue!(
      name: "Requester",
      user: @user,
      scopes: %w[requests:write]
    )

    post api_v1_requests_path,
      headers: { "Authorization" => "Bearer #{raw}" },
      params: {
        username: users(:two).username,
        work_id: "openlibrary:OL_FORBIDDEN_API_REQUEST_123W",
        book_type: "ebook",
        title: "Forbidden API Request Book"
      }

    assert_response :not_found
  end

  test "lists requests visible to scoped token user" do
    _token, raw = APIToken.issue!(
      name: "Reader",
      user: @user,
      scopes: %w[requests:read]
    )

    get api_v1_requests_path,
      headers: { "Authorization" => "Bearer #{raw}" }

    assert_response :success
    body = JSON.parse(response.body)
    assert body["requests"].all? { |request| request.dig("user", "username") == @user.username }
  end

  test "show includes collection request metadata" do
    book = Book.create!(title: "Saga #1", book_type: :comicbook, content_kind: :graphic, comic_vine_id: "4000-101")
    request = Request.create!(
      book: book,
      user: @user,
      status: :pending,
      request_scope: "collection",
      collection_source: "comic_vine",
      collection_id: "4050-99",
      collection_title: "Saga"
    )

    get api_v1_request_path(request),
      headers: { "Authorization" => "Bearer apitoken" }

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal "collection", body.dig("request", "request_scope")
    assert_equal "comic_vine", body.dig("request", "collection_source")
    assert_equal "4050-99", body.dig("request", "collection_id")
    assert_equal "Saga", body.dig("request", "collection_title")
  end

  test "requires request write scope to create" do
    _token, raw = APIToken.issue!(
      name: "Reader",
      user: @user,
      scopes: %w[requests:read]
    )

    post api_v1_requests_path,
      headers: { "Authorization" => "Bearer #{raw}" },
      params: {
        work_id: "openlibrary:OL_SCOPE_DENIED_123W",
        book_type: "ebook",
        title: "Denied API Request Book"
      }

    assert_response :forbidden
  end

  test "rejects request creation without a registered user" do
    post api_v1_requests_path,
      headers: { "Authorization" => "Bearer apitoken" },
      params: {
        username: "missing",
        work_id: "openlibrary:OL_API_MISSING_USER_123W",
        book_type: "ebook",
        title: "Missing User Book"
      }

    assert_response :not_found
  end

  test "returns validation errors from shared request creation layer" do
    post api_v1_requests_path,
      headers: { "Authorization" => "Bearer apitoken" },
      params: {
        username: @user.username,
        work_id: "openlibrary:OL_EBOOK_1",
        book_type: "ebook",
        title: "The Pending Ebook"
      }

    assert_response :unprocessable_entity
    body = JSON.parse(response.body)
    assert_includes body["errors"].join, "already has an active request"
  end

  test "shows a request for legacy admin token" do
    request = requests(:pending_request)

    get api_v1_request_path(request),
      headers: { "Authorization" => "Bearer apitoken" }

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal request.id, body["id"]
    assert_equal request.book.title, body.dig("book", "title")
  end

  test "filters listed requests by status and created_via with limit" do
    requests(:pending_request).update!(created_via: "api")
    requests(:failed_request).update!(created_via: "telegram")

    get api_v1_requests_path(status: "pending", created_via: "api", limit: 1),
      headers: { "Authorization" => "Bearer apitoken" }

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal 1, body["requests"].size
    assert_equal "pending", body.dig("requests", 0, "status")
    assert_equal "api", body.dig("requests", 0, "request", "created_via")
  end

  test "serializes and filters the additive awaiting purchase status" do
    book = Book.create!(
      title: "API Store Offer",
      book_type: :ebook,
      open_library_work_id: "OL_API_AWAITING_PURCHASE"
    )
    request = Request.create!(
      book: book,
      user: @user,
      status: :awaiting_purchase,
      created_via: "api"
    )

    get api_v1_requests_path(status: "awaiting_purchase", limit: 100),
      headers: { "Authorization" => "Bearer apitoken" }

    assert_response :success
    body = JSON.parse(response.body)
    assert_includes body["requests"].pluck("id"), request.id
    assert body["requests"].all? { |payload| payload["status"] == "awaiting_purchase" }
    payload = body["requests"].find { |candidate| candidate["id"] == request.id }
    assert_equal "awaiting_purchase", payload.dig("request", "status")

    get api_v1_request_path(request),
      headers: { "Authorization" => "Bearer apitoken" }

    assert_response :success
    payload = JSON.parse(response.body)
    assert_equal "awaiting_purchase", payload["status"]
    assert_equal "awaiting_purchase", payload.dig("request", "status")
  end

  test "legacy admin token can create request by user id with multiple book types" do
    assert_difference "Request.count", 2 do
      post api_v1_requests_path,
        headers: { "Authorization" => "Bearer apitoken" },
        params: {
          user_id: @user.id,
          work_id: "openlibrary:OL_MULTI_API_REQUEST_123W",
          book_types: %w[ebook audiobook],
          title: "Multi API Request"
        }
    end

    assert_response :created
  end

  test "cancels a cancellable request" do
    request = requests(:pending_request)

    delete api_v1_request_path(request),
      headers: {
        "Authorization" => "Bearer apitoken",
        "HTTP_REFERER" => "http://[malformed"
      }

    assert_response :success
    assert_equal "failed", request.reload.status
  end

  test "rejects cancellation while a request upload is pending" do
    request = requests(:pending_request)
    upload = Upload.create!(
      user: @user,
      request: request,
      original_filename: "api-pending.epub",
      file_path: "/tmp/api-pending.epub",
      status: :pending
    )

    delete api_v1_request_path(request),
      headers: { "Authorization" => "Bearer apitoken" }

    assert_response :unprocessable_entity
    assert_match(/upload.*in progress/i, JSON.parse(response.body).fetch("errors").join)
    assert request.reload.pending?
    assert upload.reload.pending?
  end

  test "rejects cancel for completed request" do
    request = Request.create!(book: books(:audiobook_acquired), user: @user, status: :completed)

    delete api_v1_request_path(request),
      headers: { "Authorization" => "Bearer apitoken" }

    assert_response :unprocessable_entity
    assert_includes JSON.parse(response.body)["errors"].join, "Cannot cancel"
  end

  test "retries retryable request" do
    request = requests(:not_found_waiting)

    post retry_api_v1_request_path(request),
      headers: {
        "Authorization" => "Bearer apitoken",
        "HTTP_REFERER" => "https://attacker.example/phishing"
      }

    assert_response :success
    assert_equal "pending", request.reload.status
  end

  test "rejects retry for completed request" do
    request = Request.create!(book: books(:audiobook_acquired), user: @user, status: :completed)

    post retry_api_v1_request_path(request),
      headers: { "Authorization" => "Bearer apitoken" }

    assert_response :unprocessable_entity
    assert_includes JSON.parse(response.body)["errors"].join, "cannot be retried"
  end

  test "lists search results with blocklist fields for scoped reader" do
    _token, raw = APIToken.issue!(
      name: "Reader",
      user: @user,
      scopes: %w[requests:read]
    )
    blocklisted = search_results(:blocklisted_result)

    get search_results_api_v1_request_path(requests(:pending_request)),
      headers: { "Authorization" => "Bearer #{raw}" }

    assert_response :success
    body = JSON.parse(response.body)
    payload = body["search_results"].find { |result| result["id"] == blocklisted.id }
    assert payload
    assert_equal true, payload["blocklisted"]
    assert_equal "Previous download failed", payload["blocklist_reason"]
    assert payload.key?("downloadable")
  end

  test "lists normalized DRM-free store offers separately from acquisition results" do
    SettingsService.set(:ebooks_com_enabled, true)
    SettingsService.set(:ebooks_com_country_code, "PT")
    _token, raw = APIToken.issue!(
      name: "Reader",
      user: @user,
      scopes: %w[requests:read]
    )
    request = requests(:pending_request)
    offer = request.store_offers.create!(
      provider: "ebooks_com",
      external_id: "347175270",
      title: "The Pending Ebook",
      author: "Another Author",
      isbns: [ "9781480484160" ],
      language: "en",
      formats: [ "epub" ],
      market: "PT",
      drm_free: true,
      drm_type: "Watermarked",
      price_amount: BigDecimal("7.41"),
      price_currency: "EUR",
      localized_price: "7,41 €",
      storefront_url: "https://www.ebooks.com/en-pt/book/347175270/the-pending-ebook/another-author/",
      quoted_at: Time.current
    )

    get search_results_api_v1_request_path(request),
      headers: { "Authorization" => "Bearer #{raw}" }

    assert_response :success
    payload = JSON.parse(response.body)["store_offers"].sole
    assert_equal offer.id, payload["id"]
    assert_equal "eBooks.com", payload["provider_name"]
    assert_equal [ "epub" ], payload["formats"]
    assert_equal "PT", payload["market"]
    assert_equal true, payload["drm_free"]
    assert_equal "Watermarked", payload["drm_type"]
    assert_equal "7.41", payload.dig("price", "amount")
    assert_equal "EUR", payload.dig("price", "currency")
    assert_equal offer.storefront_url, payload["storefront_url"]
  end

  test "search results API hides persisted offers from a disabled store" do
    _token, raw = APIToken.issue!(
      name: "Reader",
      user: @user,
      scopes: %w[requests:read]
    )
    request = requests(:pending_request)
    request.store_offers.create!(
      provider: "ebooks_com",
      external_id: "disabled-offer",
      title: "The Pending Ebook",
      market: "PT",
      drm_free: true,
      formats: [ "epub" ],
      storefront_url: "https://www.ebooks.com/en-pt/book/disabled-offer/the-pending-ebook/"
    )
    SettingsService.set(:ebooks_com_enabled, false)

    get search_results_api_v1_request_path(request),
      headers: { "Authorization" => "Bearer #{raw}" }

    assert_response :success
    assert_empty JSON.parse(response.body)["store_offers"]
  end

  test "search results endpoint requires read scope" do
    _token, raw = APIToken.issue!(
      name: "Writer",
      user: @user,
      scopes: %w[requests:write]
    )

    get search_results_api_v1_request_path(requests(:pending_request)),
      headers: { "Authorization" => "Bearer #{raw}" }

    assert_response :forbidden
  end

  test "blocklist_and_next blocklists selected release and returns new selected result" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 50)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    _token, raw = APIToken.issue!(
      name: "Admin",
      user: users(:two),
      scopes: %w[requests:admin]
    )
    request = requests(:pending_request)
    selected = search_results(:selected_result)
    fallback = search_results(:pending_result)
    fallback.update!(title: "Another Author - The Pending Ebook English EPUB", confidence_score: 95, detected_language: "en")

    assert_enqueued_with(job: DownloadJob) do
      post blocklist_and_next_api_v1_request_path(request),
        headers: {
          "Authorization" => "Bearer #{raw}",
          "HTTP_REFERER" => "http://[malformed"
        }
    end

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal fallback.id, body.dig("selected_result", "id")
    assert selected.reload.blocklisted?
    assert fallback.reload.selected?
  end

  test "blocklist_and_next blocklists the selected release without grabbing another when auto-select is disabled" do
    SettingsService.set(:auto_select_enabled, false)
    SettingsService.set(:auto_select_confidence_threshold, 50)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    _token, raw = APIToken.issue!(
      name: "Admin",
      user: users(:two),
      scopes: %w[requests:admin]
    )
    request = requests(:pending_request)
    selected = search_results(:selected_result)
    fallback = search_results(:pending_result)
    fallback.update!(title: "Another Author - The Pending Ebook English EPUB", confidence_score: 95, detected_language: "en")

    assert_no_enqueued_jobs only: DownloadJob do
      post blocklist_and_next_api_v1_request_path(request),
        headers: { "Authorization" => "Bearer #{raw}" }
    end

    assert_response :success
    body = JSON.parse(response.body)
    assert_nil body["selected_result"]
    assert_equal "not_found", body["status"]
    assert_equal true, body["attention_needed"]
    assert_includes body["issue_description"], "Select another release manually"
    assert selected.reload.blocklisted?
    assert_not fallback.reload.selected?
    assert_equal 0, request.downloads.count
  end

  test "blocklist_and_next returns exhausted request payload" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 50)
    _token, raw = APIToken.issue!(
      name: "Admin",
      user: users(:two),
      scopes: %w[requests:admin]
    )
    book = Book.create!(title: "API Exhausted", book_type: :ebook, open_library_work_id: "OL_API_EXHAUSTED")
    request = Request.create!(book: book, user: @user, status: :downloading, language: "en")
    request.search_results.create!(
      guid: "api-selected-only",
      title: "API Exhausted EPUB",
      status: :selected,
      confidence_score: 95,
      detected_language: "en",
      download_url: "http://example.com/api-exhausted.nzb"
    )

    post blocklist_and_next_api_v1_request_path(request),
      headers: { "Authorization" => "Bearer #{raw}" }

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal "not_found", body["status"]
    assert_equal true, body["attention_needed"]
    assert_includes body["issue_description"], "No suitable alternative"
  end

  test "grab selects a search result with requests:write and starts download" do
    _token, raw = APIToken.issue!(
      name: "Writer",
      user: @user,
      scopes: %w[requests:write]
    )
    request = requests(:pending_request)
    result = search_results(:blocklisted_result)

    assert_enqueued_with(job: DownloadJob) do
      post grab_api_v1_request_path(request),
        headers: { "Authorization" => "Bearer #{raw}" },
        params: { search_result_id: result.id }
    end

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal result.id, body.dig("selected_result", "id")
    assert_not result.reload.blocklisted?
    assert result.selected?
  end

  test "grab requires search_result_id" do
    _token, raw = APIToken.issue!(
      name: "Writer",
      user: @user,
      scopes: %w[requests:write]
    )

    post grab_api_v1_request_path(requests(:pending_request)),
      headers: { "Authorization" => "Bearer #{raw}" }

    assert_response :unprocessable_entity
    assert_includes JSON.parse(response.body)["errors"].join, "search_result_id is required"
  end

  test "grab rejects tokens that only have read scope" do
    _token, raw = APIToken.issue!(
      name: "Reader",
      user: @user,
      scopes: %w[requests:read]
    )

    post grab_api_v1_request_path(requests(:pending_request)),
      headers: { "Authorization" => "Bearer #{raw}" },
      params: { search_result_id: search_results(:pending_result).id }

    assert_response :forbidden
  end

  test "grab rejects completed and processing requests" do
    _token, raw = APIToken.issue!(
      name: "Writer",
      user: @user,
      scopes: %w[requests:write]
    )
    result = search_results(:pending_result)

    completed = requests(:pending_request)
    completed.update!(status: :completed)
    post grab_api_v1_request_path(completed),
      headers: { "Authorization" => "Bearer #{raw}" },
      params: { search_result_id: result.id }
    assert_response :unprocessable_entity
    assert_match(/completed|processing|dispatching/i, JSON.parse(response.body)["errors"].join)

    processing = Request.create!(
      book: Book.create!(title: "Processing Grab", book_type: :ebook, open_library_work_id: "OL_API_GRAB_PROC"),
      user: @user,
      status: :processing
    )
    processing_result = processing.search_results.create!(
      guid: "test-guid-grab-processing",
      title: "Processing release",
      indexer: "TestIndexer",
      magnet_url: "magnet:?xt=urn:btih:grabproc",
      size_bytes: 1_000,
      seeders: 5,
      status: :pending
    )
    post grab_api_v1_request_path(processing),
      headers: { "Authorization" => "Bearer #{raw}" },
      params: { search_result_id: processing_result.id }
    assert_response :unprocessable_entity
    assert_no_enqueued_jobs(only: DownloadJob)
  end

  test "grab does not allow writing another users request without admin scope" do
    other = users(:two)
    other_request = Request.create!(
      book: Book.create!(title: "Other Book", book_type: :ebook, open_library_work_id: "OL_API_OTHER_GRAB"),
      user: other,
      status: :pending
    )
    result = other_request.search_results.create!(
      guid: "test-guid-other-grab",
      title: "Other release",
      indexer: "TestIndexer",
      magnet_url: "magnet:?xt=urn:btih:othergrab",
      size_bytes: 1_000,
      seeders: 5,
      status: :pending
    )
    _token, raw = APIToken.issue!(
      name: "Writer",
      user: @user,
      scopes: %w[requests:write]
    )

    post grab_api_v1_request_path(other_request),
      headers: { "Authorization" => "Bearer #{raw}" },
      params: { search_result_id: result.id }

    assert_response :not_found
  end

  test "blocklist_and_next can grab a specific search result and clear its blocklist" do
    _token, raw = APIToken.issue!(
      name: "Admin",
      user: users(:two),
      scopes: %w[requests:admin]
    )
    request = requests(:pending_request)
    result = search_results(:blocklisted_result)

    assert_enqueued_with(job: DownloadJob) do
      post blocklist_and_next_api_v1_request_path(request),
        headers: { "Authorization" => "Bearer #{raw}" },
        params: { search_result_id: result.id }
    end

    assert_response :success
    body = JSON.parse(response.body)
    assert_equal result.id, body.dig("selected_result", "id")
    assert_not result.reload.blocklisted?
    assert result.selected?
  end

  test "blocklist_and_next returns 422 for no selected result" do
    _token, raw = APIToken.issue!(
      name: "Admin",
      user: users(:two),
      scopes: %w[requests:admin]
    )
    book = Book.create!(title: "API No Selection", book_type: :ebook, open_library_work_id: "OL_API_NO_SELECTION")
    request = Request.create!(book: book, user: @user, status: :searching)

    post blocklist_and_next_api_v1_request_path(request),
      headers: { "Authorization" => "Bearer #{raw}" }

    assert_response :unprocessable_entity
    assert_includes JSON.parse(response.body)["errors"].join, "No selected result"
  end

  test "blocklist_and_next with unknown search_result_id returns 404" do
    _token, raw = APIToken.issue!(
      name: "Admin",
      user: users(:two),
      scopes: %w[requests:admin]
    )
    request = requests(:pending_request)

    post blocklist_and_next_api_v1_request_path(request),
      headers: { "Authorization" => "Bearer #{raw}" },
      params: { search_result_id: 0 }

    assert_response :not_found
    assert_includes JSON.parse(response.body)["errors"].join, "Search result not found"
  end

  test "blocklist_and_next with search_result_id returns 422 for undownloadable result" do
    _token, raw = APIToken.issue!(
      name: "Admin",
      user: users(:two),
      scopes: %w[requests:admin]
    )
    request = requests(:pending_request)

    post blocklist_and_next_api_v1_request_path(request),
      headers: { "Authorization" => "Bearer #{raw}" },
      params: { search_result_id: search_results(:no_link_result).id }

    assert_response :unprocessable_entity
    assert_includes JSON.parse(response.body)["errors"].join, "not downloadable"
  end

  test "blocklist_and_next requires admin scope" do
    _token, raw = APIToken.issue!(
      name: "Reader",
      user: @user,
      scopes: %w[requests:read]
    )

    post blocklist_and_next_api_v1_request_path(requests(:pending_request)),
      headers: { "Authorization" => "Bearer #{raw}" }

    assert_response :forbidden
  end

  test "grab after cancelling a finished import reuses that request's transmission torrent" do
    SettingsService.set(:auto_select_enabled, false)
    DownloadClient.update_all(enabled: false)
    hash = "ab" * 20
    book = Book.create!(
      title: "Cancelled Transmission Retry",
      book_type: :ebook,
      open_library_work_id: "OL_CANCEL_RETRY_TORRENT"
    )
    request = Request.create!(book: book, user: @user, status: :downloading)
    result = request.search_results.create!(
      guid: "cancel-retry-same-release",
      title: "Retry Release",
      indexer: "TestIndexer",
      magnet_url: "magnet:?xt=urn:btih:#{hash}",
      size_bytes: 1_000,
      seeders: 4,
      status: :selected
    )
    client = DownloadClient.create!(
      name: "Retry Transmission",
      client_type: "transmission",
      url: "http://localhost:9091/transmission/rpc",
      username: "admin",
      password: "adminadmin",
      priority: 0,
      enabled: true
    )
    download = request.downloads.create!(
      name: result.title,
      search_result: result,
      status: :downloading,
      download_type: "torrent",
      external_id: hash,
      download_client: client,
      progress: 50
    )
    Thread.current[:transmission_sessions] = {}
    Thread.current[:transmission_protocols] = {}
    removed = []
    _token, raw = APIToken.issue!(name: "Writer", user: @user, scopes: %w[requests:write])

    VCR.turned_off do
      stub_cancelled_retry_transmission!(hash, removed: removed)

      assert_enqueued_with(job: PostProcessingJob, args: [ download.id ]) do
        DownloadMonitorJob.perform_now
      end

      assert download.reload.completed?
      assert request.reload.downloading?

      request.cancel!
      PostProcessingJob.perform_now(download.id)

      assert request.reload.failed?
      assert download.reload.completed?
      assert_equal hash, download.external_id
      assert_nil download.post_processing_job_id

      assert_enqueued_with(job: DownloadJob) do
        post grab_api_v1_request_path(request),
          headers: { "Authorization" => "Bearer #{raw}" },
          params: { search_result_id: result.id }
      end
    end

    assert_response :success
    request.reload
    retried = request.downloads.order(:id).last
    assert request.downloading?
    assert_not_equal download.id, retried.id
    assert retried.queued?
    assert_equal hash, download.reload.external_id
    # The completed row kept its hash, and grabbing put this same request back
    # into downloading. That must not make the old row own the torrent again.
    assert_nil DownloadJob.new.send(
      :other_download_with_external_id,
      hash,
      retried.id,
      download_client_id: client.id
    )

    VCR.turned_off do
      DownloadJob.perform_now(retried.id)
    end

    retried.reload
    assert retried.downloading?
    assert_equal hash, retried.external_id
    assert_equal client.id.to_s, retried.download_client_id
    assert_not result.reload.blocklisted?
    assert result.selected?
    assert request.reload.downloading?
    assert_not request.attention_needed?
    assert_equal hash, download.reload.external_id
    assert download.completed?
    assert_empty removed
  end

  private

  def stub_cancelled_retry_transmission!(hash, removed:)
    session_ready = false
    stub_request(:post, "http://localhost:9091/transmission/rpc").to_return do |request|
      body = JSON.parse(request.body)
      method = body["method"]
      if method == "session_get" && !session_ready
        session_ready = true
        {
          status: 409,
          headers: { "x-transmission-session-id" => "session-id" },
          body: { "result" => "session", "arguments" => {} }.to_json
        }
      elsif method == "session_get"
        {
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "jsonrpc" => "2.0", "result" => { "version" => "4.1.1" }, "id" => 1 }.to_json
        }
      elsif method == "torrent_get"
        {
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            "jsonrpc" => "2.0",
            "result" => {
              "torrents" => [
                {
                  "hash_string" => hash,
                  "name" => "Retry Release",
                  "percent_done" => 1.0,
                  "left_until_done" => 0,
                  "status" => 0,
                  "error" => 0,
                  "error_string" => "",
                  "total_size" => 1_000,
                  "download_dir" => "/downloads/complete"
                }
              ]
            },
            "id" => 1
          }.to_json
        }
      elsif method == "torrent_add"
        {
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            "jsonrpc" => "2.0",
            "result" => { "torrent_duplicate" => { "hash_string" => hash } },
            "id" => 1
          }.to_json
        }
      elsif method == "torrent_remove"
        removed << body["params"]
        {
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "jsonrpc" => "2.0", "result" => {}, "id" => 1 }.to_json
        }
      else
        raise "Unexpected Transmission method #{method}"
      end
    end
  end
end
