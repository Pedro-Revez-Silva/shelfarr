require "test_helper"
require_relative "../../test_helpers/consumer_test_helper"
require_relative "../../test_helpers/web_preview_test_helper"

class WebPreview::AudioChaptersTest < ActionDispatch::IntegrationTest
  include ConsumerTestHelper
  include WebPreviewTestHelper

  setup do
    prepare_consumer_library
    @asset = consumer_asset(@audiobook)
    @path = "/preview/api/v1/library/#{@audiobook.id}/audio_chapters"
    @raw = {
      "streams" => [ { "codec_type" => "audio" } ],
      "format" => { "duration" => "55", "tags" => { "ASIN" => "B000123456" } },
      "chapters" => [
        { "start_time" => "0", "end_time" => "20", "tags" => { "title" => "Chapter 1" } },
        { "start_time" => "20", "end_time" => "40", "tags" => { "title" => "Chapter 2" } },
        { "start_time" => "40", "end_time" => "55", "tags" => { "title" => "Chapter 3" } }
      ]
    }
  end

  teardown { FileUtils.remove_entry(@root) }

  test "both players read the same saved timeline while progress stays relative to the file" do
    as_editor do
      current = read_editor
      assert_equal "B000123456", current.fetch("asin")
      assert_equal 55, current.fetch("duration_seconds")
      chapters = current.fetch("chapters")
      chapters.first["title"] = "Preface"
      existing = ConsumerProgress.create!(book: @audiobook, user: users(:one), asset_id: @asset.id, position_seconds: 17, version: 1, client_mutation_id: SecureRandom.uuid)

      write_list(current.fetch("revision"), chapters)
      assert_response :success
      assert_equal chapters, response.parsed_body.dig("editor", "chapters")

      preview_get web_preview_api_reader_path(id: @audiobook.id), user: users(:two)
      assert_response :success
      assert_equal chapters, response.parsed_body.dig("publication", "assets", 0, "audio_timeline", "chapters")
      get api_consumer_v1_library_path(@audiobook), headers: @headers
      assert_response :success
      assert_equal chapters, response.parsed_body.dig("assets", 0, "audio_timeline", "chapters")
      assert_equal [ @asset.id, 17, 1 ], existing.reload.values_at(:asset_id, :position_seconds, :version)

      write_list(current.fetch("revision"), chapters)
      assert_response :conflict
      version = read_editor.fetch("revision")
      write_list(version, nil)
      assert_response :success
      assert_equal "Chapter 1", response.parsed_body.dig("editor", "chapters", 0, "title")
    end
  end

  test "unmatched sections keep local names and provider suggestions never move chapter marks" do
    as_editor do
      current = read_editor
      remote = stub_request(:get, "https://api.audnex.us/books/B000123456/chapters?region=us").to_return(
        body: { asin: "B000123456", region: "us", isAccurate: true, runtimeLengthMs: 45500, chapters: [
          { startOffsetMs: 500, lengthMs: 20000, title: "Preface" },
          { startOffsetMs: 20500, lengthMs: 20000, title: "Introduction" },
          { startOffsetMs: 40500, lengthMs: 5000, title: "Other bonus" }
        ] }.to_json
      )
      post "#{@path}/#{@asset.id}/match", params: { revision: current.fetch("revision"), region: "us" }, headers: account_headers(users(:two)), as: :json
      assert_response :success
      assert_requested remote
      chapters = response.parsed_body.fetch("chapters")
      assert_equal [ "Preface", "Introduction", "Chapter 3" ], chapters.pluck("title")
      assert_equal current.fetch("chapters").map { |chapter| chapter.except("title") }, chapters.map { |chapter| chapter.except("title") }
      assert_equal 0, AudioChapterOverride.count
    end
  end

  test "an override cannot survive a replacement of the audio generation" do
    as_editor do
      current = read_editor
      chapter = current.fetch("chapters").first.merge("title" => "Edited")
      write_list(current.fetch("revision"), [ chapter ])
      assert_response :success
      File.binwrite(@audio_path, "a different generation of this file")
      write_list(response.parsed_body.dig("editor", "revision"), [ chapter ])
      assert_response :gone
      assert_equal "Chapter 1", read_editor.dig("chapters", 0, "title")
    end
  end

  test "invalid ranges and members cannot change the chapter list" do
    as_editor do
      current = read_editor
      invalid = current.fetch("chapters").first.merge("end_seconds" => 56)
      write_list(current.fetch("revision"), [ invalid ])
      assert_response :unprocessable_entity
      sign_out
      sign_in_as(users(:one))
      preview_get @path
      assert_response :not_found
      put "#{@path}/#{@asset.id}", params: { revision: current.fetch("revision"), chapters: nil }, headers: account_headers(users(:one)), as: :json
      assert_response :not_found
      assert_equal 0, AudioChapterOverride.count
    end
  end

  test "a slow metadata probe still returns playable assets and an available editor" do
    Dir.mktmpdir do |directory|
      executable = File.join(directory, "ffprobe")
      File.write(executable, "#!/bin/sh\nexec /bin/sleep 5\n")
      File.chmod(0o700, executable)
      with_env("PATH" => directory) do
        get api_consumer_v1_library_path(@audiobook), headers: @headers
        assert_response :success
        assert_equal @asset.id, response.parsed_body.dig("assets", 0, "id")
        assert_nil response.parsed_body.dig("assets", 0, "audio_timeline")

        with_preview_users(users(:two)) do
          sign_in_as(users(:two))
          assert_nil read_editor.fetch("duration_seconds")
        end
      end
    end
  end

  private

  def as_editor
    with_preview_users(users(:one), users(:two)) do
      sign_in_as(users(:two))
      AudiobookProbeService.stub(:timeline, @raw) { yield }
    end
  end

  def read_editor
    preview_get @path, user: users(:two)
    assert_response :success
    response.parsed_body.fetch("editor")
  end

  def write_list(revision, chapters)
    put "#{@path}/#{@asset.id}", params: { revision: revision, chapters: chapters }, headers: account_headers(users(:two)), as: :json
  end
end
