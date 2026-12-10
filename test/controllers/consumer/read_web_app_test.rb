# frozen_string_literal: true

require "test_helper"
require_relative "../../test_helpers/consumer_test_helper"
require_relative "../../test_helpers/web_preview_test_helper"

class Consumer::ReadWebAppTest < ActionDispatch::IntegrationTest
  include ConsumerTestHelper
  include WebPreviewTestHelper

  setup { prepare_consumer_library }
  teardown { FileUtils.remove_entry(@root) }

  test "an enabled reader's library address opens the TypeScript Library with its filters" do
    with_preview_users(users(:one)) do
      sign_in_as users(:one)

      get consumer_library_path(q: "A & B", type: "audiobook", status: "in_progress", sort: "title")
      assert_redirected_to web_preview_library_path(q: "A & B", type: "audiobook", status: "in_progress", sort: "title")
      assert_equal "private, no-store", response.headers["Cache-Control"]

      get consumer_library_path(sort: "recent")
      assert_redirected_to web_preview_library_path
    end
  end

  test "an enabled reader's book, downloads and offline addresses boot the TypeScript reader inside the existing worker scope" do
    with_preview_users(users(:one)) do
      sign_in_as users(:one)

      get consumer_publication_path(@audiobook)
      assert_response :success
      assert_equal "private, no-store", response.headers["Cache-Control"]
      assert_includes response.headers["Content-Security-Policy"], "manifest-src 'self'"
      book = response.body
      boot = read_boot
      assert_equal %w[account api base continuity_cookie downloads library mount page_engine preview_downloads publications reader_engine runtime sign_in version], boot.keys.sort
      assert_equal [ "read", "", "/read", "/read/downloads", "/read/offline/account", "/read/offline/publications", "/preview" ],
        boot.values_at("runtime", "base", "library", "downloads", "account", "publications", "mount")
      assert_equal OfflineContinuity.cookie_name("/read"), boot.fetch("continuity_cookie")
      assert_select "meta[name=csrf-token][content='']"
      assert_select "link[rel=manifest]"
      assert_not_includes book, @audiobook.title
      assert_not_includes book, users(:one).id.to_s.then { |id| "\"account\":\"#{id}\"" }

      get consumer_downloads_path
      assert_response :success
      assert_equal book, response.body, "every /read shell is the same account-free document"

      get consumer_publication_path(id: "999999")
      assert_response :not_found
    end
  end

  test "accounts outside the rollout keep the classic /read pages and offline shell" do
    with_preview_users(users(:one)) do
      sign_in_as users(:two)

      get consumer_library_path
      assert_response :success
      assert_select "script#shelfarr-boot", count: 0
      get consumer_publication_path(@audiobook)
      assert_response :success
      assert_select "[data-controller~=consumer-reader]"
      get consumer_downloads_path
      assert_select "[data-controller=consumer-downloads]"

      get consumer_offline_shell_path
      assert_select "[data-controller=consumer-offline-shell]"
      assert_not worker_config.fetch("assets").any? { |path| path.include?("web/preview") }
    end
  end

  test "with the release for everyone the worker precaches the TypeScript shell, its bundle, engines and fonts" do
    with_env(WebPreview::Access::VARIABLE => "all") do
      get consumer_offline_shell_path
      assert_response :success
      assert_equal "no-cache", response.headers["Cache-Control"]
      shell = response.body
      assert_equal "read", read_boot.fetch("runtime")
      assert_select "form", count: 0

      sign_in_as users(:one)
      get consumer_offline_shell_path
      assert_equal shell, response.body, "the offline shell is the same for every visitor"

      assets = worker_config.fetch("assets")
      assert_equal consumer_offline_shell_path, worker_config.fetch("shell")
      %w[web/preview-\h+\.js web/preview-\h+\.css Newsreader-Regular-\h+\.ttf Newsreader-SemiBold-\h+\.ttf consumer_reader_engine-\h+\.js consumer_pdf_engine-\h+\.js
        pdfjs/pdf\.worker-\h+\.js pdfjs/wasm/openjpeg-\h+\.wasm].each do |pattern|
        assert assets.any? { |path| path.match?(%r{\A/assets/#{pattern}\z}) }, "#{pattern} in #{assets.inspect}"
      end
      assert_not assets.any? { |path| path.include?("consumer_offline-") }
      assert assets.all? { |path| path.start_with?("/assets/") }
    end
  end

  test "the worker version changes when the offline shell switches between classic and TypeScript" do
    get consumer_offline_worker_path
    classic = worker_config.fetch("version")
    with_env(WebPreview::Access::VARIABLE => "all") do
      get consumer_offline_worker_path
      assert_not_equal classic, worker_config.fetch("version")
    end
  end

  test "the reader publication carries audio chapters only when asked for one book" do
    FileUtils.cp(Rails.root.join("test/fixtures/files/consumer_sample.mp3"), @audio_path)
    sign_in_as users(:one)
    get consumer_offline_publications_path(ids: @audiobook.id.to_s, timeline: "1")
    assert_response :success
    timeline = response.parsed_body.fetch("publications").sole.fetch("assets").sole
    assert timeline.key?("audio_timeline"), timeline.keys.inspect

    get consumer_offline_publications_path(ids: [ @audiobook.id, @ebook.id ].join(","), timeline: "1")
    assert response.parsed_body.fetch("publications").all? { |publication| publication.fetch("assets").none? { |asset| asset.key?("audio_timeline") } }

    get consumer_offline_publications_path(ids: @audiobook.id.to_s)
    assert_not response.parsed_body.fetch("publications").sole.fetch("assets").sole.key?("audio_timeline")
  end

  test "the TypeScript Library links books to the /read reader and its downloads" do
    with_preview_users(users(:one)) do
      sign_in_as users(:one)
      get web_preview_library_path
      boot = JSON.parse(css_select("script#shelfarr-boot").sole.text)
      assert_equal({ "base" => "", "account" => "/read/offline/account", "publications" => "/read/offline/publications", "downloads" => "/read/downloads",
        "continuity_cookie" => OfflineContinuity.cookie_name("/read") }, boot.fetch("read"))
      assert_equal %w[cbz epub pdf], boot.fetch("reader_formats")
    end
  end

  test "reading status checks the account supplied by the reader and accepts legacy requests" do
    member, other = users(:one), users(:two)
    sign_in_as other
    address = consumer_reading_status_path(@ebook)

    assert_no_difference "ConsumerReadingState.count" do
      put address, as: :json, params: { status: "finished" }, headers: { "X-Shelfarr-Account" => member.id.to_s }
      assert_response :unauthorized
      assert_equal({ "error" => "account_changed" }, response.parsed_body)
    end

    put address, as: :json, params: { status: "finished" }, headers: { "X-Shelfarr-Account" => other.id.to_s }
    assert_response :success
    assert_equal "finished", ConsumerReadingState.find_by!(user: other, book: @ebook).status

    put address, params: { status: "unread" }
    assert_redirected_to consumer_publication_path(@ebook)
    assert_equal "unread", ConsumerReadingState.find_by!(user: other, book: @ebook).status
  end

  private

  def read_boot
    JSON.parse(css_select("script#shelfarr-boot").sole.text)
  end

  def worker_config
    get consumer_offline_worker_path
    JSON.parse(response.body[/\Aself\.SHELFARR_OFFLINE = (.*);$/, 1])
  end
end
