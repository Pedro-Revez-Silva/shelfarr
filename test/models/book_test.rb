# frozen_string_literal: true

require "test_helper"

class BookTest < ActiveSupport::TestCase
  test "reference target roots serialize immutable path and identity records" do
    book = Book.create!(
      title: "Reference provenance",
      book_type: :ebook,
      reference_target_roots: [
        { path: "/debrid", device: 10, inode: 20 },
        FileCopyService::ReferenceRootSnapshot.new(path: Pathname("/debrid"), device: 10, inode: 20),
        { "path" => "/other", "device" => 30, "inode" => 40 }
      ]
    )

    roots = book.reload.reference_target_roots
    assert_equal [ "/debrid", "/other" ], roots.map { |root| root.path.to_s }
    assert_equal [ [ 10, 20 ], [ 30, 40 ] ], roots.map { |root| [ root.device, root.inode ] }
    assert_equal \
      '[{"path":"/debrid","device":10,"inode":20},{"path":"/other","device":30,"inode":40}]',
      book[:reference_target_roots]
  end

  test "malformed reference target roots fail closed" do
    book = Book.create!(title: "Malformed provenance", book_type: :ebook)
    Book.where(id: book.id).update_all(reference_target_roots: '{"root":"/"}')

    assert_empty book.reload.reference_target_roots
    assert book.reference_target_roots_recorded?
  end

  test "blank non-null reference target provenance is recorded" do
    book = Book.create!(title: "Blank provenance", book_type: :ebook)
    Book.where(id: book.id).update_all(reference_target_roots: "")

    assert_empty book.reload.reference_target_roots
    assert book.reference_target_roots_recorded?
  end

  test "obsolete path-only reference provenance is not accepted" do
    book = Book.create!(title: "Obsolete provenance", book_type: :ebook)
    Book.where(id: book.id).update_all(reference_target_roots: '["/debrid"]')

    assert_empty book.reload.reference_target_roots
    assert book.reference_target_roots_recorded?
  end

  test "invalid or conflicting reference target roots cannot be dumped" do
    assert_raises(ArgumentError) { Book.dump_reference_target_roots([ "/debrid" ]) }
    assert_raises(ArgumentError) do
      Book.dump_reference_target_roots([
        { path: "/debrid", device: 10, inode: 20 },
        { path: "/debrid", device: 10, inode: 21 }
      ])
    end
  end

  test "acquired scope only includes books with a usable path" do
    acquired = Book.create!(title: "Acquired", book_type: :ebook, file_path: "/books/acquired.epub")
    blank = Book.create!(title: "Blank", book_type: :ebook, file_path: "")
    whitespace = Book.create!(title: "Whitespace", book_type: :ebook, file_path: "  ")
    missing = Book.create!(title: "Missing", book_type: :ebook, file_path: nil)

    assert_includes Book.acquired, acquired
    assert_not_includes Book.acquired, blank
    assert_not_includes Book.acquired, whitespace
    assert_not_includes Book.acquired, missing
  end

  test "an acquisition reservation blocks another pipeline without entering the library scope" do
    book = Book.create!(
      title: "Reserved title",
      book_type: :ebook,
      acquisition_reservation_token: "reservation-token",
      acquisition_reservation_owner_type: "Download",
      acquisition_reservation_owner_id: 123
    )

    assert book.acquisition_reserved?
    assert book.acquisition_blocked?
    assert_not book.acquired?
    assert_not_includes Book.acquired, book
    assert_includes Book.pending, book
  end

  test "model destruction preserves Download and Upload acquisition reservations" do
    [ "Download", "Upload" ].each_with_index do |owner_type, index|
      book = Book.create!(
        title: "#{owner_type} reserved title",
        book_type: :ebook,
        acquisition_reservation_token: "#{owner_type.downcase}-reservation-token",
        acquisition_reservation_owner_type: owner_type,
        acquisition_reservation_owner_id: 1_000 + index
      )

      error = assert_raises(ActiveRecord::RecordNotDestroyed) { book.destroy! }

      assert_match(/acquisition.*recovery reservation/i, error.record.errors.full_messages.to_sentence)
      assert Book.exists?(book.id)
    end
  end

  test "model destruction preserves recoverable post-processing ownership" do
    book = Book.create!(title: "Post-processing recovery book", book_type: :ebook)
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :processing
    )
    request.downloads.create!(
      name: book.title,
      status: :completed,
      post_processing_job_id: "post-processing-book-owner"
    )

    assert book.post_processing_recovery_pending?
    error = assert_raises(ActiveRecord::RecordNotDestroyed) { book.destroy! }

    assert_match(/post-processing/i, error.record.errors.full_messages.to_sentence)
    assert Book.exists?(book.id)
    assert Request.exists?(request.id)
  end

  test "model destruction preserves completed source cleanup state" do
    book = Book.create!(title: "Completed cleanup book", book_type: :ebook)
    request = Request.create!(
      book: book,
      user: users(:one),
      status: :completed
    )
    request.downloads.create!(
      name: book.title,
      status: :completed,
      post_processing_cleanup_state: '{"version":1}'
    )

    assert book.post_processing_recovery_pending?
    assert_raises(ActiveRecord::RecordNotDestroyed) { book.destroy! }
    assert Book.exists?(book.id)
    assert Request.exists?(request.id)
  end

  test "uses consolidated content kind values" do
    assert_equal({ "book" => 0, "graphic" => 1 }, Book.content_kinds)

    graphic_book = Book.new(title: "Graphic Novel", book_type: :comicbook, content_kind: :graphic)
    assert_equal "Comics & Manga", graphic_book.book_type_label
  end

  test "work_id helpers support google books ids" do
    book = Book.create!(
      title: "Test Book",
      book_type: :ebook,
      google_books_id: "abc123"
    )

    assert_equal "google_books:abc123", book.unified_work_id
    assert_equal book, Book.find_by_work_id("google_books:abc123", book_type: :ebook)

    initialized = Book.find_or_initialize_by_work_id("google_books:def456", book_type: :audiobook)

    assert initialized.new_record?
    assert_equal "def456", initialized.google_books_id
    assert_equal "audiobook", initialized.book_type
  end

  test "preload_by_work_ids returns books keyed by work id and book type" do
    audiobook = Book.create!(
      title: "Audio",
      book_type: :audiobook,
      google_books_id: "gb-audio"
    )
    ebook = Book.create!(
      title: "Ebook",
      book_type: :ebook,
      open_library_work_id: "OL123W"
    )

    lookup = Book.preload_by_work_ids([ "google_books:gb-audio", "openlibrary:OL123W" ])

    assert_equal audiobook, lookup.dig("google_books:gb-audio", "audiobook")
    assert_equal ebook, lookup.dig("openlibrary:OL123W", "ebook")
    assert_equal audiobook, Book.find_in_lookup(lookup, [ "google_books:gb-audio" ], book_type: :audiobook)
  end

  test "work_id helpers support dnb ids" do
    book = Book.create!(title: "Tintenherz", book_type: :ebook, dnb_id: "958577617")

    assert_equal "dnb:958577617", book.unified_work_id
    assert_equal [ "dnb:958577617" ], Book.work_ids_for(book)
    assert_equal book, Book.find_by_work_id("dnb:958577617", book_type: :ebook)
    assert_nil Book.find_by_work_id("dnb:958577617", book_type: :audiobook)
    assert_equal book, Book.find_by_any_work_id([ "hardcover:1", "dnb:958577617" ], book_type: :ebook)
    assert_equal book, Book.find_or_initialize_by_work_id("dnb:958577617", book_type: :ebook)

    initialized = Book.find_or_initialize_by_work_id("dnb:1379107830", book_type: :audiobook)
    assert initialized.new_record?
    assert_equal "1379107830", initialized.dnb_id
    assert_nil initialized.open_library_work_id
  end

  test "assigning a dnb id keeps an existing one and other identities" do
    book = Book.new(title: "Tintenherz", book_type: :ebook, hardcover_id: "1")
    book.assign_work_id("dnb:958577617")
    book.assign_work_id("dnb:1379107830")

    assert_equal "958577617", book.dnb_id
    assert_equal "hardcover:1", book.unified_work_id
    assert_equal %w[hardcover:1 dnb:958577617], Book.work_ids_for(book)
  end

  test "dnb books link to the catalogue" do
    book = Book.new(title: "Tintenherz", book_type: :ebook, dnb_id: "958577617")

    assert_equal "Deutsche Nationalbibliothek", book.metadata_source_name
    assert_equal "https://d-nb.info/958577617", book.metadata_source_url
    assert_nil Book.new(title: "Bad", book_type: :ebook, dnb_id: "../admin").metadata_source_url
  end

  test "metadata source helpers expose provider label and url" do
    google_book = Book.new(title: "Google Book", book_type: :ebook, google_books_id: "abc123")
    open_library_book = Book.new(title: "Open Book", book_type: :ebook, open_library_work_id: "OL123W")
    hardcover_book = Book.new(title: "Hardcover Book", book_type: :ebook, hardcover_id: "789")
    malformed_hardcover_book = Book.new(title: "Malformed Hardcover Book", book_type: :ebook, hardcover_id: "789/unsafe")
    missing_source_book = Book.new(title: "Missing Source Book", book_type: :ebook)

    assert_equal "Google Books", google_book.metadata_source_name
    assert_equal "https://books.google.com/books?id=abc123", google_book.metadata_source_url
    assert_equal "Metadata from Google Books", google_book.metadata_source_attribution
    assert_equal "Open Library", open_library_book.metadata_source_name
    assert_equal "https://openlibrary.org/works/OL123W", open_library_book.metadata_source_url
    assert_equal "Hardcover", hardcover_book.metadata_source_name
    assert_equal "https://hardcover.app/id/book/789", hardcover_book.metadata_source_url
    assert_nil malformed_hardcover_book.metadata_source_url
    assert_nil missing_source_book.metadata_source_url
  end


  test "model destruction preserves an Owned import which references its created book" do
    book = Book.create!(title: "Owned recovery book", book_type: :audiobook)
    connection = OwnedLibraryConnection.create!(enabled: true)
    item = connection.owned_library_items.create!(
      external_id: "B0BOOK#{SecureRandom.hex(3).upcase}",
      title: book.title,
      ownership_type: "purchased"
    )
    media_import = item.owned_media_imports.create!(
      status: "processing",
      created_book: book
    )

    error = assert_raises(ActiveRecord::RecordNotDestroyed) { book.destroy! }

    assert_match(/Audible backup.*recovery state/i, error.record.errors.full_messages.to_sentence)
    assert Book.exists?(book.id)
    assert_equal book, media_import.reload.created_book
  end
  test "a record-only removal refused inside a caller's transaction leaves nothing for that caller to commit" do
    ingress, size = UploadImportFileService.stage_ingress!(
      StringIO.new("staged upload bytes"), "book-removal-#{SecureRandom.hex(8)}.epub", max_bytes: 1.megabyte
    )
    book = Book.create!(title: "Ambient removal", book_type: :ebook, file_path: "/ebooks/ambient.epub")
    request = Request.create!(book: book, user: users(:one), status: :pending)
    upload = Upload.create!(user: users(:one), request: request, original_filename: "pending.epub",
      file_path: ingress, file_size: size, status: :pending)
    veto = ->(record) { record.errors.add(:base, "Injected refusal") && throw(:abort) if record.id == book.id }
    Book.set_callback(:destroy, :before, veto)

    Book.transaction do
      assert_raises(ActiveRecord::RecordNotDestroyed) do
        book.remove_from_library_as_admin!(delete_files: false, user: users(:two))
      end
    end

    assert_equal [ true, true, true ], [ Book.exists?(book.id), Request.exists?(request.id), Upload.exists?(upload.id) ]
    assert_not ActivityLog.exists?(action: "book.deleted", trackable: book)
    assert_equal "staged upload bytes", File.binread(ingress)
  ensure
    Book.skip_callback(:destroy, :before, veto) if veto
    FileUtils.rm_f(ingress) if ingress
  end

  test "a record-only removal refused by a later request leaves earlier requests and downloads untouched" do
    book = Book.create!(title: "Two request removal", book_type: :ebook)
    first = Request.create!(book: book, user: users(:one), status: :downloading)
    first_download = first.downloads.create!(name: book.title, status: :downloading)
    second = Request.create!(book: book, user: users(:one), status: :pending)
    second_download = second.downloads.create!(name: book.title, status: :failed)
    claim_direct_recovery = lambda do |record|
      if record.id == first.id
        second_download.update_columns(direct_staging_path: "/ebooks/.shelfarr-staging/direct", direct_staging_device: 1, direct_staging_inode: 2)
      end
    end
    Request.set_callback(:update, :after, claim_direct_recovery)

    error = assert_raises(Request::CancellationBlockedError) do
      book.remove_from_library_as_admin!(delete_files: false, user: users(:two))
    end

    assert_equal second.direct_acquisition_recovery_message, error.message
    assert first.reload.downloading?
    assert first_download.reload.downloading?
    assert_nil second_download.reload.direct_staging_path
    assert Book.exists?(book.id)
  ensure
    Request.skip_callback(:update, :after, claim_direct_recovery) if claim_direct_recovery
  end
  test "a record-only removal refused by the download client leaves the book unchanged" do
    book = Book.create!(title: "Client refusal", book_type: :ebook, file_path: "/ebooks/client.epub")
    book.update_columns(updated_at: 2.days.ago)
    request = Request.create!(book: book, user: users(:one), status: :completed)
    before = book.reload.updated_at
    refuse = ->(*) { raise Request::CancellationBlockedError, "client kept the job" }

    Request.stub(:remove_download_client_jobs!, refuse) do
      assert_raises(Request::CancellationBlockedError) do
        book.remove_from_library_as_admin!(delete_files: false, user: users(:two))
      end
    end

    assert_equal before, book.reload.updated_at
    assert Request.exists?(request.id)
  end

  test "a record removal bound to a revision the book no longer has changes nothing and contacts no client" do
    book = Book.create!(title: "Bound removal", book_type: :ebook, file_path: "/ebooks/bound.epub")
    request = Request.create!(book: book, user: users(:one), status: :downloading)
    download = request.downloads.create!(name: book.title, status: :failed)
    revision = book.record_removal_revision
    book.update!(file_path: "/ebooks/bound (2).epub")
    contacted = false

    Request.stub(:remove_download_client_jobs!, ->(*) { contacted = true }) do
      assert_raises(Book::RecordRemovalChanged) do
        book.remove_from_library_as_admin!(delete_files: false, user: users(:two), confirmed_revision: revision)
      end
    end

    assert_not contacted
    assert request.reload.downloading?
    assert download.reload.failed?
    assert Book.exists?(book.id)
  end

  test "the removal revision follows the book's path and its exact set of requests" do
    book = Book.create!(title: "Revision", book_type: :ebook, file_path: "/ebooks/revision.epub")
    first = book.record_removal_revision
    assert_match(/\A\h{64}\z/, first)
    assert_equal first, book.reload.record_removal_revision

    request = Request.create!(book: book, user: users(:one), status: :completed)
    with_request = book.record_removal_revision
    assert_not_equal first, with_request
    request.destroy!
    assert_equal first, book.record_removal_revision
    book.update!(file_path: "/ebooks/other.epub")
    assert_not_equal first, book.record_removal_revision
    moved = book.record_removal_revision
    travel 1.second do
      book.update!(title: "Renamed")
    end
    assert_not_equal moved, book.record_removal_revision
  end

  test "a matching revision removes the record exactly as an unbound record removal does" do
    book = Book.create!(title: "Matching revision", book_type: :ebook, file_path: "/ebooks/matching.epub")
    request = Request.create!(book: book, user: users(:one), status: :completed)

    book.remove_from_library_as_admin!(delete_files: false, user: users(:two), confirmed_revision: book.record_removal_revision)

    assert_not Book.exists?(book.id)
    assert_not Request.exists?(request.id)
  end

  test "a revision or an admission check cannot be combined with file deletion" do
    book = Book.create!(title: "No bound deletion", book_type: :ebook, file_path: "/ebooks/no-bound.epub")
    assert_raises(ArgumentError) do
      book.remove_from_library_as_admin!(delete_files: true, user: users(:two), confirmed_revision: book.record_removal_revision)
    end
    assert_raises(ArgumentError) do
      book.remove_from_library_as_admin!(delete_files: true, user: users(:two)) { true }
    end
    assert Book.exists?(book.id)
  end

  test "the admission check runs right after each removal lock and its refusal keeps the record" do
    book = Book.create!(title: "Admitted twice", book_type: :ebook, file_path: "/ebooks/admitted.epub")
    request = Request.create!(book: book, user: users(:one), status: :completed)
    locks = 0
    checks = []
    locking = Book.instance_method(:lock_for_record_removal!)
    Book.define_method(:lock_for_record_removal!) do
      locking.bind_call(self).tap { locks += 1 }
    end
    admit = lambda do
      checks << locks
      raise Request::CancellationBlockedError, "refused at the final check" if checks.size == 2
    end

    error = assert_raises(Request::CancellationBlockedError) do
      book.remove_from_library_as_admin!(delete_files: false, user: users(:two), &admit)
    end

    assert_equal "refused at the final check", error.message
    assert_equal [ 1, 2 ], checks
    assert Book.exists?(book.id)
    assert Request.exists?(request.id)
  ensure
    Book.define_method(:lock_for_record_removal!, locking) if locking
  end
end
