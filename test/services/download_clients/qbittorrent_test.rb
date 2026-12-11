# frozen_string_literal: true

require "test_helper"

class DownloadClients::QbittorrentTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  QBITTORRENT_API_KEY = "qbt_aaaaaaaaaaaaaaaaaaaaaaaaaaaa"

  setup do
    @client_record = DownloadClient.create!(
      name: "Test qBittorrent",
      client_type: "qbittorrent",
      url: "http://localhost:8080",
      username: "admin",
      password: "adminadmin",
      priority: 0,
      enabled: true
    )
    @client = @client_record.adapter

    Thread.current[:qbittorrent_sessions] = {}
  end

  test "add_torrent authenticates and adds torrent with magnet link" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2", "name" => "Test", "progress" => 0, "state" => "downloading", "size" => 100, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent("magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")
      assert_equal "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2", result
    end
  end

  test "guarded magnet submission strips tracker and webseed endpoints" do
    hash = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
    magnet = "magnet:?xt=urn:btih:#{hash}&tr=http%3A%2F%2F169.254.169.254%2Ftracker&ws=http%3A%2F%2F10.0.0.5%2Fbook"

    prepared = @client.send(:prepare_torrent_submission, magnet, validate_source_url: true)

    assert_equal "magnet:?xt=urn:btih:#{hash}", prepared[:url]
    assert_equal hash, prepared[:hash]
  end

  test "guarded magnet submission rejects a missing BTIH" do
    assert_raises(DownloadClients::Base::Error) do
      @client.send(
        :prepare_torrent_submission,
        "magnet:?tr=http%3A%2F%2F169.254.169.254%2Ftracker",
        validate_source_url: true
      )
    end
  end

  test "guarded magnet submission rejects oversized parameter sets before parsing" do
    magnet = "magnet:?xt=urn:btih:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&dn=#{'x' * DownloadClients::Base::MAX_UNTRUSTED_MAGNET_BYTES}"

    assert_raises(DownloadClients::Base::Error) do
      @client.send(:prepare_torrent_submission, magnet, validate_source_url: true)
    end
  end

  test "guarded torrent data strips tracker and webseed endpoints" do
    torrent = {
      "announce" => "http://169.254.169.254/tracker",
      "announce-list" => [ [ "http://10.0.0.5/tracker" ] ],
      "url-list" => [ "http://127.0.0.1/book.zip" ],
      "httpseeds" => [ "http://192.168.1.2/book.zip" ],
      "nodes" => [ [ "10.0.0.6", 6881 ] ],
      "info" => {
        "name" => "book.zip",
        "piece length" => 16_384,
        "pieces" => "x" * 20,
        "length" => 1_000
      }
    }.bencode

    sanitized = BEncode.load(@client.send(:sanitize_untrusted_torrent_data!, torrent))

    assert_equal [ "info" ], sanitized.keys
    assert_equal 1_000, sanitized.dig("info", "length")
  end

  test "guarded torrent data rejects malformed file metadata with a typed error" do
    malformed = { "info" => { "files" => [ "chapter.mp3" ] } }.bencode

    assert_raises(DownloadClients::Base::Error) do
      @client.send(:sanitize_untrusted_torrent_data!, malformed)
    end
  end

  test "guarded torrent data rejects incomplete v1 file and piece schemas" do
    malformed = {
      "info" => {
        "name" => "book",
        "piece length" => 16_384,
        "pieces" => "x" * 20,
        "files" => [ { "length" => 1_000 } ]
      }
    }.bencode

    assert_raises(DownloadClients::Base::Error) do
      @client.send(:sanitize_untrusted_torrent_data!, malformed)
    end
  end

  test "guarded torrent data rejects alternate and symlink path metadata" do
    malformed = {
      "info" => {
        "name" => "book",
        "piece length" => 16_384,
        "pieces" => "x" * 20,
        "files" => [
          {
            "length" => 1_000,
            "path" => [ "chapter.mp3" ],
            "path.utf-8" => [ "other.mp3" ],
            "attr" => "l",
            "symlink path" => [ "target" ]
          }
        ]
      }
    }.bencode

    assert_raises(DownloadClients::Base::Error) do
      @client.send(:sanitize_untrusted_torrent_data!, malformed)
    end
  end

  test "guarded torrent data rejects duplicate and ancestor-conflicting paths" do
    malformed = {
      "info" => {
        "name" => "book",
        "piece length" => 16_384,
        "pieces" => "x" * 20,
        "files" => [
          { "length" => 500, "path" => [ "chapter" ] },
          { "length" => 500, "path" => [ "chapter", "part.mp3" ] }
        ]
      }
    }.bencode

    assert_raises(DownloadClients::Base::Error) do
      @client.send(:sanitize_untrusted_torrent_data!, malformed)
    end
  end

  test "guarded torrent data rejects excessive bencode nesting before decoding" do
    nested = ("l" * (DownloadClients::Base::MAX_BENCODE_DEPTH + 1)) +
      ("e" * (DownloadClients::Base::MAX_BENCODE_DEPTH + 1))

    error = assert_raises(DownloadClients::Base::Error) do
      @client.send(:sanitize_untrusted_torrent_data!, nested)
    end
    assert_includes error.message, "nested too deeply"
  end

  test "guarded torrent data rejects oversized integers before decoding" do
    oversized = "d4:infod6:lengthi#{'9' * (DownloadClients::Base::MAX_BENCODE_INTEGER_DIGITS + 1)}eee"

    error = assert_raises(DownloadClients::Base::Error) do
      @client.send(:sanitize_untrusted_torrent_data!, oversized)
    end
    assert_includes error.message, "integer exceeds"
  end

  test "guarded torrent data rejects malformed private metadata with a typed error" do
    malformed = {
      "info" => {
        "private" => {},
        "name" => "book.zip",
        "length" => 1_000
      }
    }.bencode

    assert_raises(DownloadClients::Base::Error) do
      @client.send(:sanitize_untrusted_torrent_data!, malformed)
    end
  end

  test "guarded torrent fetch rejects an oversized response before buffering it" do
    previous_resolver = OutboundUrlGuard.resolver
    OutboundUrlGuard.resolver = ->(_host) { [ "203.0.113.10" ] }

    VCR.turned_off do
      stub_request(:get, "https://files.test/book.torrent")
        .to_return(
          status: 200,
          headers: { "Content-Length" => (DownloadClients::Base::MAX_GUARDED_TORRENT_BYTES + 1).to_s },
          body: ""
        )

      error = assert_raises(DownloadClients::Base::Error) do
        @client.send(:resolve_guarded_torrent_source, "https://files.test/book.torrent")
      end
      assert_includes error.message, "size limit"
    end
  ensure
    OutboundUrlGuard.resolver = previous_resolver
  end

  test "add_torrent waits for delayed torrent registration using configured verification settings" do
    @client_record.update!(
      torrent_verification_max_attempts: 5,
      torrent_verification_wait_time: 0
    )

    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")
        .to_return(
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json },
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json },
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json },
          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [ { "hash" => "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2", "name" => "Delayed Test", "progress" => 0, "state" => "downloading", "size" => 100, "content_path" => "/downloads" } ].to_json
          }
        )

      result = @client.add_torrent("magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")

      assert_equal "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2", result
    end
  end

  test "add_torrent accepts whitespace-padded success response" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.\n")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2", "name" => "Test", "progress" => 0, "state" => "downloading", "size" => 100, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent("magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")

      assert_equal "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2", result
    end
  end

  test "add_torrent returns torrent id from qBittorrent JSON success response" do
    VCR.turned_off do
      info_dict = {
        "name" => "JSON Response Book.epub",
        "piece length" => 16384,
        "pieces" => "j" * 20,
        "length" => 512
      }
      torrent_data = { "info" => info_dict }.bencode
      expected_hash = Digest::SHA1.hexdigest(info_dict.bencode).downcase

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://prowlarr:9696/api/v1/indexer/download/456")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/x-bittorrent" },
          body: torrent_data
        )

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            "success_count" => 1,
            "failure_count" => 0,
            "pending_count" => 0,
            "added_torrent_ids" => [ expected_hash ]
          }.to_json
        )

      result = @client.add_torrent("http://prowlarr:9696/api/v1/indexer/download/456")

      assert_equal expected_hash, result
    end
  end

  test "add_torrent accepts qBittorrent async JSON success response" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://example.com/file.torrent")
        .to_timeout

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(
          status: 202,
          headers: { "Content-Type" => "application/json" },
          body: {
            "success_count" => 0,
            "failure_count" => 0,
            "pending_count" => 1,
            "added_torrent_ids" => []
          }.to_json
        )

      stub_tagged_hash_poll("async123")

      result = @client.add_torrent("http://example.com/file.torrent")

      assert_equal "async123", result
    end
  end

  test "add_torrent falls back to polling when torrent file cannot be downloaded" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://example.com/file.torrent")
        .to_timeout

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      stub_tagged_hash_poll("def456abc789")

      result = @client.add_torrent("http://example.com/file.torrent")
      assert_equal "def456abc789", result
    end
  end

  test "add_torrent polling fallback returns the torrent carrying this add's tag" do
    foreign_hash = "a" * 40
    tagged_hash = "b" * 40
    torrent_url = "http://prowlarr.example:9696/1/download?id=115"
    @client_record.update!(category: "shelfarr")
    captured = {}
    unfiltered_calls = 0

    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, torrent_url)
        .to_return(status: 403, body: "Indexer grab limit reached")
      stub_webapi_version!("2.8.3")
      stub_dispatch_tag_delete!

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with { |request|
          body = request.body
          parsed = body.is_a?(Hash) ? body : URI.decode_www_form(body.to_s).to_h
          captured.replace(parsed.transform_keys(&:to_s))
          true
        }
        .to_return(status: 200, body: "Ok.")

      stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
        .to_return do |request|
          tag = Rack::Utils.parse_query(request.uri.query.to_s)["tag"]
          payload = if tag.present?
            [ { "hash" => tagged_hash, "tags" => tag } ]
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

      result = @client.stub(:sleep, nil) { @client.add_torrent(torrent_url) }

      assert_equal tagged_hash, result, "polling fallback returned #{result.inspect} instead of the tagged torrent"
      assert_match(/\Ashelfarr-[0-9a-f]{16}\z/, captured["tags"])
      assert_equal "shelfarr", captured["category"]
    end
  end

  test "refuses to add an unhashed torrent when WebAPI is older than 2.6.2" do
    torrent_url = "http://indexer.example/download/1"
    foreign_hash = "e" * 40
    add_request = nil

    VCR.turned_off do
      stub_qbit_login!
      stub_webapi_version!("2.6.1")
      stub_request(:get, torrent_url).to_return(status: 403, body: "no")
      add_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")
      stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => foreign_hash, "name" => "Foreign" } ].to_json
        )

      result = nil
      error = nil
      begin
        result = @client.stub(:sleep, nil) { @client.add_torrent(torrent_url) }
      rescue DownloadClients::Base::Error => caught
        error = caught
      end

      assert error, "expected a configuration error before adding, got #{result.inspect}"
      assert_match(/tag/i, error.message)
      assert_match(/2\.6\.2/, error.message)
      assert_not_requested add_request
      refute_equal foreign_hash, result
    end
  end

  test "add_torrent tags an unhashed torrent on WebAPI 2.6.2" do
    torrent_url = "http://indexer.example/download/262"
    tagged_hash = "c" * 40
    captured = {}

    VCR.turned_off do
      stub_qbit_login!
      stub_webapi_version!("2.6.2")
      stub_request(:get, torrent_url).to_return(status: 403, body: "no")
      stub_dispatch_tag_delete!
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with { |request|
          captured.replace(add_torrent_params(request).transform_keys(&:to_s))
          true
        }
        .to_return(status: 200, body: "Ok.")
      stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
        .to_return do |request|
          tag = Rack::Utils.parse_query(request.uri.query.to_s)["tag"].to_s
          body = [ { "hash" => tagged_hash, "tags" => tag } ]
          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: body.to_json
          }
        end

      result = @client.stub(:sleep, nil) { @client.add_torrent(torrent_url) }

      assert_equal tagged_hash, result
      assert_match(/\Ashelfarr-[0-9a-f]{16}\z/, captured["tags"])
    end
  end

  test "deletes the dispatch tag after correlating the added torrent" do
    torrent_url = "http://indexer.example/download/correlated"
    tagged_hash = "d" * 40
    sent_tag = nil
    deleted_tags = nil

    VCR.turned_off do
      stub_qbit_login!
      stub_webapi_version!("2.8.3")
      stub_request(:get, torrent_url).to_return(status: 403, body: "no")
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with { |request|
          sent_tag = add_torrent_params(request)["tags"]
          true
        }
        .to_return(status: 200, body: "Ok.")
      stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
        .to_return do |request|
          tag = Rack::Utils.parse_query(request.uri.query.to_s)["tag"].to_s
          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [ { "hash" => tagged_hash, "tags" => tag } ].to_json
          }
        end
      delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
        .with { |request|
          deleted_tags = add_torrent_params(request)["tags"]
          true
        }
        .to_return(status: 200, body: "")

      result = @client.stub(:sleep, nil) { @client.add_torrent(torrent_url) }

      assert_equal tagged_hash, result
      assert_match(/\Ashelfarr-[0-9a-f]{16}\z/, sent_tag)
      assert_equal sent_tag, deleted_tags
      assert_requested delete_request, times: 1
      assert_no_enqueued_jobs only: QbittorrentDispatchTagCleanupJob
    end
  end

  test "deletes the dispatch tag when the add response already includes the hash" do
    torrent_url = "http://indexer.example/download/early-id"
    added_hash = "1" * 40
    sent_tag = nil
    deleted_tags = nil

    VCR.turned_off do
      stub_qbit_login!
      stub_webapi_version!("2.11.0")
      stub_request(:get, torrent_url).to_return(status: 403, body: "no")
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with { |request|
          sent_tag = add_torrent_params(request)["tags"]
          true
        }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "added_torrent_ids" => [ added_hash ], "success_count" => 1 }.to_json
        )
      delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
        .with { |request|
          deleted_tags = add_torrent_params(request)["tags"]
          true
        }
        .to_return(status: 200, body: "")

      result = @client.add_torrent(torrent_url)

      assert_equal added_hash, result
      assert_match(/\Ashelfarr-[0-9a-f]{16}\z/, sent_tag)
      assert_equal sent_tag, deleted_tags
      assert_requested delete_request, times: 1
    end
  end

  test "deletes the dispatch tag when tagged hash detection is abandoned" do
    torrent_url = "http://indexer.example/download/abandoned"
    foreign_hash = "9" * 40
    sent_tag = nil
    deleted_tags = nil

    VCR.turned_off do
      stub_qbit_login!
      stub_webapi_version!("2.8.3")
      stub_request(:get, torrent_url).to_return(status: 403, body: "no")
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with { |request|
          sent_tag = add_torrent_params(request)["tags"]
          true
        }
        .to_return(status: 200, body: "Ok.")
      stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => foreign_hash, "name" => "Foreign" } ].to_json
        )
      delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
        .with { |request|
          deleted_tags = add_torrent_params(request)["tags"]
          true
        }
        .to_return(status: 200, body: "")

      result = @client.stub(:sleep, nil) { @client.add_torrent(torrent_url) }

      assert_nil result
      assert_match(/\Ashelfarr-[0-9a-f]{16}\z/, sent_tag)
      assert_equal sent_tag, deleted_tags
      assert_requested delete_request, times: 1
    end
  end

  test "reconciles a dispatch tag recreated after an abandoned async url fetch" do
    torrent_url = "http://indexer.example/download/slow-fetch"
    foreign_hash = "8" * 40
    sent_tag = nil

    VCR.turned_off do
      stub_qbit_login!
      stub_webapi_version!("2.8.3")
      stub_request(:get, torrent_url).to_return(status: 403, body: "no")
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with { |request|
          sent_tag = add_torrent_params(request)["tags"]
          true
        }
        .to_return(status: 200, body: "Ok.")
      stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => foreign_hash, "name" => "Foreign" } ].to_json
        )
      delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
        .to_return(status: 200, body: "")

      result = @client.stub(:sleep, nil) { @client.add_torrent(torrent_url) }

      assert_nil result
      assert_match(/\Ashelfarr-[0-9a-f]{16}\z/, sent_tag)
      assert_enqueued_jobs QbittorrentDispatchTagCleanupJob::CLEANUP_DELAYS.size,
        only: QbittorrentDispatchTagCleanupJob
      assert_enqueued_with(
        job: QbittorrentDispatchTagCleanupJob,
        args: [ @client_record.id, sent_tag ]
      )

      # Polling already deleted the tag. A slow fetch then recreates it, so
      # reconciliation has to delete that same tag again.
      QbittorrentDispatchTagCleanupJob.perform_now(@client_record.id, sent_tag)

      assert_requested delete_request, times: 2
    end
  end

  test "deletes the dispatch tag when the add request fails" do
    torrent_url = "http://indexer.example/download/add-failed"
    sent_tag = nil
    deleted_tags = nil

    VCR.turned_off do
      stub_qbit_login!
      stub_webapi_version!("2.8.3")
      stub_request(:get, torrent_url).to_return(status: 403, body: "no")
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with { |request|
          sent_tag = add_torrent_params(request)["tags"]
          true
        }
        .to_return(status: 503, body: "unavailable")
      delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
        .with { |request|
          deleted_tags = add_torrent_params(request)["tags"]
          true
        }
        .to_return(status: 200, body: "")

      error = assert_raises(DownloadClients::Base::ConnectionError) do
        @client.add_torrent(torrent_url)
      end

      assert_equal "qBittorrent API error: 503", error.message
      assert_match(/\Ashelfarr-[0-9a-f]{16}\z/, sent_tag)
      assert_equal sent_tag, deleted_tags
      assert_requested delete_request, times: 1
    end
  end

  test "schedules dispatch tag cleanup when the hash poll fails" do
    torrent_url = "http://indexer.example/download/poll-failed"
    sent_tag = nil

    VCR.turned_off do
      stub_qbit_login!
      stub_webapi_version!("2.8.3")
      stub_request(:get, torrent_url).to_return(status: 403, body: "no")
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with { |request|
          sent_tag = add_torrent_params(request)["tags"]
          true
        }
        .to_return(status: 200, body: "Ok.")
      stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
        .to_raise(Faraday::ConnectionFailed.new("connection reset"))
      delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
        .to_return(status: 200, body: "")

      error = assert_raises(DownloadClients::Base::ConnectionError) do
        @client.stub(:sleep, nil) { @client.add_torrent(torrent_url) }
      end

      assert_match(/connection reset/, error.message)
      assert_match(/\Ashelfarr-[0-9a-f]{16}\z/, sent_tag)
      assert_requested delete_request, times: 1
      assert_enqueued_jobs QbittorrentDispatchTagCleanupJob::CLEANUP_DELAYS.size,
        only: QbittorrentDispatchTagCleanupJob
      assert_enqueued_with(
        job: QbittorrentDispatchTagCleanupJob,
        args: [ @client_record.id, sent_tag ]
      )
    end
  end

  test "retries dispatch tag deletion when correlation succeeds but deleteTags fails" do
    torrent_url = "http://indexer.example/download/delete-tag-rejected"
    tagged_hash = "f" * 40
    sent_tag = nil

    VCR.turned_off do
      stub_qbit_login!
      stub_webapi_version!("2.8.3")
      stub_request(:get, torrent_url).to_return(status: 403, body: "no")
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with { |request|
          sent_tag = add_torrent_params(request)["tags"]
          true
        }
        .to_return(status: 200, body: "Ok.")
      stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
        .to_return do |request|
          tag = Rack::Utils.parse_query(request.uri.query.to_s)["tag"].to_s
          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [ { "hash" => tagged_hash, "tags" => tag } ].to_json
          }
        end
      delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
        .to_return(status: 500, body: "unavailable")

      result = @client.stub(:sleep, nil) { @client.add_torrent(torrent_url) }

      assert_equal tagged_hash, result
      assert_match(/\Ashelfarr-[0-9a-f]{16}\z/, sent_tag)
      assert_requested delete_request, times: 1
      assert_enqueued_with(
        job: QbittorrentDispatchTagCleanupJob,
        args: [ @client_record.id, sent_tag ]
      )
    end
  end

  test "returns the correlated hash when dispatch tag deletion fails" do
    torrent_url = "http://indexer.example/download/delete-fails"
    tagged_hash = "c" * 40

    VCR.turned_off do
      stub_qbit_login!
      stub_webapi_version!("2.8.3")
      stub_request(:get, torrent_url).to_return(status: 403, body: "no")
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")
      stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
        .to_return do |request|
          tag = Rack::Utils.parse_query(request.uri.query.to_s)["tag"].to_s
          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [ { "hash" => tagged_hash, "tags" => tag } ].to_json
          }
        end
      delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
        .to_raise(Faraday::ConnectionFailed.new("connection reset"))

      result = @client.stub(:sleep, nil) { @client.add_torrent(torrent_url) }

      assert_equal tagged_hash, result
      assert_requested delete_request, times: 1
    end
  end

  test "reauthenticates once when an expired session rejects dispatch tag deletion" do
    tag = "shelfarr-abcdef0123456789"
    Thread.current[:qbittorrent_sessions][@client_record.id] = {
      cookie_name: "SID",
      cookie_value: "expired"
    }
    cookies = []

    VCR.turned_off do
      login = stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=fresh; path=/" },
          body: "Ok."
        )
      delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
        .with(body: hash_including("tags" => tag))
        .to_return do |request|
          cookies << request.headers["Cookie"]
          {
            status: cookies.size == 1 ? 403 : 200,
            body: cookies.size == 1 ? "Forbidden" : ""
          }
        end

      assert_equal true, @client.remove_dispatch_tag(tag)

      assert_requested login, times: 1
      assert_requested delete_request, times: 2
      assert_equal [ "SID=expired", "SID=fresh" ], cookies
      assert_equal "fresh", Thread.current[:qbittorrent_sessions][@client_record.id][:cookie_value]
    end
  end

  test "does not replace a rejected bearer token by logging in for dispatch tag deletion" do
    tag = "shelfarr-abcdef0123456789"
    @client_record.update!(api_key: QBITTORRENT_API_KEY)

    VCR.turned_off do
      delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
        .with { |request|
          request.headers["Authorization"] == "Bearer #{QBITTORRENT_API_KEY}" &&
            request.headers["Cookie"].nil?
        }
        .to_return(status: 403, body: "Forbidden")

      assert_equal false, @client.remove_dispatch_tag(tag)

      assert_requested delete_request, times: 1
      assert_not_requested :post, "http://localhost:8080/api/v2/auth/login"
    end
  end

  test "add_torrent skips hash pre-computation for relative torrent URLs and falls back to polling" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      # Since relative URL cannot be used for hash pre-computation, it should fall back to polling
      # First call: get existing hashes (empty)
      # Second call: after adding, find new hash
      stub_tagged_hash_poll("relative123")

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      result = @client.add_torrent("/download/123.torrent")
      assert_equal "relative123", result
    end
  end

  test "list_torrents returns array of TorrentInfo" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            {
              "hash" => "abc123def456",
              "name" => "Test Torrent",
              "progress" => 0.75,
              "state" => "downloading",
              "size" => 1073741824,
              "content_path" => "/downloads/Test Torrent"
            }
          ].to_json
        )

      torrents = @client.list_torrents

      assert_kind_of Array, torrents
      assert_equal 1, torrents.size

      torrent = torrents.first
      assert_kind_of DownloadClients::Base::TorrentInfo, torrent
      assert_equal "abc123def456", torrent.hash
      assert_equal "Test Torrent", torrent.name
      assert_equal 75, torrent.progress
      assert_equal :downloading, torrent.state
    end
  end

  test "list_torrents normalizes qBittorrent v5 stopped states" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            {
              "hash" => "stopped-up-hash",
              "name" => "Stopped Upload",
              "progress" => 1.0,
              "state" => "stoppedUP",
              "size" => 1073741824,
              "content_path" => "/downloads/Stopped Upload"
            },
            {
              "hash" => "stopped-down-hash",
              "name" => "Stopped Download",
              "progress" => 0.42,
              "state" => "stoppedDL",
              "size" => 1073741824,
              "content_path" => "/downloads/Stopped Download"
            }
          ].to_json
        )

      torrents = @client.list_torrents.index_by(&:hash)

      assert_equal :completed, torrents.fetch("stopped-up-hash").state
      assert_equal :paused, torrents.fetch("stopped-down-hash").state
    end
  end

  test "test_connection returns true when successful" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://localhost:8080/api/v2/app/version")
        .to_return(status: 200, body: "v4.6.0")

      assert @client.test_connection
    end
  end

  test "test_connection uses bearer API key without cookie login" do
    VCR.turned_off do
      @client_record.update!(api_key: QBITTORRENT_API_KEY)
      Thread.current[:qbittorrent_sessions][@client_record.id] = {
        cookie_name: "SID",
        cookie_value: "stale_session_id"
      }

      version_stub = stub_request(:get, "http://localhost:8080/api/v2/app/version")
        .with do |request|
          request.headers["Authorization"] == "Bearer #{QBITTORRENT_API_KEY}" &&
            request.headers["Cookie"].nil?
        end
        .to_return(status: 200, body: "v5.2.0")

      assert @client.test_connection
      assert_requested version_stub
      assert_not_requested(:post, "http://localhost:8080/api/v2/auth/login")
    end
  end

  test "test_connection does not fall back to cookie login when bearer API key is rejected" do
    VCR.turned_off do
      @client_record.update!(api_key: QBITTORRENT_API_KEY)

      stub_request(:get, "http://localhost:8080/api/v2/app/version")
        .with(headers: { "Authorization" => "Bearer #{QBITTORRENT_API_KEY}" })
        .to_return(status: 403, body: "Forbidden")

      error = assert_raises(DownloadClients::Base::AuthenticationError) do
        @client.test_connection
      end

      assert_equal "Unauthorized", error.message
      assert_not_requested(:post, "http://localhost:8080/api/v2/auth/login")
    end
  end

  test "remove_torrent reports a rejected bearer API key as an authentication failure" do
    VCR.turned_off do
      @client_record.update!(api_key: QBITTORRENT_API_KEY)

      stub_request(:post, "http://localhost:8080/api/v2/torrents/delete")
        .with(headers: { "Authorization" => "Bearer #{QBITTORRENT_API_KEY}" })
        .to_return(status: 403, body: "Forbidden")

      error = assert_raises(DownloadClients::Base::AuthenticationError) do
        @client.remove_torrent("rejected-hash")
      end

      assert_equal "qBittorrent authentication failed (HTTP 403) at http://localhost:8080", error.message
      assert_not_requested(:post, "http://localhost:8080/api/v2/auth/login")
    end
  end

  test "test_connection retains cookie login for a legacy malformed API key" do
    VCR.turned_off do
      @client_record.update_column(:api_key, "legacy-client-api-key")
      @client = @client_record.reload.adapter

      login_stub = stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      version_stub = stub_request(:get, "http://localhost:8080/api/v2/app/version")
        .with(headers: { "Cookie" => "SID=test_session_id" })
        .to_return(status: 200, body: "v4.6.0")

      assert @client.test_connection
      assert_requested login_stub
      assert_requested version_stub
    end
  end

  test "test_connection raises unauthorized when login is rejected" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(status: 401, body: "Fails.")

      error = assert_raises(DownloadClients::Base::AuthenticationError) do
        @client.test_connection
      end

      assert_equal "Unauthorized", error.message
    end
  end

  test "test_connection raises connection refused" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_raise(Errno::ECONNREFUSED.new("Connection refused - connect(2)"))

      error = assert_raises(DownloadClients::Base::ConnectionError) do
        @client.test_connection
      end

      assert_equal "Connection refused", error.message
    end
  end

  test "test_connection raises a timeout" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login").to_timeout

      error = assert_raises(DownloadClients::Base::ConnectionError) do
        @client.test_connection
      end

      assert_equal "Connection timed out", error.message
    end
  end

  test "test_connection raises DNS failures" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login").to_raise(
        SocketError.new("Failed to open TCP connection to localhost:8080 (getaddrinfo: Name or service not known)")
      )

      error = assert_raises(DownloadClients::Base::ConnectionError) do
        @client.test_connection
      end

      assert_equal "Could not resolve host", error.message
    end
  end

  test "test_connection raises TLS failures" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_raise(Faraday::SSLError.new("SSL certificate verify failed"))

      error = assert_raises(DownloadClients::Base::ConnectionError) do
        @client.test_connection
      end

      assert_equal "TLS connection failed", error.message
    end
  end

  test "test_connection reports an authentication failure" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(status: 401, body: "Fails.")

      error = assert_raises(DownloadClients::Base::AuthenticationError) do
        @client.test_connection
      end

      assert_equal "Unauthorized", error.message
    end
  end

  test "test_connection raises when the API endpoint returns 404" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      # Simulates seedbox subpath issue where auth works but API returns 404
      stub_request(:get, "http://localhost:8080/api/v2/app/version")
        .to_return(status: 404, body: "<html><head><title>404 Not Found</title></head></html>")

      error = assert_raises(DownloadClients::Base::Error) do
        @client.test_connection
      end

      assert_equal DownloadClients::Base::Error, error.class
      assert_equal "qBittorrent API error: 404", error.message
    end
  end

  test "TorrentInfo.completed? returns true for completed state" do
    info = DownloadClients::Base::TorrentInfo.new(
      hash: "abc123", name: "Test", progress: 100,
      state: :completed, size_bytes: 1000, download_path: "/downloads"
    )
    assert info.completed?
  end

  test "TorrentInfo.downloading? returns true for downloading state" do
    info = DownloadClients::Base::TorrentInfo.new(
      hash: "abc123", name: "Test", progress: 50,
      state: :downloading, size_bytes: 1000, download_path: "/downloads"
    )
    assert info.downloading?
  end

  test "TorrentInfo.failed? returns true for failed state" do
    info = DownloadClients::Base::TorrentInfo.new(
      hash: "abc123", name: "Test", progress: 0,
      state: :failed, size_bytes: 1000, download_path: "/downloads"
    )
    assert info.failed?
  end

  test "parse_torrent falls back to save_path + name when content_path is missing" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [
            {
              "hash" => "abc123def456",
              "name" => "Test Torrent",
              "progress" => 1.0,
              "state" => "uploading",
              "size" => 1073741824,
              "save_path" => "/downloads/category"
            }
          ].to_json
        )

      torrents = @client.list_torrents

      assert_equal 1, torrents.size
      torrent = torrents.first
      assert_equal "/downloads/category/Test Torrent", torrent.download_path
    end
  end

  # === Hash Extraction Tests (Race Condition Fix) ===

  test "add_torrent extracts hash from downloaded torrent file" do
    VCR.turned_off do
      info_dict = {
        "name" => "Test Book.epub",
        "piece length" => 16384,
        "pieces" => "12345678901234567890", # 20 bytes (1 SHA1 hash)
        "length" => 1024
      }
      torrent_data = { "info" => info_dict }.bencode

      # Calculate expected hash (SHA1 of bencoded info dict)
      expected_hash = Digest::SHA1.hexdigest(info_dict.bencode).downcase

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://tracker.example.com/download/123.torrent")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/x-bittorrent" },
          body: torrent_data
        )

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{expected_hash}")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => expected_hash, "name" => "Test Book.epub", "progress" => 0, "state" => "downloading", "size" => 1024, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent("http://tracker.example.com/download/123.torrent")

      assert_equal expected_hash, result
      assert_requested(:get, "http://tracker.example.com/download/123.torrent")
    end
  end

  test "add_torrent extracts hash from torrent URL with query parameters" do
    VCR.turned_off do
      info_dict = {
        "name" => "Another Book.epub",
        "piece length" => 16384,
        "pieces" => "abcdefghijklmnopqrst",
        "length" => 2048
      }
      torrent_data = { "info" => info_dict }.bencode
      expected_hash = Digest::SHA1.hexdigest(info_dict.bencode).downcase

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://tracker.example.com/download.php?id=456&passkey=abc123")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/x-bittorrent" },
          body: torrent_data
        )

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{expected_hash}")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => expected_hash, "name" => "Another Book.epub", "progress" => 0, "state" => "downloading", "size" => 2048, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent("http://tracker.example.com/download.php?id=456&passkey=abc123")

      assert_equal expected_hash, result
    end
  end

  test "add_torrent falls back to polling when torrent download fails" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://tracker.example.com/download/missing.torrent")
        .to_return(status: 404, body: "Not Found")

      # Since torrent download failed, it should capture existing hashes first
      # First call: get existing hashes (empty)
      # Second call: after adding, find new hash
      stub_tagged_hash_poll("fallback123")

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      result = @client.add_torrent("http://tracker.example.com/download/missing.torrent")

      assert_equal "fallback123", result
    end
  end

  test "add_torrent falls back to polling when torrent file is invalid" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://tracker.example.com/download/invalid.torrent")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "text/html" },
          body: "<html>Login required</html>"
        )

      stub_tagged_hash_poll("polled456")

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      result = @client.add_torrent("http://tracker.example.com/download/invalid.torrent")

      assert_equal "polled456", result
    end
  end

  test "add_torrent handles torrent file without info dict" do
    VCR.turned_off do
      torrent_data = { "announce" => "http://tracker.example.com/announce" }.bencode

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://tracker.example.com/download/noinfo.torrent")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/x-bittorrent" },
          body: torrent_data
        )

      stub_tagged_hash_poll("noinfo789")

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      result = @client.add_torrent("http://tracker.example.com/download/noinfo.torrent")

      assert_equal "noinfo789", result
    end
  end

  test "add_torrent verifies torrent exists after adding with pre-computed hash" do
    VCR.turned_off do
      info_dict = { "name" => "Book.epub", "piece length" => 16384, "pieces" => "x" * 20, "length" => 100 }
      torrent_data = { "info" => info_dict }.bencode
      expected_hash = Digest::SHA1.hexdigest(info_dict.bencode).downcase

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://tracker.example.com/file.torrent")
        .to_return(status: 200, body: torrent_data)

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      info_stub = stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{expected_hash}")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => expected_hash, "name" => "Book.epub", "progress" => 0, "state" => "downloading", "size" => 100, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent("http://tracker.example.com/file.torrent")

      assert_equal expected_hash, result
      assert_requested(info_stub, times: 1)
    end
  end

  test "concurrent add_torrent calls get different hashes when pre-computed" do
    VCR.turned_off do
      info_dict_a = { "name" => "Book A.epub", "piece length" => 16384, "pieces" => "a" * 20, "length" => 100 }
      info_dict_b = { "name" => "Book B.epub", "piece length" => 16384, "pieces" => "b" * 20, "length" => 200 }
      torrent_data_a = { "info" => info_dict_a }.bencode
      torrent_data_b = { "info" => info_dict_b }.bencode
      expected_hash_a = Digest::SHA1.hexdigest(info_dict_a.bencode).downcase
      expected_hash_b = Digest::SHA1.hexdigest(info_dict_b.bencode).downcase

      assert_not_equal expected_hash_a, expected_hash_b

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://tracker.example.com/book_a.torrent")
        .to_return(status: 200, body: torrent_data_a)
      stub_request(:get, "http://tracker.example.com/book_b.torrent")
        .to_return(status: 200, body: torrent_data_b)

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{expected_hash_a}")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => expected_hash_a, "name" => "Book A.epub", "progress" => 0, "state" => "downloading", "size" => 100, "content_path" => "/downloads" } ].to_json
        )
      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{expected_hash_b}")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => expected_hash_b, "name" => "Book B.epub", "progress" => 0, "state" => "downloading", "size" => 200, "content_path" => "/downloads" } ].to_json
        )

      result_a = @client.add_torrent("http://tracker.example.com/book_a.torrent")
      result_b = @client.add_torrent("http://tracker.example.com/book_b.torrent")

      assert_equal expected_hash_a, result_a, "First torrent should get hash A"
      assert_equal expected_hash_b, result_b, "Second torrent should get hash B"
      assert_not_equal result_a, result_b, "Hashes should be different"
    end
  end

  test "add_torrent follows redirects when downloading torrent file" do
    VCR.turned_off do
      info_dict = { "name" => "Redirect Book.epub", "piece length" => 16384, "pieces" => "r" * 20, "length" => 100 }
      torrent_data = { "info" => info_dict }.bencode
      expected_hash = Digest::SHA1.hexdigest(info_dict.bencode).downcase

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://tracker.example.com/download/redirect.torrent")
        .to_return(status: 302, headers: { "Location" => "http://cdn.example.com/actual.torrent" })
      stub_request(:get, "http://cdn.example.com/actual.torrent")
        .to_return(status: 200, body: torrent_data)

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{expected_hash}")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => expected_hash, "name" => "Redirect Book.epub", "progress" => 0, "state" => "downloading", "size" => 100, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent("http://tracker.example.com/download/redirect.torrent")

      assert_equal expected_hash, result
    end
  end

  test "add_torrent submits resolved magnet URL when torrent URL redirects to magnet" do
    VCR.turned_off do
      magnet_url = "magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://tracker.example.com/download/redirect")
        .to_return(status: 302, headers: { "Location" => magnet_url })

      add_stub = stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with(body: hash_including("urls" => magnet_url))
        .to_return(status: 200, body: "Ok.")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2", "name" => "Test", "progress" => 0, "state" => "downloading", "size" => 100, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent("http://tracker.example.com/download/redirect")

      assert_equal "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2", result
      assert_requested(add_stub)
      assert_requested(:get, "http://tracker.example.com/download/redirect", times: 1)
    end
  end

  test "add_torrent uploads torrent file data as multipart payload without urls parameter" do
    VCR.turned_off do
      info_dict = {
        "name" => "Seedbox Book.epub",
        "piece length" => 16384,
        "pieces" => "s" * 20,
        "length" => 512
      }
      torrent_data = { "info" => info_dict }.bencode
      expected_hash = Digest::SHA1.hexdigest(info_dict.bencode).downcase

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://prowlarr:9696/api/v1/indexer/download/123")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/x-bittorrent" },
          body: torrent_data
        )

      add_stub = stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with do |request|
          request.headers["Content-Type"]&.include?("multipart/form-data") &&
            request.body.include?("name=\"torrents\"") &&
            !request.body.include?("name=\"urls\"")
        end
        .to_return(status: 200, body: "Ok.")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{expected_hash}")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => expected_hash, "name" => "Seedbox Book.epub", "progress" => 0, "state" => "downloading", "size" => 512, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent("http://prowlarr:9696/api/v1/indexer/download/123")

      assert_equal expected_hash, result
      assert_requested(add_stub)
      assert_requested(:get, "http://prowlarr:9696/api/v1/indexer/download/123", times: 1)
    end
  end

  test "add_torrent authenticates multipart API requests with bearer API key" do
    VCR.turned_off do
      @client_record.update!(api_key: QBITTORRENT_API_KEY)
      info_dict = {
        "name" => "API Key Book.epub",
        "piece length" => 16384,
        "pieces" => "s" * 20,
        "length" => 512
      }
      torrent_data = { "info" => info_dict }.bencode
      expected_hash = Digest::SHA1.hexdigest(info_dict.bencode).downcase

      download_stub = stub_request(:get, "http://prowlarr:9696/api/v1/indexer/download/api-key")
        .with { |request| request.headers["Authorization"].nil? }
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/x-bittorrent" },
          body: torrent_data
        )

      add_stub = stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with do |request|
          request.headers["Authorization"] == "Bearer #{QBITTORRENT_API_KEY}" &&
            request.headers["Cookie"].nil? &&
            request.headers["Content-Type"]&.include?("multipart/form-data")
        end
        .to_return(status: 200, body: "Ok.")

      verification_stub = stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{expected_hash}")
        .with(headers: { "Authorization" => "Bearer #{QBITTORRENT_API_KEY}" })
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => expected_hash, "name" => "API Key Book.epub", "progress" => 0, "state" => "downloading", "size" => 512, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent("http://prowlarr:9696/api/v1/indexer/download/api-key")

      assert_equal expected_hash, result
      assert_requested download_stub
      assert_requested add_stub
      assert_requested verification_stub
      assert_not_requested(:post, "http://localhost:8080/api/v2/auth/login")
    end
  end


  test "add_torrent returns nil when verification fails (torrent rejected by qBittorrent)" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      # Stub add torrent - qBittorrent returns "Ok." even when it fails silently
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      result = @client.add_torrent("magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")

      # Should return nil because verification failed
      assert_nil result
    end
  end

  test "add_torrent raises ConnectionError for transient API HTTP statuses" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      [ 408, 425, 429, 500, 503 ].each do |status|
        stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
          .to_return(
            status: status,
            headers: { "Content-Type" => "application/json" },
            body: { "error" => "unavailable" }.to_json
          )

        error = assert_raises(DownloadClients::Base::ConnectionError) do
          @client.add_torrent("magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")
        end
        assert_instance_of DownloadClients::Base::ConnectionError, error
        assert_equal "qBittorrent API error: #{status}", error.message
      end
    end
  end

  test "add_torrent returns nil for a 400 client rejection" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 400, headers: { "Content-Type" => "text/plain" }, body: "Fails to add torrent")

      assert_nil @client.add_torrent("magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")
    end
  end

  test "add_torrent returns nil for a 404 client rejection" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 404, headers: { "Content-Type" => "text/plain" }, body: "Not Found")

      assert_nil @client.add_torrent("magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")
    end
  end

  test "handle_response maps transient HTTP statuses to ConnectionError" do
    error = assert_raises(DownloadClients::Base::ConnectionError) do
      @client.send(:handle_response, qbittorrent_response(status: 503, body: {})) { |data| data }
    end
    assert_instance_of DownloadClients::Base::ConnectionError, error
    assert_equal "qBittorrent API error: 503", error.message
  end

  test "handle_response keeps a 400 API status as Error" do
    error = assert_raises(DownloadClients::Base::Error) do
      @client.send(:handle_response, qbittorrent_response(status: 400, body: {})) { |data| data }
    end
    assert_instance_of DownloadClients::Base::Error, error
    assert_equal "qBittorrent API error: 400", error.message
  end

  test "add_torrent raises ConnectionError when unguarded torrent fetch returns a transient HTTP status and URL fallback finds no hash" do
    VCR.turned_off do
      [ 408, 425, 429, 500, 503 ].each.with_index(1) do |status, index|
        torrent_url = "http://prowlarr:9696/api/v1/indexer/download/transient-#{status}?apikey=secret-indexer-key"

        stub_qbit_login!
        stub_webapi_version!("2.8.3")
        stub_request(:get, torrent_url).to_return(status: status, body: "unavailable")
        stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
          .to_return(status: 200, body: "Ok.")
        stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [].to_json
          )
        delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
          .to_return(status: 200, body: "")

        error = assert_raises(DownloadClients::Base::ConnectionError) do
          @client.stub(:sleep, nil) { @client.add_torrent(torrent_url) }
        end

        assert_equal "Torrent source returned HTTP #{status}", error.message
        assert_not_includes error.message, "secret-indexer-key"
        assert_requested delete_request, times: index
        assert_enqueued_with(job: QbittorrentDispatchTagCleanupJob)
      end
    end
  end

  test "add_torrent raises ConnectionError when unguarded torrent fetch fails with a transient network error and URL fallback finds no hash" do
    VCR.turned_off do
      [
        Faraday::ConnectionFailed.new("connection refused for http://prowlarr:9696/api/v1/indexer/download/network?apikey=secret-indexer-key"),
        Faraday::TimeoutError.new("execution expired"),
        Faraday::SSLError.new("certificate verify failed")
      ].each.with_index(1) do |fetch_error, index|
        torrent_url = "http://prowlarr:9696/api/v1/indexer/download/network?apikey=secret-indexer-key"
        log_output = StringIO.new

        stub_qbit_login!
        stub_webapi_version!("2.8.3")
        stub_request(:get, torrent_url).to_raise(fetch_error)
        stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
          .to_return(status: 200, body: "Ok.")
        stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [].to_json
          )
        delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
          .to_return(status: 200, body: "")

        error = Rails.stub(:logger, ActiveSupport::Logger.new(log_output)) do
          assert_raises(DownloadClients::Base::ConnectionError) do
            @client.stub(:sleep, nil) { @client.add_torrent(torrent_url) }
          end
        end

        assert_equal "Failed to fetch torrent source", error.message
        assert_not_includes error.message, "secret-indexer-key"
        assert_not_includes log_output.string, "secret-indexer-key"
        assert_requested delete_request, times: index
        assert_enqueued_with(job: QbittorrentDispatchTagCleanupJob)
      end
    end
  end

  test "add_torrent raises ConnectionError when unguarded torrent fetch fails transiently and qBittorrent returns 400 or 409" do
    VCR.turned_off do
      [
        [ 400, "invalid url http://prowlarr:9696/api/v1/indexer/download/reject?apikey=secret-indexer-key" ],
        [ 409, "Conflict" ]
      ].each.with_index(1) do |(add_status, add_body), index|
        torrent_url = "http://prowlarr:9696/api/v1/indexer/download/reject?apikey=secret-indexer-key"
        log_output = StringIO.new

        stub_qbit_login!
        stub_webapi_version!("2.8.3")
        stub_request(:get, torrent_url)
          .to_return(status: 503, body: "Service Unavailable")
        stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
          .to_return(status: add_status, body: add_body)
        delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
          .to_return(status: 200, body: "")

        error = Rails.stub(:logger, ActiveSupport::Logger.new(log_output)) do
          assert_raises(DownloadClients::Base::ConnectionError) do
            @client.add_torrent(torrent_url)
          end
        end

        assert_equal "Torrent source returned HTTP 503", error.message
        assert_not_includes error.message, "secret-indexer-key"
        assert_not_includes log_output.string, "secret-indexer-key"
        assert_requested delete_request, times: index
        assert_enqueued_with(job: QbittorrentDispatchTagCleanupJob)
      end
    end
  end

  test "add_torrent still extracts a magnet from a 503 source response body" do
    VCR.turned_off do
      magnet_hash = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
      magnet_url = "magnet:?xt=urn:btih:#{magnet_hash}&dn=Fallback"

      stub_qbit_login!
      stub_request(:get, "http://prowlarr:9696/api/v1/indexer/download/magnet-in-503")
        .to_return(status: 503, body: "Try #{magnet_url}")
      add_stub = stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with(body: hash_including("urls" => magnet_url))
        .to_return(status: 200, body: "Ok.")
      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{magnet_hash}")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => magnet_hash, "name" => "Fallback", "progress" => 0, "state" => "downloading", "size" => 100, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent("http://prowlarr:9696/api/v1/indexer/download/magnet-in-503")

      assert_equal magnet_hash, result
      assert_requested add_stub
    end
  end

  test "add_torrent raises ConnectionError when a 503 source returns a UTF-16 or invalid UTF-8 body" do
    VCR.turned_off do
      [
        "Service Unavailable".encode("UTF-16LE"),
        "\xff\xfe".dup.force_encoding("UTF-8")
      ].each.with_index(1) do |error_body, index|
        torrent_url = "http://prowlarr:9696/api/v1/indexer/download/encoded-503-#{index}"

        stub_qbit_login!
        stub_webapi_version!("2.8.3")
        stub_request(:get, torrent_url).to_return(status: 503, body: error_body)
        stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
          .to_return(status: 200, body: "Ok.")
        stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [].to_json
          )
        delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
          .to_return(status: 200, body: "")

        error = assert_raises(DownloadClients::Base::ConnectionError) do
          @client.stub(:sleep, nil) { @client.add_torrent(torrent_url) }
        end

        assert_equal "Torrent source returned HTTP 503", error.message
        assert_requested delete_request, times: index
      end
    end
  end

  test "add_torrent raises ConnectionError when unguarded torrent fetch fails transiently and qBittorrent returns a non-success add response" do
    VCR.turned_off do
      stub_qbit_login!
      stub_webapi_version!("2.8.3")
      stub_request(:get, "http://prowlarr:9696/api/v1/indexer/download/fails?apikey=secret-indexer-key")
        .to_return(status: 503, body: "Service Unavailable")
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Fails.")
      delete_request = stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
        .to_return(status: 200, body: "")

      error = assert_raises(DownloadClients::Base::ConnectionError) do
        @client.add_torrent("http://prowlarr:9696/api/v1/indexer/download/fails?apikey=secret-indexer-key")
      end

      assert_equal "Torrent source returned HTTP 503", error.message
      assert_not_includes error.message, "secret-indexer-key"
      assert_requested delete_request
      assert_enqueued_with(job: QbittorrentDispatchTagCleanupJob)
    end
  end

  test "add_torrent returns hash when unguarded torrent fetch fails transiently but qBittorrent URL fallback succeeds" do
    VCR.turned_off do
      stub_qbit_login!
      stub_request(:get, "http://prowlarr:9696/api/v1/indexer/download/fallback-ok")
        .to_return(status: 503, body: "Service Unavailable")
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")
      stub_tagged_hash_poll("fallback123")

      result = @client.stub(:sleep, nil) do
        @client.add_torrent("http://prowlarr:9696/api/v1/indexer/download/fallback-ok")
      end

      assert_equal "fallback123", result
    end
  end

  test "add_torrent returns nil when unguarded torrent fetch returns 404 or corrupt bencode and URL fallback finds no hash" do
    VCR.turned_off do
      {
        "http://prowlarr:9696/api/v1/indexer/download/not-found" => { status: 404, body: "Not Found" },
        "http://prowlarr:9696/api/v1/indexer/download/corrupt" => { status: 200, body: "not valid bencode" }
      }.each do |torrent_url, fetched|
        stub_qbit_login!
        stub_webapi_version!("2.8.3")
        stub_request(:get, torrent_url).to_return(fetched)
        stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
          .to_return(status: 200, body: "Ok.")
        stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [].to_json
          )
        stub_dispatch_tag_delete!

        assert_nil @client.stub(:sleep, nil) { @client.add_torrent(torrent_url) }
      end
    end
  end

  test "add_torrent returns nil when unguarded torrent fetch raises a non-transient error and URL fallback finds no hash" do
    VCR.turned_off do
      [
        Faraday::ClientError.new("bad request"),
        StandardError.new("unexpected failure")
      ].each do |fetch_error|
        torrent_url = "http://prowlarr:9696/api/v1/indexer/download/non-transient"

        stub_qbit_login!
        stub_webapi_version!("2.8.3")
        stub_request(:get, torrent_url).to_raise(fetch_error)
        stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
          .to_return(status: 200, body: "Ok.")
        stub_request(:get, %r{localhost:8080/api/v2/torrents/info})
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: [].to_json
          )
        stub_dispatch_tag_delete!

        assert_nil @client.stub(:sleep, nil) { @client.add_torrent(torrent_url) }
      end
    end
  end

  test "add_torrent returns nil when torrent fetch succeeds but qBittorrent verification fails" do
    VCR.turned_off do
      @client_record.update!(torrent_verification_max_attempts: 1, torrent_verification_wait_time: 0)

      info_dict = {
        "name" => "Missing.epub",
        "piece length" => 16384,
        "pieces" => "m" * 20,
        "length" => 256
      }
      torrent_data = { "info" => info_dict }.bencode
      expected_hash = Digest::SHA1.hexdigest(info_dict.bencode).downcase

      stub_qbit_login!
      stub_request(:get, "http://prowlarr:9696/api/v1/indexer/download/valid")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/x-bittorrent" },
          body: torrent_data
        )
      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")
      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{expected_hash}")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [].to_json
        )

      assert_nil @client.add_torrent("http://prowlarr:9696/api/v1/indexer/download/valid")
    end
  end

  test "resolve_torrent_source does not log source credentials on redirect limit or invalid URI" do
    VCR.turned_off do
      loop_url = "http://prowlarr:9696/api/v1/indexer/download/loop?apikey=secret-indexer-key"
      invalid_url = "http://prowlarr:9696/bad url?apikey=secret-indexer-key"
      log_output = StringIO.new

      stub_request(:get, loop_url).to_return(status: 302, headers: { "Location" => loop_url })

      Rails.stub(:logger, ActiveSupport::Logger.new(log_output)) do
        @client.send(:resolve_torrent_source, loop_url)
        @client.send(:resolve_torrent_source, invalid_url)
      end

      assert_not_includes log_output.string, "secret-indexer-key"
    end
  end

  test "test_connection does not create a category" do
    VCR.turned_off do
      @client_record.update!(category: "shelfarr")

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://localhost:8080/api/v2/app/version")
        .to_return(status: 200, body: "v4.6.0")

      assert @client.test_connection
      assert_not_requested :post, "http://localhost:8080/api/v2/torrents/createCategory"
    end
  end

  test "test_connection skips category creation when no category configured" do
    VCR.turned_off do
      @client_record.update!(category: nil)

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://localhost:8080/api/v2/app/version")
        .to_return(status: 200, body: "v4.6.0")

      assert @client.test_connection
      assert_not_requested(:post, "http://localhost:8080/api/v2/torrents/createCategory")
    end
  end

  test "test_connection clears session on 403 response" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://localhost:8080/api/v2/app/version")
        .to_return(status: 403, body: "Forbidden")

      error = assert_raises(DownloadClients::Base::AuthenticationError) do
        @client.test_connection
      end

      assert_equal "Unauthorized", error.message
      assert_nil Thread.current[:qbittorrent_sessions][@client_record.id][:cookie_value]
    end
  end


  test "connection_diagnostics returns save path and category info" do
    VCR.turned_off do
      @client_record.update!(category: "shelfarr")

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://localhost:8080/api/v2/app/preferences")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "save_path" => "/mnt/media/Torrents/Completed" }.to_json
        )

      stub_request(:get, "http://localhost:8080/api/v2/torrents/categories")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "shelfarr" => { "name" => "shelfarr", "savePath" => "" } }.to_json
        )

      result = @client.connection_diagnostics

      assert_equal "/mnt/media/Torrents/Completed", result[:save_path]
      assert_equal({ "shelfarr" => { "name" => "shelfarr", "savePath" => "" } }, result[:categories])
      assert_equal "", result[:category_save_path]
    end
  end

  test "connection_diagnostics returns Failed when login fails" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(status: 401, body: "Fails.")

      result = @client.connection_diagnostics

      assert RemoteResult.failed?(result)
    end
  end

  # === Seedbox / Multipart Upload Tests ===

  test "add_torrent uploads torrent file data via multipart instead of passing URL" do
    VCR.turned_off do
      info_dict = {
        "name" => "Seedbox Book.epub",
        "piece length" => 16384,
        "pieces" => "s" * 20,
        "length" => 512
      }
      torrent_data = { "info" => info_dict }.bencode
      expected_hash = Digest::SHA1.hexdigest(info_dict.bencode).downcase

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://prowlarr:9696/api/v1/indexer/download/123")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/x-bittorrent" },
          body: torrent_data
        )

      # Stub add torrent — should receive multipart upload with torrent file data,
      # NOT a URL parameter (which the seedbox qBittorrent couldn't reach)
      add_stub = stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{expected_hash}")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => expected_hash, "name" => "Seedbox Book.epub", "progress" => 0, "state" => "downloading", "size" => 512, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent("http://prowlarr:9696/api/v1/indexer/download/123")

      assert_equal expected_hash, result
      assert_requested(add_stub)
      assert_requested(:get, "http://prowlarr:9696/api/v1/indexer/download/123")
    end
  end

  test "add_torrent uses urls parameter for magnet links (no multipart needed)" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      add_stub = stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with(body: hash_including("urls" => "magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"))
        .to_return(status: 200, body: "Ok.")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2", "name" => "Test", "progress" => 0, "state" => "downloading", "size" => 100, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent("magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")

      assert_equal "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2", result
      assert_requested(add_stub)
    end
  end

  test "add_torrent treats qBittorrent 409 conflict as success when torrent already exists" do
    @client_record.update!(torrent_verification_max_attempts: 1, torrent_verification_wait_time: 0)

    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 409, body: "Conflict")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => "a1b2c3d4e5f6a1b2c3d4e5f6a1b2", "name" => "Already Added", "progress" => 0.1, "state" => "downloading", "size" => 100, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent("magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")

      assert_equal "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2", result
    end
  end

  test "add_torrent extracts base32 magnet hash for qBittorrent conflict recovery" do
    @client_record.update!(torrent_verification_max_attempts: 1, torrent_verification_wait_time: 0)

    VCR.turned_off do
      magnet_url = "magnet:?xt=urn:btih:UGZMHVHF62Q3FQ6U4X3KDMWD2TS7NINS&dn=Test"

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with(body: hash_including("urls" => magnet_url))
        .to_return(status: 409, body: "Conflict")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => "a1b2c3d4e5f6a1b2c3d4e5f6a1b2", "name" => "Base32 Magnet", "progress" => 0.1, "state" => "downloading", "size" => 100, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent(magnet_url)

      assert_equal "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2", result
    end
  end

  test "magnet hash extraction prefers 40 character hex over base32" do
    hash = "abcdefabcdefabcdefabcdefabcdefabcdefabcd"

    assert_equal hash, @client.send(:extract_hash_from_magnet, "magnet:?xt=urn:btih:#{hash}")
  end

  test "add_torrent retries verification when torrent takes time to appear" do
    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .to_return(status: 200, body: "Ok.")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")
        .to_return(
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [].to_json },
          { status: 200, headers: { "Content-Type" => "application/json" }, body: [ { "hash" => "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2", "name" => "Test", "progress" => 0, "state" => "downloading", "size" => 100, "content_path" => "/downloads" } ].to_json }
        )

      result = @client.add_torrent("magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2")

      assert_equal "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2", result
    end
  end

  test "add_torrent sends ratioLimit and seedingTimeLimit when seed criteria are supplied" do
    VCR.turned_off do
      captured = capture_add_torrent_request(
        "magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2",
        seed_ratio: 1.5,
        seed_time: 72
      )

      assert_in_delta 1.5, captured["ratioLimit"].to_f, 0.0001
      assert_equal 72, captured["seedingTimeLimit"].to_i
    end
  end

  test "add_torrent omits seed limits when criteria are absent" do
    VCR.turned_off do
      captured = capture_add_torrent_request(
        "magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
      )

      assert_not captured.key?("ratioLimit")
      assert_not captured.key?("seedingTimeLimit")
    end
  end

  test "add_torrent omits invalid seed limits so the client keeps global limits" do
    VCR.turned_off do
      captured = capture_add_torrent_request(
        "magnet:?xt=urn:btih:a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2",
        seed_ratio: -5,
        seed_time: -5
      )

      assert_not captured.key?("ratioLimit")
      assert_not captured.key?("seedingTimeLimit")
    end
  end

  test "add_torrent includes seed limits on the torrent file upload path" do
    VCR.turned_off do
      info_dict = {
        "name" => "Seed Criteria Book.epub",
        "piece length" => 16384,
        "pieces" => "s" * 20,
        "length" => 512
      }
      torrent_data = { "info" => info_dict }.bencode
      expected_hash = Digest::SHA1.hexdigest(info_dict.bencode).downcase

      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(
          status: 200,
          headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
          body: "Ok."
        )

      stub_request(:get, "http://prowlarr:9696/api/v1/indexer/download/seed-criteria")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/x-bittorrent" },
          body: torrent_data
        )

      add_stub = stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
        .with { |request|
          request.headers["Content-Type"]&.include?("multipart/form-data") &&
            request.body.include?("name=\"ratioLimit\"") &&
            request.body.include?("1.5") &&
            request.body.include?("name=\"seedingTimeLimit\"") &&
            request.body.include?("72")
        }
        .to_return(status: 200, body: "Ok.")

      stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{expected_hash}")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "hash" => expected_hash, "name" => "Seed Criteria Book.epub", "progress" => 0, "state" => "downloading", "size" => 512, "content_path" => "/downloads" } ].to_json
        )

      result = @client.add_torrent(
        "http://prowlarr:9696/api/v1/indexer/download/seed-criteria",
        seed_ratio: 1.5,
        seed_time: 72
      )

      assert_equal expected_hash, result
      assert_requested(add_stub)
    end
  end

  test "test_connection logs in when IPv6 localhost blackholes" do
    server = Ipv4OnlyQbittorrentApi.start
    addresses = Addrinfo.getaddrinfo("localhost", server.port, nil, :STREAM).map(&:ip_address)
    assert_includes addresses, "::1"
    assert_includes addresses, "127.0.0.1"

    client_record = DownloadClient.create!(
      name: "IPv6 blackhole qBittorrent",
      client_type: "qbittorrent",
      url: "http://localhost:#{server.port}",
      username: "admin",
      password: "adminadmin",
      priority: 1,
      enabled: true
    )
    client = client_record.adapter
    log = StringIO.new
    previous_logger = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(log)
    WebMock.allow_net_connect!

    with_blackholed_ipv6_localhost(server.port) do
      assert client.test_connection, log.string
    end

    login_params = URI.decode_www_form(server.login_body.to_s).to_h
    assert_equal "admin", login_params["username"]
    assert_equal "adminadmin", login_params["password"]
    assert_match(/SID=test_session_id/, server.version_cookie.to_s)
  ensure
    Rails.logger = previous_logger if previous_logger
    WebMock.disable_net_connect!
    server&.stop
  end

  test "HTTPS proxy connections retain the hostname without direct address probes" do
    @client_record.update!(url: "https://qbittorrent.example.test")
    connections = []
    probes = []
    new_http = Net::HTTP.method(:new)

    with_env("https_proxy" => "http://127.0.0.1:8888", "HTTPS_PROXY" => nil,
      "http_proxy" => nil, "HTTP_PROXY" => nil, "no_proxy" => nil, "NO_PROXY" => nil) do
      VCR.turned_off do
        stub_qbittorrent_connection(@client_record.url)

        Net::HTTP.stub(:new, ->(*args) { new_http.call(*args).tap { |http| connections << http } }) do
          ReachableAddress.stub(:reachable_ipaddr, ->(*) { probes << true; "203.0.113.10" }) do
            assert @client.test_connection
          end
        end
      end
    end

    assert_not_empty connections
    connections.each do |http|
      assert http.proxy?
      assert_nil http.ipaddr, "IP pinning changes the proxy CONNECT destination from the configured hostname"
      assert_equal "qbittorrent.example.test", http.address
    end
    assert_empty probes, "Proxied requests must not open direct probe connections"
  end

  test "reachable address probe skips an address whose socket cannot be created" do
    ipv6 = Addrinfo.tcp("2001:db8::1", 8080)
    ipv4 = Addrinfo.tcp("192.0.2.10", 8080)
    connected = ProbeSocket.new

    result = probe_addresses([ ipv6, ipv4 ], sockets: lambda { |family, *_rest, **_kwargs|
      raise Errno::EAFNOSUPPORT if family == Socket::AF_INET6

      connected
    }, ready: [ connected ])

    assert_equal "192.0.2.10", result
  end

  test "reachable address probe skips an address whose connect is unreachable" do
    ipv6 = Addrinfo.tcp("2001:db8::1", 8080)
    ipv4 = Addrinfo.tcp("192.0.2.10", 8080)
    blocked = ProbeSocket.new(failure: Errno::ENETUNREACH, fail_on_call: 1)
    connected = ProbeSocket.new

    result = probe_addresses([ ipv6, ipv4 ], sockets: lambda { |family, *_rest, **_kwargs|
      family == Socket::AF_INET6 ? blocked : connected
    }, ready: [ connected ])

    assert_equal "192.0.2.10", result
  end

  test "reachable address probe does not treat an in-progress connect as the connected address" do
    ipv6 = Addrinfo.tcp("2001:db8::1", 8080)
    ipv4 = Addrinfo.tcp("192.0.2.10", 8080)
    cases = [
      [ "EINPROGRESS", Errno::EINPROGRESS ],
      [ "EALREADY", Errno::EALREADY ],
      [ "WaitWritable", wait_writable_error ]
    ]

    cases.each do |label, error|
      slow = ProbeSocket.new(failure: error, fail_on_call: 2)
      connected = ProbeSocket.new

      result = probe_addresses([ ipv6, ipv4 ], sockets: lambda { |family, *_rest, **_kwargs|
        family == Socket::AF_INET6 ? slow : connected
      }, ready: [ slow, connected ])

      assert_equal "192.0.2.10", result, label
    end
  end

  test "a failed lookup raises a resolve failure without a second lookup" do
    host = "missing-qbittorrent.example"
    client = client_for("http://#{host}:8080")
    lookups = 0
    original_lookup = Addrinfo.method(:getaddrinfo)
    original_open = TCPSocket.method(:open)
    nxdomain = lambda { |name|
      next unless name == host

      lookups += 1
      raise SocketError, "getaddrinfo: Name or service not known"
    }
    error = nil

    VCR.turned_off do
      WebMock.allow_net_connect!
      Addrinfo.stub(:getaddrinfo, lambda { |*args, **kwargs|
        nxdomain.call(args[0])
        kwargs.empty? ? original_lookup.call(*args) : original_lookup.call(*args, **kwargs)
      }) do
        TCPSocket.stub(:open, lambda { |*args, **kwargs|
          nxdomain.call(args[0])
          kwargs.empty? ? original_open.call(*args) : original_open.call(*args, **kwargs)
        }) do
          error = assert_raises(DownloadClients::Base::ConnectionError) do
            client.test_connection
          end
        end
      end
    end

    assert_equal "Could not resolve host", error.message
    assert_equal 1, lookups
  ensure
    WebMock.disable_net_connect!
  end

  test "hostname resolution counts against the qBittorrent connect timeout" do
    host = "slow-qbittorrent.example"
    client = client_for("http://#{host}:8080")
    client.define_singleton_method(:login_connection) do
      api_connection(timeout: 1, open_timeout: 0.25)
    end
    lookups = 0
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    error = nil
    count_lookup = lambda { |name|
      next unless name == host

      lookups += 1
      sleep 0.7
      true
    }

    VCR.turned_off do
      WebMock.allow_net_connect!
      Addrinfo.stub(:getaddrinfo, lambda { |*args, **_kwargs|
        count_lookup.call(args[0])
        []
      }) do
        TCPSocket.stub(:open, lambda { |*args, **_kwargs|
          count_lookup.call(args[0])
          raise Errno::ETIMEDOUT
        }) do
          error = assert_raises(DownloadClients::Base::ConnectionError) do
            client.test_connection
          end
        end
      end
    end

    assert_equal 1, lookups
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.55
    assert_equal "Connection timed out", error.message
  ensure
    WebMock.disable_net_connect!
  end

  test "refused addresses raise connection refused without another connect" do
    port = unused_port
    client = client_for("http://127.0.0.1:#{port}")
    opens = 0
    original_open = TCPSocket.method(:open)
    addresses = [ Addrinfo.tcp("127.0.0.1", port), Addrinfo.tcp("127.0.0.2", port) ]
    error = nil

    VCR.turned_off do
      WebMock.allow_net_connect!
      Addrinfo.stub(:getaddrinfo, ->(*_args, **_kwargs) { addresses }) do
        TCPSocket.stub(:open, lambda { |*args, **kwargs|
          opens += 1
          kwargs.empty? ? original_open.call(*args) : original_open.call(*args, **kwargs)
        }) do
          error = assert_raises(DownloadClients::Base::ConnectionError) do
            client.test_connection
          end
        end
      end
    end

    assert_equal "Connection refused", error.message
    assert_equal 0, opens
  ensure
    WebMock.disable_net_connect!
  end

  test "test_connection times out without a second connect when every address is unreachable" do
    clock = [ 0.0 ]
    lookups = 0
    connects = nil
    error = nil
    host = "blackhole-qbittorrent.example"
    client = client_for("http://#{host}:8080")
    addresses = [ Addrinfo.tcp("127.0.0.1", 9), Addrinfo.tcp("127.0.0.2", 9) ]

    VCR.turned_off do
      WebMock.allow_net_connect!
      Process.stub(:clock_gettime, ->(*) { clock[0] }) do
        IO.stub(:select, lambda { |*args, **_kwargs|
          clock[0] += args[3].to_f
          nil
        }) do
          Addrinfo.stub(:getaddrinfo, lambda { |*args, **_kwargs|
            lookups += 1 if args[0] == host
            addresses
          }) do
            connects = count_stubbed_connects do
              error = assert_raises(DownloadClients::Base::ConnectionError) do
                client.test_connection
              end
            end
          end
        end
      end
    end

    assert_equal "Connection timed out", error.message
    assert_equal 1, lookups
    assert_equal 0, connects
  ensure
    WebMock.disable_net_connect!
  end

  private

  def client_for(url)
    @client_record.update!(url: url)
    @client_record.adapter
  end

  def unused_port
    server = TCPServer.new("127.0.0.1", 0)
    server.addr[1]
  ensure
    server&.close
  end

  def count_stubbed_connects
    connects = 0
    original = Net::HTTP.method(:new)
    Net::HTTP.stub(:new, lambda { |*args, **kwargs|
      http = kwargs.empty? ? original.call(*args) : original.call(*args, **kwargs)
      http.define_singleton_method(:connect) do
        connects += 1
        raise Errno::ETIMEDOUT
      end
      http
    }) { yield }

    connects
  end

  def with_blackholed_ipv6_localhost(port)
    rule = [ "-p", "tcp", "-d", "::1", "--dport", port.to_s, "-j", "DROP" ]
    installed = system("sudo", "-n", "ip6tables", "-I", "INPUT", *rule, out: File::NULL, err: File::NULL)
    raise "ip6tables could not blackhole ::1:#{port}" unless installed

    yield
  ensure
    system("sudo", "-n", "ip6tables", "-D", "INPUT", *rule, out: File::NULL, err: File::NULL) if installed
  end

  # qBittorrent WebAPI bound to IPv4 loopback only. curl reaches it when ::1
  # is blackholed; Net::HTTP's single open timeout does not.
  class Ipv4OnlyQbittorrentApi
    attr_reader :port, :login_body, :version_cookie

    def self.start
      server = new
      server.start
      server
    end

    def initialize
      @tcp = TCPServer.new("127.0.0.1", 0)
      @port = @tcp.addr[1]
    end

    def start
      @thread = Thread.new do
        loop do
          client = @tcp.accept
          serve(client)
        rescue IOError, Errno::EBADF
          break
        rescue StandardError
          client&.close
        end
      end
    end

    def stop
      @tcp.close
      @thread&.join(1)
    end

    private

    def serve(client)
      head = +""
      while (line = client.gets)
        head << line
        break if line == "\r\n"
      end
      headers = head.lines.map(&:strip)
      length = headers.grep(/\AContent-Length:/i).first.to_s.split(":", 2).last.to_i
      body = length.positive? ? client.read(length).to_s : ""
      path = headers.first.to_s.split[1]
      response = response_for(path, headers, body)
      client.write(response)
    ensure
      client&.close
    end

    def response_for(path, headers, body)
      case path
      when "/api/v2/auth/login"
        @login_body = body
        http_response(200, "Ok.", "Set-Cookie" => "SID=test_session_id; path=/")
      when "/api/v2/app/version"
        @version_cookie = headers.grep(/\ACookie:/i).first
        http_response(200, "v4.6.0")
      else
        http_response(404, "")
      end
    end

    def http_response(status, body, headers = {})
      reason = status == 200 ? "OK" : "Not Found"
      extra = headers.map { |key, value| "#{key}: #{value}\r\n" }.join
      "HTTP/1.1 #{status} #{reason}\r\nContent-Length: #{body.bytesize}\r\n#{extra}Connection: close\r\n\r\n#{body}"
    end
  end

  def stub_qbit_login!
    stub_request(:post, "http://localhost:8080/api/v2/auth/login")
      .to_return(
        status: 200,
        headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
        body: "Ok."
      )
  end

  def stub_webapi_version!(version)
    stub_request(:get, "http://localhost:8080/api/v2/app/webapiVersion")
      .to_return(status: 200, body: version)
  end

  def stub_dispatch_tag_delete!
    stub_request(:post, "http://localhost:8080/api/v2/torrents/deleteTags")
      .to_return(status: 200, body: "")
  end

  def stub_tagged_hash_poll(hash)
    stub_webapi_version!("2.8.3")
    stub_dispatch_tag_delete!
    payloads = [ [], [ { "hash" => hash } ] ]
    index = 0

    stub_request(:get, %r{localhost:8080/api/v2/torrents/info}).to_return do |request|
      payload = payloads[[ index, payloads.length - 1 ].min]
      index += 1
      tag = Rack::Utils.parse_query(request.uri.query.to_s)["tag"].to_s
      body = payload.map { |torrent| tag.empty? ? torrent : torrent.merge("tags" => tag) }

      {
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: body.to_json
      }
    end
  end

  def capture_add_torrent_request(url, **options)
    hash = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2"
    captured = nil

    stub_request(:post, "http://localhost:8080/api/v2/auth/login")
      .to_return(
        status: 200,
        headers: { "Set-Cookie" => "SID=test_session_id; path=/" },
        body: "Ok."
      )

    stub_request(:post, "http://localhost:8080/api/v2/torrents/add")
      .with { |request|
        captured = add_torrent_params(request)
        true
      }
      .to_return(status: 200, body: "Ok.")

    stub_request(:get, "http://localhost:8080/api/v2/torrents/info?hashes=#{hash}")
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: [ { "hash" => hash, "name" => "Test", "progress" => 0, "state" => "downloading", "size" => 100, "content_path" => "/downloads" } ].to_json
      )

    result = @client.add_torrent(url, options)
    assert_equal hash, result
    captured
  end

  def add_torrent_params(request)
    body = request.body
    return body if body.is_a?(Hash)

    URI.decode_www_form(body.to_s).to_h
  end

  def qbittorrent_response(status:, body:, headers: {})
    Struct.new(:status, :body, :headers).new(status, body, headers)
  end

  def probe_addresses(addresses, sockets:, ready:)
    selects = 0
    Addrinfo.stub(:getaddrinfo, lambda { |*_args, **_kwargs| addresses }) do
      Socket.stub(:new, sockets) do
        IO.stub(:select, lambda { |*_args, **_kwargs|
          selects += 1
          selects == 1 ? [ nil, ready, [] ] : nil
        }) do
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
          ReachableAddress.reachable_ipaddr("http://qbittorrent.example:8080", deadline)
        end
      end
    end
  end

  def wait_writable_error
    IOError.new("connect would block").tap { |error| error.extend(IO::WaitWritable) }
  end

  class ProbeSocket
    Option = Struct.new(:int)

    def initialize(failure: nil, fail_on_call: 1)
      @failure = failure
      @fail_on_call = fail_on_call
      @calls = 0
    end

    def connect_nonblock(*_args, **_kwargs)
      @calls += 1
      raise @failure if @failure && @calls >= @fail_on_call

      @calls == 1 ? :wait_writable : 0
    end

    def getsockopt(*_args, **_kwargs)
      Option.new(0)
    end

    def close
    end
  end
end
