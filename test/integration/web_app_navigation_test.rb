require "test_helper"
require_relative "../test_helpers/web_preview_test_helper"

class WebAppNavigationTest < ActionDispatch::IntegrationTest
  include WebPreviewTestHelper

  test "an enabled reader enters through Library and keeps their search and request filters" do
    with_preview_users(users(:one)) do
      sign_in_as users(:one)

      assert_handoff root_path, web_preview_library_path
      assert_handoff library_index_path(q: "A & B", type: "ebook"), web_preview_library_path(q: "A & B", type: "ebook")
      assert_handoff search_path(q: "A & B", content_kind: "manga"), web_preview_find_path(q: "A & B", kind: "graphic")
      assert_handoff search_results_path(q: "Library"), web_preview_find_path(q: "Library")
      filters = { attention: "true", status: "failed", q: "book", page: "2" }
      assert_handoff requests_path(filters), web_preview_requests_path(filters)
      assert_handoff request_path(requests(:failed_request)), web_preview_request_path(requests(:failed_request))
      assert_handoff uploads_path, web_preview_uploads_path
      assert_handoff profile_path, web_preview_account_path
      assert_handoff password_profile_path, web_preview_account_section_path(section: "security")

      follow_redirect!
      assert_response :success
      assert_select "script#shelfarr-boot"
    end
  end

  test "opening an existing search bookmark preserves its comic classification and stays on the book page" do
    with_preview_users(users(:one)) do
      sign_in_as users(:one)

      get search_details_path(work_id: "comic_vine:4000-77", title: "Test Comic", content_kind: "manga")
      assert_response :redirect
      location = URI.parse(response.location)
      assert_equal web_preview_book_path(source: "comic_vine", source_id: "4000-77"), location.path
      assert_equal "graphic", Rack::Utils.parse_query(location.query)["content_kind"]

      follow_redirect!
      assert_response :success
      assert_select "script#shelfarr-boot"

      get new_request_path(work_id: "comic_vine:4000-77", title: "Test Comic", content_kind: "graphic")
      assert_response :redirect
      location = URI.parse(response.location)
      assert_equal web_preview_book_path(source: "comic_vine", source_id: "4000-77"), location.path
      assert_equal "graphic", Rack::Utils.parse_query(location.query)["content_kind"]
    end
  end

  test "an enabled administrator reaches the right server section from old bookmarks" do
    with_preview_users(users(:two)) do
      sign_in_as users(:two)

      assert_handoff admin_root_path, web_preview_server_path
      assert_handoff admin_settings_path, web_preview_admin_settings_path
      assert_handoff admin_download_clients_path, web_preview_server_category_path(category: "downloads", anchor: "download_clients")
      assert_handoff new_admin_download_client_path, web_preview_server_category_path(category: "downloads", anchor: "new-download-client")
      assert_handoff admin_download_routing_rules_path, web_preview_server_category_path(category: "downloads", anchor: "routing_rules")
      assert_handoff admin_uploads_path, web_preview_server_category_path(category: "library", anchor: "uploads")
    end
  end

  test "the handoffs preserve permission checks and existing URLs for other users" do
    with_preview_users(users(:one)) do
      get requests_path
      assert_redirected_to new_session_path
      sign_in_as users(:two)
      get requests_path
      assert_response :success
      assert_select "script#shelfarr-boot", count: 0

      sign_out
      sign_in_as users(:one)
      get admin_settings_path
      assert_redirected_to root_path
      follow_redirect!
      assert_response :success
      assert_includes response.body, "You must be an admin to access this area."
      assert_select "script#shelfarr-boot", count: 0
    end
  end

  private

  def assert_handoff(source, destination)
    get source
    assert_redirected_to destination
    assert_equal "private, no-store", response.headers["Cache-Control"]
  end
end
