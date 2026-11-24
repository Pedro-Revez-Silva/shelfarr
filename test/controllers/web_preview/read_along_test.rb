# frozen_string_literal: true

require "test_helper"
require_relative "../../test_helpers/consumer_test_helper"
require_relative "../../test_helpers/web_preview_test_helper"
require_relative "../../test_helpers/read_along_fixtures"

class WebPreview::ReadAlongTest < ActionDispatch::IntegrationTest
  include ConsumerTestHelper
  include WebPreviewTestHelper
  include ReadAlongFixtures

  setup do
    prepare_consumer_library
    Book.where.not(id: [ @ebook.id, @audiobook.id ]).update_all(file_path: nil)
    Consumer::ReadAlong.forget_all
    write_read_along_epub(@epub_path)
    @asset = Consumer::LibraryAssets.new(@ebook).list.first
    @previous_enabled = ENV[WebPreview::Access::VARIABLE]
    ENV[WebPreview::Access::VARIABLE] = [ users(:one), users(:two) ].map { |user| user.id.to_s }.join(",")
    sign_in_as(users(:one))
  end

  teardown do
    ENV[WebPreview::Access::VARIABLE] = @previous_enabled
    FileUtils.remove_entry(@root) if @root && File.exist?(@root)
  end

  def base(asset_id = @asset.id, account: users(:one), prefix: "")
    "#{prefix}/preview/api/v1/accounts/#{account.id}/library/#{@ebook.id}/assets/#{asset_id}/read_along"
  end

  def reader_asset
    preview_get web_preview_api_reader_path(id: @ebook.id)
    response.parsed_body.dig("publication", "assets").sole
  end

  def classic_manifest
    get consumer_read_along_path(@ebook, @asset.id)
    response.parsed_body
  end

  def rebased(value, from, to)
    case value
    when Hash then value.transform_values { |item| rebased(item, from, to) }
    when Array then value.map { |item| rebased(item, from, to) }
    when String then value.start_with?(from) ? "#{to}#{value.delete_prefix(from)}" : value
    else value
    end
  end

  test "the reader publication carries the EPUB's read-along summary with a manifest under the account path, and keeps the classic link" do
    asset = reader_asset
    summary = asset.fetch("read_along")
    generation = Consumer::ReadAlong.for(@ebook, @asset).generation
    assert_equal({ "status" => "available", "source" => "media_overlay", "generation" => generation, "manifest_url" => base,
      "coverage" => { "complete" => true, "text_sections" => 2, "aligned_sections" => 2, "cues" => 8, "audio_ms" => 14_400 },
      "text_bytes" => summary.fetch("text_bytes"), "audio_bytes" => tone_bytes.bytesize }, summary)
    assert_operator summary.fetch("text_bytes"), :<, 32.megabytes
    publication = response.parsed_body.fetch("publication")
    assert_equal({ "url" => "/read/#{@ebook.id}", "read_along" => true }, publication.fetch("classic_reader"))
    assert_not publication.key?("read_along_audiobook")

    preview_get web_preview_api_reader_path(id: @audiobook.id)
    assert_not response.parsed_body.dig("publication", "assets").sole.key?("read_along")
  end

  test "the manifest is the classic reader's, with every URL under the account path, and serves the text and narration it names" do
    expected = rebased(classic_manifest, "/read/#{@ebook.id}/assets/#{@asset.id}/read_along", base)
    preview_get base
    assert_response :success
    assert_equal expected, response.parsed_body
    assert_equal "private, no-store", response.headers["Cache-Control"]
    assert_equal "same-origin", response.headers["Cross-Origin-Resource-Policy"]
    assert_equal "#{base}/resources/", response.parsed_body.fetch("resources_url")
    assert_equal "#{base}/resources/OEBPS/audio/narration.mp3", response.parsed_body.fetch("audio").sole.fetch("url")

    get "#{base}/resources/OEBPS/chapter1.xhtml"
    assert_response :success
    assert_equal "application/xhtml+xml", response.media_type
    assert_equal ConsumerReadAlongResponse::RESOURCE_POLICY, response.headers["Content-Security-Policy"]
    assert_equal "same-origin", response.headers["Cross-Origin-Resource-Policy"]
    assert_includes response.body, %(<p id="c3">)

    get "#{base}/resources/OEBPS/audio/narration.mp3", headers: { "Range" => "bytes=1000-1999" }
    assert_response :partial_content
    assert_equal tone_bytes.byteslice(1000, 1000), response.body.b

    get "#{base}/resources/OEBPS/chapter1.smil"
    assert_response :not_found
  end

  test "an imported alignment names its audiobook, plays it under the ebook's account path and lets the reader save the audiobook's place" do
    write_read_along_epub(@epub_path, overlay: false)
    FileUtils.cp(TONES, @audio_path)
    Consumer::ReadAlong::Import.new(ebook: @ebook, audiobook: @audiobook).call(read_along_document(epub_path: @epub_path, audio_path: @audio_path))
    asset = Consumer::LibraryAssets.new(@ebook).list.first
    audio_asset = Consumer::LibraryAssets.new(@audiobook).list.first
    Consumer::ProgressWriter.new(user: users(:one), book: @audiobook).call(audio_progress(asset_id: audio_asset.id, seconds: 6.5).stringify_keys)

    summary = reader_asset.fetch("read_along")
    assert_equal [ "available", "imported", base(asset.id) ], summary.values_at("status", "source", "manifest_url")
    assert_equal({ "id" => @audiobook.id.to_s, "title" => @audiobook.title, "progress" => JSON.parse(ConsumerProgress.sole.representation.to_json) },
      response.parsed_body.dig("publication", "read_along_audiobook"))

    preview_get base(asset.id)
    track = response.parsed_body.fetch("audio").sole
    assert_equal [ "publication_asset", audio_asset.id, "#{base(asset.id)}/audio/#{audio_asset.id}" ], track.values_at("kind", "asset_id", "url")
    assert_not track.key?("content_url")
    get track.fetch("url"), headers: { "Range" => "bytes=0-99" }
    assert_response :partial_content
    assert_equal tone_bytes.byteslice(0, 100), response.body.b

    put web_preview_api_progress_path(id: @audiobook.id), headers: account_headers(users(:one)), as: :json,
      params: audio_progress(asset_id: audio_asset.id, seconds: 9.0).merge(expected_version: 1, observed_at: Time.current.utc.iso8601(3))
    assert_response :success
    assert_equal 9.0, ConsumerProgress.sole.reload.position_seconds
  end

  test "another account's path, a signed-out browser, a cross-site fetch and a preview that is off are refused before any read-along byte" do
    paths = [ base, "#{base}/resources/OEBPS/chapter1.xhtml", "#{base}/resources/OEBPS/audio/narration.mp3" ]
    paths.each do |path|
      get path.sub("/accounts/#{users(:one).id}/", "/accounts/#{users(:two).id}/")
      assert_response :unauthorized, path
      assert_equal({ "error" => "account_changed" }, response.parsed_body)
      get path, headers: { "Sec-Fetch-Site" => "cross-site" }
      assert_response :forbidden, path
      assert_equal({ "error" => "cross_site_refused" }, response.parsed_body)
    end
    with_env(WebPreview::Access::VARIABLE => nil) do
      get base
      assert_response :not_found
    end
    sign_out
    paths.each do |path|
      get path
      assert_response :unauthorized, path
      assert_equal({ "error" => "signed_out" }, response.parsed_body)
    end
  end

  test "unaligned and replaced editions say so instead of serving narration" do
    old = @asset.id
    write_read_along_epub(@epub_path, title: "An updated edition")
    get base(old)
    assert_response :gone
    get "#{base(old)}/resources/OEBPS/chapter1.xhtml"
    assert_response :gone

    write_read_along_epub(@epub_path, overlay: false)
    asset = Consumer::LibraryAssets.new(@ebook).list.first
    assert_equal({ "status" => "unaligned" }, reader_asset.fetch("read_along"))
    get base(asset.id)
    assert_response :not_found
    assert_equal "read_along_unaligned", response.parsed_body.fetch("error")
  end

  test "a deployment subpath prefixes the summary and every manifest URL" do
    env = { "SCRIPT_NAME" => "/shelf" }
    get web_preview_api_reader_path(id: @ebook.id), headers: account_headers(users(:one)), env: env
    assert_equal base(prefix: "/shelf"), response.parsed_body.dig("publication", "assets").sole.dig("read_along", "manifest_url")
    get base, env: env
    manifest = response.parsed_body
    assert manifest.fetch("resources").all? { |resource| resource.fetch("url").start_with?("#{base(prefix: "/shelf")}/resources/") }
    assert_equal "#{base(prefix: "/shelf")}/resources/OEBPS/audio/narration.mp3", manifest.fetch("audio").sole.fetch("url")
  end
end
