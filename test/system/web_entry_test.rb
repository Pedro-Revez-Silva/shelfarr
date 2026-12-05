# frozen_string_literal: true

require "application_system_test_case"
require_relative "../test_helpers/web_preview_test_helper"

module WebEntryFlows
  extend ActiveSupport::Concern

  PASSWORD = "Password123!"
  REACT_ROOT = "Object.keys(document.getElementById('shelfarr-entry')).some((key) => key.startsWith('__reactContainer'))"

  included do
    include WebPreviewTestHelper

    setup do
      @previous_preview = ENV[WebPreview::Access::VARIABLE]
      ENV[WebPreview::Access::VARIABLE] = users(:one).id.to_s
      @previous_forgery = ActionController::Base.allow_forgery_protection
      ActionController::Base.allow_forgery_protection = true
      users(:one).update!(failed_login_count: 0, locked_until: nil)
    end

    teardown do
      ActionController::Base.allow_forgery_protection = @previous_forgery
      ENV[WebPreview::Access::VARIABLE] = @previous_preview
    end

    def sign_in_through_the_form
      visit new_session_path
      fill_in "Username", with: users(:one).username
      fill_in "Password", with: PASSWORD
      click_button "Sign in"
      assert_no_current_path new_session_path
      assert users(:one).sessions.exists?
    end
  end
end

class WebEntryScriptedTest < ApplicationSystemTestCase
  include WebEntryFlows

  test "the script replaces the server-rendered sign-in form with the same form and signs in" do
    visit new_session_path
    assert_selector "h1", text: "Sign in"
    page.document.synchronize { raise Capybara::ExpectationNotMet, "the TypeScript entry did not mount" unless page.evaluate_script(WebEntryFlows::REACT_ROOT) }
    assert_selector "#shelfarr-entry form", count: 1
    assert_selector "#shelfarr-entry #main", count: 1
    sign_in_through_the_form
  end
end

class WebEntryWithoutScriptsTest < ApplicationSystemTestCase
  include WebEntryFlows

  driven_by :selenium, using: :headless_chrome, screen_size: [ 1400, 1400 ], options: { name: :chrome_without_scripts, native_displayed: true } do |options|
    options.add_argument("--no-sandbox") if Process.uid.zero?
    options.add_argument("--mute-audio")
    options.add_preference("profile.managed_default_content_settings.javascript", 2)
  end

  test "with scripts off the sign-in page still signs in through its server-rendered form" do
    visit new_session_path
    assert_selector "h1", text: "Sign in"
    assert_no_text "Opening Shelfarr"
    assert_no_text "Enable JavaScript"
    refute page.evaluate_script(WebEntryFlows::REACT_ROOT)
    sign_in_through_the_form
  end
end
