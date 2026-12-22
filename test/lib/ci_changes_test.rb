# frozen_string_literal: true

require "stringio"
require "test_helper"
load Rails.root.join("bin/ci-changes")

class CiChangesTest < ActiveSupport::TestCase
  test "empty input fails open with all flags true" do
    assert_equal CiChanges.all_true, CiChanges.classify([])
    assert_equal CiChanges.all_true, CiChanges.classify([ "", "\r" ])
  end

  test "docs-only changes skip code and container jobs" do
    result = CiChanges.classify([ "docs/releases.md", "README.md" ])

    assert result.values.all?(false), result.inspect
  end

  test "test-only change runs ruby checks without go, web, companion, container, or native jobs" do
    result = CiChanges.classify([ "test/controllers/books_controller_test.rb" ])

    assert_equal true, result.fetch("ruby")
    %w[companion filesystem container web_reader web_preview go_http go_browser go_pairing go_web native_design native_android native_ios].each do |key|
      assert_equal false, result.fetch(key), key
    end
  end

  test "ordinary controller change runs ruby and container without go, web, companion, or native jobs" do
    result = CiChanges.classify([ "app/controllers/books_controller.rb" ])

    assert_equal true, result.fetch("ruby")
    assert_equal true, result.fetch("container")
    %w[companion filesystem web_reader web_preview go_http go_browser go_pairing go_web native_design native_android native_ios].each do |key|
      assert_equal false, result.fetch(key), key
    end
  end

  test "consumer api, auth concerns, and settings trigger matching go parity checks" do
    api_result = CiChanges.classify([ "app/controllers/api/consumer/v1/auth_controller.rb" ])
    assert_equal true, api_result.fetch("go_http")
    assert_equal true, api_result.fetch("go_pairing")
    assert_equal true, api_result.fetch("go_web")

    auth_result = CiChanges.classify([ "app/controllers/concerns/authentication.rb" ])
    %w[go_http go_browser go_pairing go_web].each do |key|
      assert_equal true, auth_result.fetch(key), key
    end

    settings_result = CiChanges.classify([ "app/services/settings_service.rb" ])
    %w[ruby filesystem container go_http go_browser go_pairing go_web].each do |key|
      assert_equal true, settings_result.fetch(key), key
    end

    web_session_result = CiChanges.classify([ "app/controllers/web_preview/sessions_controller.rb" ])
    assert_equal true, web_session_result.fetch("go_browser")
    assert_equal true, web_session_result.fetch("go_web")

    assert_equal true, CiChanges.classify([ "app/controllers/requests_controller.rb" ]).fetch("go_browser")
    assert_equal true, CiChanges.classify([ "app/models/consumer_progress.rb" ]).fetch("go_web")
    assert_equal true, CiChanges.classify([ "app/services/consumer/progress_writer.rb" ]).fetch("go_web")
  end

  test "shared web JS, fonts, and vendored pdf assets trigger web and go_web checks" do
    %w[
      app/javascript/consumer_page_reader.js
      app/javascript/consumer_offline.js
      app/javascript/web_app_install.js
    ].each do |path|
      result = CiChanges.classify([ path ])
      assert_equal true, result.fetch("web_preview"), path
      assert_equal true, result.fetch("go_web"), path
      assert_equal true, result.fetch("container"), path
    end

    font_result = CiChanges.classify([ "apps/design/assets/fonts/Literata.ttf" ])
    assert_equal true, font_result.fetch("go_web")
    assert_equal true, font_result.fetch("container")

    pdf_result = CiChanges.classify([ "vendor/javascript/consumer_pdf_engine.js" ])
    assert_equal true, pdf_result.fetch("web_reader")
    assert_equal true, pdf_result.fetch("go_web")

    %w[
      app/javascript/consumer_page_reader.js
      app/javascript/consumer_offline_worker.js
      app/javascript/controllers/consumer_reader_controller.js
      app/javascript/controllers/consumer_offline_signed_out_controller.js
    ].each do |path|
      assert_equal true, CiChanges.classify([ path ]).fetch("web_reader"), path
    end
  end

  test "dockerignore, Rakefile, and config.ru trigger container checks" do
    result = CiChanges.classify([ ".dockerignore" ])

    assert_equal true, result.fetch("filesystem")
    assert_equal true, result.fetch("container")

    %w[Rakefile config.ru].each do |path|
      file_result = CiChanges.classify([ path ])
      assert_equal true, file_result.fetch("ruby"), path
      assert_equal true, file_result.fetch("container"), path
    end
  end

  test "apps/web changes run web_preview, go_web, ruby, and container without triggering native apps" do
    result = CiChanges.classify([ "apps/web/src/reader/AudioPlayer.tsx" ])

    assert_equal true, result.fetch("ruby")
    assert_equal true, result.fetch("web_preview")
    assert_equal true, result.fetch("go_web")
    assert_equal true, result.fetch("container")
    %w[companion filesystem web_reader go_http go_browser go_pairing native_design native_android native_ios].each do |key|
      assert_equal false, result.fetch(key), key
    end
  end

  test "apps/android changes run native_android and native_design without triggering ios or ruby" do
    result = CiChanges.classify([ "apps/android/app/src/main/java/org/shelfarr/app/MainActivity.kt" ])

    assert_equal true, result.fetch("native_design")
    assert_equal true, result.fetch("native_android")
    assert_equal false, result.fetch("native_ios")
    assert_equal false, result.fetch("ruby")
  end

  test "apps/ios changes run native_ios and native_design without triggering android or ruby" do
    result = CiChanges.classify([ "apps/ios/ShelfarrApp/App.swift" ])

    assert_equal true, result.fetch("native_design")
    assert_equal true, result.fetch("native_ios")
    assert_equal false, result.fetch("native_android")
    assert_equal false, result.fetch("ruby")
  end

  test "apps/design changes trigger both android and ios native checks" do
    result = CiChanges.classify([ "apps/design/tokens.json" ])

    assert_equal true, result.fetch("native_design")
    assert_equal true, result.fetch("native_android")
    assert_equal true, result.fetch("native_ios")
    assert_equal false, result.fetch("ruby")
  end

  test "apps/server changes trigger all go verification jobs without native apps or ruby" do
    result = CiChanges.classify([ "apps/server/internal/http/server.go" ])

    %w[go_http go_browser go_pairing go_web].each do |key|
      assert_equal true, result.fetch(key), key
    end
    %w[ruby companion filesystem container web_reader web_preview native_design native_android native_ios].each do |key|
      assert_equal false, result.fetch(key), key
    end
  end

  test "ci.yml changes trigger all CI workflow jobs" do
    result = CiChanges.classify([ ".github/workflows/ci.yml" ])

    %w[ruby companion filesystem container web_reader web_preview go_http go_browser go_pairing go_web].each do |key|
      assert_equal true, result.fetch(key), key
    end
  end

  test "native-consumer.yml changes trigger native jobs and ruby workflow tests" do
    result = CiChanges.classify([ ".github/workflows/native-consumer.yml" ])

    %w[ruby native_design native_android native_ios].each do |key|
      assert_equal true, result.fetch(key), key
    end
  end

  test "main supports --all and --null raw UTF-8 paths" do
    all_out = StringIO.new
    assert_equal 0, CiChanges.main([ "--all" ], input: StringIO.new(""), output: all_out)
    CiChanges::KEYS.each do |key|
      assert_includes all_out.string, "#{key}=true\n"
    end

    nul_out = StringIO.new
    assert_equal 0, CiChanges.main([ "--null" ], input: StringIO.new("apps/ios/Livrés.txt\0apps/server/café.go\0"), output: nul_out)
    assert_includes nul_out.string, "native_ios=true\n"
    assert_includes nul_out.string, "native_android=false\n"
    assert_includes nul_out.string, "go_http=true\n"

    raw_out = StringIO.new
    assert_equal 0, CiChanges.main([ "--null" ], input: StringIO.new("apps/ios/\xFF.swift\0".b), output: raw_out)
    assert_includes raw_out.string, "native_ios=true\n"
  end
end
