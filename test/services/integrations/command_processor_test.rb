# frozen_string_literal: true

require "test_helper"

class Integrations::CommandProcessorTest < ActiveSupport::TestCase
  setup do
    @user = users(:one)
  end

  test "processes status command for a user" do
    result = Integrations::CommandProcessor.call(
      command: "/status",
      arguments: "",
      user: @user,
      origin: { created_via: "telegram" }
    )

    assert_includes result.text, "Latest Shelfarr requests"
    assert_empty result.search_results
  end

  test "processes search command with reusable search result metadata" do
    search_result = MetadataService::SearchResult.new(
      source: "openlibrary",
      source_id: "OL_COMMAND_SEARCH_123W",
      title: "Command Search Book",
      author: "Command Author",
      description: nil,
      year: 2024,
      cover_url: nil,
      has_audiobook: nil,
      has_ebook: nil,
      series_name: nil,
      series_position: nil
    )

    MetadataService.stub(:search, [ search_result ]) do
      result = Integrations::CommandProcessor.call(
        command: "/search",
        arguments: "command",
        user: @user,
        origin: { created_via: "telegram" }
      )

      assert_includes result.text, "Command Search Book"
      assert_includes result.text, "Open Library"
      assert_includes result.text, "Choose a format below."
      assert_not_includes result.text, search_result.work_id
      assert_equal [ search_result ], result.search_results
    end
  end

  test "search command explains dnb failures" do
    {
      DnbClient::ConnectionError => "Shelfarr could not reach the metadata service.",
      DnbClient::RateLimitError => "Search failed. Try again later."
    }.each do |error, message|
      MetadataService.stub(:search, ->(*, **) { raise error, "dnb failed" }) do
        result = Integrations::CommandProcessor.call(
          command: "/search",
          arguments: "tintenherz",
          user: @user,
          origin: { created_via: "telegram" }
        )

        assert_equal message, result.text
      end
    end
  end

  test "processes cached telegram request selection with source work ids" do
    book = Book.create!(
      title: "Existing Google Book",
      book_type: :ebook,
      google_books_id: "gb-existing"
    )
    Request.create!(book: book, user: @user, status: :pending)

    result = Integrations::CommandProcessor.call(
      command: "/request",
      arguments: "ebook",
      user: @user,
      origin: { created_via: "telegram", external_source: "telegram" },
      request_selection: {
        work_id: "openlibrary:OL_TELEGRAM_SELECTION_W",
        source_work_ids: [ "openlibrary:OL_TELEGRAM_SELECTION_W", "google_books:gb-existing" ],
        metadata_attrs: { title: "Existing Google Book", author: "Author" }
      }
    )

    assert_includes result.text, "already has an active request"
  end

  test "processes cached graphic selections as Comics & Manga requests" do
    assert_difference [ "Book.count", "Request.count" ], 1 do
      MetadataService.stub(:book_details, nil) do
        result = Integrations::CommandProcessor.call(
          command: "/request",
          arguments: "comicbook",
          user: @user,
          origin: { created_via: "telegram", external_source: "telegram" },
          request_selection: {
            work_id: "comic_vine:4000-telegram-graphic",
            source_work_ids: [ "comic_vine:4000-telegram-graphic" ],
            metadata_attrs: { title: "Telegram Graphic", content_kind: "graphic" }
          }
        )

        assert_includes result.text, "Request created"
      end
    end

    assert_equal "comicbook", Request.last.book.book_type
    assert_equal "graphic", Request.last.book.content_kind
  end

  test "processes request command through shared request creation" do
    details = MetadataService::SearchResult.new(
      source: "openlibrary",
      source_id: "OL_COMMAND_REQUEST_123W",
      title: "Command Request Book",
      author: "Command Author",
      description: nil,
      year: 2024,
      cover_url: nil,
      has_audiobook: nil,
      has_ebook: nil,
      series_name: nil,
      series_position: nil
    )

    MetadataService.stub(:book_details, details) do
      assert_difference "Request.count", 1 do
        result = Integrations::CommandProcessor.call(
          command: "/request",
          arguments: "openlibrary:OL_COMMAND_REQUEST_123W ebook",
          user: @user,
          origin: { created_via: "telegram", external_source: "telegram" }
        )

        assert_includes result.text, "Request created"
      end
    end
  end

  test "returns help text for start command" do
    result = Integrations::CommandProcessor.call(
      command: "/start",
      arguments: "",
      user: @user,
      origin: {}
    )

    assert_includes result.text, "/search"
    assert_empty result.search_results
  end

  test "whoami reports the configured request owner" do
    result = Integrations::CommandProcessor.call(
      command: "/whoami",
      arguments: "",
      user: @user,
      origin: { external_source: "telegram", external_chat_id: "-100123" }
    )

    assert_equal "Telegram requests are owned by userone.", result.text
  end

  test "returns usage for blank search and invalid request" do
    search = Integrations::CommandProcessor.call(command: "/search", arguments: "", user: @user, origin: {})
    request = Integrations::CommandProcessor.call(command: "/request", arguments: "work pdf", user: @user, origin: {})

    assert_includes search.text, "Usage: /search"
    assert_includes request.text, "Usage: /request"
  end

  test "returns friendly messages for empty search and metadata failures" do
    MetadataService.stub(:search, []) do
      result = Integrations::CommandProcessor.call(command: "/search", arguments: "missing", user: @user, origin: {})
      assert_includes result.text, "No results found"
    end

    MetadataService.stub(:search, ->(*) { raise MetadataService::Error, "bad" }) do
      result = Integrations::CommandProcessor.call(command: "/search", arguments: "bad", user: @user, origin: {})
      assert_equal "Search failed. Try again later.", result.text
    end
  end

  test "status reports no requests for user without requests" do
    user = User.create!(
      name: "No Requests",
      username: "no_requests",
      password: "Password123!",
      password_confirmation: "Password123!"
    )

    result = Integrations::CommandProcessor.call(command: "/status", arguments: "", user: user, origin: {})

    assert_equal "No requests found.", result.text
  end

  test "status scopes Telegram requests to the source chat" do
    request = requests(:pending_request)
    request.update!(created_via: "telegram", external_source: "telegram", external_chat_id: "-100123")
    requests(:failed_request).update!(created_via: "telegram", external_source: "telegram", external_chat_id: "-100999")

    result = Integrations::CommandProcessor.call(
      command: "/status",
      arguments: "",
      user: @user,
      origin: { external_source: "telegram", external_chat_id: "-100123" }
    )

    assert_includes result.text, request.book.display_name
    assert_not_includes result.text, requests(:failed_request).book.display_name
  end

  test "unknown command returns help hint" do
    result = Integrations::CommandProcessor.call(command: "/bogus", arguments: "", user: @user, origin: {})

    assert_equal "Unknown command. Use /help for available commands.", result.text
  end
end
