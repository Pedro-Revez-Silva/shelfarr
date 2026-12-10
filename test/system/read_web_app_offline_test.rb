# frozen_string_literal: true

require "application_system_test_case"
require_relative "../test_helpers/consumer_test_helper"
require_relative "../test_helpers/web_preview_test_helper"
require_relative "../support/consumer_reachability"

class ReadWebAppOfflineTest < ApplicationSystemTestCase
  include ConsumerTestHelper

  BASE = "/shelf"
  APP = Rack::URLMap.new(BASE => ConsumerReachability.new(Rails.application))

  setup do
    ConsumerReachability.reset!
    @previous_app = Capybara.app
    @previous_root = ActionController::Base.relative_url_root
    @previous_access = ENV[WebPreview::Access::VARIABLE]
    ENV[WebPreview::Access::VARIABLE] = "all"
    Capybara.app = APP
    ActionController::Base.relative_url_root = BASE
    Rails.application.importmap.send(:clear_cache)
    page.current_window.resize_to(390, 844)
    prepare_consumer_library
    FileUtils.cp(Rails.root.join("test/fixtures/files/consumer_sample.mp3"), @audio_path)
    File.unlink(@epub_path)
    write_consumer_epub(@epub_path, chapter: "Pages kept for a journey. " * 900)
    sign_in(users(:one))
  end

  teardown do
    ConsumerReachability.reset!
    clear_browser_offline_state
  ensure
    ENV[WebPreview::Access::VARIABLE] = @previous_access
    Capybara.app = @previous_app
    ActionController::Base.relative_url_root = @previous_root
    Rails.application.importmap.send(:clear_cache)
    FileUtils.remove_entry(@root) if @root && File.exist?(@root)
  end

  test "an audiobook downloaded in the TypeScript reader plays offline and its place syncs when only the Library is opened" do
    visit at(consumer_publication_path(@audiobook))
    assert_selector "h1", text: "A Listening Life", wait: 20
    within(".read-download") do
      assert_text "Listen without a connection", wait: 15
      click_button "Download"
      assert_text "Available offline", wait: 20
    end
    assert_no_horizontal_overflow
    capture("read-audio-ready-mobile.png")

    ConsumerReachability.offline = true
    visit at(consumer_publication_path(@audiobook))
    assert_selector "h1", text: "A Listening Life", wait: 20
    assert_text "Opened from this device"
    assert_text "You're offline."
    click_button "Play", wait: 15
    wait_until("offline audio plays") { page.evaluate_script("document.querySelector('audio').currentTime") > 1 }
    page.execute_script("const audio = document.querySelector('audio'); audio.currentTime = 6")
    wait_until("the seek lands") { page.evaluate_script("document.querySelector('audio').currentTime") >= 6 }
    click_button "Pause"
    paused = Time.current
    assert_text "Saved on this device. It will sync when you're back online.", wait: 15
    assert_empty users(:one).consumer_progresses
    assert_no_horizontal_overflow
    capture("read-audio-offline-mobile.png")

    visit at(consumer_library_path)
    assert_selector "h1", text: "Downloads", wait: 20
    assert_link "A Listening Life", href: at(consumer_publication_path(@audiobook))
    capture("read-downloads-offline-mobile.png")

    ConsumerReachability.offline = false
    visit at(consumer_library_path)
    assert_current_path at(web_preview_library_path), wait: 15
    progress = wait_for_progress(@audiobook)
    assert_in_delta 6, progress.position_seconds, 1.5
    assert_in_delta paused.to_f, progress.observed_at.to_f, 15
  end

  test "an EPUB downloaded in the TypeScript reader opens offline from the precached engine" do
    visit at(consumer_publication_path(@ebook))
    within(".read-download") do
      assert_text "Read without a connection", wait: 20
      click_button "Download"
      assert_text "Available offline", wait: 20
    end

    ConsumerReachability.offline = true
    visit at(consumer_publication_path(@ebook))
    assert_text "Opened from this device", wait: 20
    within_frame(find(".epub-viewport iframe", wait: 20)) { assert_text "Pages kept for a journey." }
    assert_no_horizontal_overflow
    capture("read-epub-offline-mobile.png")
  end

  test "a download whose files the browser lost is not opened offline and asks for a new download" do
    visit at(consumer_publication_path(@audiobook))
    within(".read-download") do
      click_button "Download", wait: 20
      assert_text "Available offline", wait: 20
    end
    page.evaluate_async_script(<<~JS)
      const done = arguments[arguments.length - 1]
      caches.keys().then(async names => {
        for (const name of names.filter(name => name.startsWith("shelfarr-offline-media"))) await caches.delete(name)
        done(true)
      })
    JS

    ConsumerReachability.offline = true
    visit at(consumer_publication_path(@audiobook))
    assert_text "This book isn't available on this device. Downloads that are ready are listed below.", wait: 20
    assert_text "The browser removed part of this download. Download it again."
    assert_no_selector "audio"
  end

  test "another account signing in hides the previous account's downloads offline" do
    visit at(consumer_publication_path(@audiobook))
    within(".read-download") do
      click_button "Download", wait: 20
      assert_text "Available offline", wait: 20
    end

    sign_in(users(:two), clear: false)
    visit at(consumer_downloads_path)
    assert_selector "h1", text: "Downloads", wait: 20
    assert_text "Nothing downloaded yet", wait: 15

    ConsumerReachability.offline = true
    visit at(consumer_downloads_path)
    assert_no_text "A Listening Life", wait: 10
  end

  private

  def at(path) = "#{BASE}#{path}"

  def sign_in(user, clear: true)
    session = user.sessions.create!
    signed = ActionDispatch::TestRequest.create.cookie_jar.tap { |jar| jar.signed[:session_id] = session.id }[:session_id]
    clear_browser_offline_state if clear
    visit at("/up")
    page.driver.browser.manage.add_cookie(name: "session_id", value: signed, path: "/")
  end

  def wait_for_progress(book, version: 1, timeout: 20)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      progress = users(:one).consumer_progresses.find_by(book: book)
      return progress if progress && progress.version >= version
      flunk "No saved progress (version #{version}) for #{book.title}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.2
    end
  end

  def wait_until(what, timeout: 15)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    until yield
      flunk "Timed out waiting until #{what}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.1
    end
  end

  def assert_no_horizontal_overflow
    assert page.evaluate_script("document.documentElement.scrollWidth <= window.innerWidth")
  end

  def capture(filename)
    return unless ENV["CONSUMER_SCREENSHOT_DIR"].present?

    FileUtils.mkdir_p(ENV.fetch("CONSUMER_SCREENSHOT_DIR"))
    page.save_screenshot(File.join(ENV.fetch("CONSUMER_SCREENSHOT_DIR"), filename))
  end
end
