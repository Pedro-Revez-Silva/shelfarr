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

      get search_details_path(work_id: "comic_vine:4000-77", title: "Test Comic", modal: "1")
      assert_response :redirect
      assert_equal web_preview_book_path(source: "comic_vine", source_id: "4000-77"), URI.parse(response.location).path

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

  test "old upload detail bookmarks open the selected upload in TypeScript" do
    upload = Upload.create!(user: users(:one), original_filename: "example.epub", file_path: "/tmp/example.epub")
    with_preview_users(users(:one), users(:two)) do
      sign_in_as users(:one)
      assert_handoff upload_path(upload), web_preview_uploads_path(upload: upload.id)
      get upload_path(upload.id + 100)
      assert_response :not_found

      sign_in_as users(:two)
      assert_handoff admin_upload_path(upload), web_preview_uploads_path(upload: upload.id)
    end
  end

  test "the all-accounts rollout still separates the member and admin surfaces" do
    with_env(WebPreview::Access::VARIABLE => "all") do
      book = Book.create!(title: "A stored book", book_type: :ebook, file_path: "/books/stored.epub")
      [ users(:one), users(:two) ].each do |user|
        sign_in_as user
        assert_handoff root_path, web_preview_library_path
        assert_handoff library_path(book), web_preview_publication_path(book)
        assert_handoff library_index_path(source: "audible", page: "2"), web_preview_library_path(source: "audible")
        preview_get web_preview_api_session_path, user: user
        assert_response :success
        assert_equal user.id.to_s, response.parsed_body.dig("account", "id")
        assert_equal user.admin?, response.parsed_body.key?("admin")
      end
    end
  end

  test "the all-accounts rollout opens old user-edit bookmarks in People" do
    admin = users(:two)
    removed = users(:one)
    removed.soft_delete!
    with_env(WebPreview::Access::VARIABLE => "all") do
      sign_in_as admin
      assert_handoff edit_admin_user_path(admin), web_preview_server_person_path(admin)
      assert_handoff edit_admin_user_path(removed), web_preview_server_category_path(category: "people", anchor: "users")
    end
  end

  test "a first installation in the all-accounts rollout opens TypeScript setup" do
    User.find_each(&:destroy!)
    with_env(WebPreview::Access::VARIABLE => "all") do
      get new_session_path
      assert_redirected_to sign_up_path
      follow_redirect!
      assert_select "script#shelfarr-entry-data", text: /"page":"sign_up"/

      post sign_up_path, params: { user: { name: "First Reader", username: "first_reader",
        password: "A-fixture-password-1", password_confirmation: "A-fixture-password-1" } }
      assert_redirected_to web_preview_server_setup_path
      assert User.find_by!(username: "first_reader").admin?
      follow_redirect!
      assert_select "script#shelfarr-boot"
    end
  end

  test "in the all-accounts rollout sign-in goes directly to Library and preserves requested pages" do
    with_env(WebPreview::Access::VARIABLE => "all") do
      user = users(:one)
      password = "Password123!"
      get root_path
      assert_redirected_to new_session_path
      post session_path, params: { username: user.username, password: password }
      assert_redirected_to web_preview_library_path

      sign_out
      get consumer_connect_path
      assert_redirected_to new_session_path
      post session_path, params: { username: user.username, password: password }
      assert_redirected_to consumer_connect_path
    end
  end

  test "the web app boot names the beta release only on a beta server" do
    with_env(WebPreview::Access::VARIABLE => "all") do
      sign_in_as users(:one)

      use_release_channel("beta")
      get web_preview_library_path
      assert_select "script#shelfarr-boot", text: /"beta_label":"Shelfarr 2\.0 Beta"/

      use_release_channel("stable")
      get web_preview_library_path
      assert_select "script#shelfarr-boot", text: /\A(?!.*beta_label)/m
    end
  end

  test "the backup code warning follows sign-in into the web app" do
    user = users(:one)
    user.update!(otp_required: true, otp_secret: ROTP::Base32.random)
    backup = user.generate_backup_codes!.first

    with_env(WebPreview::Access::VARIABLE => "all") do
      post session_path, params: { username: user.username, password: "Password123!" }
      assert_redirected_to verify_otp_session_path
      post submit_otp_session_path, params: { otp_code: backup }
      assert_redirected_to web_preview_library_path
      follow_redirect!
      assert_select "script#shelfarr-boot", text: /"sign_in_warning":"You used a backup code\. You have \d+ codes remaining\."/
      get web_preview_library_path
      assert_select "script#shelfarr-boot", text: /\A(?!.*sign_in_warning)/m
    end
  end

  private

  def assert_handoff(source, destination)
    get source
    assert_redirected_to destination
    assert_equal "private, no-store", response.headers["Cache-Control"]
  end
end
