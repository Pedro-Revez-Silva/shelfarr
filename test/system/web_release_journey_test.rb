require "application_system_test_case"
require_relative "../test_helpers/consumer_test_helper"
require_relative "../test_helpers/web_preview_test_helper"

class WebReleaseJourneyTest < ApplicationSystemTestCase
  include ConsumerTestHelper
  include WebPreviewTestHelper

  setup { prepare_consumer_library }
  teardown { FileUtils.remove_entry(@root) }

  test "a reader enters Library and finds a local book through the old search bookmark" do
    with_preview_users(users(:one)) do
      sign_in_as users(:one)
      visit root_path
      assert_current_path web_preview_library_path
      assert_selector "h1", exact_text: "Library"

      visit search_path(q: @ebook.title)
      assert_current_path web_preview_find_path(q: @ebook.title), ignore_query: false
      within("section[aria-labelledby='find-library-heading']") do
        assert_link @ebook.title
      end
      assert_no_link "Classic library"
      assert_no_selector "body", text: "Library preview"
    end
  end

  test "server categories fit without horizontal scrolling and their section links work" do
    with_preview_users(users(:two)) do
      sign_in_as users(:two)
      [ 1280, 390 ].each do |width|
        page.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: width, height: 850, deviceScaleFactor: 1, mobile: false)
        visit admin_settings_path(anchor: "downloads")
        assert_current_path web_preview_server_category_path(category: "library")
        assert_equal width, page.evaluate_script("window.innerWidth")
        within "nav.settings-rail" do
          assert_selector "a[aria-current='page']", exact_text: "Library and files"
          assert_selector "a", count: 8
          assert page.evaluate_script("document.querySelector('.settings-rail').scrollWidth <= document.querySelector('.settings-rail').clientWidth")
          click_link "Request policy"
        end
        find("summary", exact_text: "On this page").click
        within ".card-index[open]" do
          assert_selector "nav a", minimum: 3
          click_link "Languages"
        end
        assert_equal "#languages", page.evaluate_script("location.hash")
        assert page.evaluate_script("document.documentElement.scrollWidth <= window.innerWidth")
      end
    ensure
      page.driver.browser.execute_cdp("Emulation.clearDeviceMetricsOverride")
    end
  end

  test "choosing another file opens its text in the online reader" do
    folder = FileUtils.mkdir(File.join(@root, "Editions")).first
    FileUtils.mv(@epub_path, folder)
    write_consumer_epub(File.join(folder, "B Book.epub"), chapter: "An alternative edition.")
    @ebook.update!(file_path: folder)

    with_preview_users(users(:one)) do
      sign_in_as users(:one)
      visit library_path(@ebook)
      click_link "Start reading"
      assert_current_path consumer_publication_path(@ebook)
      within_frame(find(".epub-viewport iframe")) { assert_text "A quiet place to begin reading." }

      find("summary", exact_text: "Choose a file").click
      edition = find_link("B Book.epub")
      url = edition[:href]
      edition.click
      assert_current_path url, ignore_query: false
      within_frame(find(".epub-viewport iframe")) { assert_text "An alternative edition." }
    end
  end
end
