# frozen_string_literal: true

require "test_helper"
require "base64"
require "bencode"
require "digest/sha1"
require "securerandom"
require "tempfile"

class DownloadJobTest < ActiveJob::TestCase
  setup do
    AudiobookProbeService.probe = ->(_path) { true }
    DownloadClient.destroy_all
    @request = requests(:pending_request)
    @selected_result = search_results(:selected_result)
    SettingsService.set(:zlibrary_enabled, false)
    SettingsService.set(:zlibrary_url, "https://z-library.sk")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:gutenberg_enabled, false)
    SettingsService.set(:gutenberg_url, "https://www.gutenberg.org")
    SettingsService.set(:auto_select_enabled, false)

    @client = DownloadClient.create!(
      name: "Test qBittorrent",
      client_type: "qbittorrent",
      url: "http://localhost:8080",
      username: "admin",
      password: "adminadmin",
      priority: 0,
      enabled: true
    )

    Thread.current[:qbittorrent_sessions] = {}
    Thread.current[:transmission_protocols] = {}
    ZLibraryClient.reset_connection! if defined?(ZLibraryClient)
    GutenbergClient.reset_connection! if defined?(GutenbergClient)

    @download = @request.downloads.create!(
      name: @selected_result.title,
      size_bytes: @selected_result.size_bytes,
      search_result: @selected_result,
      status: :queued
    )
  end

  teardown do
    AudiobookProbeService.reset_probe!
    SettingsService.set(:zlibrary_enabled, false)
    SettingsService.set(:zlibrary_url, "https://z-library.sk")
    SettingsService.set(:zlibrary_email, "")
    SettingsService.set(:zlibrary_password, "")
    SettingsService.set(:gutenberg_enabled, false)
    SettingsService.set(:gutenberg_url, "https://www.gutenberg.org")
    SettingsService.set(:auto_select_enabled, false)
    ZLibraryClient.reset_connection! if defined?(ZLibraryClient)
    GutenbergClient.reset_connection! if defined?(GutenbergClient)
    IndexerClients::Prowlarr.reset_connection!
  end

  test "updates download status to downloading on success" do
    VCR.turned_off do
      stub_qbittorrent_success

      DownloadJob.perform_now(@download.id)
      @download.reload

      assert @download.downloading?
      assert_equal @client.id.to_s, @download.download_client_id
      assert @download.external_id.present?, "external_id should be set"
      assert_match(/^[a-f0-9]{40}$/, @download.external_id, "external_id should be a SHA1 hash")
    end
  end

  test "marks for attention when no search result selected" do
    @download.update!(search_result: nil)
    @request.search_results.selected.destroy_all

    DownloadJob.perform_now(@download.id)
    @download.reload
    @request.reload

    assert @download.failed?
    assert @request.attention_needed?
    assert_includes @request.issue_description, "No search result selected"
  end

  test "marks for attention when result has no download link" do
    no_link = search_results(:no_link_result)
    @download.update!(search_result: no_link)

    DownloadJob.perform_now(@download.id)
    @download.reload
    @request.reload

    assert @download.failed?
    assert @request.attention_needed?
    assert_includes @request.issue_description, "no download link"
  end

  test "uses the download search result instead of the current selected result" do
    no_link = search_results(:no_link_result)
    @download.update!(search_result: no_link)

    DownloadJob.perform_now(@download.id)
    @download.reload

    assert @download.failed?
  end

  test "falls back to selected result for existing downloads without association" do
    @download.update!(search_result: nil)

    VCR.turned_off do
      stub_qbittorrent_success

      DownloadJob.perform_now(@download.id)
      @download.reload

      assert @download.downloading?
      assert_equal @selected_result, @download.search_result
    end
  end

  test "legacy download without association blocklists resolved selected result on release failure" do
    SettingsService.set(:auto_select_enabled, false)
    @download.update!(search_result: nil)
    job = DownloadJob.new

    job.stub(:handle_standard_download, ->(*) { raise DownloadClients::Base::Error, "client rejected release" }) do
      job.perform(@download.id)
    end

    assert @download.reload.failed?
    assert_equal @selected_result, @download.search_result
    assert @selected_result.reload.blocklisted?
  end

  test "marks for attention when no download client configured" do
    @request.update!(status: :downloading)
    @client.destroy!

    DownloadJob.perform_now(@download.id)
    @download.reload
    @request.reload

    assert @download.failed?
    assert_includes @request.issue_description, "No torrent download client configured"
    assert_not @selected_result.reload.blocklisted?
    assert_idle_attention_clears_downloading
  end

  test "marks for attention on download client authentication error" do
    @request.update!(status: :downloading)
    job = DownloadJob.new

    job.stub(:handle_standard_download, ->(*) { raise DownloadClients::Base::AuthenticationError, "bad credentials" }) do
      job.perform(@download.id)
    end

    assert @download.reload.failed?
    assert_includes @request.reload.issue_description, "authentication failed"
    assert_not @selected_result.reload.blocklisted?
    assert_idle_attention_clears_downloading
  end

  test "marks for attention on download client connection error" do
    @request.update!(status: :downloading)
    job = DownloadJob.new

    job.stub(:handle_standard_download, ->(*) { raise DownloadClients::Base::ConnectionError, "offline" }) do
      job.perform(@download.id)
    end

    assert @download.reload.failed?
    assert_includes @request.reload.issue_description, "Failed to connect"
    assert_not @selected_result.reload.blocklisted?
    assert_idle_attention_clears_downloading
  end

  test "marks for attention on generic download client error" do
    @request.update!(status: :downloading)
    job = DownloadJob.new

    job.stub(:handle_standard_download, ->(*) { raise DownloadClients::Base::Error, "client boom" }) do
      job.perform(@download.id)
    end

    assert @download.reload.failed?
    assert_includes @request.reload.issue_description, "Download client error"
    assert @selected_result.reload.blocklisted?
    assert_idle_attention_clears_downloading
  end

  test "client connection error keeps downloading while another acquisition download is still active" do
    @request.update!(status: :downloading)
    @request.downloads.create!(
      name: "Still queued",
      search_result: @selected_result,
      status: :queued
    )
    job = DownloadJob.new

    job.stub(:handle_standard_download, ->(*) { raise DownloadClients::Base::ConnectionError, "offline" }) do
      job.perform(@download.id)
    end

    assert @download.reload.failed?
    assert @request.reload.downloading?
    assert @request.attention_needed?
    assert_not @request.search_refresh_allowed?
    assert_includes Request.active, @request
    assert_not @selected_result.reload.blocklisted?
  end

  test "generic download client error blocklists release and selects next candidate when auto-select is enabled" do
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 50)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    fallback = search_results(:pending_result)
    fallback.update!(title: "Another Author - The Pending Ebook English EPUB", confidence_score: 95, detected_language: "en")
    job = DownloadJob.new

    assert_enqueued_with(job: DownloadJob) do
      job.stub(:handle_standard_download, ->(*) { raise DownloadClients::Base::Error, "client rejected release" }) do
        job.perform(@download.id)
      end
    end

    assert @download.reload.failed?
    assert @selected_result.reload.blocklisted?
    assert fallback.reload.selected?
    assert @request.reload.downloading?
    assert_not @request.attention_needed?
  end

  test "marks for attention on anna archive error" do
    @selected_result.update!(source: SearchResult::SOURCE_ANNA_ARCHIVE, guid: "md5")
    job = DownloadJob.new

    job.stub(:handle_anna_archive_download, ->(*) { raise AnnaArchiveClient::Error, "anna boom" }) do
      job.perform(@download.id)
    end

    assert @download.reload.failed?
    assert_includes @request.reload.issue_description, "Anna's Archive error"
  end

  test "does not blocklist on Anna's Archive transient connection error" do
    @selected_result.update!(source: SearchResult::SOURCE_ANNA_ARCHIVE, guid: "md5")
    job = DownloadJob.new

    job.stub(:handle_anna_archive_download, ->(*) { raise AnnaArchiveClient::ConnectionError, "offline" }) do
      job.perform(@download.id)
    end

    assert @download.reload.failed?
    assert @request.reload.attention_needed?
    assert_not @selected_result.reload.blocklisted?
  end

  test "does not blocklist on Anna's Archive direct audiobook transient download error" do
    Dir.mktmpdir do |dir|
      setup_anna_archive_audiobook_download(output_path: dir)

      VCR.turned_off do
        AnnaArchiveClient.stub :get_download_url, "https://files.test/anna-audiobook.zip" do
          stub_request(:get, "https://files.test/anna-audiobook.zip")
            .to_return(status: 503, body: "Unavailable")

          DownloadJob.perform_now(@anna_archive_audiobook_download.id)
        end
      end

      assert @anna_archive_audiobook_download.reload.failed?
      assert @anna_archive_audiobook_request.reload.attention_needed?
      assert_includes @anna_archive_audiobook_request.issue_description, "Anna's Archive download failed"
      assert_not @anna_archive_audiobook_download.search_result.reload.blocklisted?
    end
  end

  test "marks for attention on z-library error" do
    @selected_result.update!(source: SearchResult::SOURCE_ZLIBRARY, guid: "missing")
    job = DownloadJob.new

    job.stub(:handle_zlibrary_download, ->(*) { raise ZLibraryClient::Error, "z boom" }) do
      job.perform(@download.id)
    end

    assert @download.reload.failed?
    assert_includes @request.reload.issue_description, "Z-Library error"
  end

  test "does not blocklist on Z-Library rate limit error" do
    @selected_result.update!(source: SearchResult::SOURCE_ZLIBRARY, guid: "missing")
    job = DownloadJob.new

    job.stub(:handle_zlibrary_download, ->(*) { raise ZLibraryClient::RateLimitError, "slow down" }) do
      job.perform(@download.id)
    end

    assert @download.reload.failed?
    assert @request.reload.attention_needed?
    assert_not @selected_result.reload.blocklisted?
  end

  test "z-library lookup heartbeats the dispatch and stops when ownership changes" do
    @selected_result.update!(source: SearchResult::SOURCE_ZLIBRARY, guid: "999:deadbeef")
    SettingsService.set(:download_enqueue_timeout_minutes, 5)
    attempts = 0
    lookup = lambda do |id:, hash:, after_attempt:|
      assert_equal "999", id
      assert_equal "deadbeef", hash
      2.times do
        travel 6.minutes
        assert after_attempt.call
        attempts += 1
        DownloadMonitorJob.new.send(:handle_stale_queued_download, Download.find(@download.id))
        assert @download.reload.downloading?
        assert_equal "dispatching", @download.download_type
      end

      @download.update!(status: :failed)
      assert_not after_attempt.call
      raise ZLibraryClient::SearchCancelled, "Search ownership changed"
    end

    assert_nothing_raised do
      ZLibraryClient.stub(:get_download_url, lookup) do
        DownloadJob.perform_now(@download.id)
      end
    end

    assert_equal 2, attempts
    assert @download.reload.failed?
    assert_not_includes @request.reload.issue_description.to_s, "Z-Library error"
  end

  test "does not blocklist on LibriVox transient connection error" do
    @selected_result.update!(
      source: SearchResult::SOURCE_LIBRIVOX,
      download_url: "https://archive.org/compress/test_librivox/formats=64KBPS%20MP3"
    )
    job = DownloadJob.new

    job.stub(:handle_librivox_download, ->(*) { raise LibrivoxClient::ConnectionError, "offline" }) do
      job.perform(@download.id)
    end

    assert @download.reload.failed?
    assert @request.reload.attention_needed?
    assert_not @selected_result.reload.blocklisted?
  end

  test "does not blocklist on transient direct download network error" do
    Dir.mktmpdir do |dir|
      SettingsService.set(:ebook_output_path, dir)
      book = Book.create!(
        title: "Transient Direct Ebook",
        author: "Network Author",
        book_type: :ebook
      )
      request = Request.create!(book: book, user: users(:one), status: :downloading)
      download_url = "https://example.com/#{SecureRandom.hex(8)}.epub"
      result = request.search_results.create!(
        guid: "gutenberg-timeout-#{SecureRandom.hex(8)}",
        title: "Transient Direct Ebook - Network Author [EPUB]",
        indexer: "Project Gutenberg",
        source: SearchResult::SOURCE_GUTENBERG,
        download_url: download_url,
        status: :selected
      )
      download = request.downloads.create!(
        name: result.title,
        search_result: result,
        status: :queued
      )

      VCR.turned_off do
        stub_request(:get, download_url)
          .to_raise(Timeout::Error.new("execution expired"))

        DownloadJob.perform_now(download.id)
      end

      assert download.reload.failed?
      assert request.reload.attention_needed?
      result.reload
      request.reload
      assert_not result.blocklisted?,
        "expected transient direct timeout not to blocklist; " \
        "blocklist_reason=#{result.blocklist_reason.inspect}; issue=#{request.issue_description.inspect}"
    end
  end

  test "does not blocklist on a direct download library configuration error" do
    @download.update!(status: :downloading, download_type: "direct")
    error = FileCopyService::DirectoryNotWritableError.new(
      "library directory is not writable",
      path: "/private/library/author/title",
      root: "/private/library"
    )

    DownloadJob.new.send(
      :handle_direct_download_failure,
      @download,
      error,
      message: "Direct download failed at /private/library/author/title"
    )

    assert @request.reload.attention_needed?
    assert_not @selected_result.reload.blocklisted?
    assert_includes @request.issue_description, "configured library storage"
    refute_includes @request.issue_description, "/private/library"
  end

  test "does not blocklist on a wrapped direct download library configuration error" do
    @download.update!(status: :downloading, download_type: "direct")
    permissions_error = FileCopyService::UnsafeFilePermissionsError.new(
      "filesystem did not preserve safe directory permissions",
      path: "/private/library/.shelfarr-staging",
      root: "/private/library"
    )
    error = FileCopyService.stub(:secure_private_directory!, ->(*) { raise permissions_error }) do
      assert_raises(DirectDownloadFileService::Error) do
        DirectDownloadFileService.staging_parent(root: "/private/library")
      end
    end

    DownloadJob.new.send(
      :handle_direct_download_failure,
      @download,
      error,
      message: "Direct download failed at /private/library/.shelfarr-staging"
    )

    assert @request.reload.attention_needed?
    assert_not @selected_result.reload.blocklisted?
    assert_includes @request.issue_description, "configured library storage"
    refute_includes @request.issue_description, "/private/library"
  end

  test "does not classify a wrapped direct network permission error as library configuration" do
    error = begin
      raise DownloadJob::DirectDownloadError, "connection denied", cause: Errno::EACCES.new("connect")
    rescue DownloadJob::DirectDownloadError => wrapped_error
      wrapped_error
    end

    assert_not DownloadJob.new.send(:direct_library_configuration_error?, error)
  end

  test "does not blocklist on LibriVox direct audiobook transient download error" do
    Dir.mktmpdir do |dir|
      setup_librivox_download(output_path: dir)

      VCR.turned_off do
        stub_request(:get, "https://archive.org/compress/test_librivox/formats=64KBPS%20MP3")
          .to_timeout

        DownloadJob.perform_now(@librivox_download.id)
      end

      @librivox_download.reload
      @librivox_request.reload
      assert @librivox_download.failed?
      assert @librivox_request.attention_needed?
      assert_includes @librivox_request.issue_description, "LibriVox download failed"
      assert_not @librivox_download.search_result.reload.blocklisted?
    end
  end

  test "does not blocklist on custom provider direct audiobook transient download error" do
    Dir.mktmpdir do |dir|
      setup_custom_provider_audiobook_download(output_path: dir)

      VCR.turned_off do
        stub_request(:post, "http://provider.test/acquire")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { download_type: "direct", direct_url: "https://files.test/custom-audiobook.m4b" }.to_json
          )

        stub_request(:get, "https://files.test/custom-audiobook.m4b")
          .to_timeout

        DownloadJob.perform_now(@custom_provider_audiobook_download.id)
      end

      @custom_provider_audiobook_download.reload
      @custom_provider_audiobook_request.reload
      assert @custom_provider_audiobook_download.failed?
      assert @custom_provider_audiobook_request.attention_needed?
      assert_includes @custom_provider_audiobook_request.issue_description, "Custom provider download failed"
      assert_not @custom_provider_audiobook_download.search_result.reload.blocklisted?
    end
  end

  test "does not blocklist on custom provider system response error" do
    @selected_result.update!(source: SearchResult::SOURCE_CUSTOM)
    job = DownloadJob.new

    job.stub(:handle_custom_provider_download, ->(*) { raise CustomAcquisitionProviderClient::ResponseError, "Provider returned HTTP 500" }) do
      job.perform(@download.id)
    end

    assert @download.reload.failed?
    assert @request.reload.attention_needed?
    assert_not @selected_result.reload.blocklisted?
  end

  test "skips non-queued downloads" do
    @download.update!(status: :downloading)

    DownloadJob.perform_now(@download.id)
    @download.reload

    assert @download.downloading?
  end

  test "uses transmission client for torrent downloads" do
    @client.destroy!
    transmission = DownloadClient.create!(
      name: "Test Transmission",
      client_type: "transmission",
      url: "http://localhost:9091",
      username: "admin",
      password: "adminadmin",
      priority: 0,
      enabled: true
    )
    Thread.current[:transmission_sessions] = {}
    Thread.current[:transmission_protocols] = {}
    torrent_data = {
      "info" => {
        "name" => "Transmission Book.epub",
        "piece length" => 16384,
        "pieces" => "s" * 20,
        "length" => 512
      }
    }.bencode
    @selected_result.update!(download_url: "http://prowlarr:9696/api/v1/indexer/download/123")

    VCR.turned_off do
      stub_request(:post, "http://localhost:9091/transmission/rpc")
        .with do |request|
          body = JSON.parse(request.body)
          body["jsonrpc"] == "2.0" &&
            body["method"] == "session_get" &&
            body["params"] == {} &&
            body["id"] == 1
        end
        .to_return(
          {
            status: 409,
            headers: { "x-transmission-session-id" => "session-id" },
            body: { "result" => "session", "arguments" => {} }.to_json
          },
          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "jsonrpc" => "2.0", "result" => { "version" => "4.1.1" }, "id" => 1 }.to_json
          }
        )
      stub_request(:get, "http://prowlarr:9696/api/v1/indexer/download/123")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/x-bittorrent" },
          body: torrent_data
        )
      stub_request(:post, "http://localhost:9091/transmission/rpc")
        .with do |request|
          body = JSON.parse(request.body)
          body["jsonrpc"] == "2.0" &&
            body["method"] == "torrent_get" &&
            body["params"] == { "ids" => "all", "fields" => [ "hash_string" ] } &&
            body["id"] == 1
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "jsonrpc" => "2.0", "result" => { "torrents" => [] }, "id" => 1 }.to_json
        )
      stub_request(:post, "http://localhost:9091/transmission/rpc")
        .with do |request|
          body = JSON.parse(request.body)
          body["jsonrpc"] == "2.0" &&
            body["method"] == "torrent_add" &&
            body["params"]["metainfo"] == Base64.strict_encode64(torrent_data) &&
            !body["params"].key?("filename") &&
            body["id"] == 1
        end
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "jsonrpc" => "2.0", "result" => { "torrent_added" => { "hash_string" => "transmission-hash" } }, "id" => 1 }.to_json
        )

      DownloadJob.perform_now(@download.id)
      @download.reload

      assert @download.downloading?
      assert_equal transmission.id.to_s, @download.download_client_id
      assert_equal "transmission-hash", @download.external_id
      assert_equal "torrent", @download.download_type
    end
  end

  test "does not blocklist when Transmission cannot fetch the torrent" do
    use_transmission_client!
    @selected_result.update!(download_url: nil, magnet_url: "magnet:?xt=urn:btih:abcdef")

    VCR.turned_off do
      stub_transmission_jsonrpc_handshake
      stub_transmission_empty_torrent_list
      stub_request(:post, "http://localhost:9091/transmission/rpc")
        .with { |request| transmission_jsonrpc?(request, method: "torrent_add") }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            "jsonrpc" => "2.0",
            "error" => {
              "code" => 7,
              "message" => "HTTP error from backend service",
              "data" => { "error_string" => "Couldn't fetch torrent: No Response (0)" }
            },
            "id" => 1
          }.to_json
        )

      DownloadJob.perform_now(@download.id)
    end

    assert @download.reload.failed?
    assert_equal "", @download.external_id.to_s
    assert @request.reload.attention_needed?
    assert_includes @request.issue_description, "Couldn't fetch torrent"
    assert_not @selected_result.reload.blocklisted?
  end

  test "does not blocklist when Transmission returns a transient HTTP status" do
    use_transmission_client!
    @selected_result.update!(download_url: nil, magnet_url: "magnet:?xt=urn:btih:abcdef")

    VCR.turned_off do
      stub_transmission_jsonrpc_handshake
      stub_transmission_empty_torrent_list
      stub_request(:post, "http://localhost:9091/transmission/rpc")
        .with { |request| transmission_jsonrpc?(request, method: "torrent_add") }
        .to_return(status: 503, headers: { "Content-Type" => "application/json" }, body: {}.to_json)

      DownloadJob.perform_now(@download.id)
    end

    assert @download.reload.failed?
    assert @request.reload.attention_needed?
    assert_not @selected_result.reload.blocklisted?
  end

  test "blocklists when Transmission rejects a corrupt torrent" do
    use_transmission_client!
    @selected_result.update!(download_url: nil, magnet_url: "magnet:?xt=urn:btih:abcdef")

    VCR.turned_off do
      stub_transmission_jsonrpc_handshake
      stub_transmission_empty_torrent_list
      stub_request(:post, "http://localhost:9091/transmission/rpc")
        .with { |request| transmission_jsonrpc?(request, method: "torrent_add") }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            "jsonrpc" => "2.0",
            "error" => { "code" => 2, "message" => "invalid or corrupt torrent file" },
            "id" => 1
          }.to_json
        )

      DownloadJob.perform_now(@download.id)
    end

    assert @download.reload.failed?
    assert @selected_result.reload.blocklisted?
    assert_includes @request.reload.issue_description, "invalid or corrupt torrent file"
  end

  test "auto-selects the next candidate when Transmission rejects a corrupt torrent" do
    use_transmission_client!
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 50)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    @selected_result.update!(download_url: nil, magnet_url: "magnet:?xt=urn:btih:abcdef")
    fallback = search_results(:pending_result)
    fallback.update!(title: "Another Author - The Pending Ebook English EPUB", confidence_score: 95, detected_language: "en")

    VCR.turned_off do
      stub_transmission_jsonrpc_handshake
      stub_transmission_empty_torrent_list
      stub_request(:post, "http://localhost:9091/transmission/rpc")
        .with { |request| transmission_jsonrpc?(request, method: "torrent_add") }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            "jsonrpc" => "2.0",
            "error" => { "code" => 2, "message" => "invalid or corrupt torrent file" },
            "id" => 1
          }.to_json
        )

      assert_enqueued_with(job: DownloadJob) do
        DownloadJob.perform_now(@download.id)
      end
    end

    assert @download.reload.failed?
    assert @selected_result.reload.blocklisted?
    assert fallback.reload.selected?
    assert @request.reload.downloading?
    assert_not @request.attention_needed?
  end

  test "auto-selects the next candidate when Transmission cannot fetch a missing torrent" do
    use_transmission_client!
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 50)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    @selected_result.update!(download_url: nil, magnet_url: "magnet:?xt=urn:btih:abcdef")
    fallback = search_results(:pending_result)
    fallback.update!(title: "Another Author - The Pending Ebook English EPUB", confidence_score: 95, detected_language: "en")

    VCR.turned_off do
      stub_transmission_jsonrpc_handshake
      stub_transmission_empty_torrent_list
      stub_request(:post, "http://localhost:9091/transmission/rpc")
        .with { |request| transmission_jsonrpc?(request, method: "torrent_add") }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            "jsonrpc" => "2.0",
            "error" => { "code" => 7, "message" => "HTTP error from backend service",
              "data" => { "error_string" => "Couldn't fetch torrent: Not Found (404)" } },
            "id" => 1
          }.to_json
        )

      assert_enqueued_with(job: DownloadJob) do
        DownloadJob.perform_now(@download.id)
      end
    end

    assert @download.reload.failed?
    assert @selected_result.reload.blocklisted?
    assert fallback.reload.selected?
    assert @request.reload.downloading?
    assert_not @request.attention_needed?
  end

  test "does not blocklist when qBittorrent add returns a transient HTTP status" do
    @selected_result.update!(
      download_url: nil,
      magnet_url: "magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
    )

    VCR.turned_off do
      stub_qbittorrent_connection("http://localhost:8080")
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(
          status: 503,
          headers: { "Content-Type" => "application/json" },
          body: { "error" => "unavailable" }.to_json
        )

      DownloadJob.perform_now(@download.id)
    end

    assert @download.reload.failed?
    assert @request.reload.attention_needed?
    assert_not @selected_result.reload.blocklisted?
  end

  test "blocklists when qBittorrent add returns a 400 rejection" do
    @selected_result.update!(
      download_url: nil,
      magnet_url: "magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
    )

    VCR.turned_off do
      stub_qbittorrent_connection("http://localhost:8080")
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 400, headers: { "Content-Type" => "text/plain" }, body: "Fails to add torrent")

      DownloadJob.perform_now(@download.id)
    end

    assert @download.reload.failed?
    assert @selected_result.reload.blocklisted?
  end

  test "does not blocklist when qBittorrent unguarded torrent fetch fails with a transient HTTP status" do
    @selected_result.update!(
      download_url: "http://prowlarr:9696/api/v1/indexer/download/503?apikey=secret-prowlarr-key",
      magnet_url: nil
    )

    VCR.turned_off do
      without_qbittorrent_sleep do
        stub_qbittorrent_connection("http://localhost:8080")
        stub_request(:get, "http://localhost:8080/api/v2/app/webapiVersion")
          .to_return(status: 200, body: "2.8.3")
        stub_request(:get, "http://prowlarr:9696/api/v1/indexer/download/503?apikey=secret-prowlarr-key")
          .to_return(status: 503, body: "Service Unavailable")
        stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
          .to_return(status: 200, body: "Ok.")
        stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [].to_json
          )
        stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
          .to_return(status: 200, body: "")

        DownloadJob.perform_now(@download.id)
      end
    end

    assert @download.reload.failed?
    assert @request.reload.attention_needed?
    assert_not @selected_result.reload.blocklisted?
    assert_includes @request.issue_description, "Torrent source returned HTTP 503"
    assert_not_includes @request.issue_description, "secret-prowlarr-key"
  end

  test "blocklists when qBittorrent unguarded torrent fetch returns 404 and URL fallback finds no torrent" do
    @selected_result.update!(
      download_url: "http://prowlarr:9696/api/v1/indexer/download/404",
      magnet_url: nil
    )

    VCR.turned_off do
      without_qbittorrent_sleep do
        stub_qbittorrent_connection("http://localhost:8080")
        stub_request(:get, "http://localhost:8080/api/v2/app/webapiVersion")
          .to_return(status: 200, body: "2.8.3")
        stub_request(:get, "http://prowlarr:9696/api/v1/indexer/download/404")
          .to_return(status: 404, body: "Not Found")
        stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
          .to_return(status: 200, body: "Ok.")
        stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [].to_json
          )
        stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
          .to_return(status: 200, body: "")

        DownloadJob.perform_now(@download.id)
      end
    end

    assert @download.reload.failed?
    assert @selected_result.reload.blocklisted?
  end

  test "uses book metadata as usenet job name for sabnzbd" do
    @client.destroy!
    sabnzbd = DownloadClient.create!(
      name: "Test SABnzbd",
      client_type: "sabnzbd",
      url: "http://localhost:8080",
      api_key: "test-api-key-12345",
      priority: 0,
      enabled: true
    )
    @selected_result.update!(
      magnet_url: nil,
      download_url: "http://prowlarr:9696/11/download?apikey=secret&file=The+Pending+Ebook",
      seeders: nil
    )

    logger = build_test_logger

    Rails.stub(:logger, logger) do
      VCR.turned_off do
        stub_request(:get, "http://localhost:8080/api")
          .with(query: hash_including(
            "mode" => "get_cats",
            "apikey" => "test-api-key-12345",
            "output" => "json"
          ))
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "categories" => [ "*" ] }.to_json
          )

        request_stub = stub_request(:get, "http://localhost:8080/api")
          .with(query: hash_including(
            "mode" => "addurl",
            "name" => "http://prowlarr:9696/11/download?apikey=secret&file=The+Pending+Ebook",
            "nzbname" => "Another Author - The Pending Ebook",
            "apikey" => "test-api-key-12345",
            "output" => "json"
          ))
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "status" => true, "nzo_ids" => [ "SABnzbd_nzo_12345" ] }.to_json
          )

        DownloadJob.perform_now(@download.id)

        assert_requested request_stub
      end
    end

    @download.reload
    assert @download.downloading?
    assert_equal sabnzbd.id.to_s, @download.download_client_id
    assert_equal "SABnzbd_nzo_12345", @download.external_id
    assert_equal "usenet", @download.download_type

    log_output = logger.messages.join("\n")
    assert_includes log_output, "apikey=[REDACTED]"
    assert_includes log_output, "file=The+Pending+Ebook"
    assert_not_includes log_output, "apikey=secret"
  end

  test "dispatches a manual NZB URL unchanged to the highest-priority healthy usenet client without logging secrets" do
    @client.destroy!
    high_priority = DownloadClient.create!(
      name: "High Priority SABnzbd",
      client_type: "sabnzbd",
      url: "http://sab-high.test:8080",
      api_key: "high-api-key",
      priority: 0,
      enabled: true
    )
    DownloadClient.create!(
      name: "Low Priority SABnzbd",
      client_type: "sabnzbd",
      url: "http://sab-low.test:8080",
      api_key: "low-api-key",
      priority: 10,
      enabled: true
    )
    signed_url = "https://alice:password@downloads.example/release/123?custom_secret=opaque&X-Amz-Signature=very-secret"
    manual_result = @request.search_results.create!(
      guid: "manual-nzb:#{Digest::SHA256.hexdigest(signed_url)}",
      title: "Manual NZB for #{@request.book.display_name}",
      indexer: "Manual NZB",
      source: SearchResult::SOURCE_MANUAL_NZB,
      download_url: signed_url,
      magnet_url: nil,
      seeders: nil,
      status: :selected
    )
    @download.update!(search_result: manual_result)
    logger = build_test_logger

    VCR.turned_off do
      high_connection = stub_request(:get, "http://sab-high.test:8080/api")
        .with(query: hash_including(
          "mode" => "get_cats",
          "apikey" => "high-api-key",
          "output" => "json"
        ))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "categories" => [ "*" ] }.to_json
        )
      low_connection = stub_request(:get, "http://sab-low.test:8080/api")
        .with(query: hash_including("mode" => "get_cats"))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "categories" => [ "*" ] }.to_json
        )
      submission = stub_request(:get, "http://sab-high.test:8080/api")
        .with(query: hash_including(
          "mode" => "addurl",
          "name" => signed_url,
          "nzbname" => "Another Author - The Pending Ebook",
          "apikey" => "high-api-key",
          "output" => "json"
        ))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "status" => true, "nzo_ids" => [ "SABnzbd_manual_123" ] }.to_json
        )

      Rails.stub(:logger, logger) do
        DownloadJob.perform_now(@download.id)
      end

      assert_requested high_connection, times: 1
      assert_not_requested low_connection
      assert_requested submission, times: 1
    end

    @download.reload
    assert @download.downloading?
    assert_equal high_priority.id.to_s, @download.download_client_id
    assert_equal "SABnzbd_manual_123", @download.external_id
    assert_equal "usenet", @download.download_type

    log_output = logger.messages.join("\n")
    assert_includes log_output, "[REDACTED MANUAL NZB URL]"
    assert_not_includes log_output, "alice"
    assert_not_includes log_output, "password"
    assert_not_includes log_output, "opaque"
    assert_not_includes log_output, "very-secret"
  end

  test "rejects manual NZB URLs targeting link-local services before client selection" do
    blocked_url = "http://169.254.169.254/latest/meta-data?token=very-secret"
    manual_result = @request.search_results.create!(
      guid: "manual-nzb:#{Digest::SHA256.hexdigest(blocked_url)}",
      title: "Manual NZB for #{@request.book.display_name}",
      indexer: "Manual NZB",
      source: SearchResult::SOURCE_MANUAL_NZB,
      download_url: blocked_url,
      magnet_url: nil,
      seeders: nil,
      status: :selected
    )
    @download.update!(search_result: manual_result)
    SettingsService.set(:auto_select_enabled, false)
    logger = build_test_logger

    Rails.stub(:logger, logger) do
      DownloadJob.perform_now(@download.id)
    end

    assert @download.reload.failed?
    assert manual_result.reload.blocklisted?
    assert_includes @request.reload.issue_description, "blocked or invalid destination"

    log_output = logger.messages.join("\n")
    assert_not_includes log_output, blocked_url
    assert_not_includes log_output, "very-secret"
  end

  test "rejects a manual replacement while a client dispatch is in flight" do
    @client.destroy!
    DownloadClient.create!(
      name: "Test SABnzbd",
      client_type: "sabnzbd",
      url: "http://localhost:8080",
      api_key: "test-api-key-12345",
      priority: 0,
      enabled: true
    )
    @selected_result.update!(
      magnet_url: nil,
      download_url: "https://indexer.example/old.nzb",
      seeders: nil,
      status: :selected
    )
    replacement_url = "https://downloads.example/replacement.nzb"
    replacement_error = nil

    VCR.turned_off do
      stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "get_cats"))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "categories" => [ "*" ] }.to_json
        )
      submission = stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "addurl", "name" => "https://indexer.example/old.nzb"))
        .to_return do
          replacement_error = assert_raises(ArgumentError) do
            @request.reload.add_manual_nzb!(replacement_url)
          end
          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "status" => true, "nzo_ids" => [ "SABnzbd_nzo_current" ] }.to_json
          }
        end

      DownloadJob.perform_now(@download.id)

      assert_requested submission
    end

    assert_match(/dispatch is in progress/, replacement_error.message)
    assert_nil @request.reload.search_results.find_by(download_url: replacement_url)
    assert @selected_result.reload.selected?
    assert @download.reload.downloading?
    assert_equal "SABnzbd_nzo_current", @download.external_id
  end

  test "cleans up a custom client dispatch that loses ownership before finalization" do
    @download.update!(status: :downloading, download_type: "dispatching")
    removed_ids = []
    claimed_download = @download
    client = Object.new
    client.define_singleton_method(:add_torrent) do |_url, _options = {}|
      claimed_download.update!(status: :failed)
      "stale-torrent-hash"
    end
    client.define_singleton_method(:remove_torrent) do |external_id, delete_files:|
      removed_ids << [ external_id, delete_files ]
      true
    end

    DownloadClientSelector.stub(:for_torrent, @client) do
      @client.stub(:adapter, client) do
        DownloadJob.new.send(
          :send_to_torrent_client,
          @download,
          @selected_result,
          "magnet:?xt=urn:btih:#{'c' * 40}"
        )
      end
    end

    assert @download.reload.failed?
    assert_nil @download.external_id
    assert_equal [ [ "stale-torrent-hash", true ] ], removed_ids
  end

  test "sends selected newznab result directly to a usenet client" do
    @client.destroy!
    sabnzbd = DownloadClient.create!(
      name: "Test SABnzbd",
      client_type: "sabnzbd",
      url: "http://localhost:8080",
      api_key: "test-api-key-12345",
      priority: 0,
      enabled: true
    )
    newznab_result = @request.search_results.create!(
      guid: "newznab-guid-123",
      title: "Newznab Ebook Result",
      indexer: "NZBHydra Books",
      source: SearchResult::SOURCE_NEWZNAB,
      download_url: "http://nzbhydra:5076/getnzb/api/123?apikey=secret",
      magnet_url: nil,
      seeders: nil,
      status: :selected
    )
    @download.update!(search_result: newznab_result)

    VCR.turned_off do
      stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including(
          "mode" => "get_cats",
          "apikey" => "test-api-key-12345",
          "output" => "json"
        ))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "categories" => [ "*" ] }.to_json
        )

      request_stub = stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including(
          "mode" => "addurl",
          "name" => "http://nzbhydra:5076/getnzb/api/123?apikey=secret",
          "nzbname" => "Another Author - The Pending Ebook",
          "apikey" => "test-api-key-12345",
          "output" => "json"
        ))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "status" => true, "nzo_ids" => [ "SABnzbd_nzo_newznab" ] }.to_json
        )

      DownloadJob.perform_now(@download.id)

      assert_requested request_stub
    end

    @download.reload
    assert @download.downloading?
    assert_equal sabnzbd.id.to_s, @download.download_client_id
    assert_equal "SABnzbd_nzo_newznab", @download.external_id
    assert_equal "usenet", @download.download_type
  end

  test "skips non-existent downloads" do
    assert_nothing_raised do
      DownloadJob.perform_now(999999)
    end
  end

  test "sanitize_filename preserves extension when truncating long filenames" do
    job = DownloadJob.new

    long_name = "A" * 250 + ".epub"
    result = job.send(:sanitize_filename, long_name)

    assert result.length <= 200
    assert result.end_with?(".epub"), "Extension should be preserved after truncation"
  end

  test "sanitize_filename handles filenames under max length" do
    job = DownloadJob.new

    short_name = "Short Book Title.epub"
    result = job.send(:sanitize_filename, short_name)

    assert_equal "Short Book Title.epub", result
  end

  test "sanitize_filename removes invalid characters" do
    job = DownloadJob.new

    name_with_invalid = "Book: A \"Test\" Title?.epub"
    result = job.send(:sanitize_filename, name_with_invalid)

    assert_not_includes result, ":"
    assert_not_includes result, "\""
    assert_not_includes result, "?"
    assert result.end_with?(".epub")
  end

  test "z-library download completes via direct http download" do
    setup_zlibrary_download

    VCR.turned_off do
      ZLibraryClient.stub :get_download_url, "https://download.z-library.sk/books/test-book.epub" do
        stub_request(:get, "https://download.z-library.sk/books/test-book.epub")
          .to_return(status: 200, body: "PK\x03\x04" + ("x" * 1024), headers: { "Content-Type" => "application/epub+zip" })

        DownloadJob.perform_now(@zlibrary_download.id)
      end
    end

    @zlibrary_download.reload
    assert @zlibrary_download.completed?
    assert_equal "direct", @zlibrary_download.download_type
  end

  test "Project Gutenberg download completes via direct http download" do
    Dir.mktmpdir do |dir|
      setup_gutenberg_download(output_path: dir)

      VCR.turned_off do
        stub_request(:get, "https://www.gutenberg.org/ebooks/1342.epub3.images")
          .with(query: hash_including("download" => "1"))
          .to_return(status: 200, body: "PK\x03\x04" + ("x" * 1024), headers: { "Content-Type" => "application/epub+zip" })

        DownloadJob.perform_now(@gutenberg_download.id)
      end

      @gutenberg_download.reload
      @gutenberg_request.reload
      assert @gutenberg_download.completed?
      assert_equal "direct", @gutenberg_download.download_type
      assert @gutenberg_request.completed?
      assert File.exist?(@gutenberg_download.download_path)
      assert_equal "Austen, Jane - Pride and Prejudice.epub", File.basename(@gutenberg_download.download_path)
      assert_equal File.dirname(@gutenberg_download.download_path), @gutenberg_request.book.file_path
      assert_equal 0o640, File.stat(@gutenberg_download.download_path).mode & 0o777
    end
  end

  test "direct ebook download fills filename template series variables" do
    Dir.mktmpdir do |dir|
      setup_gutenberg_download(output_path: dir)
      book = @gutenberg_request.book
      book.update!(
        title: "The Final Empire",
        author: "Brandon Sanderson",
        series: "Mistborn",
        series_position: "1",
        year: 2006
      )
      SettingsService.set(:ebook_path_template, "{author}/{series/}{seriesNum:00 - }{title} ({year})")
      SettingsService.set(:ebook_filename_template, "{author} - {series - }{seriesNum:00 - }{title}")

      VCR.turned_off do
        stub_request(:get, "https://www.gutenberg.org/ebooks/1342.epub3.images")
          .with(query: hash_including("download" => "1"))
          .to_return(
            status: 200,
            body: "PK\x03\x04" + ("x" * 1024),
            headers: { "Content-Type" => "application/epub+zip" }
          )

        DownloadJob.perform_now(@gutenberg_download.id)
      end

      @gutenberg_download.reload
      @gutenberg_request.reload
      book.reload
      folder = File.join(dir, "Brandon Sanderson", "Mistborn", "01 - The Final Empire (2006)")
      filename = "Brandon Sanderson - Mistborn - 01 - The Final Empire.epub"
      published = File.join(folder, filename)

      assert @gutenberg_download.completed?, @gutenberg_request.issue_description
      assert_equal folder, book.file_path
      assert_equal published, @gutenberg_download.download_path
      assert_equal filename, File.basename(@gutenberg_download.download_path)
      assert File.exist?(published)
    end
  end

  test "direct download preserves an existing destination with different bytes" do
    Dir.mktmpdir do |dir|
      setup_gutenberg_download(output_path: dir)
      destination = gutenberg_destination_path(dir)
      FileUtils.mkdir_p(File.dirname(destination))
      File.binwrite(destination, "existing-owner-bytes")

      VCR.turned_off do
        stub_request(:get, "https://www.gutenberg.org/ebooks/1342.epub3.images")
          .with(query: hash_including("download" => "1"))
          .to_return(
            status: 200,
            body: "PK\x03\x04" + ("new" * 256),
            headers: { "Content-Type" => "application/epub+zip" }
          )

        DownloadJob.perform_now(@gutenberg_download.id)
      end

      assert_equal "existing-owner-bytes", File.binread(destination)
      assert @gutenberg_download.reload.failed?
      assert @gutenberg_request.reload.attention_needed?
      assert_not @gutenberg_download.search_result.reload.blocklisted?
      assert_nil @gutenberg_request.book.reload.file_path
      assert_empty Dir.glob("#{destination}.*")
    end
  end

  test "direct download retry reuses an exact complete publication without a suffix" do
    Dir.mktmpdir do |dir|
      setup_gutenberg_download(output_path: dir)
      destination = gutenberg_destination_path(dir)
      bytes = "PK\x03\x04" + ("same" * 256)
      FileUtils.mkdir_p(File.dirname(destination))
      File.binwrite(destination, bytes)

      VCR.turned_off do
        stub_request(:get, "https://www.gutenberg.org/ebooks/1342.epub3.images")
          .with(query: hash_including("download" => "1"))
          .to_return(status: 200, body: bytes, headers: { "Content-Type" => "application/epub+zip" })

        DownloadJob.perform_now(@gutenberg_download.id)
      end

      assert @gutenberg_download.reload.completed?
      assert_equal destination, @gutenberg_download.download_path
      assert_equal File.dirname(destination), @gutenberg_request.book.reload.file_path
      assert_equal [ destination ], Dir.glob("#{destination}*")
      assert_equal bytes, File.binread(destination)
    end
  end

  test "an interrupted direct response never exposes partial bytes at the final path" do
    Dir.mktmpdir do |dir|
      setup_gutenberg_download(output_path: dir)
      destination = gutenberg_destination_path(dir)
      job = DownloadJob.new

      interrupted_download = lambda do |_result, _url, staged_file, **_options|
        staged_file.write("PK\x03\x04partial")
        staged_file.flush
        raise IOError, "simulated disk interruption"
      end

      job.stub(:download_file_via_http, interrupted_download) do
        job.perform(@gutenberg_download.id)
      end

      assert_not File.exist?(destination)
      assert @gutenberg_download.reload.failed?
      assert_nil @gutenberg_request.book.reload.file_path
      assert_empty Dir.glob(
        File.join(
          dir,
          DirectDownloadFileService::STAGING_DIRECTORY,
          DirectDownloadFileService::DIRECT_DOWNLOADS_DIRECTORY,
          "**",
          "download-*"
        )
      )
    end
  end

  test "direct download rejects a symbolic-link destination ancestor" do
    Dir.mktmpdir do |dir|
      Dir.mktmpdir do |outside|
        setup_gutenberg_download(output_path: dir)
        destination = gutenberg_destination_path(dir)
        author_directory = Pathname(destination).dirname.dirname
        File.symlink(outside, author_directory)

        VCR.turned_off do
          stub_request(:get, "https://www.gutenberg.org/ebooks/1342.epub3.images")
            .with(query: hash_including("download" => "1"))
            .to_return(
              status: 200,
              body: "PK\x03\x04" + ("x" * 1024),
              headers: { "Content-Type" => "application/epub+zip" }
            )

          DownloadJob.perform_now(@gutenberg_download.id)
        end

        assert @gutenberg_download.reload.failed?
        assert_empty Dir.children(outside)
        assert_nil @gutenberg_request.book.reload.file_path
      end
    end
  end

  test "direct download rejects a destination ancestor swapped before publication" do
    Dir.mktmpdir do |dir|
      Dir.mktmpdir do |outside|
        setup_gutenberg_download(output_path: dir)
        destination = gutenberg_destination_path(dir)
        original_copy = FileCopyService.method(:cp_io_noreplace)
        swap_then_copy = lambda do |source, path, root: nil, heartbeat: nil|
          parent = File.dirname(path)
          File.rename(parent, "#{parent}.moved")
          File.symlink(outside, parent)
          original_copy.call(source, path, root: root, heartbeat: heartbeat)
        end

        VCR.turned_off do
          stub_request(:get, "https://www.gutenberg.org/ebooks/1342.epub3.images")
            .with(query: hash_including("download" => "1"))
            .to_return(
              status: 200,
              body: "PK\x03\x04" + ("x" * 1024),
              headers: { "Content-Type" => "application/epub+zip" }
            )

          FileCopyService.stub(:cp_io_noreplace, swap_then_copy) do
            DownloadJob.perform_now(@gutenberg_download.id)
          end
        end

        assert @gutenberg_download.reload.failed?
        assert_empty Dir.children(outside)
        assert_nil @gutenberg_request.book.reload.file_path
      end
    end
  end

  test "direct download preserves a different Book acquisition winner" do
    Dir.mktmpdir do |dir|
      setup_gutenberg_download(output_path: dir)
      destination = gutenberg_destination_path(dir)
      winner_directory = File.dirname(destination)
      winner_file = File.join(winner_directory, "winner.epub")
      FileUtils.mkdir_p(winner_directory)
      File.binwrite(winner_file, "winner")
      @gutenberg_request.book.update!(file_path: winner_directory)

      VCR.turned_off do
        remote_download = stub_request(:get, "https://www.gutenberg.org/ebooks/1342.epub3.images")
          .with(query: hash_including("download" => "1"))
          .to_return(
            status: 200,
            body: "PK\x03\x04" + ("x" * 1024),
            headers: { "Content-Type" => "application/epub+zip" }
          )

        DownloadJob.perform_now(@gutenberg_download.id)
        assert_not_requested remote_download
      end

      assert_equal winner_directory, @gutenberg_request.book.reload.file_path
      assert_equal "winner", File.binread(winner_file)
      assert_not File.exist?(destination)
      assert @gutenberg_download.reload.failed?
      assert_not @gutenberg_download.search_result.reload.blocklisted?
    end
  end

  test "custom provider download acquires direct URL and completes via HTTP" do
    Dir.mktmpdir do |dir|
      setup_custom_provider_download(output_path: dir)

      VCR.turned_off do
        stub_request(:post, "http://provider.test/acquire")
          .with do |request|
            body = JSON.parse(request.body)
            body["provider_result_id"] == "custom-epub-1"
          end
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { download_type: "direct", direct_url: "https://files.test/custom-book.epub" }.to_json
          )

        stub_request(:get, "https://files.test/custom-book.epub")
          .to_return(status: 200, body: "PK\x03\x04" + ("x" * 1024), headers: { "Content-Type" => "application/epub+zip" })

        DownloadJob.perform_now(@custom_provider_download.id)
      end

      @custom_provider_download.reload
      @custom_provider_request.reload
      assert @custom_provider_download.completed?
      assert_equal "direct", @custom_provider_download.download_type
      assert @custom_provider_request.completed?
      assert File.exist?(@custom_provider_download.download_path)
      assert_equal "Provider Author - Custom Provider Book.epub", File.basename(@custom_provider_download.download_path)
    end
  end

  {
    "URL extension" => [ "book.fb2", "Custom Provider Book" ],
    "URL format parameter" => [ "book?format=fb2", "Custom Provider Book" ],
    "format hint" => [ "book", "Custom Provider Book [FB2]" ]
  }.each do |source, (filename, title)|
    test "custom provider downloads a FictionBook ebook using the #{source}" do
      Dir.mktmpdir do |dir|
        setup_custom_provider_download(output_path: dir)
        @custom_provider_download.search_result.update!(title: title)
        url = "https://files.test/#{filename}"
        declaration, document = file_fixture("test_ebook.fb2").binread.split("\n", 2)
        content = [ declaration, "<!-- #{'x' * 700} -->", document ].join("\n")

        VCR.turned_off do
          stub_request(:post, "http://provider.test/acquire").to_return_json(
            body: { download_type: "direct", direct_url: url }
          )
          stub_request(:get, url).to_return(status: 200, body: content, headers: { "Content-Type" => "application/x-fictionbook+xml" })

          DownloadJob.perform_now(@custom_provider_download.id)
        end

        assert @custom_provider_request.reload.completed?, @custom_provider_request.issue_description
        path = @custom_provider_download.reload.download_path
        assert_equal "Provider Author - Custom Provider Book.fb2", File.basename(path)
        assert_equal content, File.binread(path)
      end
    end
  end

  test "custom provider direct audiobook file downloads into audiobook output path" do
    Dir.mktmpdir do |dir|
      setup_custom_provider_audiobook_download(output_path: dir)

      VCR.turned_off do
        stub_request(:post, "http://provider.test/acquire")
          .with do |request|
            body = JSON.parse(request.body)
            body["provider_result_id"] == "custom-audio-1"
          end
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { download_type: "direct", direct_url: "https://files.test/custom-audiobook.m4b" }.to_json
          )

        stub_request(:get, "https://files.test/custom-audiobook.m4b")
          .to_return(status: 200, body: valid_m4b_audio, headers: { "Content-Type" => "audio/mp4" })

        DownloadJob.perform_now(@custom_provider_audiobook_download.id)
      end

      @custom_provider_audiobook_download.reload
      @custom_provider_audiobook_request.reload
      assert @custom_provider_audiobook_download.completed?
      assert_equal "direct", @custom_provider_audiobook_download.download_type
      assert @custom_provider_audiobook_request.completed?
      assert File.exist?(@custom_provider_audiobook_download.download_path)
      assert_equal "Provider Narrator - Custom Provider Audiobook.m4b", File.basename(@custom_provider_audiobook_download.download_path)
      assert_equal File.dirname(@custom_provider_audiobook_download.download_path), @custom_provider_audiobook_request.book.file_path
    end
  end

  test "custom provider direct WAV download reaches publication" do
    skip "ffprobe not available" unless system("ffprobe", "-version", out: File::NULL, err: File::NULL)

    AudiobookProbeService.reset_probe!
    Dir.mktmpdir do |dir|
      setup_custom_provider_audiobook_download(output_path: dir)

      VCR.turned_off do
        stub_request(:post, "http://provider.test/acquire")
          .to_return(status: 200, headers: { "Content-Type" => "application/json" },
            body: { download_type: "direct", direct_url: "https://files.test/book.wav" }.to_json)
        stub_request(:get, "https://files.test/book.wav")
          .to_return(status: 200, body: valid_wav_audio, headers: { "Content-Type" => "audio/wav" })

        DownloadJob.perform_now(@custom_provider_audiobook_download.id)
      end

      assert @custom_provider_audiobook_download.reload.completed?
      assert @custom_provider_audiobook_request.reload.completed?
      assert_equal valid_wav_audio, File.binread(@custom_provider_audiobook_download.download_path)
    end
  end

  test "Anna's Archive audiobook archive downloads into audiobook output path" do
    Dir.mktmpdir do |dir|
      audio_data = valid_mp3_audio
      zip_body = build_zip_archive(
        "chapter_01.mp3" => audio_data,
        "cover.png" => valid_png_image,
        "README.txt" => "Narrated by Example Reader\n"
      )
      setup_anna_archive_audiobook_download(output_path: dir, guid: Digest::MD5.hexdigest(zip_body))

      VCR.turned_off do
        AnnaArchiveClient.stub :get_download_url, "https://files.test/anna-audiobook.zip" do
          stub_request(:get, "https://files.test/anna-audiobook.zip")
            .to_return(status: 200, body: zip_body, headers: { "Content-Type" => "application/zip" })

          DownloadJob.perform_now(@anna_archive_audiobook_download.id)
        end
      end

      @anna_archive_audiobook_download.reload
      @anna_archive_audiobook_request.reload
      assert @anna_archive_audiobook_download.completed?
      assert_equal "direct", @anna_archive_audiobook_download.download_type
      assert @anna_archive_audiobook_request.completed?
      assert_equal @anna_archive_audiobook_request.book.file_path, @anna_archive_audiobook_download.download_path
      assert File.exist?(File.join(@anna_archive_audiobook_download.download_path, "chapter_01.mp3"))
      assert File.exist?(File.join(@anna_archive_audiobook_download.download_path, "cover.png"))
      assert_equal "Narrated by Example Reader\n",
        File.read(File.join(@anna_archive_audiobook_download.download_path, "README.txt"))
    end
  end

  test "Anna's Archive ZIP cannot bypass archive extraction with an audio URL suffix" do
    Dir.mktmpdir do |dir|
      zip_body = build_zip_archive("chapter_01.mp3" => valid_mp3_audio)
      setup_anna_archive_audiobook_download(output_path: dir, guid: Digest::MD5.hexdigest(zip_body))

      VCR.turned_off do
        AnnaArchiveClient.stub :get_download_url, "https://files.test/disguised.mp3" do
          stub_request(:get, "https://files.test/disguised.mp3")
            .to_return(status: 200, body: zip_body, headers: { "Content-Type" => "application/octet-stream" })

          DownloadJob.perform_now(@anna_archive_audiobook_download.id)
        end
      end

      assert @anna_archive_audiobook_download.reload.completed?
      assert File.exist?(File.join(@anna_archive_audiobook_download.download_path, "chapter_01.mp3"))
    end
  end

  test "Anna's Archive rejects unsafe archive entries before publication" do
    Dir.mktmpdir do |dir|
      zip_body = build_zip_archive(
        "chapter_01.mp3" => valid_mp3_audio,
        "payload.html" => "<script>malicious()</script>",
        "nested/payload.zip" => "PK\x03\x04nested"
      )
      setup_anna_archive_audiobook_download(output_path: dir, guid: Digest::MD5.hexdigest(zip_body))

      VCR.turned_off do
        AnnaArchiveClient.stub :get_download_url, "https://files.test/anna-audiobook.zip" do
          stub_request(:get, "https://files.test/anna-audiobook.zip")
            .to_return(status: 200, body: zip_body, headers: { "Content-Type" => "application/zip" })

          DownloadJob.perform_now(@anna_archive_audiobook_download.id)
        end
      end

      assert @anna_archive_audiobook_download.reload.failed?
      assert_includes @anna_archive_audiobook_request.reload.issue_description, "unsupported file type"
      assert_nil @anna_archive_audiobook_request.book.reload.file_path
    end
  end

  test "Anna's Archive rejects companion files whose contents do not match their extension" do
    Dir.mktmpdir do |dir|
      zip_body = build_zip_archive(
        "chapter_01.mp3" => valid_mp3_audio,
        "cover.jpg" => "<html><script>malicious()</script></html>"
      )
      setup_anna_archive_audiobook_download(output_path: dir, guid: Digest::MD5.hexdigest(zip_body))

      VCR.turned_off do
        AnnaArchiveClient.stub :get_download_url, "https://files.test/anna-audiobook.zip" do
          stub_request(:get, "https://files.test/anna-audiobook.zip")
            .to_return(status: 200, body: zip_body, headers: { "Content-Type" => "application/zip" })

          DownloadJob.perform_now(@anna_archive_audiobook_download.id)
        end
      end

      assert @anna_archive_audiobook_download.reload.failed?
      assert_includes @anna_archive_audiobook_request.reload.issue_description, "invalid companion file"
      assert_nil @anna_archive_audiobook_request.book.reload.file_path
    end
  end

  test "Anna's Archive rejects a direct archive that does not match its advertised MD5" do
    Dir.mktmpdir do |dir|
      zip_body = build_zip_archive("chapter_01.mp3" => valid_mp3_audio)
      setup_anna_archive_audiobook_download(output_path: dir, guid: "00000000000000000000000000000000")

      VCR.turned_off do
        AnnaArchiveClient.stub :get_download_url, "https://files.test/substituted.zip" do
          stub_request(:get, "https://files.test/substituted.zip")
            .to_return(status: 200, body: zip_body, headers: { "Content-Type" => "application/zip" })

          DownloadJob.perform_now(@anna_archive_audiobook_download.id)
        end
      end

      download = @anna_archive_audiobook_download.reload
      assert download.failed?
      assert_includes @anna_archive_audiobook_request.reload.issue_description, "did not match the selected file"
      assert_nil download.direct_staging_path
      assert_nil @anna_archive_audiobook_request.book.reload.file_path
    end
  end

  test "Anna's Archive rejects insecure direct download URLs" do
    Dir.mktmpdir do |dir|
      setup_anna_archive_audiobook_download(output_path: dir)
      insecure_url = "http://files.test/anna-audiobook.zip"

      VCR.turned_off do
        AnnaArchiveClient.stub :get_download_url, insecure_url do
          insecure_request = stub_request(:get, insecure_url)

          DownloadJob.perform_now(@anna_archive_audiobook_download.id)

          assert_not_requested insecure_request
        end
      end

      assert @anna_archive_audiobook_download.reload.failed?
      assert_includes @anna_archive_audiobook_request.reload.issue_description, "insecure download URL"
    end
  end

  test "Anna's Archive rejects audiobook archives with invalid audio files" do
    Dir.mktmpdir do |dir|
      zip_body = build_zip_archive("chapter.mp3" => "not-audio-data")
      setup_anna_archive_audiobook_download(output_path: dir, guid: Digest::MD5.hexdigest(zip_body))

      VCR.turned_off do
        AnnaArchiveClient.stub :get_download_url, "https://files.test/not-an-audiobook.zip" do
          stub_request(:get, "https://files.test/not-an-audiobook.zip")
            .to_return(status: 200, body: zip_body, headers: { "Content-Type" => "application/zip" })

          DownloadJob.perform_now(@anna_archive_audiobook_download.id)
        end
      end

      assert @anna_archive_audiobook_download.reload.failed?
      assert_includes @anna_archive_audiobook_request.reload.issue_description, "does not contain valid supported audio files"
    end
  end

  test "Anna's Archive rejects audiobook torrents that would bypass archive validation" do
    Dir.mktmpdir do |dir|
      setup_anna_archive_audiobook_download(output_path: dir)
      magnet = "magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

      AnnaArchiveClient.stub :get_download_url, magnet do
        DownloadJob.perform_now(@anna_archive_audiobook_download.id)
      end

      assert @anna_archive_audiobook_download.reload.failed?
      assert_includes @anna_archive_audiobook_request.reload.issue_description, "verified post-download archive processing"
      assert_nil @anna_archive_audiobook_request.book.reload.file_path
    end
  end

  test "Anna's Archive dispatches signed torrent URLs to the torrent client" do
    Dir.mktmpdir do |dir|
      setup_anna_archive_audiobook_download(output_path: dir, book_type: :ebook)
      torrent_url = "https://example.com/download/audiobook.torrent?token=secret"

      VCR.turned_off do
        AnnaArchiveClient.stub :get_download_url, torrent_url do
          stub_qbittorrent_success(torrent_url: torrent_url)

          with_outbound_resolver(->(_host) { [ "203.0.113.10" ] }) do
            DownloadJob.perform_now(@anna_archive_audiobook_download.id)
          end
        end
      end

      assert @anna_archive_audiobook_download.reload.downloading?
      assert_equal "torrent", @anna_archive_audiobook_download.download_type
    end
  end

  test "Anna's Archive rejects torrent redirects to private addresses" do
    Dir.mktmpdir do |dir|
      setup_anna_archive_audiobook_download(output_path: dir, book_type: :ebook)
      torrent_url = "https://files.test/audiobook.torrent"
      private_url = "http://private.test/internal.torrent"

      VCR.turned_off do
        AnnaArchiveClient.stub :get_download_url, torrent_url do
          stub_qbittorrent_connection("http://localhost:8080")
          stub_request(:get, torrent_url).to_return(status: 302, headers: { "Location" => private_url })
          private_request = stub_request(:get, private_url)
          resolver = ->(host) { host == "private.test" ? [ "10.0.0.5" ] : [ "203.0.113.10" ] }

          with_outbound_resolver(resolver) do
            DownloadJob.perform_now(@anna_archive_audiobook_download.id)
          end

          assert_not_requested private_request
        end
      end

      assert @anna_archive_audiobook_download.reload.failed?
      assert_includes @anna_archive_audiobook_request.reload.issue_description, "Refused unsafe torrent source URL"
    end
  end

  test "Anna's Archive does not blocklist transient torrent source failures" do
    Dir.mktmpdir do |dir|
      setup_anna_archive_audiobook_download(output_path: dir, book_type: :ebook)
      torrent_url = "https://files.test/audiobook.torrent"

      VCR.turned_off do
        AnnaArchiveClient.stub :get_download_url, torrent_url do
          stub_qbittorrent_connection("http://localhost:8080")
          stub_request(:get, torrent_url).to_return(status: 503, body: "Unavailable")

          with_outbound_resolver(->(_host) { [ "203.0.113.10" ] }) do
            DownloadJob.perform_now(@anna_archive_audiobook_download.id)
          end
        end
      end

      assert @anna_archive_audiobook_download.reload.failed?
      assert @anna_archive_audiobook_request.reload.attention_needed?
      assert_not @anna_archive_audiobook_download.search_result.reload.blocklisted?
    end
  end

  test "Anna's Archive does not blocklist torrent source connection failures" do
    Dir.mktmpdir do |dir|
      setup_anna_archive_audiobook_download(output_path: dir, book_type: :ebook)
      torrent_url = "https://files.test/audiobook.torrent"

      VCR.turned_off do
        AnnaArchiveClient.stub :get_download_url, torrent_url do
          stub_qbittorrent_connection("http://localhost:8080")
          stub_request(:get, torrent_url).to_raise(Errno::ECONNREFUSED.new)

          with_outbound_resolver(->(_host) { [ "203.0.113.10" ] }) do
            DownloadJob.perform_now(@anna_archive_audiobook_download.id)
          end
        end
      end

      assert @anna_archive_audiobook_download.reload.failed?
      assert @anna_archive_audiobook_request.reload.attention_needed?
      assert_not @anna_archive_audiobook_download.search_result.reload.blocklisted?
    end
  end

  test "Anna's Archive rejects malformed torrent redirects through the download lifecycle" do
    Dir.mktmpdir do |dir|
      setup_anna_archive_audiobook_download(output_path: dir, book_type: :ebook)
      torrent_url = "https://files.test/audiobook.torrent"

      VCR.turned_off do
        AnnaArchiveClient.stub :get_download_url, torrent_url do
          stub_qbittorrent_connection("http://localhost:8080")
          stub_request(:get, torrent_url).to_return(status: 302, headers: { "Location" => "http://[" })

          with_outbound_resolver(->(_host) { [ "203.0.113.10" ] }) do
            DownloadJob.perform_now(@anna_archive_audiobook_download.id)
          end
        end
      end

      assert @anna_archive_audiobook_download.reload.failed?
      assert_includes @anna_archive_audiobook_request.reload.issue_description, "Invalid torrent source redirect"
    end
  end

  test "custom provider torrent acquisition dispatches magnet to torrent client" do
    Dir.mktmpdir do |dir|
      setup_custom_provider_download(output_path: dir)
      magnet = "magnet:?xt=urn:btih:#{"a" * 40}"

      VCR.turned_off do
        stub_request(:post, "http://provider.test/acquire")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { download_type: "torrent", magnet_url: magnet }.to_json
          )
        stub_qbittorrent_connection("http://localhost:8080")
        stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
          .to_return(status: 200, body: "Ok.")
        stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [ { "hash" => "a" * 40, "name" => "Custom Torrent", "progress" => 0, "state" => "downloading", "size" => 1000, "content_path" => "/downloads/Custom Torrent" } ].to_json
          )

        DownloadJob.perform_now(@custom_provider_download.id)
      end

      @custom_provider_download.reload
      assert @custom_provider_download.downloading?
      assert_equal "torrent", @custom_provider_download.download_type
      assert_equal "a" * 40, @custom_provider_download.external_id
    end
  end

  test "custom provider usenet acquisition dispatches NZB URL to usenet client" do
    Dir.mktmpdir do |dir|
      setup_custom_provider_download(output_path: dir)
      @client.destroy!
      DownloadClient.create!(
        name: "Test SABnzbd",
        client_type: "sabnzbd",
        url: "http://localhost:8080",
        api_key: "test-api-key-12345",
        priority: 0,
        enabled: true
      )

      VCR.turned_off do
        stub_request(:post, "http://provider.test/acquire")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { download_type: "usenet", nzb_url: "https://files.test/custom-book.nzb" }.to_json
          )
        stub_request(:get, "http://localhost:8080/api")
          .with(query: hash_including("mode" => "get_cats"))
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "categories" => [ "*" ] }.to_json
          )
        stub_request(:get, "http://localhost:8080/api")
          .with(query: hash_including(
            "mode" => "addurl",
            "name" => "https://files.test/custom-book.nzb"
          ))
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "status" => true, "nzo_ids" => [ "SABnzbd_nzo_67890" ] }.to_json
          )

        DownloadJob.perform_now(@custom_provider_download.id)
      end

      @custom_provider_download.reload
      assert @custom_provider_download.downloading?
      assert_equal "usenet", @custom_provider_download.download_type
      assert_equal "SABnzbd_nzo_67890", @custom_provider_download.external_id
    end
  end

  test "custom provider acquisition with unsupported artifact type fails with attention" do
    Dir.mktmpdir do |dir|
      setup_custom_provider_download(output_path: dir)

      VCR.turned_off do
        stub_request(:post, "http://provider.test/acquire")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { download_type: "ftp", direct_url: "ftp://files.test/book.epub" }.to_json
          )

        DownloadJob.perform_now(@custom_provider_download.id)
      end

      @custom_provider_download.reload
      @custom_provider_request.reload
      assert @custom_provider_download.failed?
      assert @custom_provider_request.attention_needed?
    end
  end

  test "custom provider direct download to a private address is blocked by default" do
    Dir.mktmpdir do |dir|
      setup_custom_provider_download(output_path: dir)

      VCR.turned_off do
        stub_request(:post, "http://provider.test/acquire")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { download_type: "direct", direct_url: "http://192.168.1.5/book.epub" }.to_json
          )

        DownloadJob.perform_now(@custom_provider_download.id)
      end

      @custom_provider_download.reload
      @custom_provider_request.reload
      assert @custom_provider_download.failed?
      assert @custom_provider_request.attention_needed?
      assert_not_requested :get, "http://192.168.1.5/book.epub"
    end
  end

  test "custom provider direct download to a private address works when provider allows private network" do
    Dir.mktmpdir do |dir|
      setup_custom_provider_download(output_path: dir)
      @custom_provider_download.search_result.acquisition_provider.update!(allow_private_network: true)

      VCR.turned_off do
        stub_request(:post, "http://provider.test/acquire")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { download_type: "direct", direct_url: "http://192.168.1.5/custom-book.epub" }.to_json
          )
        stub_request(:get, "http://192.168.1.5/custom-book.epub")
          .to_return(status: 200, body: "PK\x03\x04" + ("x" * 1024), headers: { "Content-Type" => "application/epub+zip" })

        DownloadJob.perform_now(@custom_provider_download.id)
      end

      @custom_provider_download.reload
      assert @custom_provider_download.completed?
    end
  end

  test "custom provider publishes an AZW3 whose filename contains mobi" do
    Dir.mktmpdir do |dir|
      setup_custom_provider_download(output_path: dir)
      SettingsService.set(:ebook_filename_template, "{author} - {title}")
      @custom_provider_request.book.update!(title: "Mobility", author: "Lydia Kiesling")
      @custom_provider_download.search_result.update!(title: "Mobility")
      @custom_provider_download.search_result.acquisition_provider.update!(allow_private_network: true)
      azw3 = ("\0" * 60).b + "BOOKMOBI".b + ("x" * 64).b
      url = "http://192.168.1.5/books/Mobility.azw3"

      VCR.turned_off do
        stub_request(:post, "http://provider.test/acquire")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { download_type: "direct", direct_url: url }.to_json
          )
        stub_request(:get, url)
          .to_return(status: 200, body: azw3, headers: { "Content-Type" => "application/octet-stream" })

        DownloadJob.perform_now(@custom_provider_download.id)
      end

      @custom_provider_download.reload
      @custom_provider_request.reload
      assert @custom_provider_download.completed?, @custom_provider_request.issue_description
      assert @custom_provider_request.completed?
      assert_equal "Lydia Kiesling - Mobility.azw3", File.basename(@custom_provider_download.download_path)
      assert_equal azw3, File.binread(@custom_provider_download.download_path)
    end
  end

  test "custom provider direct download never follows metadata addresses even with private network allowed" do
    Dir.mktmpdir do |dir|
      setup_custom_provider_download(output_path: dir)
      @custom_provider_download.search_result.acquisition_provider.update!(allow_private_network: true)

      VCR.turned_off do
        stub_request(:post, "http://provider.test/acquire")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { download_type: "direct", direct_url: "http://169.254.169.254/latest/meta-data" }.to_json
          )

        DownloadJob.perform_now(@custom_provider_download.id)
      end

      @custom_provider_download.reload
      assert @custom_provider_download.failed?
      assert_not_requested :get, "http://169.254.169.254/latest/meta-data"
    end
  end

  test "direct download redirects to private addresses are blocked" do
    Dir.mktmpdir do |dir|
      setup_custom_provider_download(output_path: dir)

      VCR.turned_off do
        stub_request(:post, "http://provider.test/acquire")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { download_type: "direct", direct_url: "https://files.test/custom-book.epub" }.to_json
          )
        stub_request(:get, "https://files.test/custom-book.epub")
          .to_return(status: 302, headers: { "Location" => "http://10.0.0.5/internal-secret" })

        DownloadJob.perform_now(@custom_provider_download.id)
      end

      @custom_provider_download.reload
      assert @custom_provider_download.failed?
      assert_not_requested :get, "http://10.0.0.5/internal-secret"
    end
  end

  test "validate_direct_download_url rejects private addresses for non-custom sources" do
    error = assert_raises RuntimeError do
      DownloadJob.new.send(:validate_direct_download_url!, "http://127.0.0.1/book.epub")
    end

    assert_match(/Invalid direct download URL/, error.message)
  end

  test "infer_extension prefers a path format token over a surrounding mobi substring" do
    job = DownloadJob.new
    result = Struct.new(:title).new("Mobility")

    assert_equal "azw3", job.send(:infer_extension, "http://192.168.1.5/books/Mobility.azw3", result)
    assert_equal "azw3", job.send(:infer_extension, "http://192.168.1.5/mobi/Mobility.azw3?device=mobile", result)
    assert_equal "azw3", job.send(:infer_extension, "http://192.168.1.5/books/Mobility%2Eazw3", result)
    assert_equal "epub", job.send(:infer_extension, "https://www.gutenberg.org/ebooks/1342.epub3.images?download=1", result)
    assert_equal "epub", job.send(:infer_extension, "https://www.gutenberg.org/ebooks/1342.epub.noimages", result)
    assert_equal "mobi", job.send(:infer_extension, "https://www.gutenberg.org/ebooks/2.kf8.images", result)
    assert_equal "mobi", job.send(:infer_extension, "https://cdn.example/pdf/2.kindle.images", result)
  end

  test "infer_audiobook_extension requires format context for ambiguous words like opus" do
    job = DownloadJob.new
    result = Struct.new(:title)

    assert_nil job.send(:infer_audiobook_extension, "https://files.test/download", result.new("Live at the Opus House"))
    assert_equal "opus", job.send(:infer_audiobook_extension, "https://files.test/download", result.new("Book Title [OPUS]"))
    assert_equal "opus", job.send(:infer_audiobook_extension, "https://files.test/download", result.new("Book Title .opus"))
    assert_equal "mp3", job.send(:infer_audiobook_extension, "https://files.test/download", result.new("Book Title MP3 64kbps"))
    assert_equal "wma", job.send(:infer_audiobook_extension, "https://files.test/download", result.new("Book Title WMA"))
    assert_equal "mp3", job.send(:infer_audiobook_extension, "https://files.test/download", result.new("AA Milne - Winnie the Pooh [MP3]"))
    assert_equal "mp3", job.send(:infer_audiobook_extension, "https://files.test/download", result.new("[AA Milne] - Winnie the Pooh [MP3]"))
    assert_equal "mp3", job.send(:infer_audiobook_extension, "https://files.test/download", result.new("(AA Milne) - Winnie the Pooh [MP3]"))
    assert_nil job.send(:infer_audiobook_extension, "https://files.test/download", result.new("AA Milne - Winnie the Pooh"))
    assert_equal "aa", job.send(:infer_audiobook_extension, "https://files.test/download", result.new("Book Title [AA]"))
  end

  test "direct audiobook file extensions are the planner audio extensions" do
    planner = AudiobookBundleImportPlanner::KNOWN_AUDIO_EXTENSIONS

    assert_includes planner, "m4b"
    assert_equal planner, DownloadJob::DIRECT_AUDIOBOOK_FILE_EXTENSIONS
    assert_includes DownloadJob::DIRECT_AUDIOBOOK_FILE_EXTENSIONS, "m4b"
  end

  test "new audio formats still require a successful audio probe" do
    Tempfile.create([ "audio-probe", ".wav" ]) do |file|
      file.binmode
      file.write(valid_wav_audio)
      file.flush

      [ false, RemoteResult::Failed.new(RuntimeError.new("probe failed")) ].each do |result|
        AudiobookProbeService.probe = ->(_path) { result }
        assert_not DownloadJob.new.send(:valid_audiobook_signature?, file.path)
      end
    end
  end

  test "new audio formats reject playlists that refer to another audio file" do
    skip "ffprobe not available" unless system("ffprobe", "-version", out: File::NULL, err: File::NULL)

    AudiobookProbeService.reset_probe!
    Dir.mktmpdir do |directory|
      audio = File.join(directory, "book.wav")
      playlist = File.join(directory, "playlist.wav")
      File.binwrite(audio, valid_wav_audio)
      File.write(playlist, "ffconcat version 1.0\nfile book.wav\nduration 0.256\n" + ("# padding\n" * 256))

      assert DownloadJob.new.send(:valid_audiobook_signature?, audio)
      assert_not DownloadJob.new.send(:valid_audiobook_signature?, playlist)
    end
  end

  test "a mixed archive can contain MP3 and newly supported WAV audio" do
    Dir.mktmpdir do |directory|
      File.binwrite(File.join(directory, "chapter.mp3"), valid_mp3_audio)
      File.binwrite(File.join(directory, "chapter.wav"), valid_wav_audio)

      assert_nothing_raised { DownloadJob.new.send(:verify_extracted_audiobook!, directory) }
    end
  end

  test "rejects shallow ADIF AAC signatures as audiobook content" do
    Tempfile.create([ "audiobook", ".aac" ]) do |file|
      file.binmode
      file.write("ADIF" + SecureRandom.random_bytes(2.kilobytes))
      file.flush

      assert_not DownloadJob.new.send(:valid_audiobook_signature?, file.path)
    end
  end

  test "rejects audiobook archives with excessive audio file counts before probing" do
    Dir.mktmpdir do |directory|
      (DownloadJob::MAX_AUDIOBOOK_ARCHIVE_AUDIO_FILES + 1).times do |index|
        File.write(File.join(directory, "chapter-#{index}.mp3"), "")
      end

      error = assert_raises(RuntimeError) do
        DownloadJob.new.send(:verify_extracted_audiobook!, directory)
      end
      assert_includes error.message, "too many audio files"
    end
  end

  test "rejects Anna's Archive audiobook archives with excessive companion file counts" do
    Dir.mktmpdir do |directory|
      File.binwrite(File.join(directory, "chapter.mp3"), valid_mp3_audio)
      (DownloadJob::MAX_AUDIOBOOK_COMPANION_FILES + 1).times do |index|
        File.write(File.join(directory, "note-#{index}.txt"), "metadata")
      end

      error = assert_raises(RuntimeError) do
        DownloadJob.new.send(:verify_extracted_audiobook!, directory, verify_companions: true)
      end
      assert_includes error.message, "too many companion files"
    end
  end

  test "accepts printable UTF-8 text companions and rejects binary text" do
    Tempfile.create([ "notes", ".txt" ]) do |file|
      file.binmode
      file.write("Narrator: José\n")
      file.flush
      assert DownloadJob.new.send(:valid_audiobook_text?, file.path)

      file.rewind
      file.truncate(0)
      file.write("metadata\x00payload".b)
      file.flush
      assert_not DownloadJob.new.send(:valid_audiobook_text?, file.path)
    end
  end

  test "enforces the companion size limit after image sanitization" do
    Dir.mktmpdir do |directory|
      paths = 2.times.map do |index|
        File.join(directory, "cover-#{index}.png").tap { |path| File.binwrite(path, valid_png_image) }
      end
      sanitizer = lambda do |path, max_duration:|
        assert max_duration.positive?
        File.truncate(path, 60.megabytes)
        true
      end

      job = DownloadJob.new
      error = job.stub(:valid_audiobook_companion?, sanitizer) do
        assert_raises(RuntimeError) do
          job.send(:verify_audiobook_companions!, paths)
        end
      end
      assert_includes error.message, "companion files are too large"
    end
  end

  test "librivox download extracts audiobook zip into audiobook output path" do
    Dir.mktmpdir do |dir|
      setup_librivox_download(output_path: dir)
      audio_data = valid_mp3_audio
      zip_body = build_zip_archive("chapter_01.mp3" => audio_data)

      VCR.turned_off do
        stub_request(:get, "https://archive.org/compress/test_librivox/formats=64KBPS%20MP3")
          .to_return(
            status: 302,
            headers: {
              "Location" => "https://ia801600.us.archive.org/zip_dir.php?path=/35/items/test_librivox.zip&formats=64KBPS MP3"
            }
          )
        stub_request(:get, "https://ia801600.us.archive.org/zip_dir.php?path=/35/items/test_librivox.zip&formats=64KBPS%20MP3")
          .to_return(status: 200, body: zip_body, headers: { "Content-Type" => "application/zip" })

        DownloadJob.perform_now(@librivox_download.id)
      end

      @librivox_download.reload
      @librivox_request.reload
      assert @librivox_download.completed?
      assert_equal "direct", @librivox_download.download_type
      assert @librivox_request.completed?
      assert_equal @librivox_request.book.file_path, @librivox_download.download_path
      chapter = File.join(@librivox_download.download_path, "chapter_01.mp3")
      assert File.exist?(chapter)
      assert_equal 0o640, File.stat(chapter).mode & 0o777
    end
  end

  test "librivox archive uses an atomic per-title directory when audiobook output is flat" do
    Dir.mktmpdir do |dir|
      original_template = SettingsService.get(:audiobook_path_template)
      SettingsService.set(:audiobook_path_template, "")
      setup_librivox_download(output_path: dir)
      audio_data = valid_mp3_audio
      zip_body = build_zip_archive("chapter_01.mp3" => audio_data)

      VCR.turned_off do
        stub_request(:get, "https://archive.org/compress/test_librivox/formats=64KBPS%20MP3")
          .to_return(status: 200, body: zip_body, headers: { "Content-Type" => "application/zip" })

        DownloadJob.perform_now(@librivox_download.id)
      end

      destination = @librivox_download.reload.download_path
      assert @librivox_download.completed?
      assert_not_equal dir, destination
      assert_equal "Jane Austen - Test LibriVox Book", File.basename(destination)
      assert_equal audio_data, File.binread(File.join(destination, "chapter_01.mp3"))
    ensure
      SettingsService.set(:audiobook_path_template, original_template)
    end
  end

  test "librivox download rejects unsafe zip paths" do
    Dir.mktmpdir do |dir|
      setup_librivox_download(output_path: dir)
      zip_body = build_zip_archive("../escape.mp3" => "audio-data")

      VCR.turned_off do
        stub_request(:get, "https://archive.org/compress/test_librivox/formats=64KBPS%20MP3")
          .to_return(status: 200, body: zip_body, headers: { "Content-Type" => "application/zip" })

        DownloadJob.perform_now(@librivox_download.id)
      end

      @librivox_download.reload
      @librivox_request.reload
      assert @librivox_download.failed?
      assert @librivox_request.attention_needed?
      assert_not File.exist?(File.join(dir, "escape.mp3"))
    end
  end

  test "archive extraction heartbeats while traversing many small entries" do
    require "zip"

    Dir.mktmpdir do |destination|
      Tempfile.create([ "heartbeat-archive-", ".zip" ]) do |archive|
        archive.close
        Zip::File.open(archive.path, create: true) do |zipfile|
          zipfile.mkdir("disc-one")
          zipfile.mkdir("disc-two")
          zipfile.get_output_stream("chapter.mp3") { |stream| stream.write("audio") }
        end

        job = DownloadJob.new
        heartbeat_count = 0
        tick = -11.0
        clock = ->(*) { tick += 11.0 }
        heartbeat = lambda do |_download|
          heartbeat_count += 1
        end

        Process.stub(:clock_gettime, clock) do
          job.stub(:refresh_direct_download_heartbeat!, heartbeat) do
            File.open(archive.path, "rb") do |source|
              job.send(
                :extract_zip_to_directory,
                source,
                destination,
                output_root: destination,
                download: @download
              )
            end
          end
        end

        assert_operator heartbeat_count, :>=, 2
        assert_equal "audio", File.binread(File.join(destination, "chapter.mp3"))
      end
    end
  end

  test "z-library download rejects html error pages" do
    setup_zlibrary_download

    VCR.turned_off do
      ZLibraryClient.stub :get_download_url, "https://download.z-library.sk/books/test-book.epub" do
        stub_request(:get, "https://download.z-library.sk/books/test-book.epub")
          .to_return(status: 200, body: "<html><body>error</body></html>", headers: { "Content-Type" => "text/html" })

        DownloadJob.perform_now(@zlibrary_download.id)
      end
    end

    @zlibrary_download.reload
    @request.reload
    assert @zlibrary_download.failed?
    assert @request.attention_needed?
  end

  test "validate_direct_download_url rejects non-http schemes" do
    error = assert_raises RuntimeError do
      DownloadJob.new.send(:validate_direct_download_url!, "file:///tmp/book.epub")
    end

    assert_match /Invalid direct download URL/, error.message
  end

  test "validate_direct_download_url allows z-library hosts outside configured family" do
    setup_zlibrary_download

    uri = DownloadJob.new.send(:validate_direct_download_url!, "https://evil.example/book.epub", @request.search_results.selected.first)
    assert_equal "evil.example", uri.host
  end

  test "validate_direct_download_response_headers rejects html content types" do
    error = assert_raises RuntimeError do
      DownloadJob.new.send(
        :validate_direct_download_response_headers!,
        content_type: "text/html; charset=utf-8",
        content_length: "1024"
      )
    end

    assert_match /unexpected content type/i, error.message
  end

  test "validate_direct_download_response_headers rejects oversized downloads" do
    error = assert_raises RuntimeError do
      DownloadJob.new.send(
        :validate_direct_download_response_headers!,
        content_type: "application/epub+zip",
        content_length: (DownloadJob::MAX_DIRECT_DOWNLOAD_BYTES + 1).to_s
      )
    end

    assert_match /size limit/i, error.message
  end

  test "verify_downloaded_ebook rejects invalid pdf signature" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "broken.pdf")
      File.binwrite(path, "not a pdf")

      error = assert_raises RuntimeError do
        DownloadJob.new.send(:verify_downloaded_ebook!, path, expected_extension: "pdf")
      end

      assert_match /not a valid PDF/, error.message
    end
  end

  test "verify_downloaded_ebook rejects html and invalid epub and mobi files" do
    Dir.mktmpdir do |dir|
      html_path = File.join(dir, "book.epub")
      File.binwrite(html_path, "<!doctype html><html></html>")
      assert_raises(RuntimeError) { DownloadJob.new.send(:verify_downloaded_ebook!, html_path, expected_extension: "epub") }
      assert File.exist?(html_path), "validation must not unlink a path it does not own"

      epub_path = File.join(dir, "bad.epub")
      File.binwrite(epub_path, "not a zip")
      assert_raises(RuntimeError) { DownloadJob.new.send(:verify_downloaded_ebook!, epub_path, expected_extension: "epub") }

      mobi_path = File.join(dir, "bad.mobi")
      File.binwrite(mobi_path, "x" * 80)
      assert_raises(RuntimeError) { DownloadJob.new.send(:verify_downloaded_ebook!, mobi_path, expected_extension: "mobi") }
    end
  end

  test "verify_downloaded_ebook rejects missing and empty files" do
    Dir.mktmpdir do |dir|
      missing_path = File.join(dir, "missing.epub")
      assert_raises(RuntimeError) { DownloadJob.new.send(:verify_downloaded_ebook!, missing_path) }

      empty_path = File.join(dir, "empty.epub")
      File.write(empty_path, "")
      assert_raises(RuntimeError) { DownloadJob.new.send(:verify_downloaded_ebook!, empty_path) }
    end
  end

  test "send_to_torrent_client marks attention when client returns no hash" do
    @download.update!(status: :downloading, download_type: "dispatching")
    client = Object.new
    def client.add_torrent(_url, _options = {})
      nil
    end

    DownloadClientSelector.stub(:for_torrent, @client) do
      @client.stub(:adapter, client) do
        DownloadJob.new.send(:send_to_torrent_client, @download, @selected_result, "magnet:?xt=urn:btih:test")
      end
    end

    assert @download.reload.failed?
    assert @request.reload.attention_needed?
  end

  test "forwards indexer seed criteria to qBittorrent as ratioLimit and seedingTimeLimit" do
    configure_prowlarr!
    magnet = assign_magnet_result!(indexer_id: 11)

    VCR.turned_off do
      stub_prowlarr_indexers([
        {
          "id" => 11,
          "name" => "PrivateTracker",
          "fields" => [
            { "name" => "torrentBaseSettings.seedRatio", "value" => 1.5 },
            { "name" => "torrentBaseSettings.seedTime", "value" => 72 }
          ]
        }
      ])
      captured = stub_qbittorrent_magnet_add(magnet)

      DownloadJob.perform_now(@download.id)

      assert @download.reload.downloading?
      assert_in_delta 1.5, captured[:body]["ratioLimit"].to_f, 0.0001
      assert_equal 72, captured[:body]["seedingTimeLimit"].to_i
    end
  end

  test "omits seed limits when the indexer has no criteria configured" do
    configure_prowlarr!
    magnet = assign_magnet_result!(indexer_id: 11)

    VCR.turned_off do
      stub_prowlarr_indexers([
        {
          "id" => 11,
          "name" => "PublicTracker",
          "fields" => [
            { "name" => "torrentBaseSettings.seedRatio" },
            { "name" => "torrentBaseSettings.seedTime" }
          ]
        }
      ])
      captured = stub_qbittorrent_magnet_add(magnet)

      DownloadJob.perform_now(@download.id)

      assert @download.reload.downloading?
      assert_not captured[:body].key?("ratioLimit")
      assert_not captured[:body].key?("seedingTimeLimit")
    end
  end

  [ 0, -1, -2 ].each do |limit|
    test "forwards explicit seed limit #{limit} from Prowlarr through torrent dispatch" do
      configure_prowlarr!
      magnet = assign_magnet_result!(indexer_id: 11)

      VCR.turned_off do
        stub_prowlarr_indexers([
          { "id" => 11, "fields" => [
            { "name" => "torrentBaseSettings.seedRatio", "value" => limit },
            { "name" => "torrentBaseSettings.seedTime", "value" => limit }
          ] }
        ])
        captured = stub_qbittorrent_magnet_add(magnet)

        DownloadJob.perform_now(@download.id)

        assert_equal "torrent", @download.reload.download_type
        assert_equal limit.to_f, Float(captured[:body].fetch("ratioLimit"))
        assert_equal limit, Integer(captured[:body].fetch("seedingTimeLimit"))
      end
    end
  end

  test "omits seed limits when the search result indexer id is blank" do
    configure_prowlarr!
    magnet = assign_magnet_result!(indexer_id: nil)
    indexer_stub = stub_prowlarr_indexers([ { "id" => 11, "name" => "PrivateTracker" } ])

    VCR.turned_off do
      captured = stub_qbittorrent_magnet_add(magnet)

      DownloadJob.perform_now(@download.id)

      assert @download.reload.downloading?
      assert_not captured[:body].key?("ratioLimit")
      assert_not captured[:body].key?("seedingTimeLimit")
      assert_not_requested indexer_stub
    end
  end

  test "omits seed limits when the indexer id is unknown" do
    configure_prowlarr!
    magnet = assign_magnet_result!(indexer_id: 99)

    VCR.turned_off do
      stub_prowlarr_indexers([
        {
          "id" => 11,
          "name" => "PrivateTracker",
          "fields" => [
            { "name" => "torrentBaseSettings.seedRatio", "value" => 1.5 },
            { "name" => "torrentBaseSettings.seedTime", "value" => 72 }
          ]
        }
      ])
      captured = stub_qbittorrent_magnet_add(magnet)

      DownloadJob.perform_now(@download.id)

      assert @download.reload.downloading?
      assert_not captured[:body].key?("ratioLimit")
      assert_not captured[:body].key?("seedingTimeLimit")
    end
  end

  test "still dispatches when Prowlarr seed criteria lookup fails" do
    configure_prowlarr!
    magnet = assign_magnet_result!(indexer_id: 11)

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexer})
        .to_raise(Faraday::ConnectionFailed.new("Connection refused"))
      captured = stub_qbittorrent_magnet_add(magnet)

      DownloadJob.perform_now(@download.id)

      assert @download.reload.downloading?
      assert_not captured[:body].key?("ratioLimit")
      assert_not captured[:body].key?("seedingTimeLimit")
    end
  end

  test "still dispatches when Prowlarr seed criteria response contains invalid JSON" do
    configure_prowlarr!
    magnet = assign_magnet_result!(indexer_id: 11)

    VCR.turned_off do
      stub_request(:get, %r{localhost:9696/api/v1/indexer})
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: '[{"id":11,"fields":[')
      captured = stub_qbittorrent_magnet_add(magnet)

      DownloadJob.perform_now(@download.id)

      assert_equal "torrent", @download.reload.download_type
      assert_equal magnet, captured[:body]["urls"]
      assert_not captured[:body].key?("ratioLimit")
      assert_not captured[:body].key?("seedingTimeLimit")
    end
  end

  test "polling fallback does not bind a download to a torrent it did not add" do
    foreign_hash = "ab" * 20
    torrent_url = "http://prowlarr.example:9696/1/download?id=117"
    @client.update!(category: "shelfarr")
    @selected_result.update!(
      download_url: torrent_url,
      magnet_url: nil,
      source: SearchResult::SOURCE_PROWLARR
    )
    unfiltered_calls = 0
    delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/delete")
      .to_return(status: 200, body: "")

    VCR.turned_off do
      stub_qbittorrent_connection("http://localhost:8080")
      stub_request(:get, torrent_url)
        .to_return(status: 403, body: "Indexer grab limit reached")
      add_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")
      stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
        .to_return(status: 200, body: "")
      stub_request(:get, %r{http://localhost:8080/api/v2/torrents/info})
        .to_return do |request|
          tag = Rack::Utils.parse_query(request.uri.query.to_s)["tag"]
          payload = if tag.present?
            [ { "hash" => foreign_hash, "tags" => "" } ]
          else
            unfiltered_calls += 1
            unfiltered_calls == 1 ? [] : [ { "hash" => foreign_hash, "tags" => "" } ]
          end

          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: payload.to_json
          }
        end

      without_qbittorrent_sleep { DownloadJob.perform_now(@download.id) }

      assert_nil @download.reload.external_id
      assert @download.failed?
      assert_requested add_request
      assert_not_requested delete_request
    end
  end

  test "does not save an external_id that already belongs to another download" do
    info_dict = {
      "name" => "Owned Audiobook.m4b",
      "piece length" => 16_384,
      "pieces" => "o" * 20,
      "length" => 1000
    }
    owned_hash = Digest::SHA1.hexdigest(info_dict.bencode).downcase
    torrent_url = "http://indexer.example/other.torrent"
    owner_request = Request.create!(book: books(:audiobook_acquired), user: users(:one), status: :downloading)
    owner_result = owner_request.search_results.create!(
      guid: "owned-release",
      title: "Owned Audiobook",
      indexer: "PrivateTracker",
      download_url: "http://indexer.example/owned.torrent",
      status: :selected
    )
    owner_download = owner_request.downloads.create!(
      name: "Owned Audiobook",
      search_result: owner_result,
      status: :downloading,
      download_type: "torrent",
      external_id: owned_hash,
      download_client: @client
    )
    @selected_result.update!(download_url: torrent_url, magnet_url: nil, source: SearchResult::SOURCE_PROWLARR)
    delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/delete")
      .to_return(status: 200, body: "")

    VCR.turned_off do
      stub_qbittorrent_connection("http://localhost:8080")
      stub_request(:get, torrent_url)
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/x-bittorrent" },
          body: { "info" => info_dict }.bencode
        )
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")
      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{owned_hash}")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            {
              "hash" => owned_hash,
              "name" => "Owned Audiobook.m4b",
              "progress" => 0,
              "state" => "downloading",
              "size" => 1000,
              "content_path" => "/downloads/Owned Audiobook.m4b"
            }
          ].to_json
        )

      DownloadJob.perform_now(@download.id)
    end

    assert_equal [ owner_download.id ], Download.where(external_id: owned_hash).order(:id).pluck(:id)
    assert @download.reload.failed?
    assert_nil @download.external_id
    assert owner_download.reload.downloading?
    assert_not_requested delete_request
  end

  test "check_for_duplicate_external_id reports the conflicting download without raising" do
    existing = @request.downloads.create!(
      name: "Existing",
      status: :downloading,
      external_id: "same-hash",
      download_client: @client
    )

    found = nil
    assert_nothing_raised do
      found = DownloadJob.new.send(
        :check_for_duplicate_external_id,
        existing.external_id,
        @download.id,
        download_client_id: @client.id
      )
    end
    assert_equal existing, found

    existing.update!(status: :failed)
    assert_nil DownloadJob.new.send(
      :check_for_duplicate_external_id,
      existing.external_id,
      @download.id,
      download_client_id: @client.id
    )
  end

  test "saves an external id already used by another download client" do
    client_a = create_nzbget_client!(name: "NZBGet A", url: "http://nzbget-a.example:6789", priority: 0)
    client_b = create_nzbget_client!(name: "NZBGet B", url: "http://nzbget-b.example:6789", priority: 1)
    select_newznab_release!
    DownloadRoutingRule.create!(
      provider: "newznab",
      indexer_name: "NZBHydra Books",
      download_type: "usenet",
      download_client: client_b
    )
    owner = create_external_id_owner!(
      client_a,
      external_id: "1",
      download_status: :downloading,
      request_status: :downloading
    )
    removed = []

    VCR.turned_off do
      stub_nzbget_status_only!(client_a.url)
      stub_nzbget_dispatch!(client_b.url, nzb_id: 1, removed: removed)
      DownloadJob.perform_now(@download.id)
    end

    @download.reload
    assert_equal "downloading", @download.status
    assert_equal "1", @download.external_id
    assert_equal client_b.id.to_s, @download.download_client_id
    assert_not @selected_result.reload.blocklisted?
    assert_empty removed
    assert_equal "downloading", owner.reload.status
    assert_equal "1", owner.external_id
    assert_equal client_a.id.to_s, owner.download_client_id
  end

  test "removes a replaced dispatch when another download client owns the external id" do
    client_a = create_nzbget_client!(name: "NZBGet A", url: "http://nzbget-a.example:6789", priority: 1)
    client_b = create_nzbget_client!(name: "NZBGet B", url: "http://nzbget-b.example:6789", priority: 0)
    select_newznab_release!
    owner = create_external_id_owner!(
      client_a,
      external_id: "1",
      download_status: :downloading,
      request_status: :downloading
    )
    removed = []

    VCR.turned_off do
      stub_nzbget_status_only!(client_a.url)
      stub_nzbget_dispatch!(client_b.url, nzb_id: 1, removed: removed) do
        @download.update!(status: :failed)
      end
      DownloadJob.perform_now(@download.id)
    end

    assert_equal [ [ "GroupDelete", 0, "", [ 1 ] ] ], removed
    assert_equal "failed", @download.reload.status
    assert_nil @download.external_id
    assert_equal "downloading", owner.reload.status
    assert_equal "1", owner.external_id
  end

  test "reuses an external id after the owning acquisition is finished" do
    client = create_nzbget_client!(name: "NZBGet", url: "http://nzbget.example:6789", priority: 0)
    select_newznab_release!
    owner = create_external_id_owner!(
      client,
      external_id: "1",
      download_status: :completed,
      request_status: :completed,
      post_processing_job_id: "legacy-owner"
    )
    removed = []

    VCR.turned_off do
      stub_nzbget_dispatch!(client.url, nzb_id: 1, removed: removed)
      DownloadJob.perform_now(@download.id)
    end

    @download.reload
    assert_equal "downloading", @download.status
    assert_equal "1", @download.external_id
    assert_equal client.id.to_s, @download.download_client_id
    assert_not @selected_result.reload.blocklisted?
    assert_empty removed
    assert_equal "completed", owner.reload.status
    assert_equal "1", owner.external_id
  end

  test "removes a replaced dispatch when only a finished acquisition owns the external id" do
    client = create_nzbget_client!(name: "NZBGet", url: "http://nzbget.example:6789", priority: 0)
    select_newznab_release!
    owner = create_external_id_owner!(
      client,
      external_id: "1",
      download_status: :completed,
      request_status: :completed,
      post_processing_job_id: "legacy-owner"
    )
    removed = []

    VCR.turned_off do
      stub_nzbget_dispatch!(client.url, nzb_id: 1, removed: removed) do
        @download.update!(status: :failed)
      end
      DownloadJob.perform_now(@download.id)
    end

    assert_equal [ [ "GroupDelete", 0, "", [ 1 ] ] ], removed
    assert_equal "failed", @download.reload.status
    assert_nil @download.external_id
    assert_equal "completed", owner.reload.status
    assert_equal "1", owner.external_id
  end

  test "rejects an external id while the owning download's import is still pending" do
    client = create_nzbget_client!(name: "NZBGet", url: "http://nzbget.example:6789", priority: 0)
    select_newznab_release!
    owner = create_external_id_owner!(
      client,
      external_id: "1",
      download_status: :completed,
      request_status: :downloading
    )
    removed = []

    VCR.turned_off do
      stub_nzbget_dispatch!(client.url, nzb_id: 1, removed: removed)
      DownloadJob.perform_now(@download.id)
    end

    assert_equal "failed", @download.reload.status
    assert_nil @download.external_id
    assert @selected_result.reload.blocklisted?
    assert_empty removed
    assert_equal "completed", owner.reload.status
    assert_equal "1", owner.external_id
  end

  test "rejects an external id while post-processing cleanup is still pending" do
    client = create_nzbget_client!(name: "NZBGet", url: "http://nzbget.example:6789", priority: 0)
    select_newznab_release!
    owner = create_external_id_owner!(
      client,
      external_id: "1",
      download_status: :completed,
      request_status: :completed,
      post_processing_cleanup_state: '{"version":1}'
    )
    removed = []

    VCR.turned_off do
      stub_nzbget_dispatch!(client.url, nzb_id: 1, removed: removed)
      DownloadJob.perform_now(@download.id)
    end

    assert_equal "failed", @download.reload.status
    assert_nil @download.external_id
    assert @selected_result.reload.blocklisted?
    assert_empty removed
    assert_equal "1", owner.reload.external_id
  end

  test "rejects an external id while direct download recovery is still pending" do
    client = create_nzbget_client!(name: "NZBGet", url: "http://nzbget.example:6789", priority: 0)
    select_newznab_release!
    owner = create_external_id_owner!(
      client,
      external_id: "1",
      download_status: :completed,
      request_status: :completed,
      direct_staging_path: "/ebooks/.shelfarr-staging/direct-downloads/recovery/download"
    )
    removed = []

    VCR.turned_off do
      stub_nzbget_dispatch!(client.url, nzb_id: 1, removed: removed)
      DownloadJob.perform_now(@download.id)
    end

    assert_equal "failed", @download.reload.status
    assert_nil @download.external_id
    assert @selected_result.reload.blocklisted?
    assert_empty removed
    assert_equal "1", owner.reload.external_id
  end

  test "does not delete a duplicate torrent when the owning import finishes before cleanup" do
    use_transmission_client!
    owned_hash = "ab" * 20
    @selected_result.update!(download_url: nil, magnet_url: "magnet:?xt=urn:btih:#{owned_hash}")
    owner_request = Request.create!(book: books(:audiobook_acquired), user: users(:one), status: :downloading)
    owner = owner_request.downloads.create!(
      name: "Owned torrent",
      status: :completed,
      download_type: "torrent",
      external_id: owned_hash,
      download_client: @client
    )
    removed = []

    VCR.turned_off do
      stub_transmission_jsonrpc_handshake
      stub_transmission_empty_torrent_list
      stub_request(:post, "http://localhost:9091/transmission/rpc")
        .with { |request| transmission_jsonrpc?(request, method: "torrent_add") }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            "jsonrpc" => "2.0",
            "result" => { "torrent_duplicate" => { "hash_string" => owned_hash } },
            "id" => 1
          }.to_json
        )
      stub_request(:post, "http://localhost:9091/transmission/rpc")
        .with { |request| transmission_jsonrpc?(request, method: "torrent_remove") }
        .to_return do |request|
          removed << JSON.parse(request.body).fetch("params")
          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "jsonrpc" => "2.0", "result" => {}, "id" => 1 }.to_json
          }
        end

      # The owner is visible for the duplicate check, then gone for the ensure
      # re-check, matching an import that commits between those two reads.
      calls = perform_download_with_vanishing_external_id_owner

      assert_equal 1, calls
      assert_empty removed
      assert_no_enqueued_jobs only: StaleClientDispatchCleanupJob
    end

    assert @download.reload.failed?
    assert_nil @download.external_id
    assert_equal owned_hash, owner.reload.external_id
    assert owner.completed?
  end

  test "retires an unclaimed completed download when the same request replaces it" do
    @request.update!(status: :downloading)
    @download.update!(
      status: :completed,
      download_type: "torrent",
      external_id: "old-hash",
      download_client: @client
    )
    claimed = @request.downloads.create!(
      name: "Import still claimed",
      status: :completed,
      download_type: "torrent",
      external_id: "claimed-hash",
      download_client: @client,
      post_processing_job_id: "import-owner"
    )

    replacement = nil
    assert_enqueued_with(job: DownloadJob) do
      replacement = @request.select_result!(@selected_result)
    end

    assert_nil DownloadJob.new.send(
      :other_download_with_external_id,
      "old-hash",
      replacement.id,
      download_client_id: @client.id
    ), "replacing a download should release an unclaimed completed client id"
    assert_equal "old-hash", @download.reload.external_id
    assert_equal claimed, DownloadJob.new.send(
      :other_download_with_external_id,
      "claimed-hash",
      replacement.id,
      download_client_id: @client.id
    )
    assert_equal "claimed-hash", claimed.reload.external_id
  end

  test "reuses an external id from a completed download on a cancelled request" do
    client = create_nzbget_client!(name: "NZBGet", url: "http://nzbget.example:6789", priority: 0)
    select_newznab_release!
    owner = create_external_id_owner!(
      client,
      external_id: "1",
      download_status: :completed,
      request_status: :failed
    )
    removed = []

    VCR.turned_off do
      stub_nzbget_dispatch!(client.url, nzb_id: 1, removed: removed)
      DownloadJob.perform_now(@download.id)
    end

    @download.reload
    assert_equal "downloading", @download.status
    assert_equal "1", @download.external_id
    assert_equal client.id.to_s, @download.download_client_id
    assert_not @selected_result.reload.blocklisted?
    assert_empty removed
    assert_equal "completed", owner.reload.status
    assert_equal "1", owner.external_id
    assert owner.request.failed?
  end

  test "rejects an external id while a cancelled request still has an import claim" do
    client = create_nzbget_client!(name: "NZBGet", url: "http://nzbget.example:6789", priority: 0)
    select_newznab_release!
    owner = create_external_id_owner!(
      client,
      external_id: "1",
      download_status: :completed,
      request_status: :failed,
      post_processing_job_id: "import-owner"
    )
    removed = []

    VCR.turned_off do
      stub_nzbget_dispatch!(client.url, nzb_id: 1, removed: removed)
      DownloadJob.perform_now(@download.id)
    end

    assert_equal "failed", @download.reload.status
    assert_nil @download.external_id
    assert @selected_result.reload.blocklisted?
    assert_empty removed
    assert_equal "1", owner.reload.external_id
    assert owner.request.failed?
  end

  test "rejects an external id while a cancelled request still has post-processing cleanup" do
    client = create_nzbget_client!(name: "NZBGet", url: "http://nzbget.example:6789", priority: 0)
    select_newznab_release!
    owner = create_external_id_owner!(
      client,
      external_id: "1",
      download_status: :completed,
      request_status: :failed,
      post_processing_cleanup_state: '{"version":1}'
    )
    removed = []

    VCR.turned_off do
      stub_nzbget_dispatch!(client.url, nzb_id: 1, removed: removed)
      DownloadJob.perform_now(@download.id)
    end

    assert_equal "failed", @download.reload.status
    assert_nil @download.external_id
    assert @selected_result.reload.blocklisted?
    assert_empty removed
    assert_equal "1", owner.reload.external_id
  end

  test "rejects an external id while a cancelled request still has direct recovery" do
    client = create_nzbget_client!(name: "NZBGet", url: "http://nzbget.example:6789", priority: 0)
    select_newznab_release!
    owner = create_external_id_owner!(
      client,
      external_id: "1",
      download_status: :completed,
      request_status: :failed,
      direct_staging_path: "/ebooks/.shelfarr-staging/direct-downloads/recovery/download"
    )
    removed = []

    VCR.turned_off do
      stub_nzbget_dispatch!(client.url, nzb_id: 1, removed: removed)
      DownloadJob.perform_now(@download.id)
    end

    assert_equal "failed", @download.reload.status
    assert_nil @download.external_id
    assert @selected_result.reload.blocklisted?
    assert_empty removed
    assert_equal "1", owner.reload.external_id
  end

  test "does not blocklist a release when Decypharr cannot identify an unhashed torrent" do
    @client.destroy!
    DownloadClient.create!(
      name: "Decypharr",
      client_type: "decypharr",
      url: "http://localhost:8282",
      username: "admin",
      password: "adminadmin",
      priority: 0,
      enabled: true
    )
    torrent_url = "http://indexer.example/download/9"
    foreign_hash = "a" * 40
    @selected_result.update!(
      download_url: torrent_url,
      magnet_url: nil,
      source: SearchResult::SOURCE_PROWLARR,
      seeders: 2,
      status: :selected
    )
    add_request = nil

    VCR.turned_off do
      stub_request(:post, "http://localhost:8282/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "sid=test_session_id; path=/" },
          body: "Ok."
        )
      stub_request(:get, "http://localhost:8282/api/v2/app/version")
        .to_return(status: 200, body: "v1.0.0")
      stub_request(:get, "http://localhost:8282/api/v2/app/webapiVersion")
        .to_return(status: 200, body: "2.11.0")
      stub_request(:get, torrent_url).to_return(status: 403, body: "no")
      add_request = stub_request(:post, "http://localhost:8282/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")
      stub_request(:get, %r{http://localhost:8282/api/v2/torrents/info})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            {
              "hash" => foreign_hash,
              "name" => "Foreign",
              "progress" => 0,
              "state" => "downloading",
              "size" => 10
            }
          ].to_json
        )

      without_qbittorrent_sleep { DownloadJob.perform_now(@download.id) }

      assert_not_requested add_request
    end

    @download.reload
    assert_equal "failed", @download.status
    assert_nil @download.external_id
    assert_not_equal foreign_hash, @download.external_id
    assert_not @selected_result.reload.blocklisted?
    assert_match(/tag/i, @request.reload.issue_description.to_s)
  end

  test "retry does not blocklist a release after a qBittorrent configuration error" do
    torrent_url = "http://indexer.example/download/old-webapi"
    @selected_result.update!(
      download_url: torrent_url,
      magnet_url: nil,
      source: SearchResult::SOURCE_PROWLARR,
      seeders: 2,
      status: :selected
    )
    add_request = nil

    VCR.turned_off do
      stub_qbittorrent_connection("http://localhost:8080")
      stub_request(:get, "http://localhost:8080/api/v2/app/webapiVersion")
        .to_return(status: 200, body: "2.6.1")
      stub_request(:get, torrent_url).to_return(status: 403, body: "no")
      add_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      DownloadJob.perform_now(@download.id)

      assert_not_requested add_request
    end

    assert @download.reload.failed?
    assert_not @selected_result.reload.blocklisted?
    assert @selected_result.selected?
    assert @request.reload.attention_needed?
    assert_match(/2\.6\.2/, @request.issue_description.to_s)
    event = @download.request_events.where(event_type: "dispatch_failed").order(:id).last
    assert_equal true, event.details["configuration_error"]

    assert_enqueued_with(job: DownloadJob) do
      @request.retry_now!
    end

    assert_not @selected_result.reload.blocklisted?
    assert @selected_result.selected?
    retried = @request.downloads.order(:id).last
    assert_not_equal @download.id, retried.id
    assert retried.queued?
    assert_equal @selected_result.id, retried.search_result_id
    assert @request.reload.downloading?
    assert_not @request.attention_needed?
  end

  test "retry does not blocklist a release after configuration diagnostics expire" do
    torrent_url = "http://indexer.example/download/old-webapi-expired"
    @selected_result.update!(
      download_url: torrent_url,
      magnet_url: nil,
      source: SearchResult::SOURCE_PROWLARR,
      seeders: 2,
      status: :selected
    )

    VCR.turned_off do
      stub_qbittorrent_connection("http://localhost:8080")
      stub_request(:get, "http://localhost:8080/api/v2/app/webapiVersion")
        .to_return(status: 200, body: "2.6.1")
      stub_request(:get, torrent_url).to_return(status: 403, body: "no")
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      DownloadJob.perform_now(@download.id)
    end

    assert @download.reload.failed?
    assert @download.configuration_failure?
    RequestEvent.where(download_id: @download.id).update_all(created_at: 91.days.ago, updated_at: 91.days.ago)
    CleanupTempFilesJob.perform_now
    assert_empty @download.request_events.reload

    assert_enqueued_with(job: DownloadJob) do
      @request.retry_now!
    end

    assert_not @selected_result.reload.blocklisted?
    assert @selected_result.selected?
    retried = @request.downloads.order(:id).last
    assert_not_equal @download.id, retried.id
    assert retried.queued?
    assert_equal @selected_result.id, retried.search_result_id
  end

  test "sends attention notification when no search result selected" do
    @request.search_results.update_all(status: :pending)
    attention_requests = []

    NotificationService.stub :request_attention, ->(req) { attention_requests << req } do
      DownloadJob.perform_now(@download.id)
    end

    assert_equal [ @request ], attention_requests
  end

  test "sends attention notification when no download client is available" do
    DownloadClient.destroy_all
    attention_requests = []

    NotificationService.stub :request_attention, ->(req) { attention_requests << req } do
      DownloadJob.perform_now(@download.id)
    end

    assert_equal [ @request ], attention_requests
  end

  test "sends attention notification when selected result has no download link" do
    @selected_result.update!(download_url: nil, magnet_url: nil, source: "prowlarr")
    attention_requests = []

    NotificationService.stub :request_attention, ->(req) { attention_requests << req } do
      DownloadJob.perform_now(@download.id)
    end

    assert_equal [ @request ], attention_requests
  end

  test "build_usenet_job_name falls back to search result title when book metadata is blank" do
    book = Struct.new(:author, :title).new("", "")
    request = Struct.new(:book).new(book)
    search_result = Struct.new(:request, :title).new(request, "Indexer Result Title")

    result = DownloadJob.new.send(:build_usenet_job_name, search_result)

    assert_equal "Indexer Result Title", result
  end

  test "trigger_library_scan schedules a delayed inventory refresh after scan" do
    SettingsService.set(:audiobookshelf_url, "http://localhost:13378")
    SettingsService.set(:audiobookshelf_api_key, "test-api-key")
    SettingsService.set(:audiobookshelf_audiobook_library_id, "audio-lib")
    book = books(:audiobook_acquired)
    scanned = []
    clear_enqueued_jobs

    LibraryPlatformClient.stub(:scan_library, ->(library_id) { scanned << library_id }) do
      assert_enqueued_with(
        job: AudiobookshelfLibrarySyncJob,
        args: [ { post_scan: true } ]
      ) do
        DownloadJob.new.send(:trigger_library_scan, book)
      end
    end

    assert_equal [ "audio-lib" ], scanned
  end

  test "failed publication retains its reservation until verified recovery" do
    Dir.mktmpdir do |dir|
      setup_gutenberg_download(output_path: dir)
      book = @gutenberg_request.book

      VCR.turned_off do
        stub_request(:get, "https://www.gutenberg.org/ebooks/1342.epub3.images")
          .with(query: hash_including("download" => "1"))
          .to_return(
            status: 200,
            body: "PK\x03\x04" + ("test" * 256),
            headers: { "Content-Type" => "application/epub+zip" }
          )

        FileCopyService.stub(:cp_io_noreplace, ->(*_args, **_kwargs) {
          raise IOError, "simulated disk failure during publication"
        }) do
          DownloadJob.perform_now(@gutenberg_download.id)
        end
      end

      assert @gutenberg_download.reload.failed?
      assert_nil @gutenberg_request.book.reload.file_path
      assert book.reload.acquisition_reserved?
      staging = @gutenberg_download.direct_staging_path
      assert File.directory?(staging)

      @gutenberg_download.update_columns(updated_at: 1.hour.ago)
      assert_not DirectDownloadFileService.reconcile!(@gutenberg_download)

      assert_not book.reload.acquisition_reserved?
      assert_nil @gutenberg_download.reload.direct_staging_path
      assert_not File.exist?(staging)
    end
  end

  test "stale reservation from failed download is released when retrying" do
    Dir.mktmpdir do |dir|
      setup_gutenberg_download(output_path: dir)
      book = @gutenberg_request.book

      token = SecureRandom.hex(32)
      failed_download = @gutenberg_request.downloads.create!(
        name: "Failed Download",
        status: :failed,
        download_type: "direct",
        direct_reservation_token: token
      )
      book.update!(
        acquisition_reservation_token: token,
        acquisition_reservation_owner_type: "Download",
        acquisition_reservation_owner_id: failed_download.id
      )

      assert book.reload.acquisition_blocked?
      assert book.acquisition_reserved?

      VCR.turned_off do
        stub_request(:get, "https://www.gutenberg.org/ebooks/1342.epub3.images")
          .with(query: hash_including("download" => "1"))
          .to_return(
            status: 200,
            body: "PK\x03\x04" + ("test" * 256),
            headers: { "Content-Type" => "application/epub+zip" }
          )

        DownloadJob.perform_now(@gutenberg_download.id)
      end

      assert @gutenberg_download.reload.completed?
      assert_equal File.dirname(gutenberg_destination_path(dir)), @gutenberg_request.book.reload.file_path

      book.reload
      assert_nil book.acquisition_reservation_token
      assert_nil book.acquisition_reservation_owner_type
      assert_nil book.acquisition_reservation_owner_id
      assert book.acquired?
    end
  end

  test "retry explains when failed publication state must remain reserved" do
    book = @request.book
    token = SecureRandom.hex(32)
    failed_download = @request.downloads.create!(
      name: "Failed direct publication",
      status: :failed,
      download_type: "direct",
      direct_reservation_token: token,
      direct_destination_path: "/ebooks/recovery/book.epub"
    )
    book.update!(
      acquisition_reservation_token: token,
      acquisition_reservation_owner_type: "Download",
      acquisition_reservation_owner_id: failed_download.id
    )

    error = assert_raises(DownloadJob::BookAcquisitionConflictError) do
      DownloadJob.new.send(:ensure_book_available_for_direct_download!, book)
    end

    assert_match(/recovery state is being verified/, error.message)
    assert_no_match(/existing library file/, error.message)
    assert book.reload.acquisition_reserved?
  end

  test "direct retry does not describe another acquisition reservation as a library file" do
    book = @request.book
    book.update!(
      acquisition_reservation_token: SecureRandom.hex(32),
      acquisition_reservation_owner_type: "Upload",
      acquisition_reservation_owner_id: 91_001
    )

    error = assert_raises(DownloadJob::BookAcquisitionConflictError) do
      DownloadJob.new.send(:ensure_book_available_for_direct_download!, book)
    end

    assert_match(/Another acquisition still owns this title/, error.message)
    assert_no_match(/existing library file/, error.message)
    assert book.reload.acquisition_reserved?
  end

  test "Retry Anyway dispatches a replacement magnet for the same failed torrent" do
    @client.destroy!
    deluge = DownloadClient.create!(
      name: "Test Deluge",
      client_type: "deluge",
      url: "http://localhost:8112",
      password: "adminadmin",
      enabled: true
    )
    Thread.current[:deluge_sessions] = { deluge.id => { cookie: "sessionid=cached" } }
    failed_hash = "b" * 40
    expired_url = "https://indexer.example/expired.torrent"
    magnet = "magnet:?xt=urn:btih:#{failed_hash}"
    @selected_result.update!(download_url: expired_url, magnet_url: nil)
    @download.update!(external_id: failed_hash, download_type: "torrent", status: :failed)
    @request.handle_download_failure!(@download, reason: "Download not found in client")
    refreshed = IndexerClients::Result.new(
      guid: @selected_result.guid, title: @selected_result.title, indexer: @selected_result.indexer,
      size_bytes: 2048, seeders: 30, leechers: 0, download_url: nil, magnet_url: magnet,
      info_url: nil, published_at: nil
    )
    SearchJob.new.send(:save_results, @request, [ { result: refreshed, source: "prowlarr" } ])
    assert @selected_result.reload.blocklisted?

    retry_download = @request.select_result!(@selected_result)
    VCR.turned_off do
      expired = stub_request(:get, expired_url).to_return(status: 403)
      expired_add = stub_request(:post, "#{deluge.url}/json")
        .with { |request| JSON.parse(request.body)["method"] == "core.add_torrent_url" }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { error: { code: 4, message: "403 Forbidden" } }.to_json)
      add = stub_request(:post, "#{deluge.url}/json").with { |request|
        method, params = JSON.parse(request.body).values_at("method", "params")
        method == "core.add_torrent_magnet" && params.first == magnet
      }
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { result: failed_hash }.to_json)
      {
        "core.get_session_state" => [],
        "core.get_config_value" => false,
        "core.set_torrent_options" => nil,
        "core.resume_torrent" => nil
      }.each do |method, result|
        stub_request(:post, "#{deluge.url}/json")
          .with { |request| JSON.parse(request.body)["method"] == method }
          .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { result: result }.to_json)
      end

      DownloadJob.perform_now(retry_download.id)

      assert_requested add
      assert_not_requested expired
      assert_not_requested expired_add
      assert_equal failed_hash, retry_download.reload.external_id
    end
  end

  test "a Deluge staging failure is a client failure that keeps the release eligible" do
    @client.destroy!
    deluge = DownloadClient.create!(
      name: "Test Deluge",
      client_type: "deluge",
      url: "http://localhost:8112",
      password: "adminadmin",
      priority: 0,
      enabled: true
    )
    Thread.current[:deluge_sessions] = {}
    torrent_hash = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
    @selected_result.update!(magnet_url: "magnet:?xt=urn:btih:#{torrent_hash}", download_url: nil)

    VCR.turned_off do
      stub_request(:post, "http://localhost:8112/json")
        .to_return do |request|
          method = JSON.parse(request.body)["method"]
          result, error = {
            "auth.login" => [ true, nil ],
            "core.get_session_state" => [ [], nil ],
            "core.get_config_value" => [ false, nil ],
            "core.get_torrents_status" => [ {}, nil ],
            "core.add_torrent_magnet" => [ torrent_hash, nil ],
            "core.set_torrent_options" => [ nil, { "message" => "Unknown torrent" } ],
            "core.remove_torrents" => [ [], nil ]
          }.fetch(method)
          {
            status: 200,
            headers: { "Content-Type" => "application/json", "Set-Cookie" => "sessionid=test; Path=/" },
            body: { result: result, error: error, id: 1 }.to_json
          }
        end

      DownloadJob.perform_now(@download.id)
    end

    assert @download.reload.failed?
    assert @download.configuration_failure?
    assert_nil @download.blocklisted_info_hash
    assert_not @selected_result.reload.blocklisted?
    assert_requested :post, "http://localhost:8112/json", body: /"core.remove_torrents","params":\[\["#{torrent_hash}"\],false\]/
    assert_not_requested :post, "http://localhost:8112/json", body: /"core.resume_torrent"/
    assert_equal deluge.id, DownloadClientSelector.for_torrent.id
  end

  test "Retry does not blocklist a release when Deluge still holds its staged torrent" do
    @client.destroy!
    DownloadClient.create!(
      name: "Test Deluge",
      client_type: "deluge",
      url: "http://localhost:8112",
      password: "adminadmin",
      priority: 0,
      enabled: true
    )
    Thread.current[:deluge_sessions] = {}
    torrent_hash = "b1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
    @selected_result.update!(magnet_url: "magnet:?xt=urn:btih:#{torrent_hash}", download_url: nil)
    added = false

    VCR.turned_off do
      stub_request(:post, "http://localhost:8112/json")
        .to_return do |request|
          method = JSON.parse(request.body)["method"]
          duplicate = method == "core.add_torrent_magnet" && added
          added ||= method == "core.add_torrent_magnet"
          result, error = {
            "auth.login" => [ true, nil ],
            "core.get_session_state" => [ [], nil ],
            "core.get_config_value" => [ false, nil ],
            "core.add_torrent_magnet" => duplicate ? [ nil, { "message" => "Torrent already in session (#{torrent_hash})." } ] : [ torrent_hash, nil ],
            "core.set_torrent_options" => [ nil, { "message" => "Unknown torrent" } ],
            "core.remove_torrents" => [ [ [ torrent_hash, "Permission denied" ] ], nil ]
          }.fetch(method)
          {
            status: 200,
            headers: { "Content-Type" => "application/json", "Set-Cookie" => "sessionid=test; Path=/" },
            body: { result: result, error: error, id: 1 }.to_json
          }
        end

      DownloadJob.perform_now(@download.id)
      @request.reload.retry_now!
      DownloadJob.perform_now(@request.downloads.order(:id).last.id)
    end

    retried = @request.downloads.order(:id).last
    assert_not_equal @download.id, retried.id
    assert retried.failed?
    assert retried.configuration_failure?
    assert_not @selected_result.reload.blocklisted?
    assert_empty @request.reload.blocked_torrent_info_hashes
    assert_not_requested :post, "http://localhost:8112/json", body: /"core.resume_torrent"/
  end

  test "an unconfirmed Deluge add needs attention and Retry never adopts, removes or falls back from the paused torrent" do
    @client.destroy!
    DownloadClient.create!(
      name: "Test Deluge",
      client_type: "deluge",
      url: "http://localhost:8112",
      password: "adminadmin",
      priority: 0,
      enabled: true
    )
    Thread.current[:deluge_sessions] = {}
    SettingsService.set(:auto_select_enabled, true)
    torrent_hash = "c1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
    @selected_result.update!(magnet_url: "magnet:?xt=urn:btih:#{torrent_hash}", download_url: nil)
    fallback = @request.search_results.create!(
      guid: "fallback-guid",
      title: "Fallback release",
      indexer: "Test",
      magnet_url: "magnet:?xt=urn:btih:#{"d" * 40}",
      seeders: 50,
      confidence_score: 100,
      status: :pending
    )
    adds = 0

    VCR.turned_off do
      stub_request(:post, "http://localhost:8112/json")
        .to_return do |request|
          method = JSON.parse(request.body)["method"]
          if method == "core.add_torrent_magnet"
            adds += 1
            raise Faraday::TimeoutError, "timed out" if adds == 1
          end
          result, error = {
            "auth.login" => [ true, nil ],
            "core.get_session_state" => [ [], nil ],
            "core.get_config_value" => [ false, nil ],
            "core.add_torrent_magnet" => [ nil, { "message" => "Torrent already in session (#{torrent_hash})." } ]
          }.fetch(method)
          {
            status: 200,
            headers: { "Content-Type" => "application/json", "Set-Cookie" => "sessionid=test; Path=/" },
            body: { result: result, error: error, id: 1 }.to_json
          }
        end

      DownloadJob.perform_now(@download.id)

      assert @download.reload.failed?
      assert @download.configuration_failure?
      assert @request.reload.attention_needed?
      assert_match(/did not confirm whether it added/, @request.issue_description)

      @request.retry_now!
      DownloadJob.perform_now(@request.downloads.order(:id).last.id)
    end

    retried = @request.downloads.order(:id).last
    assert_not_equal @download.id, retried.id
    assert_equal @selected_result.id, retried.search_result_id
    assert retried.failed?
    assert retried.configuration_failure?
    assert_match(/did not adopt or change it/, @request.reload.issue_description)
    assert_equal 2, adds
    assert_not @selected_result.reload.blocklisted?
    assert_not fallback.reload.selected?
    assert_empty @request.blocked_torrent_info_hashes
    assert_nil retried.external_id
    assert_not_requested :post, "http://localhost:8112/json", body: /"core.(set_torrent_options|resume_torrent|remove_torrents|get_torrents_status)"/
  end

  test "a Deluge add reply without a torrent id or with a proxy error is not treated as a failed release" do
    @client.destroy!
    DownloadClient.create!(
      name: "Test Deluge",
      client_type: "deluge",
      url: "http://localhost:8112",
      password: "adminadmin",
      priority: 0,
      enabled: true
    )
    SettingsService.set(:auto_select_enabled, true)
    @selected_result.update!(magnet_url: "magnet:?xt=urn:btih:#{"e" * 40}", download_url: nil)
    fallback = @request.search_results.create!(
      guid: "fallback-guid",
      title: "Fallback release",
      indexer: "Test",
      magnet_url: "magnet:?xt=urn:btih:#{"f" * 40}",
      seeders: 50,
      confidence_score: 100,
      status: :pending
    )

    [ { status: 200, result: nil }, { status: 502, result: nil }, { status: 503, result: nil }, { status: 204, result: nil } ].each_with_index do |reply, index|
      Thread.current[:deluge_sessions] = {}
      download = index.zero? ? @download : @request.downloads.create!(name: @selected_result.title, search_result: @selected_result, status: :queued)

      VCR.turned_off do
        WebMock.reset!
        stub_request(:post, "http://localhost:8112/json")
          .to_return do |request|
            method = JSON.parse(request.body)["method"]
            status = method == "core.add_torrent_magnet" ? reply[:status] : 200
            result = { "auth.login" => true, "core.get_session_state" => [], "core.get_config_value" => false, "core.add_torrent_magnet" => reply[:result] }.fetch(method)
            {
              status: status,
              headers: { "Content-Type" => "application/json", "Set-Cookie" => "sessionid=test; Path=/" },
              body: { result: result, error: nil, id: 1 }.to_json
            }
          end

        DownloadJob.perform_now(download.id)
      end

      assert download.reload.failed?, "reply #{reply}"
      assert download.configuration_failure?, "reply #{reply}"
      assert_match(/did not confirm whether it added/, @request.reload.issue_description)
      assert_not @selected_result.reload.blocklisted?
      assert_not fallback.reload.selected?
    end
  end

  test "does not blocklist when Deluge core.add_torrent_url fails with HTTP 429 from Prowlarr backoff" do
    @client.destroy!
    DownloadClient.create!(
      name: "Test Deluge",
      client_type: "deluge",
      url: "http://localhost:8112",
      password: "adminadmin",
      priority: 0,
      enabled: true
    )
    Thread.current[:deluge_sessions] = {}
    torrent_url = "http://prowlarr:9696/api/v1/indexer/download/429?apikey=secret-prowlarr-key"
    @selected_result.update!(download_url: torrent_url, magnet_url: nil)

    VCR.turned_off do
      stub_request(:get, torrent_url).to_return(status: 429, body: "Too Many Requests")
      stub_request(:post, "http://localhost:8112/json")
        .to_return do |request|
          method = JSON.parse(request.body)["method"]
          result, error = {
            "auth.login" => [ true, nil ],
            "core.get_session_state" => [ [], nil ],
            "core.get_config_value" => [ false, nil ],
            "core.add_torrent_url" => [ nil, { "message" => "WrappedException: 429" } ]
          }.fetch(method)
          {
            status: 200,
            headers: { "Content-Type" => "application/json", "Set-Cookie" => "sessionid=test; Path=/" },
            body: { result: result, error: error, id: 1 }.to_json
          }
        end

      DownloadJob.perform_now(@download.id)
    end

    assert @download.reload.failed?
    assert @request.reload.attention_needed?
    assert_not @selected_result.reload.blocklisted?
    assert_includes @request.issue_description, "HTTP 429"
    assert_not_includes @request.issue_description, "apikey"
  end

  test "blocklists when Deluge core.add_torrent_url fails with HTTP 404" do
    @client.destroy!
    DownloadClient.create!(
      name: "Test Deluge",
      client_type: "deluge",
      url: "http://localhost:8112",
      password: "adminadmin",
      priority: 0,
      enabled: true
    )
    Thread.current[:deluge_sessions] = {}
    torrent_url = "http://prowlarr:9696/api/v1/indexer/download/404"
    @selected_result.update!(download_url: torrent_url, magnet_url: nil)

    VCR.turned_off do
      stub_request(:get, torrent_url).to_return(status: 404, body: "Not Found")
      stub_request(:post, "http://localhost:8112/json")
        .to_return do |request|
          method = JSON.parse(request.body)["method"]
          result, error = {
            "auth.login" => [ true, nil ],
            "core.get_session_state" => [ [], nil ],
            "core.get_config_value" => [ false, nil ],
            "core.add_torrent_url" => [ nil, { "message" => "404 Not Found" } ]
          }.fetch(method)
          {
            status: 200,
            headers: { "Content-Type" => "application/json", "Set-Cookie" => "sessionid=test; Path=/" },
            body: { result: result, error: error, id: 1 }.to_json
          }
        end

      DownloadJob.perform_now(@download.id)
    end

    assert @download.reload.failed?
    assert @selected_result.reload.blocklisted?
  end

  private

  def perform_download_with_vanishing_external_id_owner
    job = DownloadJob.new
    calls = 0
    original = job.method(:other_download_with_external_id)
    job.define_singleton_method(:other_download_with_external_id) do |external_id, current_download_id, download_client_id:|
      calls += 1
      next if calls > 1

      original.call(external_id, current_download_id, download_client_id: download_client_id)
    end
    job.perform(@download.id)
    calls
  end

  def create_nzbget_client!(name:, url:, priority:)
    DownloadClient.create!(
      name: name,
      client_type: "nzbget",
      url: url,
      username: "nzbget",
      password: "tegbzn6789",
      priority: priority,
      enabled: true
    )
  end

  def select_newznab_release!
    @selected_result.update!(
      indexer: "NZBHydra Books",
      source: SearchResult::SOURCE_NEWZNAB,
      download_url: "http://nzbhydra.example/getnzb/api/123",
      magnet_url: nil,
      seeders: nil,
      status: :selected
    )
    @download.update!(search_result: @selected_result)
  end

  def create_external_id_owner!(client, external_id:, download_status:, request_status:, **download_attributes)
    owner_request = Request.create!(
      book: books(:audiobook_acquired),
      user: users(:one),
      status: request_status
    )
    attributes = {
      name: "Owned download",
      status: download_status,
      download_type: "usenet",
      external_id: external_id,
      download_client: client
    }.merge(download_attributes)
    # cancel! and complete! persist this release. Fixtures for those outcomes
    # set it here so ownership is not inferred from the request status.
    if released_external_id_owner?(download_status, request_status, attributes)
      attributes[:external_id_released_at] = Time.current
    end
    owner_request.downloads.create!(attributes)
  end

  def released_external_id_owner?(download_status, request_status, attributes)
    return false unless download_status.to_sym == :completed
    return false if attributes[:post_processing_cleanup_state].present?
    return false if Request::DIRECT_RECOVERY_COLUMNS.any? { |column| !attributes[column.to_sym].nil? }

    case request_status.to_sym
    when :completed
      true
    when :failed
      attributes[:post_processing_job_id].blank?
    else
      false
    end
  end

  def stub_nzbget_status_only!(url)
    stub_nzbget_rpc(url) do |payload|
      method = payload["method"]
      raise "Unexpected NZBGet method #{method} for #{url}" unless method == "status"

      { "DownloadRate" => 0 }
    end
  end

  def stub_nzbget_dispatch!(url, nzb_id:, removed: nil)
    stub_nzbget_rpc(url) do |payload|
      case payload["method"]
      when "status"
        { "DownloadRate" => 0 }
      when "append"
        yield if block_given?
        nzb_id
      when "editqueue"
        removed << payload["params"] if removed
        true
      else
        raise "Unexpected NZBGet method #{payload["method"]} for #{url}"
      end
    end
  end

  def stub_nzbget_rpc(url)
    stub_request(:post, "#{url}/jsonrpc").to_return do |request|
      result = yield(JSON.parse(request.body))
      {
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: { "result" => result }.to_json
      }
    end
  end

  def assert_idle_attention_clears_downloading
    @request.reload
    assert @request.not_found?
    assert @request.attention_needed?
    assert @request.search_refresh_allowed?
    assert @request.can_retry?
    assert_not_includes Request.active, @request

    result = DuplicateDetectionService.check(
      work_id: @request.book.open_library_work_id,
      book_type: @request.book.book_type
    )
    assert result.warn?
    assert_includes result.message, "not found"
  end

  def setup_zlibrary_download
    SettingsService.set(:zlibrary_enabled, true)
    SettingsService.set(:zlibrary_url, "https://z-library.sk")
    SettingsService.set(:zlibrary_email, "reader@example.com")
    SettingsService.set(:zlibrary_password, "secret")
    SettingsService.set(:ebook_output_path, Dir.tmpdir)

    zlibrary_result = @request.search_results.create!(
      guid: "999:deadbeef",
      title: "Z-Library Result [EPUB]",
      indexer: "Z-Library",
      source: SearchResult::SOURCE_ZLIBRARY,
      status: :selected
    )
    @request.search_results.where.not(id: zlibrary_result.id).update_all(status: :rejected)

    @zlibrary_download = @request.downloads.create!(
      name: zlibrary_result.title,
      size_bytes: 1_000_000,
      status: :queued
    )
  end

  def setup_librivox_download(output_path:)
    SettingsService.set(:librivox_enabled, true)
    SettingsService.set(:audiobook_output_path, output_path)

    book = Book.create!(
      title: "Test LibriVox Book",
      author: "Jane Austen",
      book_type: :audiobook
    )
    @librivox_request = Request.create!(book: book, user: users(:one), status: :downloading)
    librivox_result = @librivox_request.search_results.create!(
      guid: "librivox:253",
      title: "Test LibriVox Book - Jane Austen [AUDIOBOOK ZIP] [English]",
      indexer: "LibriVox",
      source: SearchResult::SOURCE_LIBRIVOX,
      download_url: "https://archive.org/compress/test_librivox/formats=64KBPS%20MP3",
      status: :selected
    )
    @librivox_download = @librivox_request.downloads.create!(
      name: librivox_result.title,
      search_result: librivox_result,
      status: :queued
    )
  end

  def setup_anna_archive_audiobook_download(
    output_path:,
    guid: "11111111111111111111111111111111",
    book_type: :audiobook
  )
    SettingsService.set(book_type == :audiobook ? :audiobook_output_path : :ebook_output_path, output_path)

    book = Book.create!(
      title: "Anna's Archive Audiobook",
      author: "Audio Author",
      book_type: book_type
    )
    @anna_archive_audiobook_request = Request.create!(book: book, user: users(:one), status: :downloading)
    result = @anna_archive_audiobook_request.search_results.create!(
      guid: guid,
      title: "Anna's Archive Audiobook - Audio Author [#{book_type == :audiobook ? 'AUDIOBOOK ZIP' : 'EPUB'}]",
      indexer: "Anna's Archive",
      source: SearchResult::SOURCE_ANNA_ARCHIVE,
      status: :selected
    )
    @anna_archive_audiobook_download = @anna_archive_audiobook_request.downloads.create!(
      name: result.title,
      search_result: result,
      status: :queued
    )
  end

  def setup_gutenberg_download(output_path:)
    SettingsService.set(:gutenberg_enabled, true)
    SettingsService.set(:ebook_output_path, output_path)

    book = Book.create!(
      title: "Pride and Prejudice",
      author: "Austen, Jane",
      book_type: :ebook
    )
    @gutenberg_request = Request.create!(book: book, user: users(:one), status: :downloading)
    gutenberg_result = @gutenberg_request.search_results.create!(
      guid: "gutenberg:1342",
      title: "Pride and Prejudice - Austen, Jane [EPUB]",
      indexer: "Project Gutenberg",
      source: SearchResult::SOURCE_GUTENBERG,
      download_url: "https://www.gutenberg.org/ebooks/1342.epub3.images?download=1",
      status: :selected
    )
    @gutenberg_download = @gutenberg_request.downloads.create!(
      name: gutenberg_result.title,
      search_result: gutenberg_result,
      status: :queued
    )
  end

  def gutenberg_destination_path(output_path)
    book = @gutenberg_request.book
    directory = PathTemplateService.build_destination(book, base_path: output_path, request: @gutenberg_request)
    filename = PathTemplateService.build_filename(book, ".epub", request: @gutenberg_request)
    File.join(directory, filename)
  end

  def setup_custom_provider_download(output_path:)
    SettingsService.set(:ebook_output_path, output_path)

    provider = AcquisitionProvider.create!(
      name: "Local Provider",
      url: "http://provider.test",
      supports_ebooks: true,
      supports_audiobooks: false
    )
    book = Book.create!(
      title: "Custom Provider Book",
      author: "Provider Author",
      book_type: :ebook
    )
    @custom_provider_request = Request.create!(book: book, user: users(:one), status: :downloading)
    custom_result = @custom_provider_request.search_results.create!(
      guid: "custom:#{provider.id}:custom-epub-1",
      title: "Custom Provider Book - Provider Author [EPUB]",
      indexer: provider.name,
      source: SearchResult::SOURCE_CUSTOM,
      acquisition_provider: provider,
      provider_result_id: "custom-epub-1",
      provider_payload: { "download_type" => "direct", "format" => "epub" },
      status: :selected
    )
    @custom_provider_download = @custom_provider_request.downloads.create!(
      name: custom_result.title,
      search_result: custom_result,
      status: :queued
    )
  end

  def setup_custom_provider_audiobook_download(output_path:)
    SettingsService.set(:audiobook_output_path, output_path)

    provider = AcquisitionProvider.create!(
      name: "Local Audio Provider",
      url: "http://provider.test",
      supports_ebooks: false,
      supports_audiobooks: true
    )
    book = Book.create!(
      title: "Custom Provider Audiobook",
      author: "Provider Narrator",
      book_type: :audiobook
    )
    @custom_provider_audiobook_request = Request.create!(book: book, user: users(:one), status: :downloading)
    custom_result = @custom_provider_audiobook_request.search_results.create!(
      guid: "custom:#{provider.id}:custom-audio-1",
      title: "Custom Provider Audiobook - Provider Narrator [M4B]",
      indexer: provider.name,
      source: SearchResult::SOURCE_CUSTOM,
      acquisition_provider: provider,
      provider_result_id: "custom-audio-1",
      provider_payload: { "download_type" => "direct", "format" => "m4b" },
      status: :selected
    )
    @custom_provider_audiobook_download = @custom_provider_audiobook_request.downloads.create!(
      name: custom_result.title,
      search_result: custom_result,
      status: :queued
    )
  end

  def build_zip_archive(entries)
    require "zip"

    Tempfile.create([ "shelfarr-test-", ".zip" ]) do |file|
      file.close
      Zip::File.open(file.path, create: true) do |zipfile|
        entries.each do |name, content|
          zipfile.get_output_stream(name) { |stream| stream.write(content) }
        end
      end
      File.binread(file.path)
    end
  end

  def valid_mp3_audio
    id3_header = "ID3\x04\x00\x00\x00\x00\x00\x00".b
    mpeg_frame_header = "\xFF\xFB\x90\x64".b
    frames = 3.times.map { mpeg_frame_header + SecureRandom.random_bytes(413) }.join
    id3_header + frames
  end

  def valid_wav_audio
    samples = "\0".b * 4_096
    "RIFF".b + [ 36 + samples.bytesize ].pack("V") + "WAVEfmt " +
      [ 16, 1, 1, 8_000, 16_000, 2, 16 ].pack("VvvVVvv") +
      "data" + [ samples.bytesize ].pack("V") + samples
  end

  def valid_png_image
    Base64.decode64(
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    )
  end

  def valid_m4b_audio
    ftyp = [ 24 ].pack("N") + "ftyp" + "M4B \x00\x00\x00\x00M4B mp42".b
    payload = SecureRandom.random_bytes(2.kilobytes)
    ftyp + [ payload.bytesize + 8 ].pack("N") + "mdat" + payload
  end

  def configure_prowlarr!
    SettingsService.set(:prowlarr_url, "http://localhost:9696")
    SettingsService.set(:prowlarr_api_key, "test-api-key-12345")
    IndexerClients::Prowlarr.reset_connection!
  end

  def assign_magnet_result!(indexer_id:)
    hash = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
    magnet = "magnet:?xt=urn:btih:#{hash}"
    @selected_result.update!(
      indexer_id: indexer_id,
      source: SearchResult::SOURCE_PROWLARR,
      download_url: nil,
      magnet_url: magnet
    )
    magnet
  end

  def stub_prowlarr_indexers(indexers)
    stub_request(:get, %r{localhost:9696/api/v1/indexer})
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: indexers.to_json
      )
  end

  def use_transmission_client!
    @client.destroy!
    @client = DownloadClient.create!(
      name: "Test Transmission",
      client_type: "transmission",
      url: "http://localhost:9091/transmission/rpc",
      username: "admin",
      password: "adminadmin",
      priority: 0,
      enabled: true
    )
    Thread.current[:transmission_sessions] = {}
    Thread.current[:transmission_protocols] = {}
    @client
  end

  def stub_transmission_jsonrpc_handshake
    stub_request(:post, "http://localhost:9091/transmission/rpc")
      .with { |request| transmission_jsonrpc?(request, method: "session_get") }
      .to_return(
        {
          status: 409,
          headers: { "x-transmission-session-id" => "session-id" },
          body: { "result" => "session", "arguments" => {} }.to_json
        },
        {
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "jsonrpc" => "2.0", "result" => { "version" => "4.1.1" }, "id" => 1 }.to_json
        }
      )
  end

  def stub_transmission_empty_torrent_list
    stub_request(:post, "http://localhost:9091/transmission/rpc")
      .with { |request| transmission_jsonrpc?(request, method: "torrent_get") }
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: { "jsonrpc" => "2.0", "result" => { "torrents" => [] }, "id" => 1 }.to_json
      )
  end

  def transmission_jsonrpc?(request, method:)
    body = JSON.parse(request.body)
    body["jsonrpc"] == "2.0" && body["method"] == method && body["id"] == 1
  end

  def stub_qbittorrent_magnet_add(magnet)
    hash = MagnetLink.info_hash(magnet)
    captured = { body: {} }

    stub_qbittorrent_connection("http://localhost:8080")

    stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
      .with { |request|
        captured[:body] = request.body.is_a?(Hash) ? request.body : URI.decode_www_form(request.body.to_s).to_h
        true
      }
      .to_return(status: 200, body: "Ok.")

    stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{hash}")
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: [ { "hash" => hash, "name" => "Test Torrent", "progress" => 0, "state" => "downloading", "size" => 1000, "content_path" => "/downloads/Test Torrent" } ].to_json
      )

    captured
  end

  def stub_qbittorrent_success(torrent_url: "http://example.com/download/test.torrent")
    info_dict = {
      "name" => "Test Torrent",
      "piece length" => 16384,
      "pieces" => "x" * 20,
      "length" => 1000
    }
    torrent_data = { "info" => info_dict }.bencode
    # The hash will be SHA1 of the bencoded info dict. We use a fixed hash in the test since we control the torrent data
    expected_hash = Digest::SHA1.hexdigest(info_dict.bencode).downcase

    stub_request(:get, torrent_url)
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/x-bittorrent" },
        body: torrent_data
      )

    stub_qbittorrent_connection("http://localhost:8080")

    stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
      .to_return(status: 200, body: "Ok.")

    stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: [ { "hash" => expected_hash, "name" => "Test Torrent", "progress" => 0, "state" => "downloading", "size" => 1000, "content_path" => "/downloads/Test Torrent" } ].to_json
      )
  end

  def with_outbound_resolver(resolver)
    previous = OutboundUrlGuard.resolver
    OutboundUrlGuard.resolver = resolver
    yield
  ensure
    OutboundUrlGuard.resolver = previous
  end

  module QbittorrentSleepGuard
    def sleep(seconds)
      return if Thread.current[:qbittorrent_sleep_disabled]

      super
    end
  end
  private_constant :QbittorrentSleepGuard

  def without_qbittorrent_sleep
    unless DownloadClients::Qbittorrent.ancestors.include?(QbittorrentSleepGuard)
      DownloadClients::Qbittorrent.prepend(QbittorrentSleepGuard)
    end

    previous = Thread.current[:qbittorrent_sleep_disabled]
    Thread.current[:qbittorrent_sleep_disabled] = true
    yield
  ensure
    Thread.current[:qbittorrent_sleep_disabled] = previous
  end

  def build_test_logger
    Class.new do
      attr_reader :messages

      def initialize
        @messages = []
      end

      def debug(message)
        @messages << message
      end

      def info(message)
        @messages << message
      end

      def warn(message)
        @messages << message
      end

      def error(message)
        @messages << message
      end
    end.new
  end
end
