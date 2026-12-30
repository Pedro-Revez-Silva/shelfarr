# frozen_string_literal: true

require "test_helper"

class HealthCheckJobTest < ActiveJob::TestCase
  setup do
    SystemHealth.destroy_all
    MetadataProviderStatus.destroy_all
    DownloadClient.destroy_all
    Setting.where(key: "health_check_interval").delete_all
    Thread.current[:qbittorrent_sessions] = {}
  end

  test "does not schedule next run after checking (recurring job handles scheduling)" do
    assert_no_enqueued_jobs(only: HealthCheckJob) do
      HealthCheckJob.perform_now
    end
  end

  test "cleanup discards only identifiable legacy delayed full-check jobs" do
    SolidQueue::Record.establish_connection(:queue)
    legacy = create_queue_health_job(scheduled_at: 5.minutes.from_now)
    manual = create_queue_health_job(scheduled_at: Time.current)
    targeted = create_queue_health_job(
      scheduled_at: 5.minutes.from_now,
      arguments: { service: "hardcover" }
    )
    recurring = create_queue_health_job(
      scheduled_at: 5.minutes.from_now,
      arguments: { scheduled: true }
    )
    SolidQueue::RecurringExecution.create!(
      job: recurring,
      task_key: "health_check",
      run_at: 5.minutes.from_now
    )
    claimed = create_queue_health_job(scheduled_at: 5.minutes.from_now)
    claimed.scheduled_execution.destroy!
    process = SolidQueue::Process.register(
      kind: "Worker",
      name: "health-check-cleanup-test-#{SecureRandom.hex(4)}",
      pid: Process.pid,
      hostname: "test",
      metadata: {}
    )
    SolidQueue::ClaimedExecution.create!(job: claimed, process: process)

    assert_equal 1, HealthCheckJob.discard_legacy_scheduled_chains!

    assert_not SolidQueue::Job.exists?(legacy.id)
    [ manual, targeted, recurring, claimed ].each do |preserved|
      assert SolidQueue::Job.exists?(preserved.id), "expected job #{preserved.id} to be preserved"
    end
  end

  test "scheduled checks honor the configured interval on minute boundaries" do
    SettingsService.set(:health_check_interval, 600)

    travel_to Time.zone.parse("2026-08-26 12:00:00") do
      SystemHealth::SERVICES.each do |service|
        SystemHealth.create!(
          service: service,
          status: :not_configured,
          last_check_at: 9.minutes.ago
        )
      end

      assert_not HealthCheckJob.scheduled_due?

      SystemHealth.update_all(last_check_at: 10.minutes.ago)
      assert HealthCheckJob.scheduled_due?
    end
  end

  test "scheduled checks run when a service has never been checked" do
    SystemHealth::SERVICES.each do |service|
      SystemHealth.create!(service: service, status: :not_configured, last_check_at: 1.minute.ago)
    end
    SystemHealth.find_by!(service: "hardcover").update_column(:last_check_at, nil)

    assert HealthCheckJob.scheduled_due?
  end

  test "checks only the specified service when service param is given" do
    Setting.where(key: %w[prowlarr_url prowlarr_api_key]).destroy_all

    assert_no_enqueued_jobs(only: HealthCheckJob) do
      HealthCheckJob.perform_now(service: "prowlarr")
    end

    health = SystemHealth.for_service("prowlarr")
    assert health.not_configured?
  end

  test "marks prowlarr as not_configured when not configured" do
    Setting.where(key: %w[prowlarr_url prowlarr_api_key]).destroy_all

    HealthCheckJob.perform_now

    health = SystemHealth.for_service("prowlarr")
    assert health.not_configured?
    assert_includes health.message, "Not configured"
  end

  test "marks prowlarr as healthy when configured and connected" do
    setup_prowlarr_settings

    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/api/v1/indexer")
        .to_return(status: 200, body: "[]")

      HealthCheckJob.perform_now

      health = SystemHealth.for_service("prowlarr")
      assert health.healthy?
      assert_includes health.message, "successful"
    end
  end

  test "records the indexer failure reason" do
    setup_prowlarr_settings

    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/api/v1/indexer").to_return(status: 401)

      HealthCheckJob.perform_now(service: "indexer")

      health = SystemHealth.for_service("indexer")
      assert health.down?
      assert_includes health.message, "Unauthorized"
    end
  end

  test "records an indexer timeout" do
    setup_prowlarr_settings
    IndexerClients::Prowlarr.reset_connection!

    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/api/v1/indexer").to_timeout

      HealthCheckJob.perform_now(service: "indexer")

      health = SystemHealth.for_service("indexer")
      assert health.down?
      assert_includes health.message, "Connection timed out"
    end
  end

  test "marks prowlarr as down when connection fails" do
    setup_prowlarr_settings

    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/api/v1/indexer")
        .to_return(status: 500)

      HealthCheckJob.perform_now

      health = SystemHealth.for_service("prowlarr")
      assert health.down?
    end
  end

  test "marks indexer healthy after an unreachable Prowlarr URL is corrected without resetting the connection" do
    SettingsService.set(:indexer_provider, "prowlarr")
    SettingsService.set(:prowlarr_url, "http://old-prowlarr.example:9696")
    SettingsService.set(:prowlarr_api_key, "old-key")
    IndexerClients::Prowlarr.reset_connection!

    VCR.turned_off do
      stub_request(:get, "http://old-prowlarr.example:9696/api/v1/indexer")
        .with(headers: { "X-Api-Key" => "old-key" })
        .to_raise(Faraday::ConnectionFailed.new("Failed to open TCP connection to old-prowlarr.example:9696"))

      HealthCheckJob.perform_now(service: "indexer")

      health = SystemHealth.for_service("indexer")
      assert health.down?
      assert_includes health.message, "Failed to connect"

      SettingsService.set(:prowlarr_url, "http://new-prowlarr.example:9696")
      SettingsService.set(:prowlarr_api_key, "new-key")

      stub_request(:get, "http://new-prowlarr.example:9696/api/v1/indexer")
        .with(headers: { "X-Api-Key" => "new-key" })
        .to_return(status: 200, body: "[]", headers: { "Content-Type" => "application/json" })

      HealthCheckJob.perform_now(service: "indexer")

      health.reload
      assert health.healthy?, health.message
      assert_requested :get, "http://new-prowlarr.example:9696/api/v1/indexer", times: 1
      assert_requested :get, "http://old-prowlarr.example:9696/api/v1/indexer", times: 2
    end
  ensure
    IndexerClients::Prowlarr.reset_connection!
  end

  test "marks indexer as healthy when jackett is selected and connected" do
    SettingsService.set(:indexer_provider, "jackett")
    SettingsService.set(:jackett_url, "http://localhost:9117")
    SettingsService.set(:jackett_api_key, "jackett-key")

    VCR.turned_off do
      stub_request(:get, %r{localhost:9117/api/v2\.0/indexers/all/results/torznab/api})
        .with(query: hash_including("apikey" => "jackett-key", "t" => "caps"))
        .to_return(status: 200, body: "<caps />", headers: { "Content-Type" => "application/xml" })

      HealthCheckJob.perform_now(service: "indexer")

      health = SystemHealth.for_service("indexer")
      assert health.healthy?
      assert_includes health.message, "successful"
    end
  end

  test "marks download_client as not_configured when no clients configured" do
    DownloadClient.destroy_all

    HealthCheckJob.perform_now

    health = SystemHealth.for_service("download_client")
    assert health.not_configured?
    assert_includes health.message, "No download clients configured"
  end

  test "marks download_client as healthy when all clients connect" do
    client = create_download_client

    VCR.turned_off do
      stub_qbittorrent_auth_success

      HealthCheckJob.perform_now

      health = SystemHealth.for_service("download_client")
      assert health.healthy?
      assert_includes health.message, "1 clients connected"
    end
  end

  test "records the download client failure reason" do
    client = create_download_client

    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_raise(Errno::ECONNREFUSED.new("Connection refused - connect(2)"))

      HealthCheckJob.perform_now(service: "download_client")

      health = SystemHealth.for_service("download_client")
      assert health.down?
      assert_includes health.message, client.name
      assert_includes health.message, "Connection refused"
    end
  end

  test "marks download_client as down when all clients fail" do
    client = create_download_client

    VCR.turned_off do
      stub_request(:post, "http://localhost:8080/api/v2/auth/login")
        .to_return(status: 401, body: "Fails.")

      HealthCheckJob.perform_now

      health = SystemHealth.for_service("download_client")
      assert health.down?
      assert_includes health.message, client.name
    end
  end

  test "marks download_client as degraded when some clients fail" do
    client1 = create_download_client(name: "Working Client", url: "http://localhost:8080")
    client2 = create_download_client(name: "Failing Client", url: "http://localhost:9090")

    VCR.turned_off do
      stub_qbittorrent_connection("http://localhost:8080", session_id: "test")
      stub_request(:post, "http://localhost:9090/api/v2/auth/login")
        .to_return(status: 401, body: "Fails.")

      HealthCheckJob.perform_now

      health = SystemHealth.for_service("download_client")
      assert health.degraded?
      assert_includes health.message, "1/2 working"
      assert_includes health.message, "Failing Client"
    end
  end

  # Download paths tests
  test "marks download_paths as not_configured when no torrent clients exist" do
    DownloadClient.destroy_all

    HealthCheckJob.perform_now(service: "download_paths")

    health = SystemHealth.for_service("download_paths")
    assert health.not_configured?
    assert_includes health.message, "No torrent clients"
  end

  test "marks download_paths as healthy when local path and category folder exist" do
    Dir.mktmpdir do |download_dir|
      category_dir = File.join(download_dir, "shelfarr")
      FileUtils.mkdir_p(category_dir)

      setup_download_paths(download_dir)
      client = create_download_client(name: "Path Test Client")
      client.update!(category: "shelfarr")

      VCR.turned_off do
        stub_qbittorrent_auth_success

        stub_request(:get, "http://localhost:8080/api/v2/app/preferences")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "save_path" => download_dir }.to_json
          )
        stub_request(:get, "http://localhost:8080/api/v2/torrents/categories")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "shelfarr" => { "name" => "shelfarr", "savePath" => "" } }.to_json
          )

        HealthCheckJob.perform_now(service: "download_paths")

        health = SystemHealth.for_service("download_paths")
        assert health.healthy?
        assert_includes health.message, "accessible"
      end
    end
  end

  test "marks download_paths as failed when base local path does not exist" do
    setup_download_paths("/nonexistent/downloads")
    client = create_download_client(name: "Path Fail Client")

    VCR.turned_off do
      stub_qbittorrent_auth_success

      stub_request(:get, "http://localhost:8080/api/v2/app/preferences")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "save_path" => "/mnt/media/Torrents" }.to_json
        )
      stub_request(:get, "http://localhost:8080/api/v2/torrents/categories")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {}.to_json
        )

      HealthCheckJob.perform_now(service: "download_paths")

      health = SystemHealth.for_service("download_paths")
      assert health.down?
      assert_includes health.message, "does not exist"
    end
  end

  test "does not degrade download_paths when the qBittorrent category folder is missing" do
    Dir.mktmpdir do |download_dir|
      setup_download_paths(download_dir)
      client = create_download_client(name: "Cat Missing Client")
      client.update!(category: "shelfarr")

      VCR.turned_off do
        stub_qbittorrent_auth_success

        stub_request(:get, "http://localhost:8080/api/v2/app/preferences")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "save_path" => download_dir }.to_json
          )
        stub_request(:get, "http://localhost:8080/api/v2/torrents/categories")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "shelfarr" => { "name" => "shelfarr", "savePath" => "" } }.to_json
          )

        HealthCheckJob.perform_now(service: "download_paths")

        health = SystemHealth.for_service("download_paths")
        assert health.healthy?, health.message
        refute_includes health.message, "category folder"
      end
    end
  end

  test "degrades download_paths when the qBittorrent save path is outside the download directory" do
    Dir.mktmpdir do |download_dir|
      setup_download_paths(download_dir)
      create_download_client(name: "Outside Save Path")

      VCR.turned_off do
        stub_qbittorrent_auth_success
        stub_request(:get, "http://localhost:8080/api/v2/app/preferences")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "save_path" => "/mnt/torrents/complete" }.to_json
          )
        stub_request(:get, "http://localhost:8080/api/v2/torrents/categories")
          .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: {}.to_json)

        HealthCheckJob.perform_now(service: "download_paths")

        health = SystemHealth.for_service("download_paths")
        assert health.degraded?, health.message
        assert_includes health.message,
          "qBittorrent saves to /mnt/torrents/complete, which is not inside #{download_dir} " \
            "or does not exist in this container."
        refute health.down?
      end
    end
  end

  test "keeps download_paths healthy when import finds a host save path through the category folder" do
    Dir.mktmpdir do |download_dir|
      FileUtils.mkdir_p(File.join(download_dir, "shelfarr"))
      setup_download_paths(download_dir)
      create_download_client(name: "Host Save Path").update!(category: "shelfarr")

      VCR.turned_off do
        stub_qbittorrent_auth_success
        stub_request(:get, "http://localhost:8080/api/v2/app/preferences")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "save_path" => "/mnt/media/torrents" }.to_json
          )
        stub_request(:get, "http://localhost:8080/api/v2/torrents/categories")
          .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: {}.to_json)

        HealthCheckJob.perform_now(service: "download_paths")

        health = SystemHealth.for_service("download_paths")
        assert health.healthy?, health.message
      end
    end
  end

  test "leaves qBittorrent save paths to the client download path when one is configured" do
    Dir.mktmpdir do |download_dir|
      client_dir = File.join(download_dir, "client")
      FileUtils.mkdir_p(client_dir)
      setup_download_paths(download_dir)
      create_download_client(name: "Client Download Path").update!(download_path: client_dir)

      VCR.turned_off do
        stub_qbittorrent_auth_success
        stub_request(:get, "http://localhost:8080/api/v2/app/preferences")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "save_path" => "/mnt/media/torrents" }.to_json
          )
        stub_request(:get, "http://localhost:8080/api/v2/torrents/categories")
          .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: {}.to_json)

        HealthCheckJob.perform_now(service: "download_paths")

        health = SystemHealth.for_service("download_paths")
        assert health.healthy?, health.message
      end
    end
  end

  test "does not check category folder for non-qbittorrent clients" do
    Dir.mktmpdir do |download_dir|
      # No category subfolder exists, but that's fine for Transmission
      setup_download_paths(download_dir)
      DownloadClient.destroy_all
      DownloadClient.create!(
        name: "Transmission Client",
        client_type: "transmission",
        url: "http://localhost:9091",
        username: "admin",
        password: "password",
        category: "shelfarr",
        priority: 0,
        enabled: true
      )

      HealthCheckJob.perform_now(service: "download_paths")

      health = SystemHealth.for_service("download_paths")
      assert health.healthy?
      assert_includes health.message, "accessible"
    end
  end

  test "does not require category folder when client download_path is set" do
    Dir.mktmpdir do |client_path|
      Dir.mktmpdir do |local_path|
        setup_download_paths(local_path)
        client = create_download_client(name: "Custom Path Client")
        client.update!(category: "shelfarr", download_path: client_path)

        VCR.turned_off do
          stub_qbittorrent_auth_success
          stub_request(:get, "http://localhost:8080/api/v2/app/preferences")
            .to_return(
              status: 200,
              headers: { "Content-Type" => "application/json" },
              body: { "save_path" => local_path }.to_json
            )

          HealthCheckJob.perform_now(service: "download_paths")

          health = SystemHealth.for_service("download_paths")
          assert health.healthy?
          assert_includes health.message, "accessible"
          refute_includes health.message, "category folder"
        end
      end
    end
  end

  test "marks download_paths as degraded when client download_path does not exist" do
    Dir.mktmpdir do |local_path|
      missing_client_path = File.join(local_path, "missing-client-downloads")

      setup_download_paths(local_path)
      client = create_download_client(name: "Missing Custom Path Client")
      client.update!(category: "shelfarr", download_path: missing_client_path)

      VCR.turned_off do
        stub_qbittorrent_auth_success

        HealthCheckJob.perform_now(service: "download_paths")

        health = SystemHealth.for_service("download_paths")
        assert health.degraded?
        assert_includes health.message, "configured download path"
        assert_includes health.message, missing_client_path
      end
    end
  end

  test "records a filesystem error for download paths without failing the job" do
    Dir.mktmpdir do |download_dir|
      setup_download_paths(download_dir)
      create_download_client(name: "Path Error Client")

      exist = Dir.method(:exist?)
      Dir.stub(:exist?, ->(path) {
        raise Errno::EACCES, "Permission denied" if path == download_dir

        exist.call(path)
      }) do
        HealthCheckJob.perform_now(service: "download_paths")
      end

      health = SystemHealth.for_service("download_paths")
      assert health.down?
      assert_includes health.message, "could not be checked"
      refute_includes health.message, "Error:"
    end
  end

  test "accepts an inferred host client path with no global remote prefix" do
    Dir.mktmpdir do |local_path|
      setup_download_paths(local_path, remote_path: "")
      client = create_download_client(name: "Inferred Host Path")
      client.update!(category: "", download_path: "/unmounted-host-downloads")

      VCR.turned_off do
        stub_qbittorrent_auth_success
        stub_request(:get, "http://localhost:8080/api/v2/app/preferences")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "save_path" => local_path }.to_json
          )
        HealthCheckJob.perform_now(service: "download_paths")
        assert SystemHealth.for_service("download_paths").healthy?
      end
    end
  end

  test "treats a remappable client download path as accessible when the mount exists" do
    Dir.mktmpdir do |local_path|
      setup_download_paths(local_path, remote_path: "/mnt/torrents/complete")
      client = create_download_client(name: "Remapped Path Client")
      client.update!(category: "", download_path: "/mnt/torrents/complete")

      VCR.turned_off do
        stub_qbittorrent_auth_success
        stub_request(:get, "http://localhost:8080/api/v2/app/preferences")
          .to_return(
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "save_path" => "/mnt/torrents/complete" }.to_json
          )

        HealthCheckJob.perform_now(service: "download_paths")

        health = SystemHealth.for_service("download_paths")
        assert health.healthy?, health.message
        assert_includes health.message, "accessible"
        refute_includes health.message, "does not exist"
      end
    end
  end

  test "marks output_paths as healthy when paths exist and are writable" do
    Dir.mktmpdir do |audiobook_dir|
      Dir.mktmpdir do |ebook_dir|
        setup_output_paths(audiobook_dir, ebook_dir)

        HealthCheckJob.perform_now

        health = SystemHealth.for_service("output_paths")
        assert health.healthy?
        assert_includes health.message, "accessible"
      end
    end
  end

  test "reports retained broad legacy direct staging without exposing its output root" do
    Dir.mktmpdir("legacy-audiobooks") do |audiobook_dir|
      Dir.mktmpdir("legacy-ebooks-private-root") do |ebook_dir|
        setup_output_paths(audiobook_dir, ebook_dir)
        legacy = File.join(ebook_dir, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
        FileUtils.mkdir_p(legacy)
        File.chmod(0o777, legacy)

        HealthCheckJob.perform_now(service: "output_paths")

        health = SystemHealth.for_service("output_paths")
        assert health.degraded?
        assert_includes health.message, "Ebook legacy direct-download staging"
        assert_includes health.message, "0777"
        assert_includes health.message, "retained"
        assert_includes health.message, DirectDownloadFileService::STAGING_DIRECTORY
        refute_includes health.message, ebook_dir
      end
    end
  end

  test "reports nonempty private legacy direct staging without exposing its output root" do
    Dir.mktmpdir("legacy-audiobooks") do |audiobook_dir|
      Dir.mktmpdir("legacy-ebooks-private-root") do |ebook_dir|
        setup_output_paths(audiobook_dir, ebook_dir)
        legacy = File.join(ebook_dir, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
        FileUtils.mkdir_p(File.join(legacy, DirectDownloadFileService::DIRECT_DOWNLOADS_DIRECTORY))
        File.chmod(0o700, legacy)

        HealthCheckJob.perform_now(service: "output_paths")

        health = SystemHealth.for_service("output_paths")
        assert health.degraded?
        assert_includes health.message, "Ebook legacy direct-download staging"
        assert_includes health.message, "contains retained entries"
        assert_includes health.message, DirectDownloadFileService::STAGING_DIRECTORY
        refute_includes health.message, ebook_dir
      end
    end
  end

  test "marks output_paths as degraded when one path has issues" do
    Dir.mktmpdir do |valid_dir|
      setup_output_paths(valid_dir, "/nonexistent/path")

      HealthCheckJob.perform_now

      health = SystemHealth.for_service("output_paths")
      assert health.degraded?
      assert_includes health.message, "Ebook path"
    end
  end

  test "marks output_paths as down when both paths have issues" do
    setup_output_paths("/nonexistent/audiobooks", "/nonexistent/ebooks")

    HealthCheckJob.perform_now

    health = SystemHealth.for_service("output_paths")
    assert health.down?
  end

  test "marks output_paths as down when paths not configured" do
    Setting.find_or_create_by(key: "audiobook_output_path").update!(
      value: "",
      value_type: "string",
      category: "paths"
    )
    Setting.find_or_create_by(key: "ebook_output_path").update!(
      value: "",
      value_type: "string",
      category: "paths"
    )

    HealthCheckJob.perform_now

    health = SystemHealth.for_service("output_paths")
    assert health.down?
    assert_includes health.message, "not configured"
  end

  test "does not treat current owned-media staging as leftover on either output root" do
    Dir.mktmpdir("owned-audiobooks") do |audiobook_dir|
      Dir.mktmpdir("owned-ebooks") do |ebook_dir|
        setup_output_paths(audiobook_dir, ebook_dir)
        [ audiobook_dir, ebook_dir ].each do |root|
          staging = File.join(root, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
          FileUtils.mkdir_p(File.join(staging, "uploads"))
          FileUtils.mkdir_p(File.join(staging, "locks"))
          File.chmod(0o700, staging)
        end

        HealthCheckJob.perform_now(service: "output_paths")

        health = SystemHealth.for_service("output_paths")
        assert health.healthy?
        assert_includes health.message, "accessible"
        refute_includes health.message, "legacy"
      end
    end
  end

  test "does not treat current owned-media staging as leftover when a mount forces directory mode 0775" do
    Dir.mktmpdir("cifs-audiobooks") do |audiobook_dir|
      Dir.mktmpdir("owned-ebooks") do |ebook_dir|
        setup_output_paths(audiobook_dir, ebook_dir)
        database_fingerprint = Digest::SHA256.hexdigest(
          ActiveRecord::Base.connection_db_config.database.to_s
        ).first(12)
        staging = File.join(audiobook_dir, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
        uploads = File.join(staging, "uploads")
        upload_staging = File.join(uploads, database_fingerprint)
        locks = File.join(staging, "locks")
        FileUtils.mkdir_p(upload_staging)
        FileUtils.mkdir_p(locks)
        [ staging, uploads, upload_staging, locks ].each { |path| File.chmod(0o775, path) }

        HealthCheckJob.perform_now(service: "output_paths")

        health = SystemHealth.for_service("output_paths")
        assert health.healthy?
        assert_includes health.message, "accessible"
        refute_includes health.message, "legacy"
        refute_includes health.message, "0775"
      end
    end
  end

  test "still reports leftover direct-download data beside owned-media staging" do
    Dir.mktmpdir("owned-audiobooks") do |audiobook_dir|
      Dir.mktmpdir("legacy-ebooks") do |ebook_dir|
        setup_output_paths(audiobook_dir, ebook_dir)

        owned = File.join(audiobook_dir, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
        FileUtils.mkdir_p(File.join(owned, "uploads"))
        FileUtils.mkdir_p(File.join(owned, "locks"))
        File.chmod(0o700, owned)

        leftover = File.join(ebook_dir, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
        FileUtils.mkdir_p(File.join(leftover, "uploads"))
        FileUtils.mkdir_p(File.join(leftover, "locks"))
        FileUtils.mkdir_p(File.join(leftover, DirectDownloadFileService::DIRECT_DOWNLOADS_DIRECTORY))
        File.chmod(0o700, leftover)

        HealthCheckJob.perform_now(service: "output_paths")

        health = SystemHealth.for_service("output_paths")
        assert health.degraded?
        assert_includes health.message, "Ebook legacy direct-download staging"
        assert_includes health.message, "contains retained entries"
        refute_includes health.message, "Audiobook legacy"
        refute_includes health.message, ebook_dir
      end
    end
  end

  test "reports leftover staging on both roots as degraded without hiding either warning" do
    Dir.mktmpdir("legacy-audiobooks") do |audiobook_dir|
      Dir.mktmpdir("legacy-ebooks") do |ebook_dir|
        setup_output_paths(audiobook_dir, ebook_dir)
        [ audiobook_dir, ebook_dir ].each do |root|
          leftover = File.join(root, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
          FileUtils.mkdir_p(File.join(leftover, DirectDownloadFileService::DIRECT_DOWNLOADS_DIRECTORY))
          File.chmod(0o700, leftover)
        end

        HealthCheckJob.perform_now(service: "output_paths")

        health = SystemHealth.for_service("output_paths")
        assert health.degraded?
        assert_includes health.message, "Audiobook legacy direct-download staging"
        assert_includes health.message, "Ebook legacy direct-download staging"
        assert_includes health.message, "contains retained entries"
        assert_includes health.message, DirectDownloadFileService::STAGING_DIRECTORY
        refute_includes health.message, audiobook_dir
        refute_includes health.message, ebook_dir
      end
    end
  end

  test "keeps leftover staging text when the other output path cannot be checked" do
    Dir.mktmpdir("legacy-audiobooks") do |audiobook_dir|
      Dir.mktmpdir("legacy-ebooks") do |ebook_dir|
        setup_output_paths(audiobook_dir, ebook_dir)
        leftover = File.join(ebook_dir, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
        FileUtils.mkdir_p(File.join(leftover, DirectDownloadFileService::DIRECT_DOWNLOADS_DIRECTORY))
        File.chmod(0o700, leftover)

        exist = Dir.method(:exist?)
        Dir.stub(:exist?, ->(path) {
          raise Errno::EACCES, "Permission denied" if path == audiobook_dir

          exist.call(path)
        }) do
          HealthCheckJob.perform_now(service: "output_paths")
        end

        health = SystemHealth.for_service("output_paths")
        assert health.down?
        assert_includes health.message, "Audiobook path could not be checked"
        assert_includes health.message, "Ebook legacy direct-download staging"
        assert_includes health.message, "contains retained entries"
        refute_includes health.message, "Error:"
        refute_includes health.message, ebook_dir
      end
    end
  end

  test "records a filesystem error for one output path without failing the job" do
    Dir.mktmpdir do |ebook_dir|
      missing_audiobook = File.join(ebook_dir, "audiobooks")
      setup_output_paths(missing_audiobook, ebook_dir)

      exist = Dir.method(:exist?)
      Dir.stub(:exist?, ->(path) {
        raise Errno::EACCES, "Permission denied" if path == missing_audiobook

        exist.call(path)
      }) do
        HealthCheckJob.perform_now(service: "output_paths")
      end

      health = SystemHealth.for_service("output_paths")
      assert health.degraded?
      assert_includes health.message, "Audiobook path could not be checked"
      refute_includes health.message, "Error:"
    end
  end

  test "keeps leftover inspect failures from the diagnostic instead of a generic error" do
    Dir.mktmpdir("legacy-audiobooks") do |audiobook_dir|
      Dir.mktmpdir("legacy-ebooks") do |ebook_dir|
        setup_output_paths(audiobook_dir, ebook_dir)

        original_lstat = File.method(:lstat)
        File.stub(:lstat, ->(path) {
          if File.basename(path.to_s) == DirectDownloadFileService::LEGACY_STAGING_DIRECTORY
            raise Errno::EIO, "Input/output error"
          end

          original_lstat.call(path)
        }) do
          HealthCheckJob.perform_now(service: "output_paths")
        end

        health = SystemHealth.for_service("output_paths")
        assert health.degraded?
        assert_includes health.message, "Audiobook legacy direct-download staging"
        assert_includes health.message, "Ebook legacy direct-download staging"
        assert_includes health.message, "could not be safely inspected"
        refute_includes health.message, "Error:"
        refute_includes health.message, audiobook_dir
        refute_includes health.message, ebook_dir
      end
    end
  end

  test "marks audiobookshelf as not_configured when not configured" do
    Setting.where(key: %w[audiobookshelf_url audiobookshelf_api_key]).destroy_all

    HealthCheckJob.perform_now

    health = SystemHealth.for_service("audiobookshelf")
    assert health.not_configured?
    assert_includes health.message, "Not configured"
  end

  test "degrades audiobookshelf when a library folder is not the import path" do
    setup_audiobookshelf_settings
    SettingsService.set(:audiobookshelf_audiobook_library_id, "lib-audio")
    SettingsService.set(:audiobook_output_path, "/shelfarr/audiobooks")

    VCR.turned_off do
      stub_request(:get, "http://localhost:13378/api/libraries")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            "libraries" => [
              { "id" => "lib-audio", "name" => "Audiobooks", "mediaType" => "book",
                "folders" => [ { "fullPath" => "/abs/audiobooks" } ] }
            ]
          }.to_json
        )

      HealthCheckJob.perform_now(service: "audiobookshelf")

      health = SystemHealth.for_service("audiobookshelf")
      assert health.degraded?, health.message
      assert_includes health.message,
        "ABS folder is /abs/audiobooks; Shelfarr imports to /shelfarr/audiobooks. " \
          "Mount the same directory at the same path in both containers, or change the output path."
      refute health.down?
    end
  end

  test "degrades audiobookshelf when the selected library has no folder" do
    setup_audiobookshelf_settings
    SettingsService.set(:audiobookshelf_ebook_library_id, "lib-ebooks")
    SettingsService.set(:ebook_output_path, "/shelfarr/ebooks")

    VCR.turned_off do
      stub_request(:get, "http://localhost:13378/api/libraries")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            "libraries" => [ { "id" => "lib-ebooks", "name" => "Ebooks", "mediaType" => "book", "folders" => [] } ]
          }.to_json
        )

      HealthCheckJob.perform_now(service: "audiobookshelf")

      health = SystemHealth.for_service("audiobookshelf")
      assert health.degraded?, health.message
      assert_includes health.message, "ABS did not report a folder."
    end
  end

  test "marks audiobookshelf as healthy when configured and connected" do
    setup_audiobookshelf_settings

    VCR.turned_off do
      stub_request(:get, "http://localhost:13378/api/libraries")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "libraries" => [ { "id" => "lib-1", "name" => "Audiobooks" } ] }.to_json
        )

      HealthCheckJob.perform_now

      health = SystemHealth.for_service("audiobookshelf")
      assert health.healthy?
      assert_includes health.message, "successful"
    end
  end

  test "records an audiobookshelf unauthorized failure" do
    setup_audiobookshelf_settings

    VCR.turned_off do
      stub_request(:get, "http://localhost:13378/api/libraries").to_return(status: 403)

      HealthCheckJob.perform_now(service: "audiobookshelf")

      health = SystemHealth.for_service("audiobookshelf")
      assert health.down?
      assert_includes health.message, "Unauthorized"
    end
  end

  test "marks audiobookshelf as down when connection fails" do
    setup_audiobookshelf_settings

    VCR.turned_off do
      stub_request(:get, "http://localhost:13378/api/libraries")
        .to_return(status: 401)

      HealthCheckJob.perform_now

      health = SystemHealth.for_service("audiobookshelf")
      assert health.down?
    end
  end

  test "records a successful Hardcover health check for provider availability" do
    HardcoverClient.stub(:configured?, true) do
      HardcoverClient.stub(:test_connection, true) do
        HealthCheckJob.perform_now(service: "hardcover")
      end
    end

    health = SystemHealth.for_service("hardcover")
    provider = MetadataProviderStatus.for_provider("hardcover")
    assert health.healthy?
    assert health.last_check_at.present?
    assert_equal "healthy", provider.status
    assert provider.last_success_at.present?
  end

  test "reports Hardcover rate limiting without treating the token as invalid" do
    error = HardcoverClient::RateLimitError.new("limited for 2 minutes", retry_after: 120)

    HardcoverClient.stub(:configured?, true) do
      HardcoverClient.stub(:test_connection, -> { raise error }) do
        HealthCheckJob.perform_now(service: "hardcover")
      end
    end

    health = SystemHealth.for_service("hardcover")
    provider = MetadataProviderStatus.for_provider("hardcover")
    assert health.degraded?
    assert health.last_check_at.present?
    assert_includes health.message, "limited"
    assert_equal "rate_limited", provider.status
    assert_in_delta error.retry_at, provider.rate_limited_until, 1.second
    assert_nil provider.last_success_at
  end

  test "marks indexer as degraded when Prowlarr indexers are in backoff via indexerstatus" do
    setup_prowlarr_settings

    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/api/v1/indexer")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "id" => 1, "name" => "StructuredIndexer", "enable" => true } ].to_json
        )
      stub_request(:get, "http://localhost:9696/api/v1/indexerstatus")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "indexerId" => 1, "disabledTill" => 1.hour.from_now.utc.iso8601 } ].to_json
        )

      HealthCheckJob.perform_now(service: "indexer")
    end

    health = SystemHealth.for_service("indexer")
    assert health.degraded?, health.message
    assert_includes health.message, "backoff"
    assert_includes health.message, "StructuredIndexer"
  end

  test "marks indexer as degraded when Prowlarr returns HTTP 429" do
    setup_prowlarr_settings

    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/api/v1/indexer")
        .to_return(status: 429, headers: { "Content-Type" => "application/json" }, body: "")

      HealthCheckJob.perform_now(service: "indexer")
    end

    health = SystemHealth.for_service("indexer")
    assert health.degraded?, health.message
    assert_includes health.message, "HTTP 429"
  end

  test "marks indexer as degraded when Prowlarr indexerstatus returns HTTP 429" do
    setup_prowlarr_settings

    VCR.turned_off do
      stub_request(:get, "http://localhost:9696/api/v1/indexer")
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: [ { "id" => 1, "name" => "StructuredIndexer", "enable" => true } ].to_json
        )
      stub_request(:get, "http://localhost:9696/api/v1/indexerstatus")
        .to_return(status: 429, headers: { "Content-Type" => "application/json" }, body: "")

      HealthCheckJob.perform_now(service: "indexer")
    end

    health = SystemHealth.for_service("indexer")
    assert health.degraded?, health.message
    assert_includes health.message, "429"
  end

  private

  def create_queue_health_job(scheduled_at:, arguments: {})
    active_job = arguments.empty? ? HealthCheckJob.new : HealthCheckJob.new(**arguments)
    SolidQueue::Job.create!(
      active_job_id: active_job.job_id,
      class_name: "HealthCheckJob",
      queue_name: "default",
      arguments: active_job.serialize,
      scheduled_at: scheduled_at
    )
  end

  def create_download_client(name: "Test Client", url: "http://localhost:8080")
    DownloadClient.create!(
      name: name,
      client_type: "qbittorrent",
      url: url,
      username: "admin",
      password: "password",
      priority: DownloadClient.count,
      enabled: true
    )
  end

  def setup_prowlarr_settings
    Setting.find_or_create_by(key: "prowlarr_url").update!(
      value: "http://localhost:9696",
      value_type: "string",
      category: "prowlarr"
    )
    Setting.find_or_create_by(key: "prowlarr_api_key").update!(
      value: "test-api-key",
      value_type: "string",
      category: "prowlarr"
    )
  end

  def setup_audiobookshelf_settings
    Setting.find_or_create_by(key: "audiobookshelf_url").update!(
      value: "http://localhost:13378",
      value_type: "string",
      category: "audiobookshelf"
    )
    Setting.find_or_create_by(key: "audiobookshelf_api_key").update!(
      value: "test-api-key",
      value_type: "string",
      category: "audiobookshelf"
    )
  end

  def setup_output_paths(audiobook_path, ebook_path)
    Setting.find_or_create_by(key: "audiobook_output_path").update!(
      value: audiobook_path,
      value_type: "string",
      category: "paths"
    )
    Setting.find_or_create_by(key: "ebook_output_path").update!(
      value: ebook_path,
      value_type: "string",
      category: "paths"
    )
  end

  def setup_download_paths(local_path, remote_path: nil)
    Setting.find_or_create_by(key: "download_local_path").update!(
      value: local_path,
      value_type: "string",
      category: "paths"
    )
    return if remote_path.nil?

    Setting.find_or_create_by(key: "download_remote_path").update!(
      value: remote_path,
      value_type: "string",
      category: "paths"
    )
  end

  def stub_qbittorrent_auth_success
    stub_qbittorrent_connection("http://localhost:8080")
  end
end
