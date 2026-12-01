# frozen_string_literal: true

require "test_helper"
require_relative "../../test_helpers/web_preview_test_helper"

class WebPreview::FollowingTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include WebPreviewTestHelper

  PUBLIC_LIST = { "id" => 77, "name" => "Space Opera", "slug" => "space-opera", "books_count" => 2, "likes_count" => 3,
    "privacy_setting_id" => 1, "public" => true, "user_id" => 31, "user" => { "username" => "curator" } }.freeze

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
  end

  def read(path, user: @member)
    preview_get path, user: user
    response.parsed_body
  end

  def write(path, method: :post, user: @member, **body)
    public_send(method, path, params: body, headers: account_headers(user), as: :json)
    response.parsed_body
  end

  test "without a connection the page lists only the member's own follows and no Hardcover shelves" do
    mine = create_hardcover_subscription(@member, kind: "list", target_id: 77, title: "Space Opera")
    create_hardcover_item(mine, book_id: 1, state: "pending")
    create_hardcover_item(mine, book_id: 2, state: "failed")
    create_hardcover_subscription(@other, kind: "list", target_id: 88, title: "Not yours")

    body = read(web_preview_api_following_path)

    assert_response :success
    assert_equal({ "state" => "none", "username" => nil }, body["connection"])
    assert_equal true, body["catalogue"]
    assert_nil body["yours"]
    assert_equal [ [ mine.id.to_s, "Space Opera", "list", "active" ] ], body["subscriptions"].map { |summary| summary.values_at("id", "title", "kind", "status") }
    assert_equal({ "pending" => 1, "upcoming" => 0, "queued" => 0, "requested" => 0, "failed" => 1 }, body["subscriptions"].sole["counts"])
    assert_not_requested :post, HardcoverClient::BASE_URL
  end

  test "with a connection the page offers Want to Read and the member's own Hardcover lists" do
    create_hardcover_connection(@member, hardcover_user_id: 4242, username: "reader")
    shelf = create_hardcover_subscription(@member, kind: "want_to_read", status: "draft")
    stub_hardcover_graphql("ShelfarrUserLists" => { "lists" => [ PUBLIC_LIST, PUBLIC_LIST.merge("id" => 78, "name" => "Hidden", "public" => false, "privacy_setting_id" => 3) ] })

    body = with_hardcover_memory_cache { read(web_preview_api_following_path) }

    assert_equal({ "state" => "active", "username" => "reader" }, body["connection"])
    assert_equal({ "id" => shelf.id.to_s, "status" => "draft" }, body.dig("yours", "want_to_read", "following"))
    assert_equal [ [ "77", true ], [ "78", false ] ], body.dig("yours", "lists").map { |list| list.values_at("id", "public") }
    assert_nil body.dig("yours", "problem")
  end

  test "a list that Hardcover cannot give is reported without failing the page" do
    create_hardcover_connection(@member)
    stub_request(:post, HardcoverClient::BASE_URL).to_return(status: 500, body: "{}")

    body = with_hardcover_memory_cache { read(web_preview_api_following_path) }

    assert_response :success
    assert_equal [ [], "unavailable" ], body["yours"].values_at("lists", "problem")
  end

  test "following a public list starts a preview that requests nothing" do
    stub_hardcover_graphql("ShelfarrPublicList" => { "lists" => [ PUBLIC_LIST ] })

    body = nil
    assert_no_difference(-> { Request.count }) do
      assert_enqueued_with(job: HardcoverSubscriptionSyncJob) { body = write(web_preview_api_following_path, kind: "list", target_id: "77") }
    end

    assert_response :created
    subscription = @member.hardcover_subscriptions.sole
    assert_equal [ subscription.id.to_s, "draft", "Space Opera", "curator", false ], [ *body["subscription"].values_at("id", "status", "title", "owner"), body["existing"] ]

    subscription.update!(status: "active")
    again = write(web_preview_api_following_path, kind: "list", target_id: "77")
    assert_response :ok
    assert_equal [ true, "active" ], [ again["existing"], again.dig("subscription", "status") ]
  end

  test "Want to Read needs the member's own connection and a malformed follow is refused" do
    write(web_preview_api_following_path, kind: "want_to_read")
    assert_response :conflict
    assert_equal "hardcover_connection_required", response.parsed_body["error"]

    write(web_preview_api_following_path, kind: "shelf")
    assert_response :unprocessable_entity
    write(web_preview_api_following_path, kind: "list", target_id: 77)
    assert_response :unprocessable_entity
    write(web_preview_api_following_path, kind: "list", target_id: "abc")
    assert_response :not_found

    assert_equal 0, @member.hardcover_subscriptions.count
    assert_not_requested :post, HardcoverClient::BASE_URL
  end

  test "a follow is shown by filter with its books, their formats and the actions they allow" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77, title: "Space Opera")
    create_hardcover_item(subscription, book_id: 1, state: "pending", title: "New one", position: 1)
    create_hardcover_item(subscription, book_id: 2, state: "failed", title: "Broken", position: 2, last_error: "No copy found", next_attempt_at: 1.hour.from_now)
    create_hardcover_item(subscription, book_id: 3, state: "ignored", title: "Dismissed", position: 3)
    Book.create!(title: "New one", hardcover_id: "1", book_type: :ebook, file_path: "/ebooks/new.epub")

    body = read(web_preview_api_following_item_path(subscription))

    assert_equal "new", body["filter"], "new books are shown first"
    assert_equal({ "all" => 3, "new" => 1, "upcoming" => 0, "requested" => 0, "attention" => 1, "not_requested" => 1 }, body["counts"])
    assert_equal [ "New one" ], body["items"].map { |item| item["title"] }
    item = body["items"].sole
    assert_equal [ "pending", true, [ "ignore" ] ], item.values_at("state", "selectable", "actions")
    assert_equal({ "source" => "hardcover", "id" => "1" }, item["book"].except("metadata"))
    assert_equal "in_library", item["formats"].find { |format| format["book_type"] == "ebook" }["state"]

    all = read(web_preview_api_following_item_path(subscription, filter: "all"))
    assert_equal [ "New one", "Broken", "Dismissed" ], all["items"].map { |entry| entry["title"] }
    broken = all["items"].second
    assert_equal [ "No copy found", true, [ "retry", "ignore" ] ], broken.values_at("problem", "retrying", "actions")
    assert_equal [ "restore" ], all["items"].third["actions"]
  end

  test "another member's follow cannot be seen or changed" do
    theirs = create_hardcover_subscription(@other, kind: "list", target_id: 88, status: "draft")
    item = create_hardcover_item(theirs, book_id: 1)

    read(web_preview_api_following_item_path(theirs))
    assert_response :not_found
    [ web_preview_api_following_confirm_path(theirs), web_preview_api_following_pause_path(theirs), web_preview_api_following_stop_path(theirs),
      web_preview_api_following_book_path(theirs, item_id: item.id) ].each do |path|
      write(path, book_types: [ "ebook" ], automatic: false, item_ids: [], change: "ignore")
      assert_response :not_found
    end
    assert theirs.reload.draft?
    assert_equal "known", item.reload.state
  end

  test "confirming a preview records the baseline and queues only the chosen released books" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77, status: "draft", title: "Space Opera")
    chosen = create_hardcover_item(subscription, book_id: 1, title: "Chosen")
    left = create_hardcover_item(subscription, book_id: 2, title: "Left")
    soon = create_hardcover_item(subscription, book_id: 3, title: "Soon", state: "upcoming", release_date: 1.month.from_now.to_date)

    body = nil
    assert_enqueued_with(job: HardcoverImportJob) do
      body = write(web_preview_api_following_confirm_path(subscription), book_types: [ "ebook", "audiobook" ], automatic: true, item_ids: [ chosen.id.to_s, soon.id.to_s ],
        version: WebPreview::FollowingJson.version(subscription))
    end

    assert_response :success
    assert_equal "Following Space Opera. Queued 1 book for request. New additions will be requested automatically.", body["notice"]
    assert_equal [ "active", true ], body["subscription"].values_at("status", "automatic")
    assert_equal [ "queued", "known", "upcoming" ], [ chosen, left, soon ].map { |item| item.reload.state }
    assert soon.wanted?
    assert_equal %w[ebook audiobook], chosen.book_types

    write(web_preview_api_following_confirm_path(subscription), book_types: [ "ebook" ], automatic: false, item_ids: [], version: WebPreview::FollowingJson.version(subscription))
    assert_response :conflict
    assert_equal "following_changed", response.parsed_body["error"]
  end

  test "a preview shown for one Hardcover account cannot confirm the account connected since, nor request its books" do
    create_hardcover_connection(@member, hardcover_user_id: 4242)
    shelf = create_hardcover_subscription(@member, kind: "want_to_read", status: "draft")
    old_item = create_hardcover_item(shelf, book_id: 8, title: "Old account's book")
    shown = read(web_preview_api_following_item_path(shelf))
    shelf.restart_preview_for!(account_id: 5151, username: "other_reader")
    shelf.update!(snapshot_state: "ready")
    replacement = create_hardcover_item(shelf, book_id: 9, title: "Other account's book")

    write(web_preview_api_following_confirm_path(shelf), book_types: [ "ebook" ], automatic: true, item_ids: shown.dig("every_released", "item_ids"),
      version: shown.dig("subscription", "version"))

    assert_equal [ 409, "following_changed" ], [ response.status, response.parsed_body["error"] ]
    assert shelf.reload.draft?
    assert_equal "known", replacement.reload.state
    assert_not HardcoverSubscriptionItem.exists?(old_item.id)
    write(web_preview_api_following_confirm_path(shelf), book_types: [ "ebook" ], automatic: false, item_ids: [])
    assert_response :unprocessable_entity

    shelf.update!(status: "active")
    write(web_preview_api_following_request_path(shelf), book_types: [ "ebook" ], item_ids: shown.dig("every_released", "item_ids"))
    assert_equal [ 422, "invalid_request" ], [ response.status, response.parsed_body["error"] ]
    assert_equal "known", replacement.reload.state
  end

  test "a preview Hardcover refreshed after the page was shown is not confirmed" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77, status: "draft")
    shown_item = create_hardcover_item(subscription, book_id: 1)
    shown = read(web_preview_api_following_item_path(subscription))
    subscription.update!(snapshot_completed_at: 1.minute.from_now)
    added = create_hardcover_item(subscription, book_id: 2, title: "Added after the page was shown")

    write(web_preview_api_following_confirm_path(subscription), book_types: [ "ebook" ], automatic: false, item_ids: shown.dig("every_released", "item_ids"),
      version: shown.dig("subscription", "version"))

    assert_equal [ 409, "following_changed" ], [ response.status, response.parsed_body["error"] ]
    assert subscription.reload.draft?
    assert_equal [ "known", "known" ], [ shown_item, added ].map { |item| item.reload.state }
  end

  test "every released book requests exactly the books the page listed, even after a check saved more and then failed" do
    configure_hardcover_instance_token
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77)
    shown_item = create_hardcover_item(subscription, book_id: 1, state: "pending")
    shown = read(web_preview_api_following_item_path(subscription))
    calls = 0
    stub_hardcover_graphql("ShelfarrPublicListBooksSince" => ->(variables) do
      calls += 1
      next [ 503, { "errors" => [ { "message" => "Service temporarily unavailable" } ] } ] if calls > 1

      rows = (100..(99 + variables["limit"])).map { |id| hardcover_list_book_row(hardcover_book(id: id), id: id, date_added: 1.minute.ago.iso8601) }
      { "list_books" => rows }
    end)
    HardcoverSubscriptionSyncJob.perform_now(subscription.id, mode: "manual")
    saved = subscription.items.where.not(id: shown_item.id)
    assert_operator saved.count, :>, 0, "the first page was saved before the check failed"
    assert subscription.reload.last_error.present?

    body = write(web_preview_api_following_request_path(subscription), book_types: [ "ebook" ], item_ids: shown.dig("every_released", "item_ids"))

    assert_equal [ shown_item.id.to_s ], shown.dig("every_released", "item_ids")
    assert_equal "Queued 1 book for request.", body["notice"]
    assert_equal [ shown_item.id ], subscription.items.where(state: "queued").pluck(:id)
    assert_equal [ "pending" ], saved.distinct.pluck(:state)
  end

  test "a submission never grows: select_all is ignored, an empty set queues nothing, and a retry queues nothing new" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77, status: "draft")
    first = create_hardcover_item(subscription, book_id: 1)
    other = create_hardcover_item(subscription, book_id: 2)
    version = read(web_preview_api_following_item_path(subscription)).dig("subscription", "version")

    body = write(web_preview_api_following_confirm_path(subscription), book_types: [ "ebook" ], automatic: false, item_ids: [], select_all: true, version: version)
    assert_equal "Following Subscription list. New additions will be listed here for you to review.", body["notice"]
    assert_equal [ "known", "known" ], [ first, other ].map { |item| item.reload.state }

    write(web_preview_api_following_request_path(subscription), book_types: [ "ebook" ], item_ids: [], select_all: true)
    assert_equal [ 422, "invalid_request" ], [ response.status, response.parsed_body["error"] ]
    write(web_preview_api_following_request_path(subscription), book_types: [ "ebook" ], item_ids: [ first.id.to_s ])
    assert_equal "Queued 1 book for request.", response.parsed_body["notice"]
    write(web_preview_api_following_request_path(subscription), book_types: [ "ebook" ], item_ids: [ first.id.to_s ])
    assert_equal "Nothing to request.", response.parsed_body["notice"]
    assert_equal [ "queued", "known" ], [ first, other ].map { |item| item.reload.state }
  end

  test "every released book drops captured books dismissed or postponed since, while ticked books keep the classic rules" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77)
    kept = create_hardcover_item(subscription, book_id: 1, state: "pending")
    dismissed = create_hardcover_item(subscription, book_id: 2, state: "pending")
    postponed = create_hardcover_item(subscription, book_id: 3, state: "known")
    captured = read(web_preview_api_following_item_path(subscription)).dig("every_released", "item_ids")
    assert_equal [ kept, dismissed, postponed ].map { |item| item.id.to_s }, captured
    write(web_preview_api_following_book_path(subscription, item_id: dismissed.id), change: "ignore")
    postponed.update!(state: "upcoming", release_date: 1.month.from_now.to_date)

    body = write(web_preview_api_following_request_path(subscription), book_types: [ "ebook" ], item_ids: captured, released_only: true)

    assert_equal "Queued 1 book for request.", body["notice"]
    assert_equal [ [ "queued", true ], [ "ignored", false ], [ "upcoming", false ] ], [ kept, dismissed, postponed ].map { |item| item.reload.slice(:state, :wanted).values }

    write(web_preview_api_following_request_path(subscription), book_types: [ "ebook" ], item_ids: [ postponed.id.to_s ])
    assert_equal [ "upcoming", true ], postponed.reload.slice(:state, :wanted).values, "a book the reader ticked is still marked to request on release"
    write(web_preview_api_following_request_path(subscription), book_types: [ "ebook" ], item_ids: captured, released_only: "yes")
    assert_response :unprocessable_entity
  end

  test "a preview confirmed with every released book leaves out a book dismissed after it was captured" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77, status: "draft")
    kept = create_hardcover_item(subscription, book_id: 1)
    dismissed = create_hardcover_item(subscription, book_id: 2)
    shown = read(web_preview_api_following_item_path(subscription))
    write(web_preview_api_following_book_path(subscription, item_id: dismissed.id), change: "ignore")

    write(web_preview_api_following_confirm_path(subscription), book_types: [ "ebook" ], automatic: false, item_ids: shown.dig("every_released", "item_ids"), released_only: true,
      version: shown.dig("subscription", "version"))

    assert_response :success
    assert_equal [ "queued", "ignored" ], [ kept, dismissed ].map { |item| item.reload.state }
  end

  test "every released book is bounded at 1,000 explicit ids across pages, and a larger submission is refused" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77)
    now = Time.current
    HardcoverSubscriptionItem.insert_all((1..1_005).map { |id| { hardcover_subscription_id: subscription.id, hardcover_book_id: id, title: "Book #{id}", state: "known",
      first_seen_at: now, entry_added_at: now, created_at: now, updated_at: now } })
    create_hardcover_item(subscription, book_id: 5_000, state: "upcoming", release_date: 1.month.from_now.to_date)
    create_hardcover_item(subscription, book_id: 5_001, state: "ignored")

    body = read(web_preview_api_following_item_path(subscription, filter: "all", page: "3"))

    eligible = body["every_released"]
    assert_equal [ 1_000, 1_000, true ], [ eligible["item_ids"].size, eligible["limit"], eligible["capped"] ]
    assert_equal subscription.items.where(state: "known").order(:id).limit(1_000).pluck(:id).map(&:to_s), eligible["item_ids"]
    assert_equal [ 3, 21, 1_007 ], body.values_at("page", "pages", "total")
    assert_equal 48, body["items"].size

    write(web_preview_api_following_request_path(subscription), book_types: [ "ebook" ], item_ids: [ *eligible["item_ids"], "999999" ])
    assert_response :unprocessable_entity
    assert_equal 0, subscription.items.where(state: "queued").count

    from_page_three = body["items"].first(3).map { |item| item["id"] }
    write(web_preview_api_following_request_path(subscription), book_types: [ "ebook" ], item_ids: from_page_three)
    assert_equal from_page_three.sort, subscription.items.where(state: "queued").pluck(:id).map(&:to_s).sort
  end

  test "a preview whose account was disconnected after the page was shown is not confirmed" do
    connection = create_hardcover_connection(@member, hardcover_user_id: 4242)
    shelf = create_hardcover_subscription(@member, kind: "want_to_read", status: "draft")
    item = create_hardcover_item(shelf, book_id: 9)
    shown = read(web_preview_api_following_item_path(shelf)).dig("subscription", "version")
    Hardcover::ConnectionManager.disconnect!(connection)

    write(web_preview_api_following_confirm_path(shelf), book_types: [ "ebook" ], automatic: true, item_ids: [ item.id.to_s ], version: shown)

    assert_response :conflict
    assert_not shelf.reload.active?
    assert_equal "known", item.reload.state
  end

  test "a failed check is reported without the provider's own words" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77)
    subscription.update!(last_error: "GraphQL error: synthetic-private-marker field users.email")

    body = read(web_preview_api_following_item_path(subscription))
    overview = read(web_preview_api_following_path)

    assert_equal WebPreview::FollowingJson::CHECK_FAILED, body.dig("subscription", "problem")
    assert_equal WebPreview::FollowingJson::CHECK_FAILED, overview["subscriptions"].sole["problem"]
    assert_not_includes response.body, "synthetic-private-marker"
  end

  test "a page that is not a number is read as the first page" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77)

    get web_preview_api_following_item_path(subscription), params: { page: [ "2" ], filter: { "x" => "y" } }, headers: account_headers(@member)

    assert_response :success
    assert_equal [ 1, "all" ], response.parsed_body.values_at("page", "filter")
  end

  test "a preview that is still loading, or a submission without formats, is not confirmed" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77, status: "draft")
    subscription.update!(snapshot_state: "loading")

    write(web_preview_api_following_confirm_path(subscription), book_types: [ "ebook" ], automatic: false, item_ids: [], version: WebPreview::FollowingJson.version(subscription))
    assert_equal [ 409, "following_not_ready" ], [ response.status, response.parsed_body["error"] ]

    subscription.update!(snapshot_state: "ready")
    write(web_preview_api_following_confirm_path(subscription), book_types: [], automatic: false, item_ids: [], version: WebPreview::FollowingJson.version(subscription))
    assert_equal [ 422, "invalid_request" ], [ response.status, response.parsed_body["error"] ]
    write(web_preview_api_following_confirm_path(subscription), book_types: [ "paperback" ], automatic: false, item_ids: [], version: WebPreview::FollowingJson.version(subscription))
    assert_response :unprocessable_entity
    write(web_preview_api_following_confirm_path(subscription), book_types: [ "ebook" ], automatic: "yes", item_ids: [], version: WebPreview::FollowingJson.version(subscription))
    assert_response :unprocessable_entity
    assert subscription.reload.draft?
  end

  test "saving settings turns off automatic requests and returns waiting books to New" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77, automatic: true)
    waiting = create_hardcover_item(subscription, book_id: 1, state: "queued", wanted: false, book_types: [ "ebook" ])

    body = write(web_preview_api_following_settings_path(subscription), method: :put, book_types: [ "audiobook" ], automatic: false)

    assert_equal "Settings saved. 1 book waiting for an automatic request moved to New for you to review.", body["notice"]
    assert_equal [ false, [ "audiobook" ] ], body["subscription"].values_at("automatic", "book_types")
    assert_equal "pending", waiting.reload.state

    draft = create_hardcover_subscription(@member, kind: "author", target_id: 9, status: "draft")
    write(web_preview_api_following_settings_path(draft), method: :put, book_types: [ "ebook" ], automatic: false)
    assert_response :conflict
  end

  test "requesting selected books, or every released one the page listed, queues them once" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77)
    first = create_hardcover_item(subscription, book_id: 1, state: "pending")
    second = create_hardcover_item(subscription, book_id: 2, state: "known")
    done = create_hardcover_item(subscription, book_id: 3, state: "requested")

    body = write(web_preview_api_following_request_path(subscription), book_types: [ "ebook" ], item_ids: [ first.id.to_s, done.id.to_s ])
    assert_equal "Queued 1 book for request.", body["notice"]
    assert_equal [ "queued", "known", "requested" ], [ first, second, done ].map { |item| item.reload.state }

    listed = read(web_preview_api_following_item_path(subscription)).dig("every_released", "item_ids")
    assert_equal [ second.id.to_s ], listed
    body = write(web_preview_api_following_request_path(subscription), book_types: [ "ebook" ], item_ids: listed)
    assert_equal "Queued 1 book for request.", body["notice"]
    assert_equal "queued", second.reload.state

    write(web_preview_api_following_request_path(subscription), book_types: [ "ebook" ], item_ids: [])
    assert_response :unprocessable_entity
  end

  test "checking, pausing, resuming and stopping a follow follow the classic rules" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77)
    subscription.update!(last_synced_at: 1.minute.ago)
    Request.create!(user: @member, book: Book.create!(title: "Kept", hardcover_id: "5", book_type: :ebook))

    assert_equal [ "recent", "Checked recently. Try again in a few minutes." ], write(web_preview_api_following_check_path(subscription)).values_at("outcome", "notice")
    subscription.update!(last_synced_at: 1.hour.ago)
    assert_enqueued_with(job: HardcoverSubscriptionSyncJob) { write(web_preview_api_following_check_path(subscription)) }
    assert_equal "checking", response.parsed_body["outcome"]

    assert_equal "paused", write(web_preview_api_following_pause_path(subscription)).dig("subscription", "status")
    assert_equal "paused", write(web_preview_api_following_check_path(subscription))["outcome"]
    assert_equal "active", write(web_preview_api_following_resume_path(subscription)).dig("subscription", "status")

    body = assert_no_difference(-> { Request.count }) { write(web_preview_api_following_stop_path(subscription)) }
    assert_equal "Stopped following Subscription list. Existing requests were kept.", body["notice"]
    assert_not HardcoverSubscription.exists?(subscription.id)
    read(web_preview_api_following_item_path(subscription))
    assert_response :not_found
  end

  test "a shelf of another Hardcover account, or with no connection, is not resumed" do
    shelf = create_hardcover_subscription(@member, kind: "want_to_read", status: "paused", account_id: 4242)

    write(web_preview_api_following_resume_path(shelf))
    assert_equal [ 409, "hardcover_connection_required" ], [ response.status, response.parsed_body["error"] ]

    create_hardcover_connection(@member, hardcover_user_id: 9999)
    write(web_preview_api_following_resume_path(shelf))
    assert_equal [ 409, "hardcover_other_account" ], [ response.status, response.parsed_body["error"] ]
    assert shelf.reload.paused?
  end

  test "a book can be dismissed, restored and retried, and nothing else" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77)
    item = create_hardcover_item(subscription, book_id: 1, state: "pending")
    failed = create_hardcover_item(subscription, book_id: 2, state: "failed", attempts: 5)

    write(web_preview_api_following_book_path(subscription, item_id: item.id), change: "ignore")
    assert_equal "ignored", item.reload.state
    write(web_preview_api_following_book_path(subscription, item_id: item.id), change: "restore")
    assert_equal "pending", item.reload.state
    assert_enqueued_with(job: HardcoverImportJob) { write(web_preview_api_following_book_path(subscription, item_id: failed.id), change: "retry") }
    assert_equal [ "queued", 0 ], [ failed.reload.state, failed.attempts ]

    write(web_preview_api_following_book_path(subscription, item_id: item.id), change: "delete")
    assert_response :unprocessable_entity
    other = create_hardcover_subscription(@member, kind: "author", target_id: 3)
    write(web_preview_api_following_book_path(other, item_id: item.id), change: "ignore")
    assert_response :not_found
  end

  test "switched off, Following refuses and changes nothing" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77)
    SettingsService.set(:hardcover_enabled, false)

    read(web_preview_api_following_path)
    assert_equal [ 409, "hardcover_off" ], [ response.status, response.parsed_body["error"] ]
    write(web_preview_api_following_pause_path(subscription))
    assert_response :conflict
    assert subscription.reload.active?
  end

  test "a write without the page's form token is refused" do
    subscription = create_hardcover_subscription(@member, kind: "list", target_id: 77)

    with_forgery_protection do
      write(web_preview_api_following_pause_path(subscription))
    end

    assert_equal [ 422, "invalid_csrf" ], [ response.status, response.parsed_body["error"] ]
    assert subscription.reload.active?
  end

  test "every Find browse and Following address opens the warm shell, including from old bookmarks" do
    [ web_preview_find_lists_path, web_preview_find_list_path(77), web_preview_find_authors_path, web_preview_find_author_path(501),
      web_preview_following_path, web_preview_following_item_path(1) ].each do |path|
      get path
      assert_response :success, path
      assert_equal "private, no-store", response.headers["Cache-Control"]
      assert_select "script#shelfarr-boot"
    end

    get hardcover_subscriptions_path
    assert_redirected_to web_preview_following_path
    get discover_lists_path(q: "history")
    assert_redirected_to web_preview_find_lists_path(q: "history")

    with_preview_users(@other) do
      stub_hardcover_graphql("ShelfarrPopularLists" => { "lists" => [] })
      get hardcover_subscriptions_path
      assert_response :success
      get discover_lists_path
      assert_response :success
    end
  end
end
