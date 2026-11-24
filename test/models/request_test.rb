# frozen_string_literal: true

require "test_helper"

class RequestTest < ActiveSupport::TestCase
  test "adds awaiting purchase without renumbering existing statuses" do
    assert_equal({
      "pending" => 0,
      "searching" => 1,
      "not_found" => 2,
      "downloading" => 3,
      "processing" => 4,
      "completed" => 5,
      "failed" => 6,
      "awaiting_purchase" => 7
    }, Request.statuses)
  end

  test "treats awaiting purchase as open and retryable but not actively acquiring" do
    request = Request.create!(
      book: books(:ebook_pending),
      user: users(:one),
      status: :awaiting_purchase
    )

    assert request.open?
    assert request.can_retry?
    assert_includes Request.open, request
    assert_not request.active?
    assert_not_includes Request.active, request
  end

  test "search refresh is available only from non-acquisition request states" do
    Request::SEARCH_REFRESHABLE_STATUSES.each do |status|
      request = Request.create!(
        book: books(:ebook_pending),
        user: users(:one),
        status: status
      )

      assert request.search_refresh_allowed?, "expected #{status} to allow search refresh"
    end

    %w[downloading processing completed].each do |status|
      request = Request.create!(
        book: books(:ebook_pending),
        user: users(:one),
        status: status
      )

      assert_not request.search_refresh_allowed?, "expected #{status} to block search refresh"
      assert_raises(Request::SearchRefreshBlockedError) { request.refresh_search! }
    end
  end

  test "search refresh rechecks acquisition state under the transition lock" do
    request = Request.create!(
      book: books(:ebook_pending),
      user: users(:one),
      status: :pending
    )
    selected = request.search_results.create!(
      guid: "refresh-race-selected",
      title: "Refresh race selected release",
      magnet_url: "magnet:?xt=urn:btih:#{'a' * 40}",
      status: :selected
    )
    disposable = request.search_results.create!(
      guid: "refresh-race-disposable",
      title: "Refresh race disposable release",
      magnet_url: "magnet:?xt=urn:btih:#{'b' * 40}",
      status: :pending
    )
    stale_request = Request.find(request.id)
    download = request.downloads.create!(
      name: selected.title,
      search_result: selected,
      status: :queued
    )
    request.update!(status: :downloading)
    previous_generation = request.search_generation

    error = assert_raises(Request::SearchRefreshBlockedError) do
      stale_request.refresh_search!
    end

    assert_match(/acquisition.*active|awaiting recovery/i, error.message)
    assert request.reload.downloading?
    assert_equal previous_generation, request.search_generation
    assert SearchResult.exists?(selected.id)
    assert SearchResult.exists?(disposable.id)
    assert_equal selected, download.reload.search_result
  end

  test "search refresh preserves selected and manual results after safe admission" do
    request = Request.create!(
      book: books(:ebook_pending),
      user: users(:one),
      status: :not_found,
      attention_needed: true,
      issue_description: "Old search needs attention"
    )
    selected = request.search_results.create!(
      guid: "refresh-preserved-selected",
      title: "Preserved selected release",
      magnet_url: "magnet:?xt=urn:btih:#{'c' * 40}",
      status: :selected
    )
    manual = request.search_results.create!(
      guid: "manual-magnet:#{'d' * 40}",
      title: "Preserved manual release",
      magnet_url: "magnet:?xt=urn:btih:#{'d' * 40}",
      source: SearchResult::SOURCE_MANUAL_MAGNET,
      status: :pending
    )
    disposable = request.search_results.create!(
      guid: "refresh-removed-provider",
      title: "Removed provider release",
      magnet_url: "magnet:?xt=urn:btih:#{'e' * 40}",
      status: :pending
    )

    request.refresh_search!

    assert request.reload.pending?
    assert_not request.attention_needed?
    assert_nil request.issue_description
    assert SearchResult.exists?(selected.id)
    assert SearchResult.exists?(manual.id)
    assert_not SearchResult.exists?(disposable.id)
  end

  test "search refresh rejects upload and direct-download recovery from otherwise safe states" do
    upload_request = Request.create!(
      book: books(:ebook_pending),
      user: users(:one),
      status: :pending
    )
    Upload.create!(
      user: users(:one),
      request: upload_request,
      original_filename: "refresh-blocked.epub",
      file_path: "/tmp/refresh-blocked.epub",
      status: :pending
    )

    direct_request = Request.create!(
      book: books(:ebook_pending),
      user: users(:one),
      status: :failed
    )
    direct_request.downloads.create!(
      name: "Refresh direct recovery",
      status: :failed,
      direct_reservation_token: SecureRandom.hex(16)
    )

    assert_not upload_request.search_refresh_allowed?
    assert_not direct_request.search_refresh_allowed?
    assert_raises(Request::SearchRefreshBlockedError) { upload_request.refresh_search! }
    assert_raises(Request::SearchRefreshBlockedError) { direct_request.refresh_search! }
  end

  test "validates request scope" do
    request = Request.new(
      book: books(:ebook_pending),
      user: users(:one),
      status: :pending,
      request_scope: "invalid"
    )

    assert_not request.valid?
    assert_includes request.errors[:request_scope], "is not included in the list"
  end

  test "model destruction cannot cascade through a pending upload" do
    request = Request.create!(
      book: Book.create!(title: "Pending upload invariant", book_type: :ebook),
      user: users(:one),
      status: :pending
    )
    upload = Upload.create!(
      user: users(:one),
      request: request,
      original_filename: "pending.epub",
      file_path: "/tmp/pending-request-invariant.epub",
      status: :pending
    )

    error = assert_raises(ActiveRecord::RecordNotDestroyed) { request.destroy! }

    assert_match(/upload or Audible backup/i, error.record.errors.full_messages.to_sentence)
    assert Request.exists?(request.id)
    assert Upload.exists?(upload.id)
  end

  test "model destruction preserves Owned recovery state reached through its upload" do
    request = Request.create!(
      book: Book.create!(title: "Owned recovery invariant", book_type: :audiobook),
      user: users(:one),
      status: :failed
    )
    upload = Upload.create!(
      user: users(:one),
      request: request,
      original_filename: "owned.m4b",
      file_path: "/tmp/owned-request-invariant.m4b",
      status: :failed
    )
    connection = OwnedLibraryConnection.create!(enabled: true)
    item = connection.owned_library_items.create!(
      external_id: "B0REQUEST#{SecureRandom.hex(3).upcase}",
      title: "Owned recovery invariant",
      ownership_type: "purchased"
    )
    media_import = item.owned_media_imports.create!(
      request: request,
      upload: upload,
      requested_by: users(:one),
      status: "failed",
      destination_path: "/audiobooks/Owned recovery invariant.m4b",
      library_path: "/audiobooks/Owned recovery invariant.m4b",
      staged_device: 12,
      staged_inode: 34
    )

    assert_raises(ActiveRecord::RecordNotDestroyed) { request.destroy! }

    assert Request.exists?(request.id)
    assert Upload.exists?(upload.id)
    assert_equal request, media_import.reload.request
    assert_equal upload, media_import.upload
  end

  test "model destruction preserves an upload-owned Book reservation" do
    request = Request.create!(
      book: Book.create!(title: "Request upload reservation", book_type: :ebook),
      user: users(:one),
      status: :failed
    )
    upload = Upload.create!(
      user: users(:one),
      request: request,
      book: request.book,
      original_filename: "reserved.epub",
      file_path: "/tmp/request-upload-reservation.epub",
      status: :failed
    )
    token = SecureRandom.hex(16)
    upload.update!(book_reservation_token: token)
    request.book.update!(
      acquisition_reservation_token: token,
      acquisition_reservation_owner_type: "Upload",
      acquisition_reservation_owner_id: upload.id
    )

    assert request.upload_cancellation_blocked?
    assert_raises(ActiveRecord::RecordNotDestroyed) { request.destroy! }
    assert Request.exists?(request.id)
    assert Upload.exists?(upload.id)
    assert request.book.reload.acquisition_reserved?
  end

  test "model destruction cannot cascade through direct download recovery state" do
    request = Request.create!(
      book: Book.create!(title: "Direct recovery invariant", book_type: :ebook),
      user: users(:one),
      status: :failed
    )
    download = request.downloads.create!(
      name: "Direct recovery invariant",
      status: :failed,
      download_type: "direct",
      direct_staging_path: "/ebooks/.shelfarr-staging/direct-downloads/test/download"
    )

    error = assert_raises(ActiveRecord::RecordNotDestroyed) { request.destroy! }

    assert_match(/direct download awaiting safe recovery/i, error.record.errors.full_messages.to_sentence)
    assert Request.exists?(request.id)
    assert Download.exists?(download.id)
  end

  test "partial direct recovery metadata blocks cancellation and model destruction" do
    request = Request.create!(
      book: Book.create!(title: "Partial direct state", book_type: :ebook),
      user: users(:one),
      status: :failed
    )
    download = request.downloads.create!(
      name: "Partial direct state",
      status: :failed,
      direct_content_manifest: '["file",12,"digest"]'
    )

    assert request.direct_acquisition_recovery_pending?
    assert_not request.can_be_cancelled?
    assert_raises(ActiveRecord::RecordNotDestroyed) { request.destroy! }
    assert Download.exists?(download.id)
  end

  test "cancel! asks its admission under the lock and keeps the request when the admission refuses" do
    request = Request.create!(book: Book.create!(title: "Admission refused", book_type: :ebook), user: users(:one), status: :not_found, attention_needed: true, issue_description: "No copies")
    seen = nil

    error = assert_raises(RuntimeError) { request.cancel! { |locked| seen = locked.attention_needed?; raise "changed" } }

    assert_equal "changed", error.message
    assert seen
    assert_equal [ "not_found", true, "No copies" ], request.reload.values_at(:status, :attention_needed, :issue_description)
  end

  test "cancel! answers what happened to each running download's removal from its client" do
    request = Request.create!(book: Book.create!(title: "Client removal", book_type: :ebook), user: users(:one), status: :downloading)
    client = DownloadClient.create!(name: "Refusing client", client_type: :qbittorrent, url: "http://127.0.0.1:9", username: "u", password: "p", enabled: true, priority: 0)
    request.downloads.create!(name: "Refused", status: :downloading, external_id: "a" * 40, download_client: client)
    request.downloads.create!(name: "Without a client job", status: :queued)
    gone = DownloadClient.create!(name: "Deleted client", client_type: :qbittorrent, url: "http://127.0.0.1:9", username: "u", password: "p", enabled: true, priority: 1)
    request.downloads.create!(name: "Orphaned", status: :downloading, external_id: "b" * 40, download_client: gone)
    gone.destroy!
    refusing = Object.new
    refusing.define_singleton_method(:remove_torrent) { |*, **| false }
    original = DownloadClient.instance_method(:client_instance)
    begin
      DownloadClient.define_method(:client_instance) { refusing }
      removals = request.cancel!
      unscheduled = StaleClientDispatchCleanupJob.stub(:perform_later, ->(*) { raise SolidQueue::Job::EnqueueError, "queue down" }) do
        request.remove_download_from_client(request.downloads.find_by!(name: "Refused"))
      end
    ensure
      DownloadClient.define_method(:client_instance, original)
    end

    assert_equal %i[cleanup_scheduled client_missing], removals
    assert_equal :cleanup_unscheduled, unscheduled
    assert_equal [], Request.create!(book: Book.create!(title: "No downloads", book_type: :ebook), user: users(:one), status: :not_found).cancel!
  end

  test "retry_now! asks its admission under the lock before a fresh search or a failed copy's blocklist, and changes nothing when it refuses" do
    fresh = Request.create!(book: Book.create!(title: "Fresh admission", book_type: :ebook), user: users(:one), status: :not_found, attention_needed: true, issue_description: "No copies")
    copy = Request.create!(book: Book.create!(title: "Copy admission", book_type: :ebook), user: users(:one), status: :failed, attention_needed: true, issue_description: "Download failed")
    chosen = copy.search_results.create!(guid: "copy-admission", title: "Copy admission.epub", source: SearchResult::SOURCE_PROWLARR, magnet_url: "magnet:?xt=urn:btih:#{"f" * 40}", status: :selected)
    copy.downloads.create!(name: chosen.title, search_result: chosen, status: :failed)
    generation = fresh.search_generation

    [ fresh, copy ].each { |request| assert_raises(RuntimeError) { request.retry_now! { raise "changed" } } }

    assert_equal [ "not_found", true, generation ], fresh.reload.values_at(:status, :attention_needed, :search_generation)
    assert_equal [ "failed", true ], copy.reload.values_at(:status, :attention_needed)
    assert_not chosen.reload.blocklisted?
  end

  test "retry_post_processing_now! asks its admission under the lock and keeps the recovery claim when the admission refuses" do
    request = Request.create!(book: Book.create!(title: "Import admission", book_type: :ebook), user: users(:one), status: :processing, attention_needed: true, issue_description: "Import failed")
    download = request.downloads.create!(name: "Import admission", status: :completed, post_processing_job_id: "handled-owner")

    assert_raises(RuntimeError) { request.retry_post_processing_now! { raise "changed" } }

    assert_equal [ "processing", true ], request.reload.values_at(:status, :attention_needed)
    assert_equal "handled-owner", download.reload.post_processing_job_id
  end

  test "durable post-processing ownership blocks cancellation and destruction" do
    request = Request.create!(
      book: Book.create!(title: "Post-processing invariant", book_type: :ebook),
      user: users(:one),
      status: :processing
    )
    download = request.downloads.create!(
      name: "Post-processing invariant",
      status: :completed,
      post_processing_job_id: "durable-post-processing-owner"
    )

    assert request.post_processing_recovery_pending?
    assert_not request.can_be_cancelled?
    error = assert_raises(Request::CancellationBlockedError) { request.cancel! }
    destroyed = assert_raises(ActiveRecord::RecordNotDestroyed) { request.destroy! }

    assert_match(/post-processing recovery/i, error.message)
    assert_match(/post-processing/i, destroyed.record.errors.full_messages.to_sentence)
    assert Request.exists?(request.id)
    assert Download.exists?(download.id)
  end

  test "legacy owner IDs on completed requests are not treated as pending recovery" do
    request = Request.create!(
      book: Book.create!(title: "Legacy completed owner", book_type: :ebook),
      user: users(:one),
      status: :completed
    )
    request.downloads.create!(
      name: "Legacy completed owner",
      status: :completed,
      post_processing_job_id: "legacy-success-owner"
    )

    assert_not request.post_processing_recovery_pending?
    assert_nothing_raised { request.destroy! }
  end

  test "reopening a completed request drops a legacy import owner" do
    book = Book.create!(title: "Legacy reopen", book_type: :ebook, file_path: "/ebooks/legacy-reopen")
    request = Request.create!(book: book, user: users(:one), status: :completed)
    download = request.downloads.create!(
      name: "Legacy reopen",
      status: :completed,
      post_processing_job_id: "legacy-success-owner"
    )
    result = request.search_results.create!(
      guid: "legacy-reopen",
      title: "Legacy reopen other format",
      download_url: "https://example.com/legacy-reopen.epub",
      status: :pending
    )

    request.select_result!(result)

    assert_nil download.reload.post_processing_job_id
    assert request.reload.downloading?
    assert_not request.post_processing_recovery_pending?
    assert_not book.reload.post_processing_recovery_pending?
  end

  test "reopening a completed request keeps a source cleanup claim" do
    book = Book.create!(title: "Cleanup reopen", book_type: :ebook, file_path: "/ebooks/cleanup-reopen")
    request = Request.create!(book: book, user: users(:one), status: :completed)
    download = request.downloads.create!(
      name: "Cleanup reopen",
      status: :completed,
      post_processing_job_id: "cleanup-owner",
      post_processing_cleanup_state: '{"version":1}'
    )
    result = request.search_results.create!(
      guid: "cleanup-reopen",
      title: "Cleanup reopen other format",
      download_url: "https://example.com/cleanup-reopen.epub",
      status: :pending
    )

    request.select_result!(result)

    download.reload
    assert_equal "cleanup-owner", download.post_processing_job_id
    assert_equal '{"version":1}', download.post_processing_cleanup_state
    assert request.reload.downloading?
    assert request.post_processing_recovery_pending?
    assert book.reload.post_processing_recovery_pending?
  end

  test "completed source cleanup state blocks request destruction" do
    request = Request.create!(
      book: Book.create!(title: "Completed cleanup", book_type: :ebook),
      user: users(:one),
      status: :completed
    )
    download = request.downloads.create!(
      name: "Completed cleanup",
      status: :completed,
      post_processing_cleanup_state: '{"version":1}'
    )

    assert request.post_processing_recovery_pending?
    assert_raises(ActiveRecord::RecordNotDestroyed) { request.destroy! }
    assert Request.exists?(request.id)
    assert Download.exists?(download.id)
  end

  test "cancel rechecks upload blockers after taking the transition lock" do
    request = Request.create!(
      book: Book.create!(title: "Cancel interleaving", book_type: :ebook),
      user: users(:one),
      status: :pending
    )
    upload = Upload.create!(
      user: users(:one),
      request: request,
      original_filename: "cancel-race.epub",
      file_path: "/tmp/cancel-race.epub",
      status: :pending
    )
    events = []
    original_lock = request.method(:serialize_acquisition_transition!)
    recorded_lock = lambda do
      events << :transition_lock
      original_lock.call
    end
    original_blocker = request.method(:upload_cancellation_blocked?)
    recorded_blocker = lambda do
      events << :blocker_check
      original_blocker.call
    end

    error = request.stub(:serialize_acquisition_transition!, recorded_lock) do
      request.stub(:upload_cancellation_blocked?, recorded_blocker) do
        assert_raises(Request::CancellationBlockedError) { request.cancel! }
      end
    end

    assert_equal [ :transition_lock, :blocker_check ], events
    assert_match(/upload.*in progress/i, error.message)
    assert request.reload.pending?
    assert upload.reload.pending?
  end

  test "direct recovery requires explicit preservation mode when recording cancellation" do
    request = Request.create!(
      book: Book.create!(title: "Direct cancellation transition", book_type: :ebook),
      user: users(:one),
      status: :downloading
    )
    download = request.downloads.create!(
      name: "Direct cancellation transition",
      status: :downloading,
      download_type: "direct",
      direct_staging_path: "/ebooks/.shelfarr-staging/direct-downloads/transition/download"
    )

    error = assert_raises(Request::CancellationBlockedError) { request.cancel! }
    assert_match(/direct download awaiting safe recovery/i, error.message)
    assert request.reload.downloading?
    assert download.reload.downloading?

    request.cancel!(allow_direct_recovery: true)

    assert request.reload.failed?
    assert download.reload.failed?
    assert_equal "/ebooks/.shelfarr-staging/direct-downloads/transition/download",
      download.direct_staging_path
  end

  test "cancel rechecks completed state after a stale cancellable preflight" do
    request = Request.create!(
      book: Book.create!(title: "Completion wins cancellation race", book_type: :ebook),
      user: users(:one),
      status: :pending
    )

    assert request.can_be_cancelled?

    request.complete!

    error = assert_raises(Request::CancellationBlockedError) { request.cancel! }

    assert_match(/completed status/i, error.message)
    assert request.reload.completed?
  end

  test "a live library copy blocks result selection and keeps the importer owner" do
    book = Book.create!(title: "Live Import", author: "Ada Lovelace", book_type: :ebook)
    request = Request.create!(book: book, user: users(:one), status: :downloading)
    source = nil
    library = nil
    owner_id = nil
    queue_job = nil
    reached_copy = false
    original_queue_config = SolidQueue::Record.connection_db_config

    Dir.mktmpdir do |root|
      download_root = File.join(root, "downloads")
      source = File.join(download_root, "source")
      library = File.join(root, "library")
      FileUtils.mkdir_p(source)
      FileUtils.mkdir_p(library)
      File.binwrite(File.join(source, "Example.pdf"), "%PDF-1.7\n%live import\n")

      SettingsService.set(:completed_download_import_mode, "copy")
      SettingsService.set(:download_local_path, download_root)
      SettingsService.set(:ebook_output_path, library)
      SettingsService.set(:ebook_path_template, "")
      SettingsService.set(:ebook_filename_template, "{author} - {title}")
      SettingsService.set(:audiobookshelf_url, "")

      pdf = request.search_results.create!(
        guid: "torrent:live-import-pdf",
        title: "Live Import [PDF]",
        indexer: "Test",
        download_url: "https://example.test/live-import.torrent",
        seeders: 4,
        size_bytes: 5_000_000,
        status: :selected
      )
      epub = request.search_results.create!(
        guid: "gutenberg:live-import",
        title: "Live Import [EPUB]",
        indexer: "Project Gutenberg",
        source: SearchResult::SOURCE_GUTENBERG,
        download_url: "https://www.gutenberg.org/ebooks/1.epub3.images?download=1",
        size_bytes: 80_000,
        status: :pending
      )
      download = request.downloads.create!(
        name: pdf.title,
        search_result: pdf,
        status: :completed,
        download_path: source,
        size_bytes: pdf.size_bytes,
        progress: 100
      )
      real_copy = FileCopyService.method(:cp_noreplace)
      pausing_copy = lambda do |src, dest, **options|
        unless reached_copy
          reached_copy = true
          download.reload
          request.reload
          owner_id = download.post_processing_job_id
          assert request.processing?
          assert owner_id.present?

          # The copy does not touch the download row. The worker's Solid Queue
          # record stays unfinished until that worker returns.
          SolidQueue::Record.establish_connection(:queue)
          queue_job = SolidQueue::Job.create!(
            active_job_id: owner_id,
            class_name: "PostProcessingJob",
            queue_name: "default",
            arguments: { "job_class" => "PostProcessingJob", "arguments" => [] },
            priority: 0,
            scheduled_at: Time.current
          )

          error = assert_raises(ArgumentError, "live import must reject result selection") do
            request.select_result!(epub)
          end
          assert_match(/library import is still running/i, error.message)
          assert_equal owner_id, download.reload.post_processing_job_id
          assert request.reload.processing?
          assert_equal 1, request.downloads.count

          request.update!(status: :completed, completed_at: Time.current)
          assert request.post_processing_recovery_pending?
          assert book.reload.post_processing_recovery_pending?

          error = assert_raises(ArgumentError, "reopening must not retire a live importer") do
            request.select_result!(epub)
          end
          assert_match(/library import is still running/i, error.message)
          assert_equal owner_id, download.reload.post_processing_job_id
          assert_equal 1, request.downloads.count

          destroyed = assert_raises(ActiveRecord::RecordNotDestroyed) { request.destroy! }
          assert_match(/post-processing/i, destroyed.record.errors.full_messages.to_sentence)
          assert Download.exists?(download.id)

          request.reload.update!(status: :processing, completed_at: nil)
        end
        real_copy.call(src, dest, **options)
      end

      LibraryPlatformClient.stub(:configured?, false) do
        NotificationService.stub(:request_completed, ->(_request) { true }) do
          FileCopyService.stub(:cp_noreplace, pausing_copy) do
            PostProcessingJob.perform_now(download.id)
          end
        end
      end

      assert reached_copy, "import never reached the library copy: #{request.reload.issue_description}"
      assert request.reload.completed?
      assert_nil download.reload.post_processing_job_id
      assert_equal File.join(library, "Ada Lovelace - Live Import.pdf"), book.reload.file_path
      assert File.exist?(book.file_path)
      assert_equal 1, request.downloads.count
    end
  ensure
    if queue_job
      SolidQueue::ReadyExecution.where(job_id: queue_job.id).delete_all
      SolidQueue::ScheduledExecution.where(job_id: queue_job.id).delete_all
      SolidQueue::ClaimedExecution.where(job_id: queue_job.id).delete_all
      SolidQueue::BlockedExecution.where(job_id: queue_job.id).delete_all
      SolidQueue::FailedExecution.where(job_id: queue_job.id).delete_all
      queue_job.delete
    end
    SolidQueue::Record.establish_connection(original_queue_config) if original_queue_config
  end

  test "a live direct replacement lease blocks retirement from another request" do
    Dir.mktmpdir do |root|
      library = File.join(root, "audiobooks")
      FileUtils.mkdir_p(library)
      SettingsService.set(:audiobook_output_path, library)
      old_dir = File.join(library, "Ada", "Title")
      isolated = File.join(library, "Ada", "Title (2)")
      published = File.join(isolated, "01.mp3")
      FileUtils.mkdir_p(old_dir)
      FileUtils.mkdir_p(isolated)
      File.binwrite(File.join(old_dir, "old.mp3"), "old audio")
      File.binwrite(published, "new track")
      book = Book.create!(title: "Title", author: "Ada", book_type: :audiobook, file_path: old_dir)
      earlier = Request.create!(book: book, user: users(:one), status: :failed)
      other = earlier.search_results.create!(
        guid: "direct-lease-other",
        title: "Other release",
        indexer: "Test",
        download_url: "https://example.com/other.torrent",
        status: :pending
      )
      later = Request.create!(book: book, user: users(:one), status: :downloading)
      result = later.search_results.create!(
        guid: "direct-lease-current",
        title: "Current release",
        indexer: "Test",
        download_url: "https://example.com/current.torrent",
        status: :selected
      )
      live = later.downloads.create!(
        name: "Current release",
        search_result: result,
        status: :downloading,
        download_type: "direct",
        direct_staging_path: File.join(library, ".shelfarr-staging-v2", "direct-downloads", "download"),
        replace_library_file: true,
        library_replacement_state: JSON.generate(
          "previous_path" => old_dir,
          "destination" => isolated,
          "book_path" => isolated,
          "layout" => "directory",
          "cleanup_pending" => true,
          "published_paths" => [ published ]
        )
      )
      live.touch

      error = assert_raises(ArgumentError) do
        earlier.select_result!(other, replace_library_file: true)
      end

      assert_match(/library file/i, error.message)
      assert_equal "new track", File.binread(published)
      assert_includes live.reload.library_replacement_state.to_s, published
      assert_equal "old audio", File.binread(File.join(old_dir, "old.mp3"))
      assert_equal 0, earlier.downloads.count
    end
  end
end
