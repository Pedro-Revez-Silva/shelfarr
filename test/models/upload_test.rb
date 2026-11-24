# frozen_string_literal: true

require "test_helper"

class UploadTest < ActiveSupport::TestCase
  test "audiobook extensions are the planner list plus zip and rar" do
    planner = AudiobookBundleImportPlanner::KNOWN_AUDIO_EXTENSIONS

    assert_includes planner, "m4b"
    assert_equal planner + %w[zip rar], Upload::AUDIOBOOK_EXTENSIONS
    assert_includes Upload::AUDIOBOOK_EXTENSIONS, "m4b"
    assert Upload.new(original_filename: "book.flac").audiobook_file?
    assert Upload.new(original_filename: "book.zip").archive_file?
    assert_not Upload.new(original_filename: "book.epub").audiobook_file?
  end

  test "manual matching creates the inferred format with only corrected metadata" do
    %w[m4b epub cbz].zip(%w[audiobook ebook comicbook]).each do |extension, book_type|
      upload = Upload.create!(user: users(:two), original_filename: "unrecognized.#{extension}", status: :failed)

      assert_difference "Book.count", 1 do
        upload.match_and_retry!(title: "  Corrected title  ", author: "  Corrected author  ")
      end

      assert upload.reload.pending?
      assert upload.manual_match?
      assert upload.manual_match_created_book?
      assert_equal book_type, upload.book_type
      assert_equal book_type, upload.book.book_type
      assert_equal "Corrected title", upload.book.title
      assert_equal "Corrected author", upload.book.author
      assert_equal extension == "cbz" ? "graphic" : "book", upload.book.content_kind
    end
  end

  test "stale duplicate manual match cannot create a second book or replace the choice" do
    upload = Upload.create!(user: users(:two), original_filename: "unrecognized.epub", status: :failed)
    stale_upload = Upload.find(upload.id)
    upload.match_and_retry!(title: "Chosen title")

    assert_no_difference "Book.count" do
      assert_raises(ActiveRecord::RecordInvalid) { stale_upload.match_and_retry!(title: "Second title") }
    end
    assert_equal "Chosen title", upload.reload.book.title
    assert upload.pending?
  end

  test "every durable recovery marker blocks manual reassignment" do
    upload = Upload.create!(user: users(:two), original_filename: "unrecognized.epub", status: :failed)
    %i[destination_path destination_root destination_configured_root library_path content_sha256 cleanup_source_path book_reservation_token].each do |attribute|
      upload.update!(attribute => "reserved-state")
      assert_not upload.manual_match_available?, attribute.to_s
      assert_no_difference "Book.count" do
        assert_raises(ActiveRecord::RecordInvalid) { upload.match_and_retry!(title: "Replacement") }
      end
      upload.update!(attribute => nil)
    end
    assert upload.manual_match_available?
  end

  test "invalid new-book metadata rolls back the match and can be corrected" do
    upload = Upload.create!(user: users(:two), original_filename: "unrecognized.epub", status: :failed, error_message: "Original failure")

    assert_no_difference "Book.count" do
      assert_raises(ActiveRecord::RecordInvalid) { upload.match_and_retry!(title: "  ") }
    end
    assert upload.reload.failed?
    assert_not upload.manual_match?
    assert_nil upload.book_id
    assert_equal "Original failure", upload.error_message

    upload.match_and_retry!(title: "Corrected title")
    assert upload.reload.pending?
  end

  test "replacing an owned manual creation prunes the abandoned matching candidate" do
    upload = create_manual_match
    abandoned = upload.book
    assert_equal abandoned, BookMatcherService.match(title: abandoned.title, author: abandoned.author, book_type: :ebook).book

    assert_no_difference "Book.count" do
      upload.match_and_retry!(title: "Replacement title")
    end

    assert_not Book.exists?(abandoned.id)
    assert_not_equal abandoned.id, BookMatcherService.match(title: abandoned.title, author: abandoned.author, book_type: :ebook).book&.id
    assert_equal "Replacement title", upload.reload.book.title
    assert upload.manual_match_created_book?
  end

  test "selecting the same owned book retains ownership for later abandonment" do
    upload = create_manual_match
    original = upload.book

    upload.match_and_retry!(book_id: original.id)
    assert upload.reload.manual_match_created_book?
    assert_equal original, upload.book

    upload.update!(status: :failed)
    upload.match_and_retry!(title: "A later correction")
    assert_not Book.exists?(original.id)
  end

  test "replacing or deleting an existing selection never prunes that book" do
    existing = Book.create!(title: "Existing metadata", book_type: :ebook)
    upload = create_manual_match
    created_id = upload.book_id

    upload.match_and_retry!(book_id: existing.id)
    assert_not upload.reload.manual_match_created_book?
    assert_not Book.exists?(created_id)
    upload.update!(status: :failed)
    upload.match_and_retry!(title: "New corrected metadata")
    assert Book.exists?(existing.id)
    upload.update!(status: :failed)
    upload.match_and_retry!(book_id: existing.id)
    upload.destroy!
    assert Book.exists?(existing.id)
  end

  test "deleting a pending or failed upload prunes only its unused manual creation" do
    [ :pending, :failed ].each do |status|
      upload = create_manual_match(status: status)
      book_id = upload.book_id

      assert_difference "Book.count", -1 do
        upload.destroy!
      end

      assert_not Upload.exists?(upload.id)
      assert_not Book.exists?(book_id)
    end
  end

  test "completed uploads preserve the created book even if its file is no longer available" do
    upload = create_manual_match(status: :completed)
    book_id = upload.book_id

    upload.destroy!

    assert Book.exists?(book_id)
  end

  test "processing or recovery-bearing uploads cannot prune their selected creation" do
    [ { status: :processing }, { destination_path: "/library/reserved.epub" } ].each do |attributes|
      upload = create_manual_match
      upload.update!(attributes)
      book_id = upload.book_id

      assert_raises(ActiveRecord::RecordNotDestroyed) { upload.destroy! }

      assert Upload.exists?(upload.id)
      assert Book.exists?(book_id)
    end
  end

  test "replacement and deletion preserve manual creations adopted by another owner" do
    [ :replace, :destroy ].each do |action|
      %i[acquired reservation upload request owned_item import_history post_processing].each do |adoption|
        upload = create_manual_match
        original = upload.book
        adopt_manual_book(original, adoption)

        if action == :replace
          upload.match_and_retry!(title: "Replacement for #{adoption}")
          assert upload.reload.pending?
        else
          upload.destroy!
          assert_not Upload.exists?(upload.id)
        end

        assert Book.exists?(original.id), "#{action} must preserve #{adoption}"
      end
    end
  end

  test "metadata cleanup errors occur before ingress removal and preserve both records" do
    path, size = UploadImportFileService.stage_ingress!(
      StringIO.new("preserve ingress"), "manual-cleanup-#{SecureRandom.hex(8)}.epub", max_bytes: 1.megabyte
    )
    upload = create_manual_match
    upload.update!(file_path: path, file_size: size)
    book_id = upload.book_id
    failure = ->(book) { raise IOError, "Metadata deletion failed" if book.id == book_id }
    Book.set_callback(:destroy, :before, failure)

    assert_raises(IOError) { upload.destroy! }

    assert_equal "preserve ingress", File.binread(path)
    assert_equal book_id, upload.reload.book_id
    assert Book.exists?(book_id)
  ensure
    Book.skip_callback(:destroy, :before, failure) if failure
    UploadImportFileService.discard_ingress!(path) if path
  end

  test "destroy removes only a private browser ingress file" do
    path, size = UploadImportFileService.stage_ingress!(
      StringIO.new("temporary ingress"),
      "upload-model-#{SecureRandom.hex(8)}.epub",
      max_bytes: 1.megabyte
    )
    upload = Upload.create!(
      user: users(:one),
      original_filename: "temporary.epub",
      file_path: path,
      file_size: size,
      status: :pending
    )

    upload.destroy!

    assert_not File.exist?(path)
  ensure
    FileUtils.rm_f(path) if path
  end

  test "a rolled back destroy keeps the private ingress file and its row" do
    path, upload = create_staged_upload("rolled back ingress")

    Upload.transaction do
      upload.destroy!
      raise ActiveRecord::Rollback
    end

    assert Upload.exists?(upload.id)
    assert_equal "rolled back ingress", File.binread(path)
    assert_equal 0, open_descriptors_for(path)
  ensure
    FileUtils.rm_f(path) if path
  end

  test "destroy inside a transaction discards ingress only after the outer commit" do
    path, upload = create_staged_upload("outer commit ingress")

    Upload.transaction do
      upload.destroy!
      assert_equal "outer commit ingress", File.binread(path)
    end

    assert_not Upload.exists?(upload.id)
    assert_not File.exist?(path)
    assert_equal 0, open_descriptors_for("#{path} (deleted)")
  ensure
    FileUtils.rm_f(path) if path
  end

  test "a failed ingress capture or discard keeps the input and still commits every removal" do
    retained_path, retained = create_staged_upload("uncaptured ingress")
    failing_path, failing = create_staged_upload("failing discard ingress")
    other_path, other = create_staged_upload("other ingress")
    real_claim = UploadImportFileService.method(:claim_ingress)
    claim = lambda do |path|
      next RemoteResult::Failed.new(Errno::EIO.new) if path == retained_path

      real_claim.call(path)
    end
    real_discard = UploadImportFileService.method(:discard_claimed_ingress!)
    discard = lambda do |held|
      raise Errno::EIO if held.path == failing_path

      real_discard.call(held)
    end
    logged = capture_warnings do
      UploadImportFileService.stub(:claim_ingress, claim) do
        UploadImportFileService.stub(:discard_claimed_ingress!, discard) do
          Upload.transaction { [ retained, failing, other ].each(&:destroy!) }
        end
      end
    end

    assert_not Upload.exists?(id: [ retained.id, failing.id, other.id ])
    assert_equal "uncaptured ingress", File.binread(retained_path)
    assert_equal "failing discard ingress", File.binread(failing_path)
    assert_not File.exist?(other_path)
    assert_includes logged, "[Upload] Retained private input for removed upload ##{retained.id}: Errno::EIO"
    assert_includes logged, "[Upload] Retained private input for removed upload ##{failing.id}: Errno::EIO"
  ensure
    [ retained_path, failing_path, other_path ].compact.each { |path| FileUtils.rm_f(path) }
  end

  test "a repeated destroy in one transaction keeps a replacement written at the staged path" do
    path, upload = create_staged_upload("original ingress")

    Upload.transaction do
      upload.destroy!
      File.unlink(path)
      File.binwrite(path, "replacement ingress")
      upload.destroy!
    end

    assert_not Upload.exists?(upload.id)
    assert_equal "replacement ingress", File.binread(path)
    assert_equal 0, open_descriptors_for(path)
  ensure
    FileUtils.rm_f(path) if path
  end

  test "a duplicate instance that deletes no row releases its claim at commit" do
    path, upload = create_staged_upload("duplicate ingress")
    duplicate = Upload.find(upload.id)

    Upload.transaction do
      upload.destroy!
      duplicate.destroy
    end

    assert_not File.exist?(path)
    assert_equal [ 0, 0 ], [ open_descriptors_for("#{path} (deleted)"), open_descriptors_for(File.dirname(path)) ]
  ensure
    FileUtils.rm_f(path) if path
  end

  test "a claim that fails to close after commit never escapes or skips other uploads" do
    failing_path, failing = create_staged_upload("failing release ingress")
    other_path, other = create_staged_upload("other ingress")
    real_claim = UploadImportFileService.method(:claim_ingress)
    claim = lambda do |path|
      held = real_claim.call(path)
      path == failing_path ? held.with(file: CloseFailingFile.new(held.file)) : held
    end
    logged = capture_warnings do
      UploadImportFileService.stub(:claim_ingress, claim) do
        Upload.transaction { [ failing, other ].each(&:destroy!) }
      end
    end

    assert_not Upload.exists?(id: [ failing.id, other.id ])
    assert_not File.exist?(failing_path)
    assert_not File.exist?(other_path)
    assert_equal 0, open_descriptors_for("#{other_path} (deleted)")
    assert_includes logged, "[Upload] Could not release the private input claim for upload ##{failing.id}: Errno::EIO"
  ensure
    [ failing_path, other_path ].compact.each { |path| FileUtils.rm_f(path) }
  end

  test "a later commit callback error still leaves the discarded upload's claim released" do
    path, upload = create_staged_upload("discarded ingress")
    book = Book.create!(title: "Commit callback failure", book_type: :ebook)
    failure = ->(record) { raise IOError, "later callback failed" if record.id == book.id }
    Book.set_callback(:commit, :after, failure)

    assert_raises(IOError) do
      Upload.transaction do
        upload.destroy!
        book.touch
      end
    end

    assert_not File.exist?(path)
    assert_equal [ 0, 0 ], [ open_descriptors_for("#{path} (deleted)"), open_descriptors_for(File.dirname(path)) ]
  ensure
    Book.skip_callback(:commit, :after, failure) if failure
    FileUtils.rm_f(path) if path
  end

  test "destroy keeps the staged file of a completed upload" do
    path, upload = create_staged_upload("completed ingress")
    upload.update!(status: :completed)

    upload.destroy!

    assert_equal "completed ingress", File.binread(path)
  ensure
    FileUtils.rm_f(path) if path
  end

  test "destroy never unlinks an unreserved non-ingress pathname" do
    root = Dir.mktmpdir("upload-model-library")
    library_path = File.join(root, "library.epub")
    File.binwrite(library_path, "library bytes")
    upload = Upload.create!(
      user: users(:one),
      original_filename: "library.epub",
      file_path: library_path,
      status: :failed
    )

    upload.destroy!

    assert_equal "library bytes", File.binread(library_path)
  ensure
    FileUtils.rm_rf(root) if root
  end

  test "destroy aborts while an ordinary recovery reservation is present" do
    root = Dir.mktmpdir("upload-model-reservation")
    source = File.join(root, "source.epub")
    destination = File.join(root, "library", "reserved.epub")
    File.binwrite(source, "reserved bytes")
    upload = Upload.create!(
      user: users(:one),
      original_filename: "reserved.epub",
      file_path: source,
      file_size: File.size(source),
      status: :failed,
      destination_path: destination,
      destination_root: File.realpath(root),
      destination_configured_root: root,
      library_path: destination,
      content_sha256: Digest::SHA256.file(source).hexdigest,
      cleanup_source_path: File.realpath(source)
    )

    assert_raises(ActiveRecord::RecordNotDestroyed) { upload.destroy! }

    assert Upload.exists?(upload.id)
    assert_equal "reserved bytes", File.binread(source)
  ensure
    FileUtils.rm_rf(root) if root
  end

  test "destroy aborts while the upload owns a Book acquisition reservation" do
    book = Book.create!(title: "Upload-owned reservation", book_type: :ebook)
    upload = Upload.create!(
      user: users(:one),
      book: book,
      original_filename: "reserved.epub",
      file_path: "/tmp/upload-owned-reservation.epub",
      status: :failed
    )
    token = SecureRandom.hex(16)
    upload.update!(book_reservation_token: token)
    book.update!(
      acquisition_reservation_token: token,
      acquisition_reservation_owner_type: "Upload",
      acquisition_reservation_owner_id: upload.id
    )

    assert_raises(ActiveRecord::RecordNotDestroyed) { upload.destroy! }

    assert Upload.exists?(upload.id)
    assert book.reload.acquisition_reserved?
  end

  class CloseFailingFile < SimpleDelegator
    def close
      __getobj__.close
      raise Errno::EIO
    end
  end

  private

  def create_staged_upload(content)
    path, size = UploadImportFileService.stage_ingress!(
      StringIO.new(content), "upload-model-#{SecureRandom.hex(8)}.epub", max_bytes: 1.megabyte
    )
    upload = Upload.create!(user: users(:one), original_filename: "staged.epub",
      file_path: path, file_size: size, status: :pending)
    [ path, upload ]
  end

  def open_descriptors_for(path)
    Dir.children("/proc/self/fd").count do |descriptor|
      File.readlink("/proc/self/fd/#{descriptor}") == path.to_s
    rescue Errno::ENOENT
      false
    end
  end

  def capture_warnings
    output = StringIO.new
    logger = ActiveSupport::Logger.new(output)
    logger.level = Logger::WARN
    Rails.logger.broadcast_to(logger)
    yield
    output.string
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  def create_manual_match(status: :failed)
    upload = Upload.create!(user: users(:two), original_filename: "manual.epub", status: :failed)
    upload.match_and_retry!(title: "Manual creation #{SecureRandom.hex(4)}")
    upload.update!(status: status)
    upload
  end

  def adopt_manual_book(book, adoption)
    case adoption
    when :acquired
      book.update!(file_path: "/library/adopted.epub")
    when :reservation
      book.update!(acquisition_reservation_token: "other-owner-#{book.id}",
        acquisition_reservation_owner_type: "Download", acquisition_reservation_owner_id: book.id)
    when :upload
      Upload.create!(user: users(:one), original_filename: "shared.epub", status: :completed, book: book)
    when :request, :post_processing
      request = Request.create!(user: users(:one), book: book, status: :processing)
      if adoption == :post_processing
        request.downloads.create!(name: book.title, status: :completed, post_processing_job_id: "book-recovery-owner")
        assert book.post_processing_recovery_pending?
      end
    when :owned_item, :import_history
      connection = OwnedLibraryConnection.first || OwnedLibraryConnection.create!(enabled: false)
      item = connection.owned_library_items.create!(external_id: "B0MANUAL#{book.id}", title: book.title,
        ownership_type: "purchased", book: adoption == :owned_item ? book : nil)
      item.owned_media_imports.create!(created_book: book, status: "completed") if adoption == :import_history
    end
  end
end
