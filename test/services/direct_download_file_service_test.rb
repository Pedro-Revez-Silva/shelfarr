# frozen_string_literal: true

require "test_helper"
require "digest"
require "tempfile"

class DirectDownloadFileServiceTest < ActiveSupport::TestCase
  setup do
    @output_root = Dir.mktmpdir
    @book = Book.create!(title: "Direct Recovery", author: "Safety Author", book_type: :ebook)
    @request = Request.create!(book: @book, user: users(:one), status: :downloading)
    @download = @request.downloads.create!(
      name: "Direct Recovery",
      status: :downloading,
      download_type: "direct"
    )
    @destination = File.join(@output_root, "Safety Author", "Direct Recovery", "book.epub")
    @service = build_service
  end

  teardown do
    FileUtils.rm_rf(@output_root)
  end

  test "publishes a file outside a database transaction while a durable Book reservation is visible" do
    staging = @service.create_staging!
    observed_transaction = nil
    observed_reservation = nil
    baseline_transactions = ActiveRecord::Base.connection.open_transactions
    original_copy = FileCopyService.method(:cp_io_noreplace)

    Tempfile.create([ "book-", ".epub" ], staging) do |source|
      source.binmode
      source.write("PK\x03\x04complete ebook")
      source.flush
      source.fsync

      FileCopyService.stub(:cp_io_noreplace, lambda { |io, destination, root:, heartbeat: nil|
        observed_transaction = ActiveRecord::Base.connection.open_transactions
        observed_reservation = @book.reload.acquisition_reserved?
        original_copy.call(io, destination, root: root, heartbeat: heartbeat)
      }) do
        assert @service.publish_file_and_finalize!(source)
      end
    end

    assert_equal baseline_transactions, observed_transaction
    assert observed_reservation
    assert_equal File.dirname(@destination), @book.reload.file_path
    assert @download.reload.completed?
    assert @request.reload.completed?
    assert_equal "PK\x03\x04complete ebook", File.binread(@destination)
    assert_equal 0o640, File.stat(@destination).mode & 0o777
    assert @service.cleanup_after_run!
    assert_nil @download.reload.direct_staging_path
  end

  test "completed DrvFS direct file cleanup removes private v2 staging and recovery state" do
    with_forced_drvfs_mount(@output_root) do
      staging = @service.create_staging!
      staged = FileCopyService.create_private_file(
        staging,
        root: @output_root,
        prefix: "ebook-",
        suffix: ".epub"
      )
      begin
        staged.io.write("PK\x03\x04complete DrvFS ebook")
        staged.io.flush
        staged.io.fsync
        assert @service.publish_file_and_finalize!(staged.io)
      ensure
        staged.io.close unless staged.io.closed?
      end

      assert File.directory?(staging)
      assert @service.cleanup_after_run!
      assert_not File.exist?(staging)
    end

    assert_nil @download.reload.direct_staging_path
    assert_nil @download.direct_output_root
    assert_nil @download.direct_destination_path
    assert_nil @download.direct_content_manifest
    assert_nil @download.direct_staging_parent_device
    assert_equal "PK\x03\x04complete DrvFS ebook", File.binread(@destination)
  end

  test "completed direct file cleanup removes private staging when atomic quarantine renames are unsupported" do
    SettingsService.set(:allow_nonatomic_nfs_directory_publication, false)
    staging = publish_direct_ebook!("PK\x03\x04complete ebook")
    staged_file = Dir.children(staging).find { |name| File.file?(File.join(staging, name)) }

    assert staged_file
    assert_not_equal 0, File.size(File.join(staging, staged_file))

    removed = with_rejected_private_staging_quarantine_renames do
      @service.cleanup_after_run!
    end

    assert_not File.exist?(staging),
      "private staging directory was left behind after a successful direct import"
    assert removed
    assert_nil @download.reload.direct_staging_path
    assert_equal "PK\x03\x04complete ebook", File.binread(@destination)
  end

  test "completed direct file cleanup removes private staging when filesystem identities are unreliable" do
    staging = publish_direct_ebook!("PK\x03\x04unreliable identity ebook")

    removed = FileCopyService.stub(:hardlink_identity_unreliable?, true) do
      @service.cleanup_after_run!
    end

    assert_not File.exist?(staging),
      "private staging directory was left behind after a successful direct import"
    assert removed
    assert_nil @download.reload.direct_staging_path
    assert_equal "PK\x03\x04unreliable identity ebook", File.binread(@destination)
  end

  test "new staging bypasses an unrepairable broad legacy namespace" do
    legacy = File.join(@output_root, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
    legacy_marker = File.join(legacy, "retained-legacy-entry")
    FileUtils.mkdir_p(legacy)
    File.binwrite(legacy_marker, "legacy bytes")
    File.chmod(0o777, legacy)
    legacy_stat = File.stat(legacy)
    legacy_identity = [ legacy_stat.dev, legacy_stat.ino ]
    chmod_identities = []
    real_fchmod = FileCopyService.method(:native_fchmod)
    guarded_fchmod = lambda do |descriptor, mode|
      descriptor_stat = IO.for_fd(descriptor, autoclose: false).stat
      identity = [ descriptor_stat.dev, descriptor_stat.ino ]
      chmod_identities << identity
      raise Errno::EPERM, "legacy fchmod denied" if identity == legacy_identity

      real_fchmod.call(descriptor, mode)
    end

    parent = FileCopyService.stub(:native_fchmod, guarded_fchmod) do
      DirectDownloadFileService.staging_parent(root: @output_root)
    end

    expected = File.join(
      @output_root,
      DirectDownloadFileService::STAGING_DIRECTORY,
      DirectDownloadFileService::DIRECT_DOWNLOADS_DIRECTORY,
      DirectDownloadFileService.database_fingerprint
    )
    assert_equal expected, parent.to_s
    assert_equal 0o700, File.stat(parent).mode & 0o7777
    assert_equal [ legacy_stat.dev, legacy_stat.ino ], [ File.stat(legacy).dev, File.stat(legacy).ino ]
    assert_equal 0o777, File.stat(legacy).mode & 0o7777
    assert_equal "legacy bytes", File.binread(legacy_marker)
    assert_not_includes chmod_identities, legacy_identity
  end

  test "legacy staging diagnostic recognizes current owned-media directories" do
    legacy = File.join(@output_root, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
    uploads = File.join(legacy, "uploads")
    locks = File.join(legacy, "locks")
    FileUtils.mkdir_p(uploads)
    FileUtils.mkdir_p(locks)
    File.chmod(0o700, legacy)
    File.chmod(0o700, uploads)
    File.chmod(0o700, locks)

    database_fingerprint = Digest::SHA256.hexdigest(
      ActiveRecord::Base.connection_db_config.database.to_s
    ).first(12)
    upload_staging = File.join(uploads, database_fingerprint)
    FileUtils.mkdir_p(upload_staging)
    File.chmod(0o700, upload_staging)

    assert_nil DirectDownloadFileService.legacy_staging_diagnostic(root: @output_root)
  end

  test "legacy staging diagnostic does not treat current owned-media staging as leftover when a mount forces mode 0775" do
    legacy = File.join(@output_root, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
    uploads = File.join(legacy, "uploads")
    locks = File.join(legacy, "locks")
    database_fingerprint = Digest::SHA256.hexdigest(
      ActiveRecord::Base.connection_db_config.database.to_s
    ).first(12)
    upload_staging = File.join(uploads, database_fingerprint)
    FileUtils.mkdir_p(upload_staging)
    FileUtils.mkdir_p(locks)

    # CIFS 3.1.1 mounts with forced dir_mode=0775 recreate Shelfarr's current
    # uploads/<fingerprint>/ tree at 0775. Mode alone must not classify that
    # live layout as leftover direct-download staging.
    [ legacy, uploads, locks, upload_staging ].each { |path| File.chmod(0o775, path) }

    assert_equal 0o775, File.lstat(legacy).mode & 0o7777
    assert_nil DirectDownloadFileService.legacy_staging_diagnostic(root: @output_root)
  end

  test "legacy staging diagnostic accepts only uploads directory" do
    legacy = File.join(@output_root, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
    uploads = File.join(legacy, "uploads")
    FileUtils.mkdir_p(uploads)
    File.chmod(0o700, legacy)

    assert_nil DirectDownloadFileService.legacy_staging_diagnostic(root: @output_root)
  end

  test "legacy staging diagnostic warns about actual leftover direct-download data" do
    legacy = File.join(@output_root, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
    uploads = File.join(legacy, "uploads")
    direct_downloads = File.join(legacy, "direct-downloads")
    FileUtils.mkdir_p(uploads)
    FileUtils.mkdir_p(direct_downloads)
    File.chmod(0o700, legacy)

    diagnostic = DirectDownloadFileService.legacy_staging_diagnostic(root: @output_root)
    assert_match(/contains retained entries/, diagnostic)
  end

  test "legacy staging diagnostic rejects an allowed basename that is a file" do
    legacy = File.join(@output_root, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
    FileUtils.mkdir_p(legacy)
    File.write(File.join(legacy, "uploads"), "retained data")
    File.chmod(0o700, legacy)

    diagnostic = DirectDownloadFileService.legacy_staging_diagnostic(root: @output_root)

    assert_match(/contains retained entries/, diagnostic)
  end

  test "legacy staging diagnostic rejects an allowed basename that is a symlink" do
    legacy = File.join(@output_root, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY)
    target = File.join(@output_root, "external-locks")
    FileUtils.mkdir_p([ legacy, target ])
    File.symlink(target, File.join(legacy, "locks"))
    File.chmod(0o700, legacy)

    diagnostic = DirectDownloadFileService.legacy_staging_diagnostic(root: @output_root)

    assert_match(/contains retained entries/, diagnostic)
  end

  test "rejects destinations in every internal library namespace" do
    LibraryPathSafety::INTERNAL_DIRECTORIES.each do |directory|
      internal = File.join(@output_root, directory, "book.epub")

      assert_raises(DirectDownloadFileService::Error) do
        DirectDownloadFileService.new(
          download: @download,
          book: @book,
          output_root: @output_root,
          destination_path: internal,
          book_path: internal,
          kind: :file
        )
      end
    end
  end

  test "stale persisted legacy staging retains its recovery owner for manual review" do
    legacy_parent = File.join(
      @output_root,
      DirectDownloadFileService::LEGACY_STAGING_DIRECTORY,
      DirectDownloadFileService::DIRECT_DOWNLOADS_DIRECTORY,
      DirectDownloadFileService.database_fingerprint
    )
    legacy_staging = File.join(legacy_parent, "download-#{@download.id}-#{'a' * 32}")
    legacy_partial = File.join(legacy_staging, "partial.epub")
    FileUtils.mkdir_p(legacy_staging)
    File.binwrite(legacy_partial, "untrusted legacy bytes")
    [
      File.join(@output_root, DirectDownloadFileService::LEGACY_STAGING_DIRECTORY),
      File.join(
        @output_root,
        DirectDownloadFileService::LEGACY_STAGING_DIRECTORY,
        DirectDownloadFileService::DIRECT_DOWNLOADS_DIRECTORY
      ),
      legacy_parent,
      legacy_staging
    ].each { |path| File.chmod(0o700, path) }
    staging_stat = File.stat(legacy_staging)
    parent_stat = File.stat(legacy_parent)
    root_stat = File.stat(@output_root)
    token = SecureRandom.hex(32)
    @book.update!(
      acquisition_reservation_token: token,
      acquisition_reservation_owner_type: "Download",
      acquisition_reservation_owner_id: @download.id
    )
    @download.update_columns(
      status: Download.statuses[:failed],
      direct_reservation_token: token,
      direct_staging_path: legacy_staging,
      direct_staging_device: staging_stat.dev,
      direct_staging_inode: staging_stat.ino,
      direct_staging_parent_device: parent_stat.dev,
      direct_staging_parent_inode: parent_stat.ino,
      direct_output_root: @output_root,
      direct_output_root_device: root_stat.dev,
      direct_output_root_inode: root_stat.ino,
      updated_at: 1.hour.ago
    )
    legacy_identity = [ staging_stat.dev, staging_stat.ino ]
    result = DirectDownloadFileService.reconcile!(@download)

    assert_not result
    assert_equal legacy_staging, @download.reload.direct_staging_path
    assert_equal token, @download.direct_reservation_token
    assert @book.reload.acquisition_reserved?
    assert_match(
      /contains retained entries/,
      DirectDownloadFileService.legacy_staging_diagnostic(root: @output_root)
    )
    assert_equal legacy_identity, [ File.stat(legacy_staging).dev, File.stat(legacy_staging).ino ]
    assert_equal 0o700, File.stat(legacy_staging).mode & 0o7777
    assert_equal "untrusted legacy bytes", File.binread(legacy_partial)
  end

  test "an interrupted publication retains ownership until recovery safely removes staging" do
    staging = @service.create_staging!

    Tempfile.create([ "book-", ".epub" ], staging) do |source|
      source.write("PK\x03\x04complete ebook")
      source.flush

      FileCopyService.stub(:cp_io_noreplace, ->(*) { raise IOError, "interrupted publication" }) do
        assert_raises(IOError) { @service.publish_file_and_finalize!(source) }
      end
    end

    assert @book.reload.acquisition_reserved?
    assert_nil @book.file_path
    assert_not File.exist?(@destination)
    assert_not @service.cleanup_after_run!
    @download.update_columns(status: Download.statuses[:failed], updated_at: 1.hour.ago)
    assert_not DirectDownloadFileService.reconcile!(@download)
    assert_not @book.reload.acquisition_reserved?
    assert_nil @download.reload.direct_staging_path
  end

  test "recovery releases a failed reservation with no publication state" do
    token = SecureRandom.hex(32)
    @book.update!(
      acquisition_reservation_token: token,
      acquisition_reservation_owner_type: "Download",
      acquisition_reservation_owner_id: @download.id
    )
    @download.update!(
      status: :failed,
      direct_reservation_token: token
    )

    assert_not DirectDownloadFileService.reconcile!(@download)

    assert_not @book.reload.acquisition_reserved?
    assert_nil @download.reload.direct_reservation_token
  end

  test "recovery retains a failed reservation with ambiguous publication state" do
    token = SecureRandom.hex(32)
    @book.update!(
      acquisition_reservation_token: token,
      acquisition_reservation_owner_type: "Download",
      acquisition_reservation_owner_id: @download.id
    )
    @download.update!(
      status: :failed,
      direct_reservation_token: token,
      direct_destination_path: @destination
    )

    assert_not DirectDownloadFileService.reconcile!(@download)

    assert @book.reload.acquisition_reserved?
    assert_equal token, @download.reload.direct_reservation_token
    assert_equal @destination, @download.direct_destination_path
  end

  test "reservation recovery releases an ownerless failed-download reservation" do
    token = SecureRandom.hex(32)
    missing_download_id = Download.maximum(:id).to_i + 10_000
    @book.update!(
      acquisition_reservation_token: token,
      acquisition_reservation_owner_type: "Download",
      acquisition_reservation_owner_id: missing_download_id
    )

    assert DirectDownloadFileService.reconcile_reservation!(@book)

    assert_not @book.reload.acquisition_reserved?
    assert_nil @book.acquisition_reservation_owner_type
    assert_nil @book.acquisition_reservation_owner_id
  end

  test "orphan recovery preserves reservations attached to acquired books" do
    token = SecureRandom.hex(32)
    @book.update!(
      file_path: File.dirname(@destination),
      acquisition_reservation_token: token,
      acquisition_reservation_owner_type: "Download",
      acquisition_reservation_owner_id: Download.maximum(:id).to_i + 10_000
    )

    assert_equal 0, DirectDownloadFileService.reconcile_orphaned_reservations!

    assert_equal token, @book.reload.acquisition_reservation_token
  end

  test "a conflicting file is preserved and does not strand a reservation" do
    staging = @service.create_staging!
    FileUtils.mkdir_p(File.dirname(@destination))
    File.binwrite(@destination, "winner bytes")

    Tempfile.create([ "book-", ".epub" ], staging) do |source|
      source.write("PK\x03\x04replacement")
      source.flush

      assert_raises DirectDownloadFileService::ConflictError do
        @service.publish_file_and_finalize!(source)
      end
    end

    assert_equal "winner bytes", File.binread(@destination)
    assert_not @book.reload.acquisition_reserved?
    assert_nil @book.file_path
    assert @service.cleanup_after_run!
  end

  test "file publication under a replaced output root never completes the Book" do
    staging = @service.create_staging!
    displaced_root = "#{@output_root}-original"
    original_copy = FileCopyService.method(:cp_io_noreplace)
    swap_then_copy = lambda do |source, destination, root:, heartbeat: nil|
      File.rename(@output_root, displaced_root)
      FileUtils.mkdir_p(File.dirname(destination))
      original_copy.call(source, destination, root: root, heartbeat: heartbeat)
    end

    Tempfile.create([ "book-", ".epub" ], staging) do |source|
      source.write("PK\x03\x04replacement-root")
      source.flush

      FileCopyService.stub(:cp_io_noreplace, swap_then_copy) do
        assert_raises(DirectDownloadFileService::Error) do
          @service.publish_file_and_finalize!(source)
        end
      end
    end

    assert_nil @book.reload.file_path
    assert @book.acquisition_reserved?
    assert @download.reload.downloading?
    assert @download.direct_staging_path.present?
    assert File.exist?(@destination)
    assert_not @service.cleanup_after_run!
  ensure
    if displaced_root && File.directory?(displaced_root)
      FileUtils.rm_rf(@output_root)
      File.rename(displaced_root, @output_root)
    end
  end

  test "publishes a complete directory at one atomic no-replace boundary" do
    service = directory_service
    staging = service.create_staging!
    source = File.join(staging, "extracted")
    FileUtils.mkdir_p(File.join(source, "disc"))
    File.binwrite(File.join(source, "chapter_01.mp3"), "one")
    File.binwrite(File.join(source, "disc", "chapter_02.mp3"), "two")

    assert service.publish_directory_and_finalize!(source)

    assert_not File.exist?(source)
    assert_equal "one", File.binread(File.join(directory_destination, "chapter_01.mp3"))
    assert_equal "two", File.binread(File.join(directory_destination, "disc", "chapter_02.mp3"))
    assert_equal 0o640, File.stat(File.join(directory_destination, "chapter_01.mp3")).mode & 0o777
    assert_equal 0o750, File.stat(File.join(directory_destination, "disc")).mode & 0o777
    assert_equal directory_destination, @book.reload.file_path
    assert service.cleanup_after_run!
  end

  test "directory publication forwards the configured non-atomic NFS opt-in" do
    SettingsService.set(:allow_nonatomic_nfs_directory_publication, true)
    service = directory_service
    staging = service.create_staging!
    source = File.join(staging, "extracted")
    FileUtils.mkdir_p(source)
    File.binwrite(File.join(source, "chapter.mp3"), "chapter")
    original_publish = FileCopyService.method(:mv_directory_noreplace)
    observed_opt_in = nil

    FileCopyService.stub(:mv_directory_noreplace, lambda { |source_path, destination, **options|
      observed_opt_in = options[:allow_nonatomic]
      original_publish.call(source_path, destination, **options)
    }) do
      assert service.publish_directory_and_finalize!(source)
    end

    assert_equal true, observed_opt_in
    assert_equal "chapter", File.binread(File.join(directory_destination, "chapter.mp3"))
  end

  test "a late directory conflict leaves no newly merged entries" do
    service = directory_service
    staging = service.create_staging!
    source = File.join(staging, "extracted")
    FileUtils.mkdir_p(source)
    File.binwrite(File.join(source, "chapter_01.mp3"), "replacement")
    File.binwrite(File.join(source, "chapter_02.mp3"), "new")
    FileUtils.mkdir_p(directory_destination)
    File.binwrite(File.join(directory_destination, "chapter_01.mp3"), "winner")

    assert_raises DirectDownloadFileService::ConflictError do
      service.publish_directory_and_finalize!(source)
    end

    assert_equal [ "chapter_01.mp3" ], Dir.children(directory_destination)
    assert_equal "winner", File.binread(File.join(directory_destination, "chapter_01.mp3"))
    assert File.exist?(File.join(source, "chapter_02.mp3"))
    assert_not @book.reload.acquisition_reserved?
    assert service.cleanup_after_run!
  end

  test "directory publication under a replaced output root never completes the Book" do
    service = directory_service
    staging = service.create_staging!
    source = File.join(staging, "extracted")
    FileUtils.mkdir_p(source)
    File.binwrite(File.join(source, "chapter.mp3"), "complete")
    displaced_root = "#{@output_root}-original"

    unsafe_publish = lambda do |source_path, destination, **_options|
      source_relative = Pathname(source_path).relative_path_from(Pathname(@output_root).expand_path)
      File.rename(@output_root, displaced_root)
      FileUtils.mkdir_p(File.dirname(destination))
      displaced_source = File.join(displaced_root, source_relative)
      File.rename(displaced_source, destination)
      destination
    end

    FileCopyService.stub(:mv_directory_noreplace, unsafe_publish) do
      assert_raises(DirectDownloadFileService::Error) do
        service.publish_directory_and_finalize!(source)
      end
    end

    assert_nil @book.reload.file_path
    assert @book.acquisition_reserved?
    assert @download.reload.downloading?
    assert @download.direct_staging_path.present?
    assert_equal "complete", File.binread(File.join(directory_destination, "chapter.mp3"))
    assert_not service.cleanup_after_run!
  ensure
    if displaced_root && File.directory?(displaced_root)
      FileUtils.rm_rf(@output_root)
      File.rename(displaced_root, @output_root)
    end
  end

  test "directory publication rejects symbolic links and FIFOs before reserving the Book" do
    skip "mkfifo is unavailable" unless File.respond_to?(:mkfifo)

    [ :symlink, :fifo ].each do |kind|
      service = directory_service
      staging = service.create_staging!
      source = File.join(staging, "extracted")
      FileUtils.mkdir_p(source)
      unsafe = File.join(source, "unsafe")
      if kind == :symlink
        outside = File.join(@output_root, "outside")
        File.binwrite(outside, "outside")
        File.symlink(outside, unsafe)
      else
        File.mkfifo(unsafe, 0o600)
      end

      assert_raises FileCopyService::UnsafePathError do
        service.publish_directory_and_finalize!(source)
      end
      assert_not @book.reload.acquisition_reserved?
      assert_not File.exist?(directory_destination)
      File.unlink(unsafe)
      assert service.cleanup_after_run!
    end
  end

  test "recovery finalizes a complete publication left after a hard exit" do
    staging = @service.create_staging!
    source_path = File.join(staging, "book.epub")
    bytes = "PK\x03\x04hard-exit-complete"
    File.binwrite(source_path, bytes)
    manifest = [ "file", bytes.bytesize, Digest::SHA256.hexdigest(bytes) ]
    @service.send(:persist_manifest!, manifest)
    @service.send(:reserve_book!)
    FileUtils.mkdir_p(File.dirname(@destination))
    FileCopyService.cp_noreplace(source_path, @destination, root: @output_root)
    @download.update_columns(status: Download.statuses[:failed], updated_at: 1.hour.ago)

    assert DirectDownloadFileService.reconcile!(@download)

    assert @download.reload.completed?
    assert @request.reload.completed?
    assert_equal File.dirname(@destination), @book.reload.file_path
    assert_equal bytes, File.binread(@destination)
    assert_nil @download.direct_staging_path
    assert_not File.exist?(staging)
  end

  test "monitor failure leases live staging until its atomic publication can be finalized" do
    staging = @service.create_staging!
    source_path = File.join(staging, "book.epub")
    bytes = "PK\x03\x04paused-worker-complete"
    File.binwrite(source_path, bytes)
    manifest = [ "file", bytes.bytesize, Digest::SHA256.hexdigest(bytes) ]
    @service.send(:persist_manifest!, manifest)
    @service.send(:reserve_book!)
    @download.update_columns(updated_at: DownloadMonitorJob::DIRECT_DOWNLOAD_STALE_TIMEOUT.ago - 1.minute)

    DownloadMonitorJob.new.send(:handle_stale_direct_download, @download.reload)

    assert @download.reload.failed?
    assert @book.reload.acquisition_reserved?
    assert_equal staging, @download.direct_staging_path
    assert File.directory?(staging)

    FileUtils.mkdir_p(File.dirname(@destination))
    FileCopyService.cp_noreplace(source_path, @destination, root: @output_root)

    assert DirectDownloadFileService.reconcile!(@download)
    assert @download.reload.completed?
    assert @request.reload.completed?
    assert_equal File.dirname(@destination), @book.reload.file_path
    assert_not File.exist?(staging)
  end

  test "recovery removes an incomplete hard-exit staging tree and releases its reservation" do
    staging = @service.create_staging!
    source_path = File.join(staging, "book.epub")
    bytes = "PK\x03\x04partial"
    File.binwrite(source_path, bytes)
    @service.send(:persist_manifest!, [ "file", bytes.bytesize, Digest::SHA256.hexdigest(bytes) ])
    @service.send(:reserve_book!)
    @download.update_columns(status: Download.statuses[:failed], updated_at: 1.hour.ago)

    assert_not DirectDownloadFileService.reconcile!(@download)

    assert_not @book.reload.acquisition_reserved?
    assert_nil @book.file_path
    assert_nil @download.reload.direct_staging_path
    assert_not File.exist?(staging)
  end

  test "recovery never deletes a replacement at the persisted staging pathname" do
    staging = @service.create_staging!
    displaced = "#{staging}-original"
    File.rename(staging, displaced)
    FileUtils.mkdir_p(staging)
    File.binwrite(File.join(staging, "replacement"), "preserve me")
    @download.update_columns(status: Download.statuses[:failed], updated_at: 1.hour.ago)

    assert_not DirectDownloadFileService.reconcile!(@download)

    assert_equal "preserve me", File.binread(File.join(staging, "replacement"))
    assert_equal staging, @download.reload.direct_staging_path
    assert File.directory?(displaced)
  end

  test "DrvFS recovery retains a private same-mode staging replacement" do
    displaced = nil
    with_forced_drvfs_mount(@output_root) do
      staging = @service.create_staging!
      displaced = "#{staging}-original"
      File.rename(staging, displaced)
      FileUtils.mkdir_p(staging, mode: 0o700)
      File.chmod(0o700, staging)
      replacement = FileCopyService.create_private_file(
        staging,
        root: @output_root,
        prefix: "replacement-"
      )
      replacement.io.write("preserve replacement")
      replacement.io.close
      @download.update_columns(status: Download.statuses[:failed], updated_at: 1.hour.ago)

      assert_not DirectDownloadFileService.reconcile!(@download)
      assert_equal "preserve replacement", File.binread(replacement.name)
      assert_equal staging, @download.reload.direct_staging_path
    end
  ensure
    FileUtils.rm_rf(displaced) if displaced
  end

  test "recovery retains state when the persisted staging parent was replaced" do
    staging = @service.create_staging!
    @service.send(:reserve_book!)
    parent = File.dirname(staging)
    displaced_parent = "#{parent}-original"
    File.rename(parent, displaced_parent)
    FileUtils.mkdir_p(parent)
    @download.update_columns(status: Download.statuses[:failed], updated_at: 1.hour.ago)

    assert_not DirectDownloadFileService.reconcile!(@download)

    assert_equal staging, @download.reload.direct_staging_path
    assert @book.reload.acquisition_reserved?
    assert File.directory?(File.join(displaced_parent, File.basename(staging)))
  end

  test "recovery clears state after the exact staging tree was already removed" do
    staging = @service.create_staging!
    snapshot = FileCopyService.snapshot_source_root(staging)
    assert FileCopyService.remove_source_tree(snapshot)
    @download.update_columns(status: Download.statuses[:failed], updated_at: 1.hour.ago)

    assert_not DirectDownloadFileService.reconcile!(@download)

    assert_nil @download.reload.direct_staging_path
    assert_not File.exist?(staging)
  end

  test "failed staging persistence never deletes a replacement at the created pathname" do
    displaced = nil
    service = @service
    relation = Object.new
    relation.define_singleton_method(:update_all) do |*_arguments, **_attributes|
      created_path = service.staging_path
      displaced = "#{created_path}-original"
      File.rename(created_path, displaced)
      FileUtils.mkdir_p(created_path)
      File.binwrite(File.join(created_path, "replacement"), "preserve me")
      0
    end

    Download.stub(:where, relation) do
      assert_raises(DirectDownloadFileService::Error) { @service.create_staging! }
    end

    assert_equal "preserve me", File.binread(File.join(@service.staging_path, "replacement"))
    assert File.directory?(displaced)
  end

  test "recovery retains state when the configured output root was replaced" do
    staging = @service.create_staging!
    @service.send(:reserve_book!)
    relative_staging = Pathname(staging).relative_path_from(Pathname(@output_root).expand_path)
    displaced_root = "#{@output_root}-original"
    File.rename(@output_root, displaced_root)
    FileUtils.mkdir_p(@output_root)
    replacement = File.join(Pathname(@output_root).realpath, relative_staging)
    FileUtils.mkdir_p(replacement)
    File.binwrite(File.join(replacement, "replacement"), "preserve me")
    @download.update_columns(status: Download.statuses[:failed], updated_at: 1.hour.ago)

    assert_not DirectDownloadFileService.reconcile!(@download)

    assert_equal "preserve me", File.binread(File.join(replacement, "replacement"))
    assert_equal staging, @download.reload.direct_staging_path
    assert @book.reload.acquisition_reserved?
    assert File.directory?(displaced_root)
  ensure
    FileUtils.rm_rf(displaced_root) if displaced_root
  end

  test "orphan cleanup reclaims only old unreferenced instance staging directories" do
    parent = DirectDownloadFileService.staging_parent(root: @output_root)
    orphan_id = Download.maximum(:id).to_i + 100_000
    orphan = FileCopyService.create_private_directory(
      parent.to_s,
      root: @output_root,
      prefix: "download-#{orphan_id}-"
    ).name
    File.binwrite(File.join(orphan, "large.partial"), "partial")
    old = 2.days.ago.to_time
    File.utime(old, old, File.join(orphan, "large.partial"))
    File.utime(old, old, orphan)
    active = @service.create_staging!
    File.utime(old, old, active)

    assert_equal 1, DirectDownloadFileService.cleanup_orphans!(root: @output_root)

    assert_not File.exist?(orphan)
    assert File.directory?(active)
    @download.update!(status: :failed)
    DirectDownloadFileService.reconcile!(@download)
  end

  test "orphan cleanup reclaims old private v2 staging on DrvFS" do
    with_forced_drvfs_mount(@output_root) do
      parent = DirectDownloadFileService.staging_parent(root: @output_root)
      orphan_id = Download.maximum(:id).to_i + 100_000
      orphan = FileCopyService.create_private_directory(
        parent.to_s,
        root: @output_root,
        prefix: "download-#{orphan_id}-"
      )
      staged = FileCopyService.create_private_file(
        orphan.name,
        root: @output_root,
        prefix: "ebook-",
        suffix: ".epub"
      )
      staged.io.write("PK\x03\x04orphaned DrvFS payload")
      staged.io.close
      nested = FileCopyService.ensure_private_relative_directory(
        orphan.name,
        "nested/deep",
        root: @output_root
      )
      nested_file = FileCopyService.create_private_file(
        nested,
        root: @output_root,
        prefix: "chapter-",
        suffix: ".m4b"
      )
      nested_file.io.write("nested payload")
      nested_file.io.close
      old = 2.days.ago.to_time
      File.utime(old, old, orphan.name)

      assert_equal 1, DirectDownloadFileService.cleanup_orphans!(root: @output_root)
      assert_not File.exist?(orphan.name)
    end
  end

  test "orphan cleanup does not create staging or write to disk when staging directory is absent" do
    real_mkdir = FileCopyService.method(:native_mkdirat)
    real_fchmod = FileCopyService.method(:native_fchmod)
    real_sync = FileCopyService.method(:sync_io)
    mkdir_calls = 0
    fchmod_calls = 0
    sync_calls = 0

    result = FileCopyService.stub(:native_mkdirat, lambda { |*args|
      mkdir_calls += 1
      real_mkdir.call(*args)
    }) do
      FileCopyService.stub(:native_fchmod, lambda { |*args|
        fchmod_calls += 1
        real_fchmod.call(*args)
      }) do
        FileCopyService.stub(:sync_io, lambda { |*args|
          sync_calls += 1
          real_sync.call(*args)
        }) do
          DirectDownloadFileService.cleanup_orphans!(root: @output_root)
        end
      end
    end

    assert_equal 0, result
    assert_equal 0, mkdir_calls
    assert_equal 0, fchmod_calls
    assert_equal 0, sync_calls
    assert_not File.exist?(File.join(@output_root, DirectDownloadFileService::STAGING_DIRECTORY))
  end

  test "orphan cleanup skips fchmod and fsync when staging exists without eligible orphans" do
    DirectDownloadFileService.staging_parent(root: @output_root)
    real_fchmod = FileCopyService.method(:native_fchmod)
    real_sync = FileCopyService.method(:sync_io)

    assert_idle_cleanup = lambda do
      fchmod_calls = 0
      sync_calls = 0
      result = FileCopyService.stub(:native_fchmod, lambda { |*args|
        fchmod_calls += 1
        real_fchmod.call(*args)
      }) do
        FileCopyService.stub(:sync_io, lambda { |*args|
          sync_calls += 1
          real_sync.call(*args)
        }) do
          DirectDownloadFileService.cleanup_orphans!(root: @output_root)
        end
      end
      assert_equal 0, result
      assert_equal 0, fchmod_calls
      assert_equal 0, sync_calls
    end

    assert_idle_cleanup.call

    active = @service.create_staging!
    old = 2.days.ago.to_time
    File.utime(old, old, active)

    assert_idle_cleanup.call
    assert File.directory?(active)
  end

  test "orphan cleanup repairs unsafe modes on idle staging directories without touching healthy runs" do
    parent = DirectDownloadFileService.staging_parent(root: @output_root)
    File.chmod(0o770, parent)
    assert_equal 0, DirectDownloadFileService.cleanup_orphans!(root: @output_root)
    assert_equal 0o700, File.stat(parent).mode & 0o7777

    ancestor = File.join(@output_root, DirectDownloadFileService::STAGING_DIRECTORY)
    File.chmod(0o770, ancestor)
    assert_equal 0, DirectDownloadFileService.cleanup_orphans!(root: @output_root)
    assert_equal 0o700, File.stat(ancestor).mode & 0o7777

    real_fchmod = FileCopyService.method(:native_fchmod)
    real_sync = FileCopyService.method(:sync_io)
    fchmod_calls = 0
    sync_calls = 0
    result = FileCopyService.stub(:native_fchmod, lambda { |*args|
      fchmod_calls += 1
      real_fchmod.call(*args)
    }) do
      FileCopyService.stub(:sync_io, lambda { |*args|
        sync_calls += 1
        real_sync.call(*args)
      }) do
        DirectDownloadFileService.cleanup_orphans!(root: @output_root)
      end
    end
    assert_equal 0, result
    assert_equal 0, fchmod_calls
    assert_equal 0, sync_calls
  end

  test "orphan cleanup repairs an unsafe ancestor even when a descendant is a regular file" do
    ancestor = File.join(@output_root, DirectDownloadFileService::STAGING_DIRECTORY)
    malformed = File.join(ancestor, DirectDownloadFileService::DIRECT_DOWNLOADS_DIRECTORY)
    Dir.mkdir(ancestor)
    File.binwrite(malformed, "not a directory")
    File.chmod(0o770, ancestor)

    assert_equal 0, DirectDownloadFileService.cleanup_orphans!(root: @output_root)
    assert_equal 0o700, File.stat(ancestor).mode & 0o7777
    assert File.file?(malformed)
    assert_equal "not a directory", File.binread(malformed)
  end

  test "orphan cleanup secures parent permissions before removing an old unreferenced orphan" do
    parent = DirectDownloadFileService.staging_parent(root: @output_root)
    orphan_id = Download.maximum(:id).to_i + 100_000
    orphan = FileCopyService.create_private_directory(
      parent.to_s,
      root: @output_root,
      prefix: "download-#{orphan_id}-"
    ).name
    old = 2.days.ago.to_time
    File.utime(old, old, orphan)
    File.chmod(0o755, parent)

    assert_equal 1, DirectDownloadFileService.cleanup_orphans!(root: @output_root)

    assert_not File.exist?(orphan)
    assert_equal 0o700, File.stat(parent).mode & 0o7777
  end

  test "orphan cleanup repairs non-traversable staging ancestor permissions and removes old orphans" do
    skip "root ignores 0400 directory traversal restrictions" if Process.euid.zero?

    parent = DirectDownloadFileService.staging_parent(root: @output_root)
    orphan_id = Download.maximum(:id).to_i + 100_000
    orphan = FileCopyService.create_private_directory(
      parent.to_s,
      root: @output_root,
      prefix: "download-#{orphan_id}-"
    ).name
    old = 2.days.ago.to_time
    File.utime(old, old, orphan)
    ancestor = File.join(@output_root, DirectDownloadFileService::STAGING_DIRECTORY)
    File.chmod(0o400, ancestor)

    begin
      assert_equal 1, DirectDownloadFileService.cleanup_orphans!(root: @output_root)
      assert_not File.exist?(orphan)
      assert_equal 0o700, File.stat(ancestor).mode & 0o7777
    ensure
      File.chmod(0o700, ancestor) if File.exist?(ancestor)
    end
  end

  test "orphan cleanup rechecks candidate age after securing the staging parent" do
    parent = DirectDownloadFileService.staging_parent(root: @output_root)
    orphan_id = Download.maximum(:id).to_i + 100_000
    orphan = FileCopyService.create_private_directory(
      parent.to_s,
      root: @output_root,
      prefix: "download-#{orphan_id}-"
    ).name
    old = 2.days.ago.to_time
    File.utime(old, old, orphan)
    original_secure_staging_parent = DirectDownloadFileService.method(:secure_staging_parent)
    refresh_staging_parent = lambda do |root:, create:|
      secured = original_secure_staging_parent.call(root: root, create: create)
      now = Time.current.to_time
      File.utime(now, now, orphan)
      secured
    end

    result = DirectDownloadFileService.stub(:secure_staging_parent, refresh_staging_parent) do
      DirectDownloadFileService.cleanup_orphans!(root: @output_root)
    end

    assert_equal 0, result
    assert File.directory?(orphan)
  end

  test "orphan cleanup repairs a non-traversable ancestor without creating missing staging subdirectories" do
    skip "root ignores 0400 directory traversal restrictions" if Process.euid.zero?

    ancestor = File.join(@output_root, DirectDownloadFileService::STAGING_DIRECTORY)
    Dir.mkdir(ancestor)
    File.chmod(0o400, ancestor)

    begin
      assert_equal 0, DirectDownloadFileService.cleanup_orphans!(root: @output_root)
      assert_equal 0o700, File.stat(ancestor).mode & 0o7777
      assert_not File.exist?(File.join(ancestor, DirectDownloadFileService::DIRECT_DOWNLOADS_DIRECTORY))
    ensure
      File.chmod(0o700, ancestor) if File.exist?(ancestor)
    end
  end

  test "orphan cleanup returns zero when staging directory is a symlink" do
    target = File.join(@output_root, "staging-target")
    Dir.mkdir(target)
    File.symlink(target, File.join(@output_root, DirectDownloadFileService::STAGING_DIRECTORY))

    assert_equal 0, DirectDownloadFileService.cleanup_orphans!(root: @output_root)
  end

  test "DrvFS orphan cleanup retains lookalikes symlinks and special entries" do
    skip "mkfifo is unavailable" unless File.respond_to?(:mkfifo)

    with_forced_drvfs_mount(@output_root) do
      parent = DirectDownloadFileService.staging_parent(root: @output_root)
      next_id = Download.maximum(:id).to_i + 100_000
      outside = File.join(@output_root, "outside-payload")
      File.binwrite(outside, "outside bytes")

      symlink_tree = FileCopyService.create_private_directory(
        parent.to_s,
        root: @output_root,
        prefix: "download-#{next_id}-"
      ).name
      File.symlink(outside, File.join(symlink_tree, "linked.epub"))

      special_tree = FileCopyService.create_private_directory(
        parent.to_s,
        root: @output_root,
        prefix: "download-#{next_id + 1}-"
      ).name
      File.mkfifo(File.join(special_tree, "partial.pipe"), 0o600)

      lookalike = File.join(parent, "download-orphan-#{'a' * 32}")
      Dir.mkdir(lookalike, 0o700)
      old = 2.days.ago.to_time
      [ symlink_tree, special_tree, lookalike ].each { |path| File.utime(old, old, path) }

      assert_equal 0, DirectDownloadFileService.cleanup_orphans!(root: @output_root)
      assert File.symlink?(File.join(symlink_tree, "linked.epub"))
      assert File.pipe?(File.join(special_tree, "partial.pipe"))
      assert File.directory?(lookalike)
      assert_equal "outside bytes", File.binread(outside)
    end
  end

  test "a retried direct replacement reuses the isolated directory" do
    SettingsService.set(:audiobook_output_path, @output_root)
    old_dir = File.join(@output_root, "Ada", "Title")
    isolated = File.join(@output_root, "Ada", "Title (2)")
    third = File.join(@output_root, "Ada", "Title (3)")
    FileUtils.mkdir_p(old_dir)
    File.binwrite(File.join(old_dir, "old.mp3"), "old audio")
    @book.update!(title: "Title", author: "Ada", book_type: :audiobook, file_path: old_dir)
    @download.update!(replace_library_file: true)
    attempts = 0
    real_move = FileCopyService.method(:mv_directory_noreplace)

    FileCopyService.stub(:mv_directory_noreplace, lambda { |source, destination, **kwargs|
      attempts += 1
      if attempts == 1
        state = @download.reload.library_replacement_state.to_s
        assert_includes state, old_dir
        assert_includes state, "Title (2)"
        FileUtils.mkdir_p(destination)
        File.binwrite(File.join(destination, "partial.mp3"), "partial")
        raise Interrupt
      end

      FileUtils.rm_rf(destination)
      real_move.call(source, destination, **kwargs)
    }) do
      service = direct_replacement_service(old_dir)
      staging = service.create_staging!
      source = stage_replacement_source(staging)

      assert_raises(Interrupt) { service.publish_directory_and_finalize!(source) }
      assert_equal old_dir, @book.reload.file_path
      assert File.directory?(isolated)
      assert_not File.exist?(third)
      assert_includes @download.reload.library_replacement_state.to_s, old_dir

      DirectDownloadFileService.send(:release_reservation!, @download.reload)
      @book.update!(
        acquisition_reservation_token: nil,
        acquisition_reservation_owner_type: nil,
        acquisition_reservation_owner_id: nil
      )
      retry_service = direct_replacement_service(old_dir)
      retry_staging = retry_service.create_staging!
      assert retry_service.publish_directory_and_finalize!(stage_replacement_source(retry_staging))
    end

    assert_equal isolated, @book.reload.file_path
    assert_equal "new audio", File.binread(File.join(isolated, "track.mp3"))
    assert_not File.exist?(old_dir)
    assert_not File.exist?(third)
    assert_nil @download.reload.library_replacement_state
  end

  test "direct replacement cleanup survives a crash after the new file is attached" do
    SettingsService.set(:audiobook_output_path, @output_root)
    old_dir = File.join(@output_root, "Ada", "Title")
    isolated = File.join(@output_root, "Ada", "Title (2)")
    FileUtils.mkdir_p(old_dir)
    File.binwrite(File.join(old_dir, "old.mp3"), "old audio")
    @book.update!(title: "Title", author: "Ada", book_type: :audiobook, file_path: old_dir)
    @download.update!(replace_library_file: true)
    service = direct_replacement_service(old_dir)
    staging = service.create_staging!
    source = stage_replacement_source(staging)

    SafeLibraryDeletionService.stub(:delete_previous_library_file!, ->(*) {
      RemoteResult::Failed.new(Errno::EIO.new("previous library file"))
    }) do
      assert service.publish_directory_and_finalize!(source)
    end

    assert service.cleanup_after_run!
    assert_equal isolated, @book.reload.file_path
    assert_equal "old audio", File.binread(File.join(old_dir, "old.mp3"))
    assert_includes @download.reload.library_replacement_state.to_s, old_dir

    DirectDownloadRecoveryJob.perform_now

    assert_not File.exist?(old_dir)
    assert_nil @download.reload.library_replacement_state
    assert_equal "new audio", File.binread(File.join(isolated, "track.mp3"))
  end

  test "replacement failure keeps every recovery record when the output root was substituted" do
    original = File.join(@output_root, "original.epub")
    destination = File.join(@output_root, "replacement.epub")
    displaced = "#{@output_root}-displaced"
    File.binwrite(original, "old library bytes")
    @book.update!(file_path: original)
    @download.update!(replace_library_file: true)
    SettingsService.set(:ebook_output_path, @output_root)
    service = replacement_file_service(destination)
    staging = service.create_staging!
    swap_then_fail = lambda do |_source, target, **_options|
      File.rename(@output_root, displaced)
      FileUtils.mkdir_p(File.dirname(target))
      File.binwrite(target, "unrelated bytes on the substitute")
      raise IOError, "output root was replaced during publication"
    end

    Tempfile.create([ "ebook-", ".epub" ], staging) do |source|
      write_staged_file(source, "PK\x03\x04new ebook")
      FileCopyService.stub(:cp_io_noreplace, swap_then_fail) do
        assert_raises(IOError) { service.publish_file_and_finalize!(source) }
      end
    end

    assert_equal "unrelated bytes on the substitute", File.binread(destination)
    @download.reload
    assert @download.direct_staging_path.present?
    assert @download.direct_reservation_token.present?
    assert_equal @download.direct_reservation_token, @book.reload.acquisition_reservation_token
    assert_includes @download.library_replacement_state.to_s, original
    assert_equal "old library bytes", File.binread(File.join(displaced, "original.epub"))
  ensure
    FileUtils.rm_rf(displaced)
  end

  test "a failed direct replacement keeps a file another writer published first" do
    original = File.join(@output_root, "original.epub")
    destination = File.join(@output_root, "replacement.epub")
    File.binwrite(original, "old library bytes")
    @book.update!(file_path: original)
    @download.update!(replace_library_file: true)
    SettingsService.set(:ebook_output_path, @output_root)
    service = replacement_file_service(destination)
    staging = service.create_staging!
    foreign_then_fail = lambda do |_source, target, **_options|
      File.binwrite(target, "unrelated bytes")
      raise IOError, "storage failed before publication"
    end

    Tempfile.create([ "ebook-", ".epub" ], staging) do |source|
      write_staged_file(source, "PK\x03\x04new ebook")
      FileCopyService.stub(:cp_io_noreplace, foreign_then_fail) do
        assert_raises(IOError) { service.publish_file_and_finalize!(source) }
      end
    end

    assert_equal "unrelated bytes", File.binread(destination)
    assert_equal original, @book.reload.file_path
  end

  test "a failed direct replacement removes the file it proved it published" do
    original = File.join(@output_root, "original.epub")
    destination = File.join(@output_root, "replacement.epub")
    File.binwrite(original, "old library bytes")
    @book.update!(file_path: original)
    @download.update!(replace_library_file: true)
    SettingsService.set(:ebook_output_path, @output_root)
    service = replacement_file_service(destination)
    staging = service.create_staging!
    real_copy = FileCopyService.method(:cp_io_noreplace)
    publish_then_fail = lambda do |source, target, **options|
      real_copy.call(source, target, **options)
      raise IOError, "sync failed after publication"
    end

    Tempfile.create([ "ebook-", ".epub" ], staging) do |source|
      write_staged_file(source, "PK\x03\x04new ebook")
      FileCopyService.stub(:cp_io_noreplace, publish_then_fail) do
        DirectDownloadFileService.stub(:publication_complete?, false) do
          assert_raises(IOError) { service.publish_file_and_finalize!(source) }
        end
      end
    end

    assert_not File.exist?(destination)
    assert_equal "old library bytes", File.binread(original)
    assert_includes @download.reload.library_replacement_state.to_s, original
  end

  test "cancelling a stopped direct directory replacement removes proven files and keeps additions" do
    SettingsService.set(:audiobook_output_path, @output_root)
    old_dir = File.join(@output_root, "Ada", "Title")
    isolated = File.join(@output_root, "Ada", "Title (2)")
    FileUtils.mkdir_p(old_dir)
    File.binwrite(File.join(old_dir, "old.mp3"), "old audio")
    @book.update!(title: "Title", author: "Ada", book_type: :audiobook, file_path: old_dir)
    @download.update!(replace_library_file: true)
    service = direct_replacement_service(old_dir)
    staging = service.create_staging!
    source = stage_replacement_source(staging)
    FileUtils.mkdir_p(File.join(source, "disc"))
    File.binwrite(File.join(source, "disc", "nested.mp3"), "nested audio")
    real_move = FileCopyService.method(:mv_directory_noreplace)

    FileCopyService.stub(:mv_directory_noreplace, lambda { |directory, destination, **options|
      real_move.call(directory, destination, **options)
      raise Interrupt
    }) do
      assert_raises(Interrupt) { service.publish_directory_and_finalize!(source) }
    end

    assert_equal "new audio", File.binread(File.join(isolated, "track.mp3"))
    File.binwrite(File.join(isolated, "added-later.mp3"), "added later")

    assert_equal true, LibraryReplacement.prepare_cancellation!(@download.reload)

    assert_equal [ "added-later.mp3" ], Dir.children(isolated)
    assert_equal "added later", File.binread(File.join(isolated, "added-later.mp3"))
    assert_equal "old audio", File.binread(File.join(old_dir, "old.mp3"))
    assert_nil @download.reload.library_replacement_state
  end

  test "a failed attempt leaves a replacement another worker already attached" do
    original = File.join(@output_root, "original.epub")
    destination = File.join(@output_root, "replacement.epub")
    File.binwrite(original, "old library bytes")
    @book.update!(file_path: original)
    @download.update!(replace_library_file: true)
    SettingsService.set(:ebook_output_path, @output_root)
    service = replacement_file_service(destination)
    staging = service.create_staging!
    real_copy = FileCopyService.method(:cp_io_noreplace)
    publish_then_fail = lambda do |source, target, **options|
      real_copy.call(source, target, **options)
      Book.where(id: @book.id).update_all(file_path: target)
      raise IOError, "sync failed after publication"
    end

    Tempfile.create([ "ebook-", ".epub" ], staging) do |source|
      write_staged_file(source, "PK\x03\x04new ebook")
      FileCopyService.stub(:cp_io_noreplace, publish_then_fail) do
        DirectDownloadFileService.stub(:publication_complete?, false) do
          assert_raises(IOError) { service.publish_file_and_finalize!(source) }
        end
      end
    end

    assert_equal "PK\x03\x04new ebook", File.binread(destination)
    assert_equal "old library bytes", File.binread(original)
  end

  test "cancelling a stopped direct file replacement removes the proven file" do
    original = File.join(@output_root, "original.epub")
    destination = File.join(@output_root, "replacement.epub")
    File.binwrite(original, "old library bytes")
    @book.update!(file_path: original)
    @download.update!(replace_library_file: true)
    SettingsService.set(:ebook_output_path, @output_root)
    service = replacement_file_service(destination)
    staging = service.create_staging!
    real_copy = FileCopyService.method(:cp_io_noreplace)

    Tempfile.create([ "ebook-", ".epub" ], staging) do |source|
      write_staged_file(source, "PK\x03\x04new ebook")
      FileCopyService.stub(:cp_io_noreplace, lambda { |io, target, **options|
        real_copy.call(io, target, **options)
        raise Interrupt
      }) do
        assert_raises(Interrupt) { service.publish_file_and_finalize!(source) }
      end
    end

    assert File.exist?(destination)
    assert_equal true, LibraryReplacement.prepare_cancellation!(@download.reload)
    assert_not File.exist?(destination)
    assert_equal "old library bytes", File.binread(original)
  end

  test "a direct replacement that fails after a complete publication still finishes" do
    original = File.join(@output_root, "original.epub")
    destination = File.join(@output_root, "replacement.epub")
    File.binwrite(original, "old library bytes")
    @book.update!(file_path: original)
    @download.update!(replace_library_file: true)
    SettingsService.set(:ebook_output_path, @output_root)
    service = replacement_file_service(destination)
    staging = service.create_staging!
    real_copy = FileCopyService.method(:cp_io_noreplace)

    Tempfile.create([ "ebook-", ".epub" ], staging) do |source|
      write_staged_file(source, "PK\x03\x04new ebook")
      FileCopyService.stub(:cp_io_noreplace, lambda { |io, target, **options|
        real_copy.call(io, target, **options)
        raise IOError, "sync failed after publication"
      }) do
        assert service.publish_file_and_finalize!(source)
      end
    end

    assert_equal destination, @book.reload.file_path
    assert_not File.exist?(original)
    assert_nil @download.reload.library_replacement_state
  end

  test "applies configured library import modes after a direct file import" do
    SettingsService.set(:library_import_file_mode, "0664")
    SettingsService.set(:library_import_folder_mode, "0775")
    root_mode = File.stat(@output_root).mode & 0o777

    publish_direct_ebook!("PK\x03\x04permissioned ebook")

    assert_equal 0o664, File.stat(@destination).mode & 0o777
    assert_equal 0o775, File.stat(File.dirname(@destination)).mode & 0o777
    assert_equal 0o775, File.stat(File.dirname(File.dirname(@destination))).mode & 0o777
    assert_equal root_mode, File.stat(@output_root).mode & 0o777
    assert @request.reload.completed?
  end

  test "directory imports apply folder and file modes and skip shared inodes" do
    SettingsService.set(:library_import_file_mode, "0664")
    SettingsService.set(:library_import_folder_mode, "0775")
    service = directory_service
    staging = service.create_staging!
    source = File.join(staging, "extracted")
    FileUtils.mkdir_p(File.join(source, "disc"))
    File.binwrite(File.join(source, "chapter_01.mp3"), "one")
    File.binwrite(File.join(source, "disc", "chapter_02.mp3"), "two")
    File.link(File.join(source, "chapter_01.mp3"), File.join(source, "chapter_01-link.mp3"))
    root_mode = File.stat(@output_root).mode & 0o777

    assert service.publish_directory_and_finalize!(source)

    linked = File.join(directory_destination, "chapter_01.mp3")
    link_name = File.join(directory_destination, "chapter_01-link.mp3")
    copied = File.join(directory_destination, "disc", "chapter_02.mp3")
    assert_equal [ File.stat(linked).dev, File.stat(linked).ino ],
      [ File.stat(link_name).dev, File.stat(link_name).ino ]
    assert_equal 0o640, File.stat(linked).mode & 0o777
    assert_equal 0o664, File.stat(copied).mode & 0o777
    assert_equal 0o775, File.stat(File.join(directory_destination, "disc")).mode & 0o777
    assert_equal 0o775, File.stat(directory_destination).mode & 0o777
    assert_equal 0o775, File.stat(File.dirname(directory_destination)).mode & 0o777
    assert_equal root_mode, File.stat(@output_root).mode & 0o777
    assert @request.reload.completed?
  end

  test "an identical existing hardlink is not chmodded" do
    SettingsService.set(:library_import_file_mode, "0664")
    SettingsService.set(:library_import_folder_mode, "0775")
    retained = File.join(@output_root, "retained-torrent.epub")
    File.binwrite(retained, "PK\x03\x04same bytes")
    File.chmod(0o604, retained)
    FileUtils.mkdir_p(File.dirname(@destination))
    File.link(retained, @destination)

    publish_direct_ebook!("PK\x03\x04same bytes")

    assert_equal [ File.stat(retained).dev, File.stat(retained).ino ],
      [ File.stat(@destination).dev, File.stat(@destination).ino ]
    assert_operator File.stat(@destination).nlink, :>, 1
    assert_equal 0o604, File.stat(retained).mode & 0o777
    assert_equal 0o604, File.stat(@destination).mode & 0o777
    assert @request.reload.completed?
  end

  test "an identical existing private file still receives the configured mode" do
    SettingsService.set(:library_import_file_mode, "0664")
    FileUtils.mkdir_p(File.dirname(@destination))
    File.binwrite(@destination, "PK\x03\x04private bytes")
    File.chmod(0o640, @destination)

    publish_direct_ebook!("PK\x03\x04private bytes")

    assert_equal 1, File.stat(@destination).nlink
    assert_equal 0o664, File.stat(@destination).mode & 0o777
    assert @request.reload.completed?
  end

  test "a direct import chmod failure does not fail publication" do
    SettingsService.set(:library_import_file_mode, "0664")
    SettingsService.set(:library_import_folder_mode, "0775")
    real_fchmod = FileCopyService.method(:native_fchmod)
    denying_fchmod = lambda do |descriptor, mode|
      raise Errno::EPERM, "smb" if [ 0o664, 0o775 ].include?(mode)

      real_fchmod.call(descriptor, mode)
    end

    FileCopyService.stub(:native_fchmod, denying_fchmod) do
      publish_direct_ebook!("PK\x03\x04chmod denied")
    end

    assert @request.reload.completed?
    assert_equal 0o640, File.stat(@destination).mode & 0o777
  end

  test "an unreadable stored file mode cannot break direct publication" do
    SettingsService.set(:library_import_file_mode, "0664")
    Setting.find_by!(key: "library_import_file_mode").update!(value: "0220")

    publish_direct_ebook!("PK\x03\x04permissioned ebook")

    assert @request.reload.completed?
    assert_equal "", SettingsService.get(:library_import_file_mode)
  end

  private

  def replacement_file_service(destination)
    DirectDownloadFileService.new(
      download: @download,
      book: @book,
      output_root: @output_root,
      destination_path: destination,
      book_path: destination,
      kind: :file
    )
  end

  def write_staged_file(file, contents)
    file.binmode
    file.write(contents)
    file.flush
    file.fsync
    file.rewind
  end

  def direct_replacement_service(library_path)
    DirectDownloadFileService.new(
      download: @download,
      book: @book,
      output_root: @output_root,
      destination_path: library_path,
      book_path: library_path,
      kind: :directory
    )
  end

  def stage_replacement_source(staging)
    source = File.join(staging, "extracted")
    FileUtils.mkdir_p(source)
    File.binwrite(File.join(source, "track.mp3"), "new audio")
    source
  end

  def build_service
    DirectDownloadFileService.new(
      download: @download,
      book: @book,
      output_root: @output_root,
      destination_path: @destination,
      book_path: File.dirname(@destination),
      kind: :file
    )
  end

  def directory_destination
    File.join(@output_root, "Safety Author", "Direct Recovery Audio")
  end

  def directory_service
    @directory_service ||= DirectDownloadFileService.new(
      download: @download,
      book: @book,
      output_root: @output_root,
      destination_path: directory_destination,
      book_path: directory_destination,
      kind: :directory
    )
  end

  def publish_direct_ebook!(contents)
    staging = @service.create_staging!
    staged = FileCopyService.create_private_file(
      staging,
      root: @output_root,
      prefix: "ebook-",
      suffix: ".epub"
    )
    begin
      staged.io.write(contents)
      staged.io.flush
      staged.io.fsync
      assert @service.publish_file_and_finalize!(staged.io)
    ensure
      staged.io.close unless staged.io.closed?
    end
    assert File.directory?(staging)
    staging
  end

  def with_rejected_private_staging_quarantine_renames
    real_rename = FileCopyService.method(:native_rename_noreplace)
    FileCopyService.stub(:native_rename_noreplace, lambda { |source_fd, source_name, destination_fd, destination_name|
      if destination_name.to_s.start_with?(".shelfarr-remove")
        raise Errno::EINVAL, "renameat2"
      end

      real_rename.call(source_fd, source_name, destination_fd, destination_name)
    }) { yield }
  end

  def with_forced_drvfs_mount(root)
    stat = File.stat(root)
    device = "#{stat.dev_major}:#{stat.dev_minor}"
    mountpoint = root.gsub(" ", "\\040")
    mountinfo =
      "500 1 #{device} / #{mountpoint} rw,noatime - 9p C:\\\\ " \
      "rw,aname=drvfs;path=C:\\\\;uid=#{Process.euid};gid=#{Process.egid};metadata\n".b
    real_binread = File.method(:binread)
    reader = lambda do |path, *arguments|
      path.to_s == "/proc/self/mountinfo" ? mountinfo : real_binread.call(path, *arguments)
    end

    FileCopyService.stub(:drvfs_mount?, true) do
      File.stub(:binread, reader) { yield }
    end
  end
end
