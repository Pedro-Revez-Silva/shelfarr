# frozen_string_literal: true

require "test_helper"
require "stringio"

class PostProcessingJobTest < ActiveJob::TestCase
  include SyntheticLibraryModesTestHelper

  setup do
    LibraryPlatformClient.reset_connections!

    @book = Book.create!(
      title: "Test Audiobook",
      author: "Test Author",
      book_type: :audiobook
    )

    @request = Request.create!(
      book: @book,
      user: users(:one),
      status: :downloading
    )

    @download = @request.downloads.create!(
      name: @book.title,
      size_bytes: 1073741824,
      status: :completed,
      download_path: "/downloads/complete/Test Audiobook",
      progress: 100
    )

    SettingsService.set(:audiobookshelf_url, "http://localhost:13378")
    SettingsService.set(:audiobookshelf_api_key, "test-api-key")
    SettingsService.set(:audiobookshelf_audiobook_library_id, "lib-123")

    @temp_download_base = Dir.mktmpdir("downloads")
    @temp_source = File.join(@temp_download_base, "source")
    FileUtils.mkdir_p(@temp_source)
    @temp_dest_base = Dir.mktmpdir("dest")

    SettingsService.set(:audiobook_output_path, @temp_dest_base)
    SettingsService.set(:download_local_path, @temp_download_base)
    SettingsService.set(:completed_download_import_mode, "copy")
    Setting.where(key: "precreate_download_archives").delete_all

    @download.update!(download_path: @temp_source)

    File.write(File.join(@temp_source, "audiobook.mp3"), "test audio content")
  end

  teardown do
    LibraryPlatformClient.reset_connections!
    FileUtils.rm_rf(@temp_download_base) if @temp_download_base && File.exist?(@temp_download_base)
    FileUtils.rm_rf(@temp_dest_base) if @temp_dest_base && File.exist?(@temp_dest_base)
  end

  test "skips non-existent downloads" do
    assert_nothing_raised do
      PostProcessingJob.perform_now(999999)
    end
  end

  test "skips non-completed downloads" do
    @download.update!(status: :downloading)

    assert_no_changes -> { @request.reload.status } do
      PostProcessingJob.perform_now(@download.id)
    end
  end

  test "directory import skips archive precreation by default and still scans and completes" do
    events = []
    imported_dir = File.join(@temp_dest_base, @book.author, @book.title)

    LibraryDownloadArchiveService.stub(:call, ->(**) { events << :archive }) do
      LibraryPlatformClient.stub(:configured?, true) do
        LibraryPlatformClient.stub(:scan_library, ->(_library_id) { events << :scan }) do
          NotificationService.stub(:request_completed, ->(request) { events << :notify; request.id }) do
            PostProcessingJob.perform_now(@download.id)
          end
        end
      end
    end

    assert @request.reload.completed?
    assert_not @request.attention_needed?
    assert File.exist?(File.join(imported_dir, "audiobook.mp3"))
    assert_equal [ :scan, :notify ], events
  end

  test "enabled archive precreation runs after scan and cannot strand a successful import" do
    SettingsService.set(:precreate_download_archives, true)
    events = []
    archive_calls = []
    imported_dir = File.join(@temp_dest_base, @book.author, @book.title)

    failing_archive = lambda do |**args|
      events << :archive
      archive_calls << args
      raise LibraryDownloadArchiveService::Error, "archive failed"
    end

    LibraryDownloadArchiveService.stub(:call, failing_archive) do
      LibraryPlatformClient.stub(:configured?, true) do
        LibraryPlatformClient.stub(:scan_library, ->(_library_id) { events << :scan }) do
          NotificationService.stub(:request_completed, ->(request) { events << :notify; request.id }) do
            PostProcessingJob.perform_now(@download.id)
          end
        end
      end
    end

    assert @request.reload.completed?
    assert_not @request.attention_needed?
    assert_nil @download.reload.post_processing_job_id
    assert File.exist?(File.join(imported_dir, "audiobook.mp3"))
    assert_equal [ :scan, :notify, :archive ], events
    assert_equal 1, archive_calls.size
    assert_equal @book, archive_calls.first[:book]
    assert_equal imported_dir, archive_calls.first[:source_path]
    assert_equal @temp_dest_base, archive_calls.first[:output_root]
  end

  test "enabled archive precreation SystemCallError still leaves scan and completion in place" do
    SettingsService.set(:precreate_download_archives, true)
    events = []

    failing_archive = lambda do |**|
      events << :archive
      raise Errno::ENOSPC, "tmp/downloads"
    end

    LibraryDownloadArchiveService.stub(:call, failing_archive) do
      LibraryPlatformClient.stub(:configured?, true) do
        LibraryPlatformClient.stub(:scan_library, ->(_library_id) { events << :scan }) do
          NotificationService.stub(:request_completed, ->(*) { events << :notify }) do
            PostProcessingJob.perform_now(@download.id)
          end
        end
      end
    end

    assert @request.reload.completed?
    assert_not @request.attention_needed?
    assert_equal [ :scan, :notify, :archive ], events
  end

  test "refuses to import a shared download client root" do
    client = DownloadClient.create!(
      name: "Shared Deluge Root",
      client_type: "deluge",
      url: "http://localhost:8112",
      password: "deluge",
      category: "shelfarr",
      download_path: @temp_source
    )
    @download.update!(download_client: client)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    refute File.exist?(File.join(expected_dest, "audiobook.mp3"))
    assert @request.reload.attention_needed?
    assert_includes @request.issue_description, "Refusing to import shared download root"
  end

  test "refuses to import a Deluge label category root when category casing differs" do
    # Deluge stores labels lowercase on disk; config may retain mixed case.
    category_root = File.join(@temp_source, "shelfarr")
    FileUtils.mkdir_p(category_root)
    File.write(File.join(category_root, "audiobook.mp3"), "test audio content")

    client = DownloadClient.create!(
      name: "Deluge Mixed Case Label",
      client_type: "deluge",
      url: "http://localhost:8112",
      password: "deluge",
      category: " Shelfarr ",
      download_path: @temp_source
    )
    @download.update!(download_client: client, download_path: category_root)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    refute File.exist?(File.join(expected_dest, "audiobook.mp3"))
    assert @request.reload.attention_needed?
    assert_includes @request.issue_description, "Refusing to import shared download root"
  end

  test "refuses a download client path outside configured source roots" do
    unauthorized_source = Dir.mktmpdir("outside-download-root")
    secret_path = File.join(unauthorized_source, "credentials.sqlite3")
    File.binwrite(secret_path, "sensitive application data")
    @download.update!(download_path: unauthorized_source)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    refute File.exist?(File.join(expected_dest, "credentials.sqlite3"))
    assert @request.reload.attention_needed?
    assert_includes @request.issue_description, "configured download root"
  ensure
    FileUtils.rm_rf(unauthorized_source) if unauthorized_source && File.exist?(unauthorized_source)
  end

  test "refuses a source symlink that escapes a configured download root" do
    unauthorized_source = Dir.mktmpdir("outside-download-root")
    File.binwrite(File.join(unauthorized_source, "credentials.sqlite3"), "sensitive application data")
    escaped_source = File.join(@temp_download_base, "escaped-source")
    File.symlink(unauthorized_source, escaped_source)
    @download.update!(download_path: escaped_source)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    refute File.exist?(File.join(expected_dest, "credentials.sqlite3"))
    assert @request.reload.attention_needed?
    assert_includes @request.issue_description, "configured download root"
  ensure
    FileUtils.rm_rf(unauthorized_source) if unauthorized_source && File.exist?(unauthorized_source)
  end

  test "reference mode refuses a final target outside every configured download root" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "reference")
    unauthorized_root = Dir.mktmpdir("outside-reference-root")
    target = File.join(unauthorized_root, "private-audiobook.mp3")
    staging = File.join(@temp_download_base, "escaped-reference.mp3")
    File.binwrite(target, "private audiobook content")
    File.symlink(target, staging)
    @download.update!(download_path: staging)

    PostProcessingJob.perform_now(@download.id)

    destination = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.attention_needed?
    assert_not File.exist?(destination)
    assert_equal "private audiobook content", File.binread(target)
  ensure
    FileUtils.rm_rf(unauthorized_root)
  end

  test "reference mode rejects a target parent swapped before target snapshot" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "reference")
    FileUtils.rm_rf(@temp_source)
    target_parent = File.join(@temp_download_base, "debrid-content")
    displaced_parent = File.join(@temp_download_base, "debrid-content-original")
    outside_root = Dir.mktmpdir("outside-reference-race")
    staging = File.join(@temp_download_base, "raced-reference.mp3")
    FileUtils.mkdir_p(target_parent)
    File.binwrite(File.join(target_parent, "audiobook.mp3"), "authorized content")
    File.binwrite(File.join(outside_root, "audiobook.mp3"), "outside secret")
    File.symlink(File.join(target_parent, "audiobook.mp3"), staging)
    @download.update!(download_path: staging)
    original_snapshot = FileCopyService.method(:snapshot_reference_target)
    swapped = false
    swap_parent = lambda do |target|
      unless swapped
        File.rename(target_parent, displaced_parent)
        File.symlink(outside_root, target_parent)
        swapped = true
      end
      original_snapshot.call(target)
    end

    FileCopyService.stub(:snapshot_reference_target, swap_parent) do
      PostProcessingJob.perform_now(@download.id)
    end

    destination = File.join(@temp_dest_base, @book.author, @book.title)
    assert swapped
    assert @request.reload.attention_needed?
    assert_not File.exist?(destination)
    assert_equal "outside secret", File.binread(File.join(outside_root, "audiobook.mp3"))
  ensure
    FileUtils.rm_rf(outside_root) if outside_root
  end

  test "skips a completed download replaced by a manual selection" do
    old_result = @request.search_results.create!(
      guid: "old-result",
      title: "Old result",
      magnet_url: "magnet:?xt=urn:btih:#{'a' * 40}",
      status: :selected
    )
    @download.update!(search_result: old_result)

    replacement = @request.add_manual_nzb!("https://downloads.example/replacement.nzb")

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.downloading?
    assert replacement.search_result.reload.selected?
    assert_nil @download.reload.post_processing_job_id
    assert_nil @book.reload.file_path
  end

  test "skips a superseded completed download when no result remains selected" do
    old_result = @request.search_results.create!(
      guid: "superseded-result",
      title: "Superseded result",
      magnet_url: "magnet:?xt=urn:btih:#{'b' * 40}",
      status: :rejected
    )
    @download.update!(search_result: old_result)

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.downloading?
    assert_nil @download.reload.post_processing_job_id
    assert_nil @book.reload.file_path
  end

  test "library_id_for routes comic books to comic library" do
    SettingsService.set(:audiobookshelf_ebook_library_id, "ebook-lib")
    SettingsService.set(:audiobookshelf_comicbook_library_id, "comic-lib")
    book = Book.create!(title: "Saga #1", author: "Brian K. Vaughan", book_type: :comicbook, content_kind: :graphic)

    assert_equal "comic-lib", PostProcessingJob.new.send(:library_id_for, book)
  end

  test "sets request status to processing then completed" do
    VCR.turned_off do
      stub_audiobookshelf_library(@temp_dest_base)
      stub_audiobookshelf_scan

      PostProcessingJob.perform_now(@download.id)
      @request.reload

      assert @request.completed?
    end
  end

  test "copies files to destination folder" do
    VCR.turned_off do
      stub_audiobookshelf_library(@temp_dest_base)
      stub_audiobookshelf_scan

      PostProcessingJob.perform_now(@download.id)

      expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
      assert File.exist?(File.join(expected_dest, "audiobook.mp3"))
    end
  end

  test "copies audiobook files with UTF-8 names into UTF-8 destination paths" do
    SettingsService.set(:audiobookshelf_url, "")
    title = "The Reverse Centaur’s Guide to Life After AI"
    filename = "Cory Doctorow - #{title}.mp3"
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, filename), "unicode audio")
    @book.update!(title: title, author: "Cory Doctorow")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, title)
    assert @request.reload.completed?
    assert_equal "unicode audio", File.read(File.join(expected_dest, filename))
  end

  test "copies UTF-8 nested audiobook directories into UTF-8 destination paths" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    title = "The Reverse Centaur’s Guide to Life After AI"
    nested_directory = "Doctorow’s Extras"
    nested_source = File.join(@temp_source, nested_directory)
    FileUtils.mkdir_p(nested_source)
    FileUtils.mv(File.join(@temp_source, "audiobook.mp3"), File.join(nested_source, "afterword.mp3"))
    @book.update!(title: title, author: "Cory Doctorow")

    PostProcessingJob.perform_now(@download.id)

    expected_file = File.join(@temp_dest_base, @book.author, title, nested_directory, "afterword.mp3")
    assert @request.reload.completed?
    assert_equal "test audio content", File.read(expected_file)
    assert_not File.exist?(@temp_source)
  end

  test "keeps multi-file audiobook directory imports flat when bundle splitting is disabled" do
    SettingsService.set(:audiobookshelf_url, "")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book One.m4b"), "book one audio")
    File.write(File.join(@temp_source, "Book Two.m4b"), "book two audio")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert_equal expected_dest, @book.reload.file_path
    assert File.exist?(File.join(expected_dest, "Book One.m4b"))
    assert File.exist?(File.join(expected_dest, "Book Two.m4b"))
    assert_not File.exist?(File.join(@temp_dest_base, @book.author, "Book One", "Book One.m4b"))
  end

  test "splits multi-file audiobook directory imports into per-file path template folders when enabled" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book One.m4b"), "book one audio")
    File.write(File.join(@temp_source, "Book One.jpg"), "book one cover")
    File.write(File.join(@temp_source, "Book Two.m4b"), "book two audio")
    File.write(File.join(@temp_source, "cover.png"), "shared cover")
    File.write(File.join(@temp_source, "README.md"), "release notes")

    PostProcessingJob.perform_now(@download.id)

    book_one_dest = File.join(@temp_dest_base, @book.author, "Book One")
    book_two_dest = File.join(@temp_dest_base, @book.author, "Book Two")
    request_dest = File.join(@temp_dest_base, @book.author, @book.title)

    assert_equal book_two_dest, @book.reload.file_path
    assert File.exist?(File.join(book_one_dest, "Book One.m4b"))
    assert File.exist?(File.join(book_one_dest, "Book One.jpg"))
    assert File.exist?(File.join(book_one_dest, "cover.png"))
    assert File.exist?(File.join(book_two_dest, "Book Two.m4b"))
    assert File.exist?(File.join(book_two_dest, "cover.png"))
    assert_not File.exist?(File.join(book_one_dest, "README.md"))
    assert_not File.exist?(File.join(book_two_dest, "README.md"))
    assert_equal "release notes", File.read(File.join(@temp_source, "README.md"))
    assert_not File.exist?(File.join(book_two_dest, "Book One.jpg"))
    assert_not File.exist?(File.join(request_dest, "Book One.m4b"))
  end

  test "keeps chapter-based audiobook files together when bundle splitting is enabled" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    File.write(File.join(@temp_source, "02 - audiobook.mp3"), "second chapter")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert_equal expected_dest, @book.reload.file_path
    assert File.exist?(File.join(expected_dest, "audiobook.mp3"))
    assert File.exist?(File.join(expected_dest, "02 - audiobook.mp3"))
  end

  test "imports every audio part and recognized covers while leaving release extras in the download" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    disc_one = File.join(@temp_source, "Disc 1")
    disc_two = File.join(@temp_source, "Disc 2")
    FileUtils.mkdir_p(disc_one)
    FileUtils.mkdir_p(disc_two)
    File.write(File.join(disc_one, "01.mp3"), "part one")
    File.write(File.join(disc_one, "02.mp3"), "part two")
    File.write(File.join(disc_two, "01.flac"), "part three")
    File.binwrite(File.join(@temp_source, "cover.jpg"), "cover bytes")
    File.binwrite(File.join(@temp_source, "folder.png"), "folder cover")
    File.binwrite(File.join(disc_one, "audiobook.jpg"), "disc image")
    File.write(File.join(@temp_source, "release.nfo"), "nfo")
    File.write(File.join(@temp_source, "readme.txt"), "notes")
    File.write(File.join(@temp_source, "bonus.pdf"), "not audio")

    PostProcessingJob.perform_now(@download.id)

    destination = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?, @request.issue_description
    assert_equal "part one", File.read(File.join(destination, "Disc 1", "01.mp3"))
    assert_equal "part two", File.read(File.join(destination, "Disc 1", "02.mp3"))
    assert_equal "part three", File.read(File.join(destination, "Disc 2", "01.flac"))
    assert_equal "cover bytes", File.binread(File.join(destination, "cover.jpg"))
    assert_equal "folder cover", File.binread(File.join(destination, "folder.png"))
    assert_not File.exist?(File.join(destination, "Disc 1", "audiobook.jpg"))
    assert_not File.exist?(File.join(destination, "release.nfo"))
    assert_not File.exist?(File.join(destination, "readme.txt"))
    assert_not File.exist?(File.join(destination, "bonus.pdf"))
    assert_not File.exist?(File.join(disc_one, "01.mp3"))
    assert_not File.exist?(File.join(@temp_source, "cover.jpg"))
    assert File.exist?(File.join(disc_one, "audiobook.jpg"))
    assert_equal "nfo", File.read(File.join(@temp_source, "release.nfo"))
    assert_equal "notes", File.read(File.join(@temp_source, "readme.txt"))
    assert_equal "not audio", File.read(File.join(@temp_source, "bonus.pdf"))
    assert File.directory?(@temp_source)
  end

  test "marks an audiobook release for attention when it has no audio files" do
    SettingsService.set(:audiobookshelf_url, "")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "readme.txt"), "notes")
    File.binwrite(File.join(@temp_source, "banner.jpg"), "\xFF\xD8\xFFpromo".b)
    File.binwrite(File.join(@temp_source, "cover.jpg"), "\xFF\xD8\xFFcover".b)

    PostProcessingJob.perform_now(@download.id)

    destination = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.attention_needed?
    assert_match(/no supported audiobook files/i, @request.issue_description)
    assert_not File.exist?(destination)
    assert File.exist?(File.join(@temp_source, "readme.txt"))
    assert File.exist?(File.join(@temp_source, "cover.jpg"))
  end

  test "imports an audio-only mp4 audiobook" do
    SettingsService.set(:audiobookshelf_url, "")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    source = File.join(@temp_source, "audiobook.mp4")
    write_audio_only_mp4(source)

    PostProcessingJob.perform_now(@download.id)

    destination = File.join(@temp_dest_base, @book.author, @book.title, "audiobook.mp4")
    assert @request.reload.completed?, @request.issue_description
    assert_equal File.binread(source), File.binread(destination)
  end

  test "imports an audio-only mp4 part mixed with another audiobook file" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, false)
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book.m4b"), "book audio")
    mp4 = File.join(@temp_source, "bonus.mp4")
    write_audio_only_mp4(mp4)

    PostProcessingJob.perform_now(@download.id)

    destination = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?, @request.issue_description
    assert_equal "book audio", File.read(File.join(destination, "Book.m4b"))
    assert_equal File.binread(mp4), File.binread(File.join(destination, "bonus.mp4"))
  end

  test "moves the matching voucher with an accepted aaxc file" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.binwrite(File.join(@temp_source, "Book.aaxc"), "encrypted audio")
    File.binwrite(File.join(@temp_source, "Book.voucher"), "voucher bytes")
    File.binwrite(File.join(@temp_source, "Extra.m4b"), "extra audio")
    File.binwrite(File.join(@temp_source, "Extra.voucher"), "m4b voucher")
    File.binwrite(File.join(@temp_source, "Other.voucher"), "unrelated voucher")

    PostProcessingJob.perform_now(@download.id)

    destination = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?, @request.issue_description
    assert_equal "encrypted audio", File.binread(File.join(destination, "Book.aaxc"))
    assert_equal "voucher bytes", File.binread(File.join(destination, "Book.voucher"))
    assert_equal "extra audio", File.binread(File.join(destination, "Extra.m4b"))
    assert_not File.exist?(File.join(destination, "Extra.voucher"))
    assert_not File.exist?(File.join(destination, "Other.voucher"))
    assert_not File.exist?(File.join(@temp_source, "Book.aaxc"))
    assert_not File.exist?(File.join(@temp_source, "Book.voucher"))
    assert_not File.exist?(File.join(@temp_source, "Extra.m4b"))
    assert_equal "m4b voucher", File.binread(File.join(@temp_source, "Extra.voucher"))
    assert_equal "unrelated voucher", File.binread(File.join(@temp_source, "Other.voucher"))
  end

  test "does not import a video mp4 as an audiobook" do
    SettingsService.set(:audiobookshelf_url, "")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book.m4b"), "book audio")
    write_video_mp4(File.join(@temp_source, "bonus.mp4"))

    PostProcessingJob.perform_now(@download.id)

    destination = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?, @request.issue_description
    assert_equal "book audio", File.read(File.join(destination, "Book.m4b"))
    assert_not File.exist?(File.join(destination, "bonus.mp4"))
    assert File.exist?(File.join(@temp_source, "bonus.mp4"))
  end

  test "imports a cover image named like the audiobook file" do
    SettingsService.set(:audiobookshelf_url, "")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Dune.m4b"), "dune audio")
    File.binwrite(File.join(@temp_source, "Dune.jpg"), "dune cover")
    File.binwrite(File.join(@temp_source, "cover.jpg"), "generic cover")
    File.binwrite(File.join(@temp_source, "banner.jpg"), "banner")
    File.write(File.join(@temp_source, "release.nfo"), "nfo")
    disc = File.join(@temp_source, "Disc 1")
    FileUtils.mkdir_p(disc)
    File.write(File.join(disc, "01.mp3"), "part")
    File.binwrite(File.join(disc, "01.jpg"), "part cover")
    File.binwrite(File.join(disc, "audiobook.jpg"), "unrelated")

    PostProcessingJob.perform_now(@download.id)

    destination = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?, @request.issue_description
    assert_equal "dune audio", File.read(File.join(destination, "Dune.m4b"))
    assert_equal "dune cover", File.binread(File.join(destination, "Dune.jpg"))
    assert_equal "generic cover", File.binread(File.join(destination, "cover.jpg"))
    assert_equal "part", File.read(File.join(destination, "Disc 1", "01.mp3"))
    assert_equal "part cover", File.binread(File.join(destination, "Disc 1", "01.jpg"))
    assert_not File.exist?(File.join(destination, "banner.jpg"))
    assert_not File.exist?(File.join(destination, "release.nfo"))
    assert_not File.exist?(File.join(destination, "Disc 1", "audiobook.jpg"))
    assert_equal "banner", File.binread(File.join(@temp_source, "banner.jpg"))
    assert_equal "nfo", File.read(File.join(@temp_source, "release.nfo"))
    assert_equal "unrelated", File.binread(File.join(disc, "audiobook.jpg"))
  end

  test "splits audiobook bundles into subfolders even when audiobook path template is blank" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_path_template, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book One.m4b"), "book one audio")
    File.write(File.join(@temp_source, "Book Two.m4b"), "book two audio")

    PostProcessingJob.perform_now(@download.id)

    book_one_dest = File.join(@temp_dest_base, "Book One")
    book_two_dest = File.join(@temp_dest_base, "Book Two")

    assert_equal book_two_dest, @book.reload.file_path
    assert File.exist?(File.join(book_one_dest, "Book One.m4b"))
    assert File.exist?(File.join(book_two_dest, "Book Two.m4b"))
    assert_not File.exist?(File.join(@temp_dest_base, "Book One.m4b"))
  end

  test "copies audiobook files directly to output folder when path template is blank" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_path_template, "")

    PostProcessingJob.perform_now(@download.id)

    assert_equal @temp_dest_base, @book.reload.file_path
    assert File.exist?(File.join(@temp_dest_base, "audiobook.mp3"))
    assert_not File.exist?(File.join(@temp_dest_base, @book.author, @book.title, "audiobook.mp3"))
  end

  test "copies ebook files directly to output folder when path template is blank" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "Dune.epub"))

    @book.update!(
      title: "Dune",
      author: "Frank Herbert",
      book_type: :ebook
    )

    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:ebook_path_template, "")
    SettingsService.set(:ebook_filename_template, "{author} - {title}")

    PostProcessingJob.perform_now(@download.id)

    imported_file = File.join(@temp_dest_base, "Frank Herbert - Dune.epub")
    assert_equal imported_file, @book.reload.file_path
    assert File.exist?(imported_file)
    assert_not File.exist?(File.join(@temp_dest_base, "Frank Herbert", "Dune", "Frank Herbert - Dune.epub"))
  end

  test "ebook and audiobook downloads share one folder on a shared root and template" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobook_output_path, @temp_dest_base)
    SettingsService.set(:ebook_path_template, "{series/}{seriesNum:00 - }{title}")
    SettingsService.set(:audiobook_path_template, "{series/}{seriesNum:00 - }{title}")
    SettingsService.set(:ebook_filename_template, "{author} - {title}")

    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "The Final Empire.epub"))
    @book.update!(
      title: "The Final Empire",
      author: "Brandon Sanderson",
      series: "Mistborn",
      series_position: "1",
      book_type: :ebook
    )

    PostProcessingJob.perform_now(@download.id)

    shared_folder = File.join(@temp_dest_base, "Mistborn", "01 - The Final Empire")
    ebook_file = File.join(shared_folder, "Brandon Sanderson - The Final Empire.epub")
    assert @request.reload.completed?, @request.issue_description
    assert_equal shared_folder, @book.reload.file_path
    assert File.exist?(ebook_file)

    audiobook = Book.create!(
      title: @book.title,
      author: @book.author,
      series: @book.series,
      series_position: @book.series_position,
      book_type: :audiobook
    )
    audio_request = Request.create!(
      book: audiobook,
      user: users(:one),
      status: :downloading
    )
    audio_source = File.join(@temp_download_base, "audio-source")
    FileUtils.mkdir_p(audio_source)
    File.write(File.join(audio_source, "audiobook.mp3"), "companion audio")
    audio_download = audio_request.downloads.create!(
      name: audiobook.title,
      size_bytes: 1024,
      status: :completed,
      download_path: audio_source,
      progress: 100
    )

    PostProcessingJob.perform_now(audio_download.id)

    assert audio_request.reload.completed?, audio_request.issue_description
    assert_equal shared_folder, audiobook.reload.file_path
    assert File.exist?(ebook_file)
    assert File.exist?(File.join(shared_folder, "audiobook.mp3"))
    assert_not File.exist?("#{shared_folder} (2)")
  end

  test "preserves original files for seeding" do
    VCR.turned_off do
      stub_audiobookshelf_library(@temp_dest_base)
      stub_audiobookshelf_scan

      original_file = File.join(@temp_source, "audiobook.mp3")
      assert File.exist?(original_file), "Source file should exist before processing"

      PostProcessingJob.perform_now(@download.id)

      assert File.exist?(original_file), "Source file should still exist after processing (copy, not move)"

      expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
      destination_file = File.join(expected_dest, "audiobook.mp3")
      assert File.exist?(destination_file), "Destination file should exist"
      refute_equal [ File.stat(original_file).dev, File.stat(original_file).ino ],
        [ File.stat(destination_file).dev, File.stat(destination_file).ino ]
    end
  end

  test "copy and reference imports do not run the hardlink identity probe" do
    SettingsService.set(:audiobookshelf_url, "")
    probe = ->(*) { flunk "the hardlink identity probe runs only when the import hardlinks" }
    source = File.join(@temp_source, "audiobook.mp3")
    destination = File.join(@temp_dest_base, @book.author, @book.title, "audiobook.mp3")

    FileCopyService.stub(:verify_hardlink_identity_support!, probe) do
      PostProcessingJob.perform_now(@download.id)
    end

    assert @request.reload.completed?, @request.issue_description
    assert File.file?(destination)
    refute_equal [ File.stat(source).dev, File.stat(source).ino ],
      [ File.stat(destination).dev, File.stat(destination).ino ]

    FileUtils.rm_rf(File.dirname(destination))
    @request.update!(status: :downloading, issue_description: nil)
    @download.update!(status: :completed, post_processing_job_id: nil)
    SettingsService.set(:completed_download_import_mode, "reference")

    FileCopyService.stub(:verify_hardlink_identity_support!, probe) do
      PostProcessingJob.perform_now(@download.id)
    end

    assert @request.reload.completed?, @request.issue_description
    assert File.symlink?(destination)
    assert_equal Pathname(source).expand_path.to_s, File.readlink(destination)
  end

  test "hardlink imports run the hardlink identity probe" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")
    probed = false
    real_probe = FileCopyService.method(:verify_hardlink_identity_support!)

    FileCopyService.stub(:verify_hardlink_identity_support!, ->(*arguments) {
      probed = true
      real_probe.call(*arguments)
    }) do
      PostProcessingJob.perform_now(@download.id)
    end

    assert probed
    assert @request.reload.completed?, @request.issue_description
    source = File.join(@temp_source, "audiobook.mp3")
    destination = File.join(@temp_dest_base, @book.author, @book.title, "audiobook.mp3")
    assert_equal [ File.stat(source).dev, File.stat(source).ino ],
      [ File.stat(destination).dev, File.stat(destination).ino ]
  end

  test "hardlinks directory imports and retains the source without scheduling cleanup" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")
    second_source = File.join(@temp_source, "second.mp3")
    File.write(second_source, "second audio content")

    output = FileCopyService.stub(:remove_source_tree, ->(*) { flunk "Hardlink imports must not schedule source cleanup" }) do
      capture_private_post_processing_logs do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    destination = File.join(@temp_dest_base, @book.author, @book.title)
    first_source = File.join(@temp_source, "audiobook.mp3")
    first_destination = File.join(destination, "audiobook.mp3")
    second_destination = File.join(destination, "second.mp3")

    assert @request.reload.completed?
    assert File.exist?(first_source)
    assert File.exist?(second_source)
    assert_equal [ File.stat(first_source).dev, File.stat(first_source).ino ],
      [ File.stat(first_destination).dev, File.stat(first_destination).ino ]
    assert_equal [ File.stat(second_source).dev, File.stat(second_source).ino ],
      [ File.stat(second_destination).dev, File.stat(second_destination).ino ]
    assert_includes output, "2 hardlinked, 0 copied after unsupported fallback, 0 reused"
  end

  test "hardlinks source aliases that share one inode" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")
    source_file = File.join(@temp_source, "audiobook.mp3")
    alias_source = File.join(@temp_source, "alternate-name.mp3")
    File.link(source_file, alias_source)

    output = capture_private_post_processing_logs do
      PostProcessingJob.perform_now(@download.id)
    end

    destination = File.join(@temp_dest_base, @book.author, @book.title)
    destination_file = File.join(destination, "audiobook.mp3")
    alias_destination = File.join(destination, "alternate-name.mp3")
    identity = [ File.stat(source_file).dev, File.stat(source_file).ino ]

    assert @request.reload.completed?
    assert File.exist?(source_file)
    assert File.exist?(alias_source)
    assert_equal identity, [ File.stat(destination_file).dev, File.stat(destination_file).ino ]
    assert_equal identity, [ File.stat(alias_destination).dev, File.stat(alias_destination).ino ]
    assert_includes output, "2 hardlinked, 0 copied after unsupported fallback, 0 reused"
  end

  test "hardlinks and renames a single file while retaining its source" do
    source_file = File.join(@temp_source, "Original Name.m4b")
    File.write(source_file, "single file audio content")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    @download.update!(download_path: source_file)

    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_filename_template, "{author} - {title}")
    SettingsService.set(:completed_download_import_mode, "hardlink")

    PostProcessingJob.perform_now(@download.id)

    destination_file = File.join(
      @temp_dest_base,
      @book.author,
      @book.title,
      "Test Author - Test Audiobook.m4b"
    )
    assert @request.reload.completed?
    assert File.exist?(source_file)
    assert_equal [ File.stat(source_file).dev, File.stat(source_file).ino ],
      [ File.stat(destination_file).dev, File.stat(destination_file).ino ]
  end

  test "falls back only for unsupported hardlinks and logs private aggregate counts" do
    secret_title = "PRIVATE HARDLINK TITLE #{SecureRandom.hex(8)}"
    secret_filename = "private-hardlink-file-#{SecureRandom.hex(8)}.mp3"
    source_file = File.join(@temp_source, secret_filename)
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(source_file, "fallback audio content")
    @book.update!(title: secret_title)

    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")

    output = FileCopyService.stub(:hardlink_noreplace, ->(*) {
      raise FileCopyService::HardlinkUnsupportedError, "unsupported at #{source_file}"
    }) do
      capture_private_post_processing_logs do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    destination_file = File.join(@temp_dest_base, @book.author, secret_title, secret_filename)
    assert @request.reload.completed?
    assert_equal "fallback audio content", File.binread(destination_file)
    assert File.exist?(source_file)
    refute_equal [ File.stat(source_file).dev, File.stat(source_file).ino ],
      [ File.stat(destination_file).dev, File.stat(destination_file).ino ]
    assert_includes output, "Hardlink unavailable for one file; falling back to a retained-source copy"
    assert_includes output, "0 hardlinked, 1 copied after unsupported fallback, 0 reused"
    refute_includes output, secret_title
    refute_includes output, secret_filename
    refute_includes output, @temp_source
    refute_includes output, @temp_dest_base
  end

  test "does not copy when hardlinking fails for a reason other than unsupported" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")

    FileCopyService.stub(:hardlink_noreplace, ->(*) { raise Errno::EACCES, "permission denied" }) do
      FileCopyService.stub(:cp_noreplace, ->(*) { flunk "Only unsupported hardlinks may fall back to copying" }) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.attention_needed?
    assert File.exist?(File.join(@temp_source, "audiobook.mp3"))
  end

  test "hardlink collisions use a suffix without replacing library content" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")
    destination = File.join(@temp_dest_base, @book.author, @book.title)
    FileUtils.mkdir_p(destination)
    existing = File.join(destination, "audiobook.mp3")
    File.write(existing, "existing library content")

    PostProcessingJob.perform_now(@download.id)

    source_file = File.join(@temp_source, "audiobook.mp3")
    imported_file = File.join(destination, "audiobook (2).mp3")
    assert @request.reload.completed?
    assert_equal "existing library content", File.binread(existing)
    assert_equal [ File.stat(source_file).dev, File.stat(source_file).ino ],
      [ File.stat(imported_file).dev, File.stat(imported_file).ino ]
    assert File.exist?(source_file)
  end

  test "suffixes an identical independent destination won after private hardlink creation" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")
    source_file = File.join(@temp_source, "audiobook.mp3")
    destination = File.join(@temp_dest_base, @book.author, @book.title)
    destination_file = File.join(destination, "audiobook.mp3")
    real_publish = FileCopyService.method(:publish_private_child_atomically_noreplace!)
    raced = false

    output = FileCopyService.stub(
      :publish_private_child_atomically_noreplace!,
      ->(parent, temporary, basename) {
        unless raced
          raced = true
          File.binwrite(File.join(destination, basename), "test audio content")
          raise Errno::EEXIST, basename
        end

        real_publish.call(parent, temporary, basename)
      }
    ) do
      FileCopyService.stub(:secure_library_file!, ->(*) { flunk "Hardlink-mode reuse must never chmod the destination" }) do
        capture_private_post_processing_logs do
          PostProcessingJob.perform_now(@download.id)
        end
      end
    end

    assert raced
    assert @request.reload.completed?
    assert_equal "test audio content", File.binread(destination_file)
    assert File.exist?(source_file)
    refute_equal [ File.stat(source_file).dev, File.stat(source_file).ino ],
      [ File.stat(destination_file).dev, File.stat(destination_file).ino ]
    suffixed_file = File.join(destination, "audiobook (2).mp3")
    assert_equal [ File.stat(source_file).dev, File.stat(source_file).ino ],
      [ File.stat(suffixed_file).dev, File.stat(suffixed_file).ino ]
    assert_empty Dir.children(destination).grep(/\A\.shelfarr-copy-/)
    assert_includes output, "1 hardlinked, 0 copied after unsupported fallback, 0 reused"
  end

  test "hardlink retries reuse the existing source inode" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")
    source_file = File.join(@temp_source, "audiobook.mp3")
    File.chmod(0o744, source_file)
    destination = File.join(@temp_dest_base, @book.author, @book.title)
    FileUtils.mkdir_p(destination)
    destination_file = File.join(destination, "audiobook.mp3")
    File.link(source_file, destination_file)

    output = FileCopyService.stub(:secure_library_file!, ->(*) { flunk "Hardlink-mode reuse must never chmod" }) do
      capture_private_post_processing_logs do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.completed?
    assert_equal [ File.stat(source_file).dev, File.stat(source_file).ino ],
      [ File.stat(destination_file).dev, File.stat(destination_file).ino ]
    assert_not File.exist?(File.join(destination, "audiobook (2).mp3"))
    assert_equal 0o744, File.stat(source_file).mode & 0o777
    assert_includes output, "0 hardlinked, 0 copied after unsupported fallback, 1 reused"
  end

  test "hardlink retries suffix an independent identical destination without chmod" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")
    source_file = File.join(@temp_source, "audiobook.mp3")
    File.chmod(0o744, source_file)
    destination = File.join(@temp_dest_base, @book.author, @book.title)
    FileUtils.mkdir_p(destination)
    destination_file = File.join(destination, "audiobook.mp3")
    File.binwrite(destination_file, "test audio content")
    File.chmod(0o777, destination_file)

    output = FileCopyService.stub(:secure_library_file!, ->(*) { flunk "Hardlink-mode reuse must never chmod the destination" }) do
      capture_private_post_processing_logs do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.completed?
    refute_equal [ File.stat(source_file).dev, File.stat(source_file).ino ],
      [ File.stat(destination_file).dev, File.stat(destination_file).ino ]
    suffixed_file = File.join(destination, "audiobook (2).mp3")
    assert_equal [ File.stat(source_file).dev, File.stat(source_file).ino ],
      [ File.stat(suffixed_file).dev, File.stat(suffixed_file).ino ]
    assert_equal 0o744, File.stat(source_file).mode & 0o777
    assert_equal 0o777, File.stat(destination_file).mode & 0o777
    assert_includes output, "1 hardlinked, 0 copied after unsupported fallback, 0 reused"
  end

  test "reference retry reuses a native target match when File.readlink fails" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "reference")
    source = File.join(@temp_source, "audiobook.mp3")
    destination = File.join(@temp_dest_base, @book.author, @book.title)
    FileUtils.mkdir_p(destination)
    referenced = File.join(destination, "audiobook.mp3")
    File.symlink(Pathname(source).expand_path.to_s, referenced)

    File.stub(:readlink, ->(*) { raise Errno::EIO, "simulated CIFS disagreement" }) do
      PostProcessingJob.perform_now(@download.id)
    end

    assert @request.reload.completed?, @request.issue_description
    assert_equal Pathname(source).expand_path.to_s, File.readlink(referenced)
    assert_not File.exist?(File.join(destination, "audiobook (2).mp3"))
    root = @book.reload.reference_target_roots.find do |candidate|
      candidate.path.to_s == Pathname(@temp_download_base).realpath.to_s
    end
    assert root
    root_stat = File.lstat(@temp_download_base)
    assert_equal [ root_stat.dev, root_stat.ino ], [ root.device, root.inode ]
  end

  test "reference mode imports a top-level source symlink to its final target" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "reference")
    FileUtils.rm_rf(@temp_source)
    target_directory = File.join(@temp_download_base, "debrid-content")
    target = File.join(target_directory, "remote-audiobook.mp3")
    staging = File.join(@temp_download_base, "staged-audiobook.mp3")
    FileUtils.mkdir_p(target_directory)
    File.binwrite(target, "remote audiobook content")
    File.symlink(target, staging)
    @download.update!(download_path: staging)

    PostProcessingJob.perform_now(@download.id)

    referenced = File.join(
      @temp_dest_base,
      @book.author,
      @book.title,
      PathTemplateService.build_filename(@book, ".mp3")
    )
    assert @request.reload.completed?, @request.issue_description
    assert File.symlink?(referenced)
    assert_equal Pathname(target).realpath.to_s, File.readlink(referenced)
    assert File.symlink?(staging), "reference imports must not clean up the staging link"
    File.unlink(staging)
    assert_equal "remote audiobook content", File.binread(referenced)
  end

  test "reference mode validates and imports a relative top-level ebook symlink" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:completed_download_import_mode, "reference")
    @book.update!(book_type: :ebook)
    FileUtils.rm_rf(@temp_source)
    staging_directory = File.join(@temp_download_base, "staging")
    target = File.join(@temp_download_base, "debrid-content", "remote-book.epub")
    staging = File.join(staging_directory, "staged-book.epub")
    FileUtils.mkdir_p([ staging_directory, File.dirname(target) ])
    File.binwrite(target, "PK\x03\x04remote ebook content")
    File.symlink(File.join("..", "debrid-content", "remote-book.epub"), staging)
    @download.update!(download_path: staging)

    PostProcessingJob.perform_now(@download.id)

    referenced = File.join(
      @temp_dest_base,
      @book.author,
      @book.title,
      PathTemplateService.build_filename(@book, ".epub")
    )
    assert @request.reload.completed?, @request.issue_description
    assert_equal Pathname(target).realpath.to_s, File.readlink(referenced)
    assert_equal "PK\x03\x04remote ebook content", File.binread(referenced)
  end

  test "reference mode authorizes a final target under the download client root" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "reference")
    content_root = Dir.mktmpdir("debrid-client-content")
    target = File.join(content_root, "remote-audiobook.mp3")
    staging = File.join(@temp_download_base, "client-staged-audiobook.mp3")
    File.binwrite(target, "client-root audiobook content")
    File.symlink(target, staging)
    client = DownloadClient.create!(
      name: "Debrid content mount",
      client_type: "deluge",
      url: "http://localhost:8112",
      password: "deluge",
      download_path: content_root
    )
    @download.update!(download_path: staging, download_client: client)

    PostProcessingJob.perform_now(@download.id)

    referenced = File.join(
      @temp_dest_base,
      @book.author,
      @book.title,
      PathTemplateService.build_filename(@book, ".mp3")
    )
    assert @request.reload.completed?, @request.issue_description
    assert_equal Pathname(target).realpath.to_s, File.readlink(referenced)
    assert_equal "client-root audiobook content", File.binread(referenced)
    assert_equal [ Pathname(content_root).realpath.to_s ],
      @book.reload.reference_target_roots.map { |root| root.path.to_s }
  ensure
    FileUtils.rm_rf(content_root)
  end

  test "reference mode authorizes a top-level target under a symlinked download client root" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "reference")
    content_parent = Dir.mktmpdir("symlinked-debrid-root")
    real_content_root = File.join(content_parent, "real-debrid-content")
    configured_content_root = File.join(content_parent, "configured-debrid-content")
    target = File.join(configured_content_root, "remote-audiobook.mp3")
    staging = File.join(@temp_download_base, "client-staged-symlinked-root.mp3")
    FileUtils.mkdir_p(real_content_root)
    File.symlink(real_content_root, configured_content_root)
    File.binwrite(File.join(real_content_root, "remote-audiobook.mp3"), "client-root audiobook content")
    File.symlink(target, staging)
    client = DownloadClient.create!(
      name: "Symlinked debrid content mount",
      client_type: "deluge",
      url: "http://localhost:8112",
      password: "deluge",
      download_path: configured_content_root
    )
    @download.update!(download_path: staging, download_client: client)

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.completed?, @request.issue_description
    root = @book.reload.reference_target_roots.sole
    root_stat = File.lstat(real_content_root)
    assert_equal Pathname(real_content_root).realpath.to_s, root.path.to_s
    assert_equal [ root_stat.dev, root_stat.ino ], [ root.device, root.inode ]
  ensure
    FileUtils.rm_rf(content_parent) if content_parent
  end

  test "reference mode imports a Decypharr directory containing immediate symlink leaves" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "reference")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    content_root = Dir.mktmpdir("decypharr-content")
    target_directory = File.join(content_root, "__all__", "release-hash")
    target = File.join(target_directory, "remote-audiobook.m4b")
    FileUtils.mkdir_p(target_directory)
    File.binwrite(target, "decypharr mounted audio")
    File.symlink(target, File.join(@temp_source, "remote-audiobook.m4b"))
    client = DownloadClient.create!(
      name: "Decypharr directory source",
      client_type: "decypharr",
      url: "http://localhost:8282",
      username: "http://shelfarr:3000",
      password: "Password123!",
      download_path: content_root
    )
    @download.update!(download_client: client)

    PostProcessingJob.perform_now(@download.id)

    referenced = File.join(
      @temp_dest_base,
      @book.author,
      @book.title,
      "remote-audiobook.m4b"
    )
    assert @request.reload.completed?, @request.issue_description
    assert File.symlink?(referenced)
    assert_equal Pathname(target).realpath.to_s, File.readlink(referenced)
    assert_equal "decypharr mounted audio", File.binread(referenced)
    assert File.symlink?(File.join(@temp_source, "remote-audiobook.m4b"))
    assert_equal [ Pathname(content_root).realpath.to_s ],
      @book.reload.reference_target_roots.map { |root| root.path.to_s }
  ensure
    FileUtils.rm_rf(content_root)
  end

  test "reference retry suffixes a mismatched symlink" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "reference")
    source = File.join(@temp_source, "audiobook.mp3")
    destination = File.join(@temp_dest_base, @book.author, @book.title)
    FileUtils.mkdir_p(destination)
    referenced = File.join(destination, "audiobook.mp3")
    File.symlink("/different/source.mp3", referenced)

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.completed?
    assert_equal "/different/source.mp3", File.readlink(referenced)
    assert_equal Pathname(source).expand_path.to_s,
      File.readlink(File.join(destination, "audiobook (2).mp3"))
  end

  test "reference EEXIST reconciliation reuses the concurrent native target match" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "reference")
    destination = File.join(@temp_dest_base, @book.author, @book.title)
    attempts = 0
    concurrent_publication = lambda do |source, target, **|
      attempts += 1
      File.symlink(Pathname(source).expand_path.to_s, target)
      raise Errno::EEXIST, target
    end

    FileCopyService.stub(:reference_noreplace, concurrent_publication) do
      PostProcessingJob.perform_now(@download.id)
    end

    assert_equal 1, attempts
    assert @request.reload.completed?
    assert File.symlink?(File.join(destination, "audiobook.mp3"))
    assert_not File.exist?(File.join(destination, "audiobook (2).mp3"))
  end

  test "hardlink retry reuses a secure fallback copy after interruption" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")
    source_file = File.join(@temp_source, "audiobook.mp3")
    destination = File.join(@temp_dest_base, @book.author, @book.title)
    destination_file = File.join(destination, "audiobook.mp3")
    hardlink_attempts = 0
    first_job = PostProcessingJob.new(@download.id)

    output = FileCopyService.stub(:hardlink_noreplace, ->(*) {
      hardlink_attempts += 1
      raise FileCopyService::HardlinkUnsupportedError, "simulated unsupported hardlink"
    }) do
      first_job.stub(:finalize_acquisition!, ->(*) { raise Interrupt, "simulated interruption" }) do
        assert_raises(Interrupt) { first_job.perform_now }
      end

      assert @request.reload.processing?
      assert_equal first_job.job_id, @download.reload.post_processing_job_id
      assert_equal 0o640, File.stat(destination_file).mode & 0o777

      retry_job = PostProcessingJob.new(@download.id, 0, first_job.job_id)
      FileCopyService.stub(:secure_library_file!, ->(*) { flunk "Hardlink-mode retry must never chmod" }) do
        capture_private_post_processing_logs do
          retry_job.perform_now
        end
      end
    end

    assert_equal 1, hardlink_attempts
    assert @request.reload.completed?
    assert File.exist?(source_file)
    assert_equal "test audio content", File.binread(destination_file)
    assert_not File.exist?(File.join(destination, "audiobook (2).mp3"))
    assert_includes output, "0 hardlinked, 0 copied after unsupported fallback, 1 reused"
  end

  test "hardlink retry reuses a synthetic-mode fallback copy after interruption" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")
    source_file = File.join(@temp_source, "audiobook.mp3")
    destination = File.join(@temp_dest_base, @book.author, @book.title)
    destination_file = File.join(destination, "audiobook.mp3")
    hardlink_attempts = 0
    first_job = PostProcessingJob.new(@download.id)

    output = with_synthetic_library_modes(
      root: @temp_dest_base,
      file_mode: 0o666,
      directory_mode: 0o777
    ) do
      FileCopyService.stub(:hardlink_noreplace, ->(*) {
        hardlink_attempts += 1
        raise FileCopyService::HardlinkUnsupportedError, "simulated unsupported hardlink"
      }) do
        first_job.stub(:finalize_acquisition!, ->(*) { raise Interrupt, "simulated interruption" }) do
          assert_raises(Interrupt) { first_job.perform_now }
        end

        assert_equal 0o666, File.stat(destination_file).mode & 0o7777

        retry_job = PostProcessingJob.new(@download.id, 0, first_job.job_id)
        capture_private_post_processing_logs do
          retry_job.perform_now
        end
      end
    end

    assert_equal 1, hardlink_attempts
    assert @request.reload.completed?
    assert File.exist?(source_file)
    assert_equal "test audio content", File.binread(destination_file)
    assert_not File.exist?(File.join(destination, "audiobook (2).mp3"))
    assert_includes output, "0 hardlinked, 0 copied after unsupported fallback, 1 reused"
  end

  test "hardlinks a shared sidecar into each split bundle destination" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    SettingsService.set(:completed_download_import_mode, "hardlink")
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    book_one_source = File.join(@temp_source, "Book One.m4b")
    book_two_source = File.join(@temp_source, "Book Two.m4b")
    cover_source = File.join(@temp_source, "cover.png")
    File.write(book_one_source, "book one audio")
    File.write(book_two_source, "book two audio")
    File.write(cover_source, "shared cover")

    output = capture_private_post_processing_logs do
      PostProcessingJob.perform_now(@download.id)
    end

    book_one_destination = File.join(@temp_dest_base, @book.author, "Book One")
    book_two_destination = File.join(@temp_dest_base, @book.author, "Book Two")
    book_one_file = File.join(book_one_destination, "Book One.m4b")
    book_two_file = File.join(book_two_destination, "Book Two.m4b")
    book_one_cover = File.join(book_one_destination, "cover.png")
    book_two_cover = File.join(book_two_destination, "cover.png")

    assert @request.reload.completed?
    assert_equal [ File.stat(book_one_source).dev, File.stat(book_one_source).ino ],
      [ File.stat(book_one_file).dev, File.stat(book_one_file).ino ]
    assert_equal [ File.stat(book_two_source).dev, File.stat(book_two_source).ino ],
      [ File.stat(book_two_file).dev, File.stat(book_two_file).ino ]
    cover_identity = [ File.stat(cover_source).dev, File.stat(cover_source).ino ]
    assert_equal cover_identity, [ File.stat(book_one_cover).dev, File.stat(book_one_cover).ino ]
    assert_equal cover_identity, [ File.stat(book_two_cover).dev, File.stat(book_two_cover).ino ]
    assert File.exist?(book_one_source)
    assert File.exist?(book_two_source)
    assert File.exist?(cover_source)
    assert_includes output, "4 hardlinked, 0 copied after unsupported fallback, 0 reused"
  end

  test "copies a repeated shared sidecar after its second hardlink is unsupported" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    SettingsService.set(:completed_download_import_mode, "hardlink")
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    book_one_source = File.join(@temp_source, "Book One.m4b")
    book_two_source = File.join(@temp_source, "Book Two.m4b")
    cover_source = File.join(@temp_source, "cover.png")
    File.write(book_one_source, "book one audio")
    File.write(book_two_source, "book two audio")
    File.write(cover_source, "shared cover")
    real_hardlink = FileCopyService.method(:hardlink_noreplace)
    cover_attempts = 0

    output = FileCopyService.stub(:hardlink_noreplace, ->(source, destination, **options) {
      if source == cover_source
        cover_attempts += 1
        if cover_attempts == 2
          raise FileCopyService::HardlinkUnsupportedError, "simulated unsupported second link"
        end
      end

      real_hardlink.call(source, destination, **options)
    }) do
      capture_private_post_processing_logs do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    book_one_destination = File.join(@temp_dest_base, @book.author, "Book One")
    book_two_destination = File.join(@temp_dest_base, @book.author, "Book Two")
    book_one_cover = File.join(book_one_destination, "cover.png")
    book_two_cover = File.join(book_two_destination, "cover.png")
    cover_identity = [ File.stat(cover_source).dev, File.stat(cover_source).ino ]

    assert @request.reload.completed?
    assert_equal 2, cover_attempts
    assert_equal cover_identity, [ File.stat(book_one_cover).dev, File.stat(book_one_cover).ino ]
    refute_equal cover_identity, [ File.stat(book_two_cover).dev, File.stat(book_two_cover).ino ]
    assert_equal "shared cover", File.binread(book_two_cover)
    assert File.exist?(cover_source)
    assert_includes output, "3 hardlinked, 1 copied after unsupported fallback, 0 reused"
  end

  test "moves directory imports when enabled" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")

    original_file = File.join(@temp_source, "audiobook.mp3")
    assert File.exist?(original_file), "Source file should exist before processing"

    FileCopyService.stub(:mv, ->(*) { flunk "Directory imports should copy entries, not move them individually" }) do
      PostProcessingJob.perform_now(@download.id)
    end

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert File.exist?(File.join(expected_dest, "audiobook.mp3")), "Destination file should exist"
    assert_not File.exist?(original_file), "Source file should be removed after successful import"
    assert_not File.exist?(@temp_source), "Source download folder should be removed after successful import"
  end

  test "directory move keeps torrent ownership until the pending source deletion finishes" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    nested = File.join(@temp_source, "Disc One")
    FileUtils.mkdir_p(nested)
    File.write(File.join(nested, "chapter.mp3"), "chapter audio")
    client = DownloadClient.create!(
      name: "Directory move ownership",
      client_type: "transmission",
      url: "http://localhost:9091",
      username: "transmission",
      password: "transmission"
    )
    external_id = "ab" * 20
    @download.update!(
      download_client: client,
      download_type: "torrent",
      external_id: external_id
    )
    job = PostProcessingJob.new(@download.id)
    observed = {}
    original_removal = job.method(:remove_import_source)

    job.stub(:remove_import_source, lambda { |source_cleanup|
      download = @download.reload
      observed[:released_at] = download.external_id_released_at
      observed[:cleanup_state] = download.post_processing_cleanup_state
      observed[:owner_id] = DownloadJob.new.send(
        :other_download_with_external_id,
        external_id,
        0,
        download_client_id: client.id
      )&.id
      original_removal.call(source_cleanup)
    }) do
      job.perform_now
    end

    assert_nil observed[:released_at], "pending directory deletion should keep the client id"
    assert observed[:cleanup_state].present?, "pending directory deletion should be a live claim"
    assert_equal @download.id, observed[:owner_id]
    assert_not File.exist?(@temp_source)
    assert_nil @download.reload.post_processing_cleanup_state
    assert_not_nil @download.external_id_released_at
    assert_nil DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )
  end

  test "directory move recovery finishes pending source deletion before releasing ownership" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    nested = File.join(@temp_source, "Disc One")
    FileUtils.mkdir_p(nested)
    File.write(File.join(nested, "chapter.mp3"), "chapter audio")
    client = DownloadClient.create!(
      name: "Directory move recovery",
      client_type: "transmission",
      url: "http://localhost:9091",
      username: "transmission",
      password: "transmission"
    )
    external_id = "cd" * 20
    @download.update!(
      download_client: client,
      download_type: "torrent",
      external_id: external_id
    )
    job = PostProcessingJob.new(@download.id)

    job.stub(:remove_import_source, ->(*) { raise Interrupt, "simulated post-commit interruption" }) do
      assert_raises(Interrupt) { job.perform_now }
    end

    assert @request.reload.completed?
    assert File.exist?(@temp_source)
    assert @download.reload.post_processing_cleanup_state.present?
    assert_nil @download.external_id_released_at
    assert_equal @download.id, DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )&.id

    PostProcessingRecoveryJob.perform_now

    assert_not File.exist?(@temp_source)
    assert_nil @download.reload.post_processing_cleanup_state
    assert_not_nil @download.external_id_released_at
    assert_nil DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )
  end

  test "directory move recovery resumes cleanup interrupted after quarantine" do
    external_id = "ef" * 20
    client = interrupt_directory_move_before_source_deletion(external_id: external_id)
    source_stat = File.stat(@temp_source)
    quarantine = File.join(
      @temp_download_base,
      ".shelfarr-remove-#{source_stat.dev.to_s(16)}-#{source_stat.ino.to_s(16)}"
    )
    File.rename(@temp_source, quarantine)
    File.unlink(File.join(quarantine, "Disc One", "chapter.mp3"))
    assert @request.post_processing_recovery_pending?
    assert @book.post_processing_recovery_pending?

    PostProcessingRecoveryJob.perform_now

    assert_not File.exist?(@temp_source)
    assert_not File.exist?(quarantine)
    assert_empty Dir.glob(File.join(@temp_download_base, ".shelfarr-remove-*"))
    assert_nil @download.reload.post_processing_cleanup_state
    assert_not_nil @download.external_id_released_at
    assert_not @request.reload.post_processing_recovery_pending?
    assert_not @book.reload.post_processing_recovery_pending?
    assert_nil DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )
    assert_nothing_raised { @request.destroy! }
    assert_nothing_raised { @book.destroy! }
  end

  test "directory move recovery releases the cleanup claim when deletion finished first" do
    external_id = "91" * 20
    client = interrupt_directory_move_before_source_deletion(external_id: external_id)
    FileUtils.rm_rf(@temp_source)
    assert @request.post_processing_recovery_pending?
    assert @book.post_processing_recovery_pending?
    assert_equal @download.id, DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )&.id

    PostProcessingRecoveryJob.perform_now

    assert_nil @download.reload.post_processing_cleanup_state
    assert_not_nil @download.external_id_released_at
    assert_not @request.reload.post_processing_recovery_pending?
    assert_not @book.reload.post_processing_recovery_pending?
    assert_nil DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )
    assert_nothing_raised { @request.destroy! }
    assert_nothing_raised { @book.destroy! }
  end

  test "directory move recovery releases the cleanup claim when a symlink replaces a finished source" do
    external_id = "a7" * 20
    client = interrupt_directory_move_before_source_deletion(external_id: external_id)
    source_stat = File.stat(@temp_source)
    quarantine = File.join(
      @temp_download_base,
      ".shelfarr-remove-#{source_stat.dev.to_s(16)}-#{source_stat.ino.to_s(16)}"
    )
    library = File.join(@temp_dest_base, @book.author, @book.title)
    File.rename(@temp_source, quarantine)
    FileUtils.rm_rf(quarantine)
    File.symlink(library, @temp_source)
    assert @request.post_processing_recovery_pending?
    assert @book.post_processing_recovery_pending?

    PostProcessingRecoveryJob.perform_now

    assert File.symlink?(@temp_source)
    assert_equal library, File.readlink(@temp_source)
    assert_equal "test audio content", File.binread(File.join(library, "audiobook.mp3"))
    assert_equal "chapter audio", File.binread(File.join(library, "Disc One", "chapter.mp3"))
    assert_not File.exist?(quarantine)
    assert_nil @download.reload.post_processing_cleanup_state
    assert_not_nil @download.external_id_released_at
    assert_not @request.reload.post_processing_recovery_pending?
    assert_not @book.reload.post_processing_recovery_pending?
    assert_nil DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )
    assert_nothing_raised { @request.destroy! }
    assert_nothing_raised { @book.destroy! }
  end

  test "directory move recovery restores an owned quarantine when an imported file changed" do
    external_id = "b8" * 20
    client = interrupt_directory_move_before_source_deletion(external_id: external_id)
    source_stat = File.stat(@temp_source)
    quarantine = File.join(
      @temp_download_base,
      ".shelfarr-remove-#{source_stat.dev.to_s(16)}-#{source_stat.ino.to_s(16)}"
    )
    File.rename(@temp_source, quarantine)
    File.unlink(File.join(quarantine, "Disc One", "chapter.mp3"))
    library_file = File.join(@temp_dest_base, @book.author, @book.title, "audiobook.mp3")
    File.binwrite(library_file, "tagged by the operator")
    assert @request.post_processing_recovery_pending?

    PostProcessingRecoveryJob.perform_now

    assert_not File.exist?(quarantine)
    assert File.directory?(@temp_source)
    assert_equal "test audio content", File.binread(File.join(@temp_source, "audiobook.mp3"))
    assert_not File.exist?(File.join(@temp_source, "Disc One", "chapter.mp3"))
    assert_equal "tagged by the operator", File.binread(library_file)
    assert_nil @download.reload.post_processing_cleanup_state
    assert_not_nil @download.external_id_released_at
    assert_not @request.reload.post_processing_recovery_pending?
    assert_not @book.reload.post_processing_recovery_pending?
    assert_nil DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )
    assert_nothing_raised { @request.destroy! }
    assert_nothing_raised { @book.destroy! }
  end

  test "directory move recovery keeps the cleanup claim until an owned quarantine can be restored" do
    external_id = "c9" * 20
    client = interrupt_directory_move_before_source_deletion(external_id: external_id)
    source_stat = File.stat(@temp_source)
    quarantine = File.join(
      @temp_download_base,
      ".shelfarr-remove-#{source_stat.dev.to_s(16)}-#{source_stat.ino.to_s(16)}"
    )
    File.rename(@temp_source, quarantine)
    File.unlink(File.join(quarantine, "audiobook.mp3"))
    FileUtils.mkdir_p(@temp_source)
    File.binwrite(File.join(@temp_source, "new-download.mp3"), "new download")
    library_file = File.join(@temp_dest_base, @book.author, @book.title, "audiobook.mp3")
    File.binwrite(library_file, "tagged by the operator")

    PostProcessingRecoveryJob.perform_now

    assert File.directory?(quarantine)
    assert_equal "chapter audio", File.binread(File.join(quarantine, "Disc One", "chapter.mp3"))
    assert_equal "new download", File.binread(File.join(@temp_source, "new-download.mp3"))
    assert_equal "tagged by the operator", File.binread(library_file)
    assert @download.reload.post_processing_cleanup_state.present?
    assert_nil @download.external_id_released_at
    assert @request.reload.post_processing_recovery_pending?
    assert @book.reload.post_processing_recovery_pending?
    assert_equal @download.id, DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )&.id
    assert_raises(ActiveRecord::RecordNotDestroyed) { @request.destroy! }
    assert_raises(ActiveRecord::RecordNotDestroyed) { @book.reload.destroy! }
  end

  test "directory move recovery releases the cleanup claim when the source parent is already gone" do
    external_id = "d4" * 20
    client = interrupt_directory_move_before_source_deletion(external_id: external_id)
    library_file = File.join(@temp_dest_base, @book.author, @book.title, "audiobook.mp3")
    File.binwrite(library_file, "tagged by the operator")
    FileUtils.rm_rf(@temp_download_base)

    PostProcessingRecoveryJob.perform_now

    assert_equal "tagged by the operator", File.binread(library_file)
    assert_nil @download.reload.post_processing_cleanup_state
    assert_not_nil @download.external_id_released_at
    assert_not @request.reload.post_processing_recovery_pending?
    assert_not @book.reload.post_processing_recovery_pending?
    assert_nil DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )
    assert_nothing_raised { @request.destroy! }
    assert_nothing_raised { @book.destroy! }
  end

  test "directory move recovery releases ownership when the source parent is gone and the library is unchanged" do
    external_id = "e6" * 20
    client = interrupt_directory_move_before_source_deletion(external_id: external_id)
    library = File.join(@temp_dest_base, @book.author, @book.title)
    library_audio = File.binread(File.join(library, "audiobook.mp3"))
    library_chapter = File.binread(File.join(library, "Disc One", "chapter.mp3"))
    FileUtils.rm_rf(@temp_download_base)
    assert_not File.exist?(@temp_download_base)

    PostProcessingRecoveryJob.perform_now

    assert_equal library_audio, File.binread(File.join(library, "audiobook.mp3"))
    assert_equal library_chapter, File.binread(File.join(library, "Disc One", "chapter.mp3"))
    assert_nil @download.reload.post_processing_cleanup_state
    assert_not_nil @download.external_id_released_at
    assert_not @request.reload.post_processing_recovery_pending?
    assert_not @book.reload.post_processing_recovery_pending?
    assert_nil DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )
    assert_nothing_raised { @request.destroy! }
    assert_nothing_raised { @book.destroy! }
  end

  test "directory move recovery keeps ownership when deletion raises ENOENT inside an owned quarantine" do
    external_id = "e7" * 20
    client = interrupt_directory_move_before_source_deletion(external_id: external_id)
    source_stat = File.stat(@temp_source)
    quarantine = File.join(
      @temp_download_base,
      ".shelfarr-remove-#{source_stat.dev.to_s(16)}-#{source_stat.ino.to_s(16)}"
    )
    File.rename(@temp_source, quarantine)
    child_quarantine = ".shelfarr-remove-child-#{SecureRandom.hex(16)}"
    File.rename(
      File.join(quarantine, "audiobook.mp3"),
      File.join(quarantine, child_quarantine)
    )

    FileCopyService.stub(:native_unlinkat, ->(*) { raise Errno::ENOENT, "missing child" }) do
      PostProcessingRecoveryJob.perform_now
    end

    assert File.directory?(quarantine)
    assert_equal "test audio content", File.binread(File.join(quarantine, child_quarantine))
    assert_includes files_under(quarantine).map { |path| File.binread(path) }, "chapter audio"
    assert @download.reload.post_processing_cleanup_state.present?
    assert_nil @download.external_id_released_at
    assert @request.reload.post_processing_recovery_pending?
    assert @book.reload.post_processing_recovery_pending?
    assert_equal @download.id, DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )&.id
    assert_raises(ActiveRecord::RecordNotDestroyed) { @request.destroy! }
    assert_raises(ActiveRecord::RecordNotDestroyed) { @book.reload.destroy! }
  end

  test "directory move recovery restores quarantined child names when an imported file changed" do
    external_id = "e8" * 20
    client = interrupt_directory_move_before_source_deletion(external_id: external_id)
    source_stat = File.stat(@temp_source)
    quarantine = File.join(
      @temp_download_base,
      ".shelfarr-remove-#{source_stat.dev.to_s(16)}-#{source_stat.ino.to_s(16)}"
    )
    File.rename(@temp_source, quarantine)
    nested_quarantine = File.join(quarantine, ".shelfarr-remove-child-#{SecureRandom.hex(16)}")
    File.rename(File.join(quarantine, "Disc One"), nested_quarantine)
    File.rename(
      File.join(nested_quarantine, "chapter.mp3"),
      File.join(nested_quarantine, ".shelfarr-remove-child-#{SecureRandom.hex(16)}")
    )
    File.rename(
      File.join(quarantine, "audiobook.mp3"),
      File.join(quarantine, ".shelfarr-remove-child-#{SecureRandom.hex(16)}")
    )
    library_file = File.join(@temp_dest_base, @book.author, @book.title, "audiobook.mp3")
    File.binwrite(library_file, "tagged by the operator")

    PostProcessingRecoveryJob.perform_now

    assert_not File.exist?(quarantine)
    assert_equal [ "Disc One", "audiobook.mp3" ], Dir.children(@temp_source).sort
    assert_equal [ "chapter.mp3" ], Dir.children(File.join(@temp_source, "Disc One"))
    assert_equal "test audio content", File.binread(File.join(@temp_source, "audiobook.mp3"))
    assert_equal "chapter audio", File.binread(File.join(@temp_source, "Disc One", "chapter.mp3"))
    assert_equal "tagged by the operator", File.binread(library_file)
    assert_nil @download.reload.post_processing_cleanup_state
    assert_not_nil @download.external_id_released_at
    assert_not @request.reload.post_processing_recovery_pending?
    assert_not @book.reload.post_processing_recovery_pending?
    assert_nil DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )
    assert_nothing_raised { @request.destroy! }
    assert_nothing_raised { @book.destroy! }
  end

  test "directory move recovery keeps ownership when a child quarantine does not match the source" do
    external_id = "e9" * 20
    client = interrupt_directory_move_before_source_deletion(external_id: external_id)
    source_stat = File.stat(@temp_source)
    quarantine = File.join(
      @temp_download_base,
      ".shelfarr-remove-#{source_stat.dev.to_s(16)}-#{source_stat.ino.to_s(16)}"
    )
    File.rename(@temp_source, quarantine)
    foreign_name = ".shelfarr-remove-child-#{SecureRandom.hex(16)}"
    File.binwrite(File.join(quarantine, foreign_name), "foreign bytes")
    library_file = File.join(@temp_dest_base, @book.author, @book.title, "audiobook.mp3")
    File.binwrite(library_file, "tagged by the operator")

    PostProcessingRecoveryJob.perform_now

    assert File.directory?(quarantine)
    assert_not File.exist?(@temp_source)
    assert_equal "foreign bytes", File.binread(File.join(quarantine, foreign_name))
    assert_equal "test audio content", File.binread(File.join(quarantine, "audiobook.mp3"))
    assert_equal "chapter audio", File.binread(File.join(quarantine, "Disc One", "chapter.mp3"))
    assert_equal "tagged by the operator", File.binread(library_file)
    assert @download.reload.post_processing_cleanup_state.present?
    assert_nil @download.external_id_released_at
    assert @request.reload.post_processing_recovery_pending?
    assert @book.reload.post_processing_recovery_pending?
    assert_equal @download.id, DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )&.id
    assert_raises(ActiveRecord::RecordNotDestroyed) { @request.destroy! }
    assert_raises(ActiveRecord::RecordNotDestroyed) { @book.reload.destroy! }
  end

  test "directory move recovery keeps the cleanup claim when the download filesystem is not mounted" do
    category = File.join(@temp_download_base, "shelfarr")
    nested_source = File.join(category, "Book")
    FileUtils.mkdir_p(category)
    FileUtils.mv(@temp_source, nested_source)
    @temp_source = nested_source
    @download.update!(download_path: @temp_source)
    external_id = "f1" * 20
    client = interrupt_directory_move_before_source_deletion(external_id: external_id)
    source_stat = File.stat(@temp_source)
    quarantine_name = ".shelfarr-remove-#{source_stat.dev.to_s(16)}-#{source_stat.ino.to_s(16)}"
    quarantine = File.join(category, quarantine_name)
    File.rename(@temp_source, quarantine)
    original_state = @download.reload.post_processing_cleanup_state
    hidden_disk = Dir.mktmpdir("unmounted-download")
    preserved = File.join(hidden_disk, "shelfarr")
    FileUtils.mv(category, preserved)
    payload = JSON.parse(original_state)
    # The mountpoint is still here, on a different device than the snapshot.
    payload["source_root"]["parent_device"] = File.stat(@temp_download_base).dev + 1
    @download.update!(post_processing_cleanup_state: JSON.generate(payload))
    assert File.directory?(@temp_download_base)
    assert_not File.exist?(category)

    PostProcessingRecoveryJob.perform_now

    assert File.directory?(File.join(preserved, quarantine_name))
    assert_equal "chapter audio", File.binread(File.join(preserved, quarantine_name, "Disc One", "chapter.mp3"))
    assert @download.reload.post_processing_cleanup_state.present?
    assert_nil @download.external_id_released_at
    assert @request.reload.post_processing_recovery_pending?
    assert_equal @download.id, DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )&.id

    FileUtils.mv(preserved, category)
    @download.update!(post_processing_cleanup_state: original_state)
    PostProcessingRecoveryJob.perform_now

    assert_not File.exist?(quarantine)
    assert_nil @download.reload.post_processing_cleanup_state
    assert_not_nil @download.external_id_released_at
    assert_nil DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )
  ensure
    FileUtils.rm_rf(hidden_disk) if hidden_disk
  end

  test "directory move recovery restores quarantined child names when the owned source file changed" do
    external_id = "f2" * 20
    client = interrupt_directory_move_before_source_deletion(external_id: external_id)
    source_stat = File.stat(@temp_source)
    quarantine = File.join(
      @temp_download_base,
      ".shelfarr-remove-#{source_stat.dev.to_s(16)}-#{source_stat.ino.to_s(16)}"
    )
    File.rename(@temp_source, quarantine)
    disc_quarantine = File.join(quarantine, ".shelfarr-remove-child-#{SecureRandom.hex(16)}")
    File.rename(File.join(quarantine, "Disc One"), disc_quarantine)
    chapter_quarantine = File.join(disc_quarantine, ".shelfarr-remove-child-#{SecureRandom.hex(16)}")
    File.rename(File.join(disc_quarantine, "chapter.mp3"), chapter_quarantine)
    File.binwrite(chapter_quarantine, "tagged chapter")
    library = File.join(@temp_dest_base, @book.author, @book.title)
    assert_equal "chapter audio", File.binread(File.join(library, "Disc One", "chapter.mp3"))

    PostProcessingRecoveryJob.perform_now

    assert_not File.exist?(quarantine)
    assert_equal [ "Disc One", "audiobook.mp3" ], Dir.children(@temp_source).sort
    assert_equal [ "chapter.mp3" ], Dir.children(File.join(@temp_source, "Disc One"))
    assert_equal "tagged chapter", File.binread(File.join(@temp_source, "Disc One", "chapter.mp3"))
    assert_equal "test audio content", File.binread(File.join(@temp_source, "audiobook.mp3"))
    assert_equal "chapter audio", File.binread(File.join(library, "Disc One", "chapter.mp3"))
    assert_nil @download.reload.post_processing_cleanup_state
    assert_not_nil @download.external_id_released_at
    assert_not @request.reload.post_processing_recovery_pending?
    assert_nil DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )
  end

  test "directory move keeps the cleanup claim when a child rename raises ENOENT" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    nested = File.join(@temp_source, "Disc One")
    FileUtils.mkdir_p(nested)
    File.write(File.join(nested, "chapter.mp3"), "chapter audio")
    client = DownloadClient.create!(
      name: "Directory move child ENOENT",
      client_type: "transmission",
      url: "http://localhost:9091",
      username: "transmission",
      password: "transmission"
    )
    external_id = "f3" * 20
    @download.update!(
      download_client: client,
      download_type: "torrent",
      external_id: external_id
    )
    source_stat = File.stat(@temp_source)
    quarantine = File.join(
      @temp_download_base,
      ".shelfarr-remove-#{source_stat.dev.to_s(16)}-#{source_stat.ino.to_s(16)}"
    )
    real_rename = FileCopyService.method(:native_rename_noreplace)

    FileCopyService.stub(:native_rename_noreplace, lambda { |source_fd, source_name, destination_fd, destination_name|
      if destination_name.to_s.start_with?(".shelfarr-remove-child-")
        raise Errno::ENOENT, "missing child"
      end

      real_rename.call(source_fd, source_name, destination_fd, destination_name)
    }) do
      PostProcessingJob.perform_now(@download.id)
    end

    assert @request.reload.completed?
    assert File.directory?(quarantine)
    assert_equal "chapter audio", File.binread(File.join(quarantine, "Disc One", "chapter.mp3"))
    assert @download.reload.post_processing_cleanup_state.present?
    assert_nil @download.external_id_released_at
    assert_equal @download.id, DownloadJob.new.send(
      :other_download_with_external_id,
      external_id,
      0,
      download_client_id: client.id
    )&.id
    assert_raises(ActiveRecord::RecordNotDestroyed) { @request.destroy! }
  end

  test "directory cleanup recovery holds the post-processing lock while deleting" do
    external_id = "f4" * 20
    interrupt_directory_move_before_source_deletion(external_id: external_id)
    held_during_delete = false
    real_remove = FileCopyService.method(:remove_source_tree)

    FileCopyService.stub(:remove_source_tree, lambda { |source_root, allow_nonatomic: false|
      held_during_delete = post_processing_lock_busy?(@download.id)
      real_remove.call(source_root, allow_nonatomic: allow_nonatomic)
    }) do
      PostProcessingRecoveryJob.perform_now
    end

    assert held_during_delete
    assert_not File.exist?(@temp_source)
    assert_nil @download.reload.post_processing_cleanup_state
  end

  test "move import removes the source on NFS EINVAL when non-atomic publication is enabled" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    SettingsService.set(:allow_nonatomic_nfs_directory_publication, true)

    with_nfs_rejecting_source_quarantine_renames do
      PostProcessingJob.perform_now(@download.id)
    end

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert File.exist?(File.join(expected_dest, "audiobook.mp3"))
    assert_not File.exist?(@temp_source)
  ensure
    SettingsService.set(:allow_nonatomic_nfs_directory_publication, false)
  end

  test "move import retains the source on NFS EINVAL and logs atomic rename unsupported" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    SettingsService.set(:allow_nonatomic_nfs_directory_publication, false)

    output = capture_private_post_processing_logs do
      with_nfs_rejecting_source_quarantine_renames do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert File.exist?(File.join(expected_dest, "audiobook.mp3"))
    assert File.exist?(@temp_source)
    assert_match(/atomic source (quarantine|rename) is unsupported/i, output)
    assert_no_match(/Source directory changed/, output)
  end

  test "moves split audiobook audio and leaves hidden release metadata in the download" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    SettingsService.set(:completed_download_import_mode, "move")
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book One.m4b"), "book one audio")
    File.write(File.join(@temp_source, "Book Two.m4b"), "book two audio")
    File.write(File.join(@temp_source, ".bundle-metadata.json"), "release metadata")

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.completed?
    assert File.exist?(File.join(@temp_dest_base, @book.author, "Book One", "Book One.m4b"))
    assert File.exist?(File.join(@temp_dest_base, @book.author, "Book Two", "Book Two.m4b"))
    assert_not File.exist?(File.join(@temp_dest_base, @book.author, "Book Two", ".bundle-metadata.json"))
    assert_not File.exist?(File.join(@temp_source, "Book One.m4b"))
    assert_not File.exist?(File.join(@temp_source, "Book Two.m4b"))
    assert_equal "release metadata", File.read(File.join(@temp_source, ".bundle-metadata.json"))
  end

  test "moves a shared split-bundle cover once and still removes the usenet download" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    SettingsService.set(:completed_download_import_mode, "move")
    SettingsService.set(:remove_completed_usenet_downloads, true)
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book One.m4b"), "book one audio")
    File.write(File.join(@temp_source, "Book Two.m4b"), "book two audio")
    File.binwrite(File.join(@temp_source, "cover.png"), "shared cover")
    File.write(File.join(@temp_source, "Book One.nfo"), "book one notes")
    client = DownloadClient.create!(
      name: "SABnzbd Shared Cover",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(download_client: client, external_id: "SABnzbd_nzo_sharedcover")

    VCR.turned_off do
      history = stub_partial_move_usenet_history("SABnzbd_nzo_sharedcover")

      PostProcessingJob.perform_now(@download.id)

      assert_requested history
    end

    book_one = File.join(@temp_dest_base, @book.author, "Book One")
    book_two = File.join(@temp_dest_base, @book.author, "Book Two")
    assert @request.reload.completed?, @request.issue_description
    assert_equal "book one audio", File.read(File.join(book_one, "Book One.m4b"))
    assert_equal "book two audio", File.read(File.join(book_two, "Book Two.m4b"))
    assert_equal "shared cover", File.binread(File.join(book_one, "cover.png"))
    assert_equal "shared cover", File.binread(File.join(book_two, "cover.png"))
    assert_not File.exist?(File.join(book_one, "Book One.nfo"))
    assert_not File.exist?(File.join(book_two, "Book One.nfo"))
    assert_not File.exist?(File.join(@temp_source, "Book One.m4b"))
    assert_not File.exist?(File.join(@temp_source, "Book Two.m4b"))
    assert_not File.exist?(File.join(@temp_source, "cover.png"))
    assert_equal "book one notes", File.read(File.join(@temp_source, "Book One.nfo"))
    assert_nil @download.reload.post_processing_cleanup_state
  end

  test "leaves hidden release metadata in the download when bundle splitting falls back" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    SettingsService.set(:completed_download_import_mode, "move")
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book One.m4b"), "book one audio")
    File.write(File.join(@temp_source, "Book Two.m4b"), "book two audio")
    hidden_directory = File.join(@temp_source, ".release-metadata")
    FileUtils.mkdir_p(hidden_directory)
    File.write(File.join(hidden_directory, "manifest.json"), "{}")

    PostProcessingJob.perform_now(@download.id)

    request_destination = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?
    assert File.exist?(File.join(request_destination, "Book One.m4b"))
    assert File.exist?(File.join(request_destination, "Book Two.m4b"))
    assert_not File.exist?(File.join(request_destination, ".release-metadata"))
    assert_not File.exist?(File.join(@temp_source, "Book One.m4b"))
    assert_equal "{}", File.read(File.join(hidden_directory, "manifest.json"))
  end

  test "rejects split destinations inside the source before move cleanup" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_output_path, @temp_source)
    SettingsService.set(:audiobook_path_template, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    SettingsService.set(:completed_download_import_mode, "move")
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    book_one_source = File.join(@temp_source, "Book One.m4b")
    book_two_source = File.join(@temp_source, "Book Two.m4b")
    File.write(book_one_source, "book one audio")
    File.write(book_two_source, "book two audio")

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.attention_needed?
    assert_match(/destination overlaps/i, @request.issue_description)
    assert File.exist?(book_one_source)
    assert File.exist?(book_two_source)
    assert File.directory?(@temp_source)
  end

  test "retries partial split imports without duplicating identical files" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book One.m4b"), "book one audio")
    File.write(File.join(@temp_source, "Book Two.m4b"), "book two audio")
    File.write(File.join(@temp_source, "cover.png"), "shared cover")
    book_one_destination = File.join(@temp_dest_base, @book.author, "Book One")
    FileUtils.mkdir_p(book_one_destination)
    File.write(File.join(book_one_destination, "Book One.m4b"), "different existing audio")
    fail_book_two_once = true

    FileCopyService.stub(:cp_noreplace, ->(source, destination, **) {
      if File.basename(source) == "Book Two.m4b" && fail_book_two_once
        fail_book_two_once = false
        raise IOError, "simulated copy failure"
      end

      FileUtils.cp(source, destination)
    }) do
      first_job = PostProcessingJob.new(@download.id)
      first_job.perform_now
      assert @request.reload.attention_needed?

      @request.clear_attention!
      retry_job = PostProcessingJob.new(@download.id, 0, @download.reload.post_processing_job_id)
      retry_job.perform_now
    end

    book_two_destination = File.join(@temp_dest_base, @book.author, "Book Two")
    assert @request.reload.completed?
    assert_equal [ "Book One (2).m4b", "Book One.m4b", "cover.png" ], Dir.children(book_one_destination).sort
    assert_equal "book one audio", File.read(File.join(book_one_destination, "Book One (2).m4b"))
    assert_equal [ "Book Two.m4b", "cover.png" ], Dir.children(book_two_destination).sort
  end

  test "removes partial temporary files before retrying a split import" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book One.m4b"), "book one complete audio")
    File.write(File.join(@temp_source, "Book Two.m4b"), "book two audio")
    fail_book_one_once = true
    real_copy = FileCopyService.method(:copy_source_io)

    FileCopyService.stub(:copy_source_io, ->(source, temporary) {
      if fail_book_one_once
        fail_book_one_once = false
        temporary.write("partial")
        temporary.flush
        raise IOError, "simulated interrupted copy"
      end

      real_copy.call(source, temporary)
    }) do
      first_job = PostProcessingJob.new(@download.id)
      first_job.perform_now
      assert @request.reload.attention_needed?

      @request.clear_attention!
      retry_job = PostProcessingJob.new(@download.id, 0, @download.reload.post_processing_job_id)
      retry_job.perform_now
    end

    book_one_destination = File.join(@temp_dest_base, @book.author, "Book One")
    assert @request.reload.completed?
    assert_equal [ "Book One.m4b" ], Dir.children(book_one_destination)
    assert_equal "book one complete audio", File.read(File.join(book_one_destination, "Book One.m4b"))
  end

  test "does not follow a destination symlink during split move imports" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    SettingsService.set(:completed_download_import_mode, "move")
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    book_one_source = File.join(@temp_source, "Book One.m4b")
    File.write(book_one_source, "book one audio")
    File.write(File.join(@temp_source, "Book Two.m4b"), "book two audio")
    book_one_destination = File.join(@temp_dest_base, @book.author, "Book One")
    FileUtils.mkdir_p(book_one_destination)
    symlink_path = File.join(book_one_destination, "Book One.m4b")
    File.symlink(book_one_source, symlink_path)

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.completed?
    assert File.symlink?(symlink_path)
    assert_equal "book one audio", File.read(File.join(book_one_destination, "Book One (2).m4b"))
    assert_not File.exist?(@temp_source)
  end

  test "does not overwrite a file created while publishing a split import" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book One.m4b"), "book one audio")
    File.write(File.join(@temp_source, "Book Two.m4b"), "book two audio")
    real_publish = FileCopyService.method(:publish_private_child_atomically_noreplace!)
    publish_race = true
    book_one_destination = File.join(@temp_dest_base, @book.author, "Book One")

    FileCopyService.stub(:publish_private_child_atomically_noreplace!, ->(parent, source, destination) {
      if publish_race
        publish_race = false
        File.write(File.join(book_one_destination, destination), "concurrent file")
        raise Errno::EEXIST, destination
      end

      real_publish.call(parent, source, destination)
    }) do
      PostProcessingJob.perform_now(@download.id)
    end

    assert @request.reload.completed?
    assert_equal "concurrent file", File.read(File.join(book_one_destination, "Book One.m4b"))
    assert_equal "book one audio", File.read(File.join(book_one_destination, "Book One (2).m4b"))
  end

  test "adds duplicate suffixes without exceeding the basename byte limit" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    long_filename = "#{'A' * 251}.m4b"
    File.write(File.join(@temp_source, long_filename), "long-name audio")
    File.write(File.join(@temp_source, "Book Two.m4b"), "book two audio")
    long_title_destination = File.join(@temp_dest_base, @book.author, "A" * 100)
    FileUtils.mkdir_p(long_title_destination)
    File.write(File.join(long_title_destination, long_filename), "existing audio")

    PostProcessingJob.perform_now(@download.id)

    duplicate_filename = "#{'A' * 247} (2).m4b"
    assert @request.reload.completed?
    assert_equal 255, duplicate_filename.bytesize
    assert_equal "existing audio", File.read(File.join(long_title_destination, long_filename))
    assert_equal "long-name audio", File.read(File.join(long_title_destination, duplicate_filename))
  end

  test "retains split imports when the destination filesystem rejects atomic publication" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book One.m4b"), "book one audio")
    File.write(File.join(@temp_source, "Book Two.m4b"), "book two audio")

    FileCopyService.stub(:native_linkat, ->(*) { raise Errno::EOPNOTSUPP, "hard links unavailable" }) do
      FileCopyService.stub(:native_rename_noreplace, false) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    book_one_destination = File.join(@temp_dest_base, @book.author, "Book One", "Book One.m4b")
    book_two_destination = File.join(@temp_dest_base, @book.author, "Book Two", "Book Two.m4b")
    assert @request.reload.attention_needed?
    assert_match(/safe filesystem operation failed/i, @request.issue_description)
    assert_not File.exist?(book_one_destination)
    assert_not File.exist?(book_two_destination)
    assert_equal "book one audio", File.read(File.join(@temp_source, "Book One.m4b"))
    assert_equal "book two audio", File.read(File.join(@temp_source, "Book Two.m4b"))
  end

  test "publishes ordinary copies through the DrvFS compatibility path" do
    SettingsService.set(:audiobookshelf_url, "")
    expected_dest = File.join(@temp_dest_base, @book.author, @book.title, "audiobook.mp3")
    real_rename = FileCopyService.method(:native_rename_noreplace)
    real_link = FileCopyService.method(:native_linkat)
    rejecting_import_rename = lambda do |*arguments|
      flunk "DrvFS imports must not rename" if arguments.last == File.basename(expected_dest)

      real_rename.call(*arguments)
    end
    rejecting_import_link = lambda do |*arguments|
      flunk "DrvFS imports must not hardlink" if arguments.last == File.basename(expected_dest)

      real_link.call(*arguments)
    end

    FileCopyService.stub(:drvfs_mount?, true) do
      FileCopyService.stub(:native_rename_noreplace, rejecting_import_rename) do
        FileCopyService.stub(:native_linkat, rejecting_import_link) do
          PostProcessingJob.perform_now(@download.id)
        end
      end
    end

    assert @request.reload.completed?
    assert_equal "test audio content", File.binread(expected_dest)
    assert_equal @request.book.reload.file_path, File.dirname(expected_dest)
    assert_empty Dir.glob(File.join(File.dirname(expected_dest), ".shelfarr-copy-*.lock"))
    journal = File.join(@temp_dest_base, FileCopyService::DRVFS_COPY_JOURNAL_BASENAME)
    assert File.file?(journal)
    assert_match(/drvfs:complete/, File.binread(journal))
  end

  test "retains interrupted DrvFS publication artifacts for actionable review" do
    SettingsService.set(:audiobookshelf_url, "")
    expected_dest = File.join(@temp_dest_base, @book.author, @book.title, "audiobook.mp3")

    FileCopyService.stub(:drvfs_mount?, true) do
      FileCopyService.stub(:copy_source_io, lambda { |_source, destination, **|
        destination.write("partial audio")
        destination.flush
        raise IOError, "simulated DrvFS interruption"
      }) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.attention_needed?
    assert_includes @request.issue_description, "retained for manual review"
    assert_includes @request.issue_description, "Shelfarr filesystem artifacts"
    assert_equal "partial audio", File.binread(expected_dest)
    journal = File.join(@temp_dest_base, FileCopyService::DRVFS_COPY_JOURNAL_BASENAME)
    assert File.file?(journal)
    assert_match(/drvfs:copying/, File.binread(journal))
  end

  test "does not overwrite a concurrent file when atomic publication is unavailable" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book One.m4b"), "book one audio")
    File.write(File.join(@temp_source, "Book Two.m4b"), "book two audio")
    publish_race = true
    book_one_destination = File.join(@temp_dest_base, @book.author, "Book One")

    FileCopyService.stub(:native_rename_noreplace, false) do
      FileCopyService.stub(:native_linkat, ->(_source_fd, _source, _destination_fd, destination) {
        if publish_race
          publish_race = false
          File.write(File.join(book_one_destination, destination), "concurrent file")
        end
        raise Errno::EOPNOTSUPP, "hard links unavailable"
      }) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.attention_needed?
    assert_match(/safe filesystem operation failed/i, @request.issue_description)
    assert_equal "concurrent file", File.read(File.join(book_one_destination, "Book One.m4b"))
    assert_not File.exist?(File.join(book_one_destination, "Book One (2).m4b"))
    assert_equal "book one audio", File.read(File.join(@temp_source, "Book One.m4b"))
    assert_equal "book two audio", File.read(File.join(@temp_source, "Book Two.m4b"))
  end

  test "reclaims interrupted temporary files after publication completed" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book One.m4b"), "book one complete audio")
    File.write(File.join(@temp_source, "Book Two.m4b"), "book two audio")
    book_one_directory = File.join(@temp_dest_base, @book.author, "Book One")
    FileUtils.mkdir_p(book_one_directory)
    book_one_destination = File.join(book_one_directory, "Book One.m4b")
    File.write(book_one_destination, "book one complete audio")
    token = "a" * 32
    temporary_path = File.join(book_one_directory, ".shelfarr-copy-#{token}.tmp")
    lock_path = File.join(book_one_directory, ".shelfarr-copy-#{token}.lock")
    File.write(temporary_path, "partial")
    temporary_stat = File.stat(temporary_path)
    File.write(
      lock_path,
      "#{FileCopyService::COPY_LOCK_MAGIC}:#{token}:full:#{temporary_stat.dev}:#{temporary_stat.ino}"
    )

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.completed?
    assert_equal "book one complete audio", File.read(book_one_destination)
    assert_not File.exist?(temporary_path)
    assert_not File.exist?(lock_path)
  end

  test "does not reclaim a temporary import owned by an active worker" do
    destination_directory = File.join(@temp_dest_base, @book.author, "Book One")
    FileUtils.mkdir_p(destination_directory)
    token = "b" * 32
    temporary_path = File.join(destination_directory, ".shelfarr-copy-#{token}.tmp")
    lock_path = File.join(destination_directory, ".shelfarr-copy-#{token}.lock")
    File.write(temporary_path, "active copy")

    File.open(lock_path, "w+") do |lock|
      temporary_stat = File.stat(temporary_path)
      lock.write(
        "#{FileCopyService::COPY_LOCK_MAGIC}:#{token}:full:#{temporary_stat.dev}:#{temporary_stat.ino}"
      )
      lock.flush
      lock.flock(File::LOCK_EX)

      FileCopyService.cleanup_interrupted_copies(destination_directory)

      assert_equal "active copy", File.read(temporary_path)
      assert File.exist?(lock_path)
    end
  end

  test "moves split audiobook audio and leaves exact-stem booklets in the download" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    SettingsService.set(:completed_download_import_mode, "move")
    @book.update!(title: "Book Two")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.write(File.join(@temp_source, "Book One.aax"), "book one audio")
    File.write(File.join(@temp_source, "Book One.pdf"), "book one companion")
    File.write(File.join(@temp_source, "Book Two.aax"), "book two audio")
    File.write(File.join(@temp_source, "Book Two.pdf"), "book two companion")

    PostProcessingJob.perform_now(@download.id)

    book_one_dest = File.join(@temp_dest_base, @book.author, "Book One")
    book_two_dest = File.join(@temp_dest_base, @book.author, "Book Two")
    assert @request.reload.completed?
    assert File.exist?(File.join(book_one_dest, "Book One.aax"))
    assert_not File.exist?(File.join(book_one_dest, "Book One.pdf"))
    assert File.exist?(File.join(book_two_dest, "Book Two.aax"))
    assert_not File.exist?(File.join(book_two_dest, "Book Two.pdf"))
    assert_not File.exist?(File.join(@temp_source, "Book One.aax"))
    assert_equal "book one companion", File.read(File.join(@temp_source, "Book One.pdf"))
    assert_equal "book two companion", File.read(File.join(@temp_source, "Book Two.pdf"))
  end

  test "moves and renames single file imports when enabled" do
    source_file = File.join(@temp_source, "Original Name.m4b")
    File.write(source_file, "single file audio content")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    @download.update!(download_path: source_file)

    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_filename_template, "{author} - {title}")
    SettingsService.set(:completed_download_import_mode, "move")

    FileCopyService.stub(:cp, ->(*) { flunk "Single-file move imports should not copy files" }) do
      PostProcessingJob.perform_now(@download.id)
    end

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert File.exist?(File.join(expected_dest, "Test Author - Test Audiobook.m4b"))
    assert_not File.exist?(source_file), "Source file should no longer exist after move import"
  end

  test "single-file move retains its source until database finalization" do
    source_file = File.join(@temp_source, "Original Name.m4b")
    File.binwrite(source_file, "single file audio content")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    @download.update!(download_path: source_file)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_filename_template, "{author} - {title}")
    SettingsService.set(:completed_download_import_mode, "move")
    first_job = PostProcessingJob.new(@download.id)

    first_job.stub(:finalize_acquisition!, ->(*) { raise Interrupt, "simulated hard kill" }) do
      assert_raises(Interrupt) { first_job.perform_now }
    end

    destination = File.join(
      @temp_dest_base,
      @book.author,
      @book.title,
      "Test Author - Test Audiobook.m4b"
    )
    assert File.exist?(source_file)
    assert_equal "single file audio content", File.binread(destination)
    assert @request.reload.processing?

    retry_job = PostProcessingJob.new(@download.id, 0, first_job.job_id)
    retry_job.perform_now

    assert @request.reload.completed?
    assert_not File.exist?(source_file)
    assert_equal [ "Test Author - Test Audiobook.m4b" ], Dir.children(File.dirname(destination))
  end

  test "single-file move removes its source after reusing an identical destination" do
    source_file = File.join(@temp_source, "Original Name.m4b")
    File.binwrite(source_file, "single file audio content")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    @download.update!(download_path: source_file)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_filename_template, "{author} - {title}")
    SettingsService.set(:completed_download_import_mode, "move")
    destination_directory = File.join(@temp_dest_base, @book.author, @book.title)
    destination = File.join(destination_directory, "Test Author - Test Audiobook.m4b")
    FileUtils.mkdir_p(destination_directory)
    File.binwrite(destination, "single file audio content")

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.completed?
    assert_not File.exist?(source_file)
    assert_equal [ "Test Author - Test Audiobook.m4b" ], Dir.children(destination_directory)
  end

  test "single-file move retains its source when a reused destination is replaced" do
    source_file = File.join(@temp_source, "Original Name.m4b")
    File.binwrite(source_file, "single file audio content")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    @download.update!(download_path: source_file)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_filename_template, "{author} - {title}")
    SettingsService.set(:completed_download_import_mode, "move")
    destination_directory = File.join(@temp_dest_base, @book.author, @book.title)
    destination = File.join(destination_directory, "Test Author - Test Audiobook.m4b")
    displaced = File.join(destination_directory, "displaced.m4b")
    FileUtils.mkdir_p(destination_directory)
    File.binwrite(destination, "single file audio content")
    real_comparison = FileCopyService.method(:same_file_content?)
    replaced = false

    comparison = lambda do |*args, **kwargs|
      identical = real_comparison.call(*args, **kwargs)
      if identical && !replaced
        replaced = true
        File.rename(destination, displaced)
        File.binwrite(destination, "unrelated replacement")
      end
      identical
    end

    FileCopyService.stub(:same_file_content?, comparison) do
      PostProcessingJob.perform_now(@download.id)
    end

    assert replaced
    assert @request.reload.attention_needed?
    assert_equal "single file audio content", File.binread(source_file)
    assert_equal "unrelated replacement", File.binread(destination)
  end

  test "single-file move recovery completes cleanup after a post-commit interruption" do
    source_file = File.join(@temp_source, "Original Name.m4b")
    File.binwrite(source_file, "single file audio content")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    @download.update!(download_path: source_file)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    job = PostProcessingJob.new(@download.id)

    job.stub(:remove_import_source, ->(*) { raise Interrupt, "simulated post-commit interruption" }) do
      assert_raises(Interrupt) { job.perform_now }
    end

    assert @request.reload.completed?
    assert File.exist?(source_file)
    assert @download.reload.post_processing_cleanup_state.present?

    PostProcessingRecoveryJob.perform_now

    assert_not File.exist?(source_file)
    assert_nil @download.reload.post_processing_cleanup_state
  end

  test "single-file move retains its source when the destination changes after finalization" do
    source_file = File.join(@temp_source, "Original Name.m4b")
    File.binwrite(source_file, "single file audio content")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    @download.update!(download_path: source_file)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_filename_template, "{author} - {title}")
    SettingsService.set(:completed_download_import_mode, "move")
    destination = File.join(
      @temp_dest_base,
      @book.author,
      @book.title,
      "Test Author - Test Audiobook.m4b"
    )
    job = PostProcessingJob.new(@download.id)
    real_finalize = job.method(:finalize_acquisition!)

    finalizing = lambda do |*args|
      finalized = real_finalize.call(*args)
      File.binwrite(destination, "replacement after finalization") if finalized
      finalized
    end

    job.stub(:finalize_acquisition!, finalizing) { job.perform_now }

    assert @request.reload.completed?
    assert_equal "single file audio content", File.binread(source_file)
    assert_equal "replacement after finalization", File.binread(destination)
    assert_nil @download.reload.post_processing_cleanup_state
  end

  test "single-file move retains its source when destination fsync is unsupported" do
    source_file = File.join(@temp_source, "Original Name.m4b")
    File.binwrite(source_file, "single file audio content")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    @download.update!(download_path: source_file)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")

    FileCopyService.stub(:sync_io, false) do
      PostProcessingJob.perform_now(@download.id)
    end

    assert @request.reload.attention_needed?
    assert_match(/fsync is unsupported/i, @request.issue_description)
    assert File.exist?(source_file)
  end

  test "single-file copy accepts safe mode when chmod is ignored" do
    source_file = File.join(@temp_source, "Original Name.m4b")
    File.binwrite(source_file, "single file audio content")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    @download.update!(download_path: source_file)
    SettingsService.set(:audiobookshelf_url, "")

    FileCopyService.stub(:native_fchmod, ->(*) { }) do
      PostProcessingJob.perform_now(@download.id)
    end

    destination = Dir.glob(File.join(@temp_dest_base, @book.author, @book.title, "*.m4b")).sole
    assert @request.reload.completed?
    assert_equal 0o600, File.stat(destination).mode & 0o777
  end

  test "single-file ebook copy fails closed without atomic publication on synthetic Windows ACL modes" do
    source_file = File.join(@temp_source, "Original.epub")
    write_valid_ebook_file(source_file)
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    @book.update!(book_type: :ebook)
    @download.update!(download_path: source_file)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    with_synthetic_library_modes(root: @temp_dest_base, file_mode: 0o666, directory_mode: 0o777) do
      without_atomic_file_publication do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.attention_needed?
    assert_match(/safe filesystem operation failed/i, @request.issue_description)
    assert_empty Dir.glob(File.join(@temp_dest_base, @book.author, @book.title, "*.epub"))
    assert_equal "PK\x03\x04valid ebook content", File.binread(source_file)
  end

  test "recursive audiobook copy fails closed without atomic publication on synthetic Windows ACL modes" do
    nested_source = File.join(@temp_source, "Disc One")
    FileUtils.mkdir_p(nested_source)
    FileUtils.mv(File.join(@temp_source, "audiobook.mp3"), File.join(nested_source, "chapter.mp3"))
    SettingsService.set(:audiobookshelf_url, "")

    with_synthetic_library_modes(root: @temp_dest_base, file_mode: 0o644, directory_mode: 0o755) do
      without_atomic_file_publication do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    destination = File.join(@temp_dest_base, @book.author, @book.title, "Disc One", "chapter.mp3")
    assert @request.reload.attention_needed?
    assert_match(/safe filesystem operation failed/i, @request.issue_description)
    assert_not File.exist?(destination)
    assert_equal "test audio content", File.binread(File.join(nested_source, "chapter.mp3"))
  end

  test "imports through a pre-existing shared author directory without changing its mode" do
    destination = PathTemplateService.build_destination(@book, base_path: @temp_dest_base)
    shared_author = File.dirname(destination)
    FileUtils.mkdir_p(shared_author)
    File.chmod(0o2775, shared_author)
    shared_mode = File.stat(shared_author).mode & 0o7777
    skip "host filesystem does not retain setgid directory modes" unless shared_mode == 0o2775
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    destination = File.join(destination, "audiobook.mp3")
    assert @request.reload.completed?
    assert_equal "test audio content", File.binread(destination)
    assert_equal 0o2775, File.stat(shared_author).mode & 0o7777
    assert_equal 0o750, File.stat(File.dirname(destination)).mode & 0o777
  end

  test "non-writable shared directories report the failing relative library path" do
    destination = PathTemplateService.build_destination(@book, base_path: @temp_dest_base)
    FileUtils.mkdir_p(destination)
    real_ensure = FileCopyService.method(:ensure_directory)
    denied_access = lambda do |path, root:, mode: FileCopyService::DIRECTORY_MODE|
      if File.expand_path(path.to_s) == File.expand_path(destination)
        raise FileCopyService::DirectoryNotWritableError.new(
          "library directory is not writable",
          path: path,
          root: root
        )
      end

      real_ensure.call(path, root: root, mode: mode)
    end
    SettingsService.set(:audiobookshelf_url, "")

    output = FileCopyService.stub(:ensure_directory, denied_access) do
      capture_private_post_processing_logs do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    relative_destination = Pathname(destination).relative_path_from(Pathname(@temp_dest_base)).to_s
    assert_includes output, "FileCopyService::DirectoryNotWritableError"
    assert_includes output, destination
    assert @request.reload.attention_needed?
    assert_includes @request.issue_description, relative_destination
    refute_includes @request.issue_description, @temp_dest_base
  end

  test "unsafe synthetic directory modes preserve typed permission diagnostics" do
    SettingsService.set(:audiobookshelf_url, "")

    output = capture_private_post_processing_logs do
      with_synthetic_library_modes(root: @temp_dest_base, file_mode: 0o4777, directory_mode: 0o1777) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert_includes output, "Download ##{@download.id} failed: FileCopyService::UnsafeFilePermissionsError"
    refute_includes output, "Download ##{@download.id} failed: RuntimeError"
    assert_match(/unsupported file or directory permissions/i, @request.reload.issue_description)
    assert_includes @request.issue_description, @book.author
    refute_includes @request.issue_description, @temp_dest_base
  end

  test "nested import permission failures preserve typed diagnostics" do
    SettingsService.set(:audiobookshelf_url, "")

    output = FileCopyService.stub(:cp_noreplace, ->(*) { raise Errno::EACCES, "permission denied" }) do
      capture_private_post_processing_logs do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert_includes output, "Download ##{@download.id} failed: Errno::EACCES"
    assert_includes output, "permission denied"
    refute_includes output, "Download ##{@download.id} failed: RuntimeError"
    assert_match(/does not have permission .*write the library/i, @request.reload.issue_description)
  end

  test "invalid filesystem diagnostic bytes do not strand post-processing" do
    SettingsService.set(:audiobookshelf_url, "")
    invalid_message = "permission denied for bad-\xFF".dup.force_encoding(Encoding::UTF_8)
    failure = lambda do |*|
      raise FileCopyService::UnsafeFilePermissionsError,
        invalid_message,
        cause: Errno::EACCES.new(invalid_message)
    end

    output = FileCopyService.stub(:cp_noreplace, failure) do
      capture_private_post_processing_logs do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert output.valid_encoding?
    assert_includes output,
      "Download ##{@download.id} failed: FileCopyService::UnsafeFilePermissionsError"
    assert_includes output, "caused by Errno::EACCES"
    assert_includes output, "\uFFFD"
    assert @request.reload.attention_needed?
    assert_match(/unsupported file or directory permissions/i, @request.issue_description)
  end

  test "invalid generic error bytes still mark post-processing for attention" do
    SettingsService.set(:audiobookshelf_url, "")
    invalid_message = "unexpected failure for bad-\xFF".dup.force_encoding(Encoding::UTF_8)
    failure = ->(*) { raise RuntimeError, invalid_message }

    output = FileCopyService.stub(:cp_noreplace, failure) do
      capture_private_post_processing_logs do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert output.valid_encoding?
    assert_includes output, "Download ##{@download.id} failed: RuntimeError"
    assert_includes output, "\uFFFD"
    assert @request.reload.attention_needed?
    assert_match(/safe filesystem operation failed/i, @request.issue_description)
  end

  test "falls back to buffered move when NFS copy_file_range fails for single files" do
    source_file = File.join(@temp_source, "Original Name.m4b")
    File.write(source_file, "single file audio content")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    @download.update!(download_path: source_file)

    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_filename_template, "{author} - {title}")
    SettingsService.set(:completed_download_import_mode, "move")

    IO.stub(:copy_stream, ->(*) { raise Errno::EACCES, "copy_file_range" }) do
      PostProcessingJob.perform_now(@download.id)
    end

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?
    assert File.exist?(File.join(expected_dest, "Test Author - Test Audiobook.m4b"))
    assert_not File.exist?(source_file), "Source file should be removed after buffered move fallback"
  end

  test "keeps source file when move import fails" do
    failing_file = File.join(@temp_source, "fail.mp3")
    File.write(failing_file, "copy failure")
    @download.update!(download_path: failing_file)

    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")

    FileCopyService.stub(:cp_noreplace, ->(*) { raise Errno::EACCES, "permission denied" }) do
      PostProcessingJob.perform_now(@download.id)
    end

    assert @request.reload.attention_needed?
    assert File.exist?(failing_file), "Failing file should remain in source after failure"
  end

  test "moves ebook directory imports and removes nested source entries when enabled" do
    FileUtils.rm_rf(@temp_source)
    nested_source = File.join(@temp_source, "Calibre Export")
    FileUtils.mkdir_p(nested_source)
    write_valid_ebook_file(File.join(nested_source, "Jurassic Park by Michael Crichton.epub"))
    File.binwrite(File.join(nested_source, "cover.jpg"), "\xFF\xD8\xFFvalid cover content".b)

    @book.update!(
      title: "Jurassic Park",
      author: "Michael Crichton",
      book_type: :ebook,
      year: 1990
    )

    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:ebook_path_template, "{author}/{title}")
    SettingsService.set(:ebook_filename_template, "{author} - {title} ({year})")
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")

    FileCopyService.stub(:mv, ->(*) { flunk "Ebook directory imports should copy files, not move them individually" }) do
      PostProcessingJob.perform_now(@download.id)
    end

    expected_dest = File.join(@temp_dest_base, "Michael Crichton", "Jurassic Park")
    assert @request.reload.completed?
    assert File.exist?(File.join(expected_dest, "Michael Crichton - Jurassic Park (1990).epub"))
    assert File.exist?(File.join(expected_dest, "cover.jpg"))
    assert_not File.exist?(nested_source), "Nested ebook source folder should be removed after a move import"
    assert_not File.exist?(@temp_source), "Ebook source folder should be removed after a move import"
  end

  test "imports every snapshotted file even when a later live directory listing omits one" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    File.binwrite(File.join(@temp_source, "second.mp3"), "second expected chapter")
    real_children = Dir.method(:children)

    omit_second_from_live_source_listing = lambda do |path, *arguments|
      if File.expand_path(path.to_s) == File.expand_path(@temp_source)
        [ "audiobook.mp3" ]
      else
        real_children.call(path, *arguments)
      end
    end

    Dir.stub(:children, omit_second_from_live_source_listing) do
      PostProcessingJob.perform_now(@download.id)
    end

    destination = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?
    assert_equal "test audio content", File.binread(File.join(destination, "audiobook.mp3"))
    assert_equal "second expected chapter", File.binread(File.join(destination, "second.mp3"))
    assert_not File.exist?(@temp_source)
  end

  test "keeps source directory intact when directory import fails with move enabled" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")

    File.write(File.join(@temp_source, "second.mp3"), "second file")
    original_file = File.join(@temp_source, "audiobook.mp3")

    real_copy = FileCopyService.method(:cp_noreplace)
    FileCopyService.stub(:cp_noreplace, ->(source, destination, **options) {
      raise "import failed" if File.basename(source) == "second.mp3"

      real_copy.call(source, destination, **options)
    }) do
      PostProcessingJob.perform_now(@download.id)
    end

    assert @request.reload.attention_needed?
    imported_file = File.join(@temp_dest_base, @book.author, @book.title, "audiobook.mp3")
    assert_equal "test audio content", File.binread(imported_file)
    assert File.exist?(original_file), "First source file should remain when a later import fails"
    assert File.exist?(File.join(@temp_source, "second.mp3")), "Failing source file should remain after partial import"
    assert File.exist?(@temp_source), "Source download folder should remain after failed import"
  end

  test "directory imports never overwrite an existing library file" do
    SettingsService.set(:audiobookshelf_url, "")
    destination = File.join(@temp_dest_base, @book.author, @book.title)
    FileUtils.mkdir_p(destination)
    existing = File.join(destination, "audiobook.mp3")
    File.binwrite(existing, "existing Audible publication")

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.completed?
    assert_equal "existing Audible publication", File.binread(existing)
    assert_equal "test audio content", File.binread(File.join(destination, "audiobook (2).mp3"))
  end

  test "directory retries reuse an identical published file and enforce its safe mode" do
    SettingsService.set(:audiobookshelf_url, "")
    destination = File.join(@temp_dest_base, @book.author, @book.title)
    FileUtils.mkdir_p(destination)
    existing = File.join(destination, "audiobook.mp3")
    File.binwrite(existing, "test audio content")
    File.chmod(0o777, existing)

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.completed?
    assert_equal [ "audiobook.mp3" ], Dir.children(destination)
    assert_equal "test audio content", File.binread(existing)
    assert_equal 0o640, File.stat(existing).mode & 0o777
  end

  test "non-reference mode rejects symbolic links and fifo entries anywhere in a recursive source" do
    SettingsService.set(:audiobookshelf_url, "")
    nested = File.join(@temp_source, "nested")
    FileUtils.mkdir_p(nested)
    File.symlink(File.join(@temp_source, "audiobook.mp3"), File.join(nested, "linked.mp3"))
    File.mkfifo(File.join(@temp_source, "release.pipe"))

    PostProcessingJob.perform_now(@download.id)

    destination = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.attention_needed?
    assert_match(/symbolic link or non-regular path/i, @request.issue_description)
    assert_not File.exist?(destination)
  end

  test "reference directory rejects chained links and special targets" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "reference")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    content_root = Dir.mktmpdir("unsafe-reference-content")
    regular = File.join(content_root, "regular.mp3")
    chained = File.join(content_root, "chained.mp3")
    fifo = File.join(content_root, "target.pipe")
    File.binwrite(regular, "audio")
    File.symlink(regular, chained)
    File.mkfifo(fifo)
    File.symlink(chained, File.join(@temp_source, "chain.mp3"))
    File.symlink(fifo, File.join(@temp_source, "fifo.mp3"))
    client = DownloadClient.create!(
      name: "Unsafe reference targets",
      client_type: "decypharr",
      url: "http://localhost:8282",
      username: "http://shelfarr:3000",
      password: "Password123!",
      download_path: content_root
    )
    @download.update!(download_client: client)

    PostProcessingJob.perform_now(@download.id)

    destination = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.attention_needed?
    assert_match(/symbolic link or non-regular path/i, @request.issue_description)
    assert_not File.exist?(destination)
    assert_equal "audio", File.binread(regular)
  ensure
    FileUtils.rm_rf(content_root)
  end

  test "never imports outside bytes after the download root is swapped" do
    SettingsService.set(:audiobookshelf_url, "")
    File.binwrite(File.join(@temp_source, "second.mp3"), "second expected chapter")
    displaced_source = "#{@temp_source}-displaced"
    outside = Dir.mktmpdir("outside-source")
    File.binwrite(File.join(outside, "audiobook.mp3"), "outside audiobook bytes")
    File.binwrite(File.join(outside, "second.mp3"), "outside second bytes")
    real_copy = FileCopyService.method(:copy_source_io)
    swapped = false

    FileCopyService.stub(:copy_source_io, ->(source, temporary) {
      real_copy.call(source, temporary)
      unless swapped
        swapped = true
        File.rename(@temp_source, displaced_source)
        File.symlink(outside, @temp_source)
      end
    }) do
      PostProcessingJob.perform_now(@download.id)
    end

    destination = File.join(@temp_dest_base, @book.author, @book.title)
    imported_contents = Dir.glob(File.join(destination, "**", "*"))
      .select { |path| File.file?(path) }
      .map { |path| File.binread(path) }
    assert @request.reload.attention_needed?
    assert_not imported_contents.any? { |content| content.start_with?("outside") }
    assert_equal "outside audiobook bytes", File.binread(File.join(outside, "audiobook.mp3"))
  ensure
    FileUtils.rm_f(@temp_source) if @temp_source && File.symlink?(@temp_source)
    FileUtils.rm_rf(displaced_source) if displaced_source
    FileUtils.rm_rf(outside) if outside
  end

  test "rejects a source swapped outside its authorized root before snapshot" do
    SettingsService.set(:audiobookshelf_url, "")
    displaced_source = "#{@temp_source}-authorized"
    outside = Dir.mktmpdir("outside-authorized-source")
    File.binwrite(File.join(outside, "audiobook.mp3"), "outside audiobook bytes")
    real_snapshot = FileCopyService.method(:snapshot_source_root)
    swapped = false

    snapshotting = lambda do |path, **options|
      unless swapped
        swapped = true
        File.rename(@temp_source, displaced_source)
        File.symlink(outside, @temp_source)
      end
      real_snapshot.call(path, **options)
    end

    FileCopyService.stub(:snapshot_source_root, snapshotting) do
      PostProcessingJob.perform_now(@download.id)
    end

    assert swapped
    assert @request.reload.attention_needed?
    assert_match(/outside configured download roots/i, @request.issue_description)
    imported = Dir.glob(File.join(@temp_dest_base, "**", "*"))
      .select { |path| File.file?(path) }
    assert_empty imported
    assert_equal "outside audiobook bytes", File.binread(File.join(outside, "audiobook.mp3"))
  ensure
    FileUtils.rm_f(@temp_source) if @temp_source && File.symlink?(@temp_source)
    FileUtils.rm_rf(displaced_source) if displaced_source
    FileUtils.rm_rf(outside) if outside
  end

  test "preserves both files and asks for review when another acquisition wins the book claim" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    existing_path = File.join(@temp_dest_base, "already-owned", "existing.m4b")
    FileUtils.mkdir_p(File.dirname(existing_path))
    File.binwrite(existing_path, "existing acquisition")
    imported_path = File.join(@temp_dest_base, @book.author, @book.title)
    job = PostProcessingJob.new(@download.id)
    real_finalize = job.method(:finalize_acquisition!)

    job.stub(:finalize_acquisition!, ->(download, request, book, path, cleanup_state = nil) {
      Book.where(id: book.id).update_all(file_path: existing_path, updated_at: Time.current)
      real_finalize.call(download, request, book, path, cleanup_state)
    }) do
      job.perform_now
    end

    assert @request.reload.attention_needed?
    assert_equal existing_path, @book.reload.file_path
    assert_equal "existing acquisition", File.binread(existing_path)
    assert_equal "test audio content", File.binread(File.join(imported_path, "audiobook.mp3"))
    assert File.exist?(@temp_source), "the source must remain until the claim is reconciled"
    assert_includes @request.issue_description, "different library file"
  end

  test "completes request when import source removal fails non-fatally" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")

    FileCopyService.stub(:remove_source_tree, ->(*) { raise Errno::EACCES, "permission denied" }) do
      PostProcessingJob.perform_now(@download.id)
    end

    @request.reload
    assert @request.completed?
    assert_not @request.attention_needed?

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert File.exist?(File.join(expected_dest, "audiobook.mp3"))
  end

  test "updates book file_path after processing" do
    VCR.turned_off do
      stub_audiobookshelf_library(@temp_dest_base)
      stub_audiobookshelf_scan

      PostProcessingJob.perform_now(@download.id)
      @book.reload

      expected_path = File.join(@temp_dest_base, @book.author, @book.title)
      assert_equal expected_path, @book.file_path
    end
  end

  test "imports under request language when the path template uses {language}" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_path_template, "{language}/{author}/{title}")
    @book.update!(language: "en")
    @request.update!(language: "es")

    PostProcessingJob.perform_now(@download.id)

    expected_path = File.join(@temp_dest_base, "es", @book.author, @book.title)
    assert_equal expected_path, @book.reload.file_path
    assert File.exist?(File.join(expected_path, "audiobook.mp3"))
  end

  test "uses the processing request language for a renamed file when another request is newer" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_path_template, "{language}/{author}/{title}")
    SettingsService.set(:audiobook_filename_template, "{language}-{title}")
    @book.update!(language: "en")
    @request.update!(language: "es")
    Request.create!(book: @book, user: users(:two), language: "fr", status: :downloading)
    @download.update!(download_path: File.join(@temp_source, "audiobook.mp3"))

    PostProcessingJob.perform_now(@download.id)

    expected_path = File.join(@temp_dest_base, "es", @book.author, @book.title)
    assert_equal expected_path, @book.reload.file_path
    assert File.exist?(File.join(expected_path, "es-Test Audiobook.mp3"))
    refute File.exist?(File.join(expected_path, "fr-Test Audiobook.mp3"))
  end

  test "updates request status to completed after processing" do
    VCR.turned_off do
      stub_audiobookshelf_library(@temp_dest_base)
      stub_audiobookshelf_scan

      PostProcessingJob.perform_now(@download.id)
      @request.reload

      assert @request.completed?
    end
  end

  test "triggers audiobookshelf library scan" do
    VCR.turned_off do
      stub_audiobookshelf_library(@temp_dest_base)
      scan_stub = stub_audiobookshelf_scan

      PostProcessingJob.perform_now(@download.id)

      assert_requested scan_stub
    end
  end

  test "continues without error if audiobookshelf scan fails" do
    VCR.turned_off do
      stub_audiobookshelf_library(@temp_dest_base)
      stub_request(:post, "http://localhost:13378/api/libraries/lib-123/scan")
        .to_return(status: 500)

      assert_nothing_raised do
        PostProcessingJob.perform_now(@download.id)
      end

      @request.reload
      assert @request.completed?
    end
  end

  test "uses fallback path when audiobookshelf not configured" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_output_path, @temp_dest_base)

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert File.exist?(File.join(expected_dest, "audiobook.mp3"))
  end

  test "handles missing author by using Unknown Author folder" do
    @book.update!(author: nil)

    VCR.turned_off do
      stub_audiobookshelf_library(@temp_dest_base)
      stub_audiobookshelf_scan

      PostProcessingJob.perform_now(@download.id)

      expected_dest = File.join(@temp_dest_base, "Unknown Author", @book.title)
      assert File.exist?(File.join(expected_dest, "audiobook.mp3"))
    end
  end

  test "sanitizes filenames with invalid characters" do
    @book.update!(author: "Author: With|Invalid*Chars", title: "Book<Title>Test?")

    VCR.turned_off do
      stub_audiobookshelf_library(@temp_dest_base)
      stub_audiobookshelf_scan

      PostProcessingJob.perform_now(@download.id)
      @book.reload

      path_parts = @book.file_path.split(File::SEPARATOR)
      author_folder = path_parts[-2]
      title_folder = path_parts[-1]

      assert_not_includes author_folder, ":"
      assert_not_includes author_folder, "|"
      assert_not_includes author_folder, "*"

      assert_not_includes title_folder, "<"
      assert_not_includes title_folder, ">"
      assert_not_includes title_folder, "?"
    end
  end

  test "succeeds even when audiobookshelf library fetch fails" do
    VCR.turned_off do
      stub_request(:get, "http://localhost:13378/api/libraries/lib-123")
        .to_return(status: 500)
      stub_request(:post, "http://localhost:13378/api/libraries/lib-123/scan")
        .to_return(status: 500)

      PostProcessingJob.perform_now(@download.id)
      @request.reload

      assert @request.completed?
      expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
      assert File.exist?(File.join(expected_dest, "audiobook.mp3"))
    end
  end

  test "remaps a host-style client download_path prefix onto the local mount" do
    FileUtils.rm_rf(@temp_source)
    nested_source = File.join(@temp_source, "completed", "shelfarr")
    FileUtils.mkdir_p(nested_source)
    write_valid_ebook_file(File.join(nested_source, "Host Client Book.epub"))

    client = DownloadClient.create!(
      name: "Host Path Client",
      client_type: :qbittorrent,
      url: "http://localhost:8080",
      download_path: "/mnt/torrents"
    )

    @book.update!(book_type: :ebook)
    @download.update!(
      download_client: client,
      download_path: "/mnt/torrents/completed/shelfarr/Host Client Book.epub"
    )

    SettingsService.set(:download_remote_path, "")
    SettingsService.set(:download_local_path, @temp_source)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    resolution = PostProcessingJob.new.send(
      :remap_download_path,
      @download.download_path,
      @download.reload
    )
    assert_equal File.join(nested_source, "Host Client Book.epub"), resolution[:path]
  end

  test "uses per-client download path when configured" do
    download_subdir = File.join(@temp_source, "Test Audiobook")
    FileUtils.mkdir_p(download_subdir)
    File.write(File.join(download_subdir, "audiobook.mp3"), "test audio content")

    client = DownloadClient.create!(
      name: "Test Client",
      client_type: :qbittorrent,
      url: "http://localhost:8080",
      download_path: @temp_source  # Client's download path points to our temp source
    )

    # Associate download with the client
    # Host path would be something like /mnt/torrents/completed/Test Audiobook
    # Client's download_path maps this to @temp_source, so we end up with @temp_source/Test Audiobook
    @download.update!(
      download_client: client,
      download_path: "/mnt/torrents/completed/Test Audiobook"  # Host path that would need remapping
    )

    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_output_path, @temp_dest_base)

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert File.exist?(File.join(expected_dest, "audiobook.mp3")), "File should be copied using client-specific path"
  end

  test "move import removes imported ebook bytes when the download folder also contains files that are not imported" do
    source_ebook, source_extra = prepare_ebook_download_with_unimported_repair_file

    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?
    assert File.exist?(File.join(expected_dest, "Test Author - Test Audiobook.epub"))
    assert_not File.exist?(source_ebook),
      "imported ebook was copied and left in the download folder"
    assert File.exist?(source_extra),
      "a file Shelfarr did not import should remain in the download folder"
  end

  test "removes a completed usenet download after moving an ebook folder that also contains unimported files" do
    source_ebook, source_extra = prepare_ebook_download_with_unimported_repair_file
    client = DownloadClient.create!(
      name: "SABnzbd Move Extra",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(download_client: client, external_id: "SABnzbd_nzo_moveextra")

    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    SettingsService.set(:remove_completed_usenet_downloads, true)

    VCR.turned_off do
      stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including(
          "mode" => "queue",
          "name" => "delete",
          "value" => "SABnzbd_nzo_moveextra"
        ))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "status" => false, "nzo_ids" => [] }.to_json
        )
      history = stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including(
          "mode" => "history",
          "name" => "delete",
          "value" => "SABnzbd_nzo_moveextra",
          "del_files" => "1"
        ))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "status" => true }.to_json
        )

      PostProcessingJob.perform_now(@download.id)

      assert_requested history
    end

    assert @request.reload.completed?
    assert_not File.exist?(source_ebook)
    assert File.exist?(source_extra)
  end

  test "partial move recovery deletes remaining imported files and the completed usenet item" do
    source_epub, source_pdf, source_extra = prepare_ebook_download_with_two_books_and_repair_file
    pdf_bytes = File.binread(source_pdf)
    client = DownloadClient.create!(
      name: "SABnzbd Partial Recovery",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(download_client: client, external_id: "SABnzbd_nzo_partial")
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    SettingsService.set(:remove_completed_usenet_downloads, true)
    job = PostProcessingJob.new(@download.id)
    real_remove = FileCopyService.method(:remove_source_file)
    real_unlink = FileCopyService.method(:native_unlinkat)

    removing = lambda do |source_snapshot, destination_snapshot: nil, destination_snapshots: nil|
      destination_snapshot ||= Array(destination_snapshots).first
      basename = source_snapshot.path.basename.to_s
      if basename == "a.epub"
        return real_remove.call(source_snapshot, destination_snapshot: destination_snapshot)
      end

      flunk "unexpected imported source #{basename}" unless basename == "b.pdf"

      unlinking = lambda do |directory_fd, name, flags = 0|
        if name == FileCopyService::COPY_QUARANTINE_ENTRY
          raise Interrupt, "killed during quarantine"
        end

        real_unlink.call(directory_fd, name, flags)
      end
      FileCopyService.stub(:native_unlinkat, unlinking) do
        real_remove.call(source_snapshot, destination_snapshot: destination_snapshot)
      end
    end

    VCR.turned_off do
      history = stub_partial_move_usenet_history("SABnzbd_nzo_partial")

      FileCopyService.stub(:remove_source_file, removing) do
        assert_raises(Interrupt) { job.perform_now }
      end

      assert @request.reload.completed?
      assert_not File.exist?(source_epub)
      assert_not File.exist?(source_pdf)
      assert File.exist?(source_extra)
      assert_equal pdf_bytes, File.binread(Dir.glob(File.join(@temp_source, ".shelfarr-source-quarantine-*", "entry")).sole)
      assert @download.reload.post_processing_cleanup_state.present?
      assert_not_requested history

      FileCopyService.stub(:snapshot_source_file, ->(*) { flunk "recovery re-snapshotted a source file" }) do
        PostProcessingRecoveryJob.perform_now
      end

      assert_requested history
    end

    library = File.join(@temp_dest_base, @book.author, @book.title)
    assert File.exist?(File.join(library, "Test Author - Test Audiobook.epub"))
    assert File.exist?(File.join(library, "Test Author - Test Audiobook.pdf"))
    assert_not File.exist?(source_pdf)
    assert_empty Dir.glob(File.join(@temp_source, ".shelfarr-source-quarantine-*"))
    assert File.exist?(source_extra)
    assert_nil @download.reload.post_processing_cleanup_state
  end

  test "partial move recovery removes the completed usenet item after imported files are already gone" do
    _source_epub, _source_pdf, source_extra = prepare_ebook_download_with_two_books_and_repair_file
    client = DownloadClient.create!(
      name: "SABnzbd Partial Client Cleanup",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(download_client: client, external_id: "SABnzbd_nzo_client")
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    SettingsService.set(:remove_completed_usenet_downloads, true)
    job = PostProcessingJob.new(@download.id)

    VCR.turned_off do
      history = stub_partial_move_usenet_history("SABnzbd_nzo_client")

      job.stub(:cleanup_usenet_download, ->(*) { raise Interrupt, "killed before client cleanup" }) do
        assert_raises(Interrupt) { job.perform_now }
      end

      assert @request.reload.completed?
      assert File.exist?(source_extra)
      assert_not Dir.glob(File.join(@temp_source, "*.epub")).any?
      assert_not Dir.glob(File.join(@temp_source, "*.pdf")).any?
      assert @download.reload.post_processing_cleanup_state.present?
      assert_not_requested history

      FileCopyService.stub(:snapshot_source_file, ->(*) { flunk "recovery re-snapshotted a source file" }) do
        PostProcessingRecoveryJob.perform_now
      end

      assert_requested history
    end

    assert File.exist?(source_extra)
    assert_nil @download.reload.post_processing_cleanup_state
  end

  test "partial move recovery retries when the library is unavailable and a source file is quarantined" do
    crashed = nil

    VCR.turned_off do
      history = stub_partial_move_usenet_history("SABnzbd_nzo_offline")
      crashed = crash_during_partial_move_quarantine!(
        external_id: "SABnzbd_nzo_offline",
        client_name: "SABnzbd Offline Library"
      )
      library = crashed.fetch(:library)
      hidden_library = "#{library}-offline"
      File.rename(library, hidden_library)

      PostProcessingRecoveryJob.perform_now

      assert @download.reload.post_processing_cleanup_state.present?,
        "cleanup journal was cleared while the library could not be opened"
      assert_equal crashed.fetch(:pdf_bytes),
        File.binread(Dir.glob(File.join(@temp_source, ".shelfarr-source-quarantine-*", "entry")).sole)
      assert_not_requested history

      File.rename(hidden_library, library)
      PostProcessingRecoveryJob.perform_now

      assert_requested history
    end

    assert_nil @download.reload.post_processing_cleanup_state
    assert_empty Dir.glob(File.join(@temp_source, ".shelfarr-source-quarantine-*"))
    assert_not File.exist?(crashed.fetch(:source_pdf))
    assert File.exist?(crashed.fetch(:source_extra))
  end

  test "partial move recovery retries a failed library check after the imported files are already gone" do
    _source_epub, _source_pdf, source_extra = prepare_ebook_download_with_two_books_and_repair_file
    client = DownloadClient.create!(
      name: "SABnzbd Offline Cleanup",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(download_client: client, external_id: "SABnzbd_nzo_offline_gone")
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    SettingsService.set(:remove_completed_usenet_downloads, true)
    job = PostProcessingJob.new(@download.id)
    library = File.join(@temp_dest_base, @book.author, @book.title)

    VCR.turned_off do
      history = stub_partial_move_usenet_history("SABnzbd_nzo_offline_gone")

      job.stub(:cleanup_usenet_download, ->(*) { raise Interrupt, "killed before client cleanup" }) do
        assert_raises(Interrupt) { job.perform_now }
      end

      hidden_library = "#{library}-offline"
      File.rename(library, hidden_library)
      PostProcessingRecoveryJob.perform_now

      assert @download.reload.post_processing_cleanup_state.present?,
        "cleanup journal was cleared while the library could not be opened"
      assert_not_requested history
      assert File.exist?(source_extra)

      File.rename(hidden_library, library)
      PostProcessingRecoveryJob.perform_now

      assert_requested history
    end

    assert_nil @download.reload.post_processing_cleanup_state
    assert File.exist?(source_extra)
  end

  test "partial move recovery restores a quarantined source when the library file changed" do
    VCR.turned_off do
      history = stub_partial_move_usenet_history("SABnzbd_nzo_changed")
      crashed = crash_during_partial_move_quarantine!(
        external_id: "SABnzbd_nzo_changed",
        client_name: "SABnzbd Changed Library"
      )
      library_epub = Dir.glob(File.join(crashed.fetch(:library), "*.epub")).sole
      library_pdf = Dir.glob(File.join(crashed.fetch(:library), "*.pdf")).sole
      File.binwrite(library_epub, "PK\x03\x04replaced library bytes")
      File.binwrite(library_pdf, "%PDF-1.7\nreplaced library bytes")

      PostProcessingRecoveryJob.perform_now

      assert File.exist?(crashed.fetch(:source_pdf)),
        "quarantined source was left hidden after the library file changed"
      assert_equal crashed.fetch(:pdf_bytes), File.binread(crashed.fetch(:source_pdf))
      assert_empty Dir.glob(File.join(@temp_source, ".shelfarr-source-quarantine-*"))
      assert_nil @download.reload.post_processing_cleanup_state
      assert_not_requested history
      assert File.exist?(crashed.fetch(:source_extra))
    end
  end

  test "partial move recovery keeps usenet cleanup when the client connection fails" do
    _source_epub, _source_pdf, source_extra = prepare_ebook_download_with_two_books_and_repair_file
    client = DownloadClient.create!(
      name: "SABnzbd Recovery Outage",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(download_client: client, external_id: "SABnzbd_nzo_outage")
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    SettingsService.set(:remove_completed_usenet_downloads, true)
    job = PostProcessingJob.new(@download.id)

    VCR.turned_off do
      outage = stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("name" => "delete"))
        .to_raise(Faraday::ConnectionFailed.new("down"))

      job.stub(:cleanup_usenet_download, ->(*) { raise Interrupt, "killed before client cleanup" }) do
        assert_raises(Interrupt) { job.perform_now }
      end

      assert @download.reload.post_processing_cleanup_state.present?
      PostProcessingRecoveryJob.perform_now

      assert @download.reload.post_processing_cleanup_state.present?,
        "pending usenet cleanup was discarded after a connection error"
      assert File.exist?(source_extra)

      remove_request_stub(outage)
      history = stub_partial_move_usenet_history("SABnzbd_nzo_outage")
      PostProcessingRecoveryJob.perform_now

      assert_requested history
    end

    assert_nil @download.reload.post_processing_cleanup_state
    assert File.exist?(source_extra)
  end

  test "partial move recovery keeps usenet cleanup when the client rejects removal" do
    _source_epub, _source_pdf, source_extra = prepare_ebook_download_with_two_books_and_repair_file
    client = DownloadClient.create!(
      name: "SABnzbd Recovery Rejected",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(download_client: client, external_id: "SABnzbd_nzo_rejected")
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    SettingsService.set(:remove_completed_usenet_downloads, true)
    job = PostProcessingJob.new(@download.id)

    VCR.turned_off do
      stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "queue", "name" => "delete", "value" => "SABnzbd_nzo_rejected"))
        .to_return(
          { status: 200, headers: { "Content-Type" => "application/json" }, body: { "status" => false }.to_json },
          { status: 200, headers: { "Content-Type" => "application/json" }, body: { "status" => false }.to_json }
        )
      history = stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including(
          "mode" => "history",
          "name" => "delete",
          "value" => "SABnzbd_nzo_rejected",
          "del_files" => "1"
        ))
        .to_return(
          { status: 200, headers: { "Content-Type" => "application/json" }, body: { "status" => false }.to_json },
          { status: 200, headers: { "Content-Type" => "application/json" }, body: { "status" => true }.to_json }
        )

      job.stub(:cleanup_usenet_download, ->(*) { raise Interrupt, "killed before client cleanup" }) do
        assert_raises(Interrupt) { job.perform_now }
      end

      PostProcessingRecoveryJob.perform_now

      assert @download.reload.post_processing_cleanup_state.present?,
        "pending usenet cleanup was discarded after the client rejected removal"
      assert File.exist?(source_extra)
      assert_nil @download.external_id_released_at

      PostProcessingRecoveryJob.perform_now

      assert_requested history, times: 2
    end

    assert_nil @download.reload.post_processing_cleanup_state
    assert_not_nil @download.external_id_released_at
  end

  test "partial move recovery finishes after confirmed usenet removal deleted the source directory" do
    prepare_ebook_download_with_two_books_and_repair_file
    client = DownloadClient.create!(
      name: "SABnzbd Removed Source", client_type: :sabnzbd,
      url: "http://localhost:8080", api_key: "test-api-key"
    )
    @download.update!(download_client: client, external_id: "SABnzbd_nzo_removed_source")
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    SettingsService.set(:remove_completed_usenet_downloads, true)
    job = PostProcessingJob.new(@download.id)
    source_device = File.stat(@temp_source).dev

    VCR.turned_off do
      stub_partial_move_usenet_history("SABnzbd_nzo_removed_source")
      stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "history", "name" => "delete", "del_files" => "1"))
        .to_return do
          FileUtils.rm_rf(@temp_source)
          { status: 200, headers: { "Content-Type" => "application/json" }, body: { "status" => true }.to_json }
        end
      job.stub(:clear_source_cleanup_state, ->(*) { raise Interrupt, "killed after client removal" }) do
        assert_raises(Interrupt) { job.perform_now }
      end

      assert_not File.exist?(@temp_source)
      assert @download.reload.post_processing_cleanup_state.present?
      assert_nil @download.external_id_released_at

      FileCopyService.stub(:deepest_existing_directory_device, source_device + 1) do
        PostProcessingRecoveryJob.perform_now
      end
      assert @download.reload.post_processing_cleanup_state.present?, "an unavailable mount must keep the journal"
      assert_nil @download.external_id_released_at

      PostProcessingRecoveryJob.perform_now
    end

    assert_nil @download.reload.post_processing_cleanup_state
    assert_not_nil @download.external_id_released_at
  end

  test "partial directory cleanup recovery holds the post-processing lock while deleting" do
    VCR.turned_off do
      stub_partial_move_usenet_history("SABnzbd_nzo_partial_lock")
      crash_during_partial_move_quarantine!(
        external_id: "SABnzbd_nzo_partial_lock", client_name: "SABnzbd Partial Lock"
      )
      held_during_delete = false
      real_remove = FileCopyService.method(:remove_source_file)

      FileCopyService.stub(:remove_source_file, lambda { |snapshot, destination_snapshot: nil, destination_snapshots: nil|
        held_during_delete = post_processing_lock_busy?(@download.id)
        destination_snapshot ||= Array(destination_snapshots).first
        real_remove.call(snapshot, destination_snapshot: destination_snapshot)
      }) do
        PostProcessingRecoveryJob.perform_now
      end

      assert held_during_delete
      assert_nil @download.reload.post_processing_cleanup_state
      assert_not_nil @download.external_id_released_at
    end
  end

  test "NFS move retains the source and does not remove the completed usenet item" do
    client = DownloadClient.create!(
      name: "SABnzbd NFS Retain",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(download_client: client, external_id: "SABnzbd_nzo_nfsretain")
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    SettingsService.set(:allow_nonatomic_nfs_directory_publication, false)
    SettingsService.set(:remove_completed_usenet_downloads, true)

    VCR.turned_off do
      queue = stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "queue", "name" => "delete"))
      history = stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "history", "name" => "delete"))

      with_nfs_rejecting_source_quarantine_renames do
        PostProcessingJob.perform_now(@download.id)
      end

      assert_not_requested queue
      assert_not_requested history
    end

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?
    assert File.exist?(File.join(expected_dest, "audiobook.mp3"))
    assert File.exist?(File.join(@temp_source, "audiobook.mp3"))
  ensure
    SettingsService.set(:allow_nonatomic_nfs_directory_publication, false)
  end

  test "removes usenet download from client after successful import" do
    client = DownloadClient.create!(
      name: "SABnzbd Test",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(download_client: client, external_id: "SABnzbd_nzo_abc123")

    SettingsService.set(:audiobookshelf_url, "")

    VCR.turned_off do
      remove_stub = stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "queue", "name" => "delete", "value" => "SABnzbd_nzo_abc123", "del_files" => "1"))
        .to_return(status: 200, body: { "status" => true }.to_json, headers: { "Content-Type" => "application/json" })

      PostProcessingJob.perform_now(@download.id)

      assert_requested remove_stub
      assert @request.reload.completed?
    end
  end

  test "retains a usenet download when destination fsync is unsupported" do
    client = DownloadClient.create!(
      name: "SABnzbd durability test",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(download_client: client, external_id: "SABnzbd_nzo_durable")
    SettingsService.set(:audiobookshelf_url, "")

    VCR.turned_off do
      remove_stub = stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "queue", "name" => "delete"))
        .to_return(status: 200, body: { "status" => true }.to_json)

      FileCopyService.stub(:sync_io, false) do
        PostProcessingJob.perform_now(@download.id)
      end

      assert_not_requested remove_stub
    end

    assert @request.reload.attention_needed?
    assert_match(/fsync is unsupported/i, @request.issue_description)
    assert File.exist?(File.join(@temp_source, "audiobook.mp3"))
  end

  test "retains a usenet download when its destination changes after finalization" do
    source_file = File.join(@temp_source, "Original Name.m4b")
    File.binwrite(source_file, "single file audio content")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    client = DownloadClient.create!(
      name: "SABnzbd destination validation",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(
      download_path: source_file,
      download_client: client,
      external_id: "SABnzbd_nzo_replaced"
    )
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_filename_template, "{author} - {title}")
    destination = File.join(
      @temp_dest_base,
      @book.author,
      @book.title,
      "Test Author - Test Audiobook.m4b"
    )
    job = PostProcessingJob.new(@download.id)
    real_finalize = job.method(:finalize_acquisition!)

    finalizing = lambda do |*args|
      finalized = real_finalize.call(*args)
      File.binwrite(destination, "replacement after finalization") if finalized
      finalized
    end

    VCR.turned_off do
      remove_stub = stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "queue", "name" => "delete"))
        .to_return(status: 200, body: { "status" => true }.to_json)

      job.stub(:finalize_acquisition!, finalizing) { job.perform_now }

      assert_not_requested remove_stub
    end

    assert @request.reload.completed?
    assert_equal "single file audio content", File.binread(source_file)
    assert_equal "replacement after finalization", File.binread(destination)
  end

  test "does not remove torrent download after import" do
    client = DownloadClient.create!(
      name: "qBittorrent Test",
      client_type: :qbittorrent,
      url: "http://localhost:8080"
    )
    @download.update!(download_client: client, external_id: "abc123hash")

    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.completed?
    assert File.exist?(File.join(@temp_source, "audiobook.mp3"))
  end

  test "does not remove usenet download when setting is disabled" do
    SettingsService.set(:remove_completed_usenet_downloads, false)

    client = DownloadClient.create!(
      name: "SABnzbd Disabled",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(download_client: client, external_id: "SABnzbd_nzo_abc123")

    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.completed?
  end

  test "import succeeds even when usenet cleanup fails" do
    client = DownloadClient.create!(
      name: "SABnzbd Failing",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(download_client: client, external_id: "SABnzbd_nzo_abc123")

    SettingsService.set(:audiobookshelf_url, "")

    VCR.turned_off do
      stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "queue", "name" => "delete"))
        .to_return(status: 500)
      stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "history", "name" => "delete"))
        .to_return(status: 500)

      PostProcessingJob.perform_now(@download.id)

      assert @request.reload.completed?
    end
  end

  test "removes an empty SABnzbd job directory after history cleanup" do
    category_dir = File.join(@temp_download_base, "complete", "shelfarr")
    job_dir = File.join(category_dir, "Test Audiobook")
    FileUtils.mkdir_p(job_dir)
    File.write(File.join(job_dir, "audiobook.mp3"), "test audio content")

    client = DownloadClient.create!(
      name: "SABnzbd Complete",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key",
      category: "shelfarr"
    )
    @download.update!(
      download_client: client,
      external_id: "SABnzbd_nzo_abc123",
      download_path: job_dir
    )

    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "copy")
    SettingsService.set(:remove_completed_usenet_downloads, true)

    VCR.turned_off do
      stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "queue", "name" => "delete"))
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "status" => false }.to_json
        )
      stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "history", "name" => "delete", "del_files" => "1"))
        .to_return do
          FileUtils.rm_f(File.join(job_dir, "audiobook.mp3"))
          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: { "status" => true }.to_json
          }
        end

      PostProcessingJob.perform_now(@download.id)

      assert @request.reload.completed?
      expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
      assert File.exist?(File.join(expected_dest, "audiobook.mp3"))
      assert_not File.exist?(job_dir)
      assert File.exist?(category_dir)
    end
  end

  test "retains nonempty and shared usenet directories" do
    category_dir = File.join(@temp_download_base, "shelfarr")
    job_dir = File.join(category_dir, "Test Audiobook")
    FileUtils.mkdir_p(job_dir)
    retained_file = File.join(job_dir, "late-file.mp3")
    File.binwrite(retained_file, "late bytes")

    client = DownloadClient.create!(
      name: "SABnzbd Safe Cleanup",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key",
      category: "shelfarr"
    )
    @download.update!(download_client: client)
    job = PostProcessingJob.new

    job.send(:remove_empty_download_job_directory, @download, job_dir, source_directory: true)
    assert_equal "late bytes", File.binread(retained_file)

    FileUtils.rm_f(retained_file)
    FileUtils.rmdir(job_dir)
    job.send(:remove_empty_download_job_directory, @download, category_dir, source_directory: true)
    assert File.directory?(category_dir)
  end

  test "remaps path using category when global remote_path is a sibling folder" do
    # Scenario: qBittorrent saves to /mnt/media/Torrents/shelfarr/TorrentName
    # but download_remote_path is /mnt/media/Torrents/Completed (SABnzbd path)
    # The category-aware remapping should detect the shared parent and remap correctly

    category_dir = File.join(@temp_source, "shelfarr")
    download_dir = File.join(category_dir, "Test Audiobook")
    FileUtils.mkdir_p(download_dir)
    File.write(File.join(download_dir, "audiobook.mp3"), "test audio content")

    client = DownloadClient.create!(
      name: "qBit Category Test",
      client_type: :qbittorrent,
      url: "http://localhost:8080",
      category: "shelfarr"
    )

    @download.update!(
      download_client: client,
      download_path: "/mnt/media/Torrents/shelfarr/Test Audiobook"
    )

    # Global settings point to a sibling folder (SABnzbd's Completed folder)
    SettingsService.set(:download_remote_path, "/mnt/media/Torrents/Completed")
    SettingsService.set(:download_local_path, @temp_source + "/Completed")
    SettingsService.set(:audiobookshelf_url, "")

    # The parent of remote_path (/mnt/media/Torrents) matches the parent of category path
    # So /mnt/media/Torrents/shelfarr/Test Audiobook → @temp_source/shelfarr/Test Audiobook
    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert File.exist?(File.join(expected_dest, "audiobook.mp3")),
      "File should be copied using category-aware sibling remapping"
  end

  test "remaps Windows download path backslashes after global prefix replacement" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "Windows Book.epub"))

    @book.update!(book_type: :ebook)
    @download.update!(download_path: "D:\\QbittorrentMove\\Windows Book.epub")

    SettingsService.set(:download_remote_path, "D:\\QbittorrentMove")
    SettingsService.set(:download_local_path, @temp_source)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert File.exist?(File.join(expected_dest, "Test Author - Test Audiobook.epub")),
      "Windows backslashes should be converted to container path separators"
  end

  test "renames ebook files copied from a source directory" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "Jurassic Park by Michael Crichton.epub"))

    @book.update!(
      title: "Jurassic Park",
      author: "Michael Crichton",
      book_type: :ebook,
      year: 1990
    )

    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:ebook_path_template, "{author}/{title}")
    SettingsService.set(:ebook_filename_template, "{author} - {title} ({year})")
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, "Michael Crichton", "Jurassic Park")
    assert File.exist?(File.join(expected_dest, "Michael Crichton - Jurassic Park (1990).epub")),
      "Ebook file from a directory source should use the filename template"
    assert_not File.exist?(File.join(expected_dest, "Jurassic Park by Michael Crichton.epub")),
      "Original ebook filename should not be copied into the library"
  end

  test "renames ebook files copied from nested source directories" do
    FileUtils.rm_rf(@temp_source)
    nested_source = File.join(@temp_source, "Calibre Export")
    FileUtils.mkdir_p(nested_source)
    write_valid_ebook_file(File.join(nested_source, "Jurassic Park by Michael Crichton.epub"))

    @book.update!(
      title: "Jurassic Park",
      author: "Michael Crichton",
      book_type: :ebook,
      year: 1990
    )

    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:ebook_path_template, "{author}/{title}")
    SettingsService.set(:ebook_filename_template, "{author} - {title} ({year})")
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, "Michael Crichton", "Jurassic Park")
    assert File.exist?(File.join(expected_dest, "Michael Crichton - Jurassic Park (1990).epub")),
      "Nested ebook file should use the filename template"
    assert_not File.exist?(File.join(expected_dest, "Calibre Export")),
      "Nested source folder should not be copied when it only contained renamed ebook files"
    assert_not File.exist?(File.join(expected_dest, "Calibre Export", "Jurassic Park by Michael Crichton.epub")),
      "Nested original ebook filename should not be copied into the library"
  end

  test "copies nested ebook sidecars beside the renamed ebook" do
    FileUtils.rm_rf(@temp_source)
    nested_source = File.join(@temp_source, "Calibre Export")
    FileUtils.mkdir_p(nested_source)
    write_valid_ebook_file(File.join(nested_source, "Jurassic Park by Michael Crichton.epub"))
    File.binwrite(File.join(nested_source, "cover.jpg"), "\xFF\xD8\xFFvalid cover content".b)

    @book.update!(
      title: "Jurassic Park",
      author: "Michael Crichton",
      book_type: :ebook,
      year: 1990
    )

    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:ebook_path_template, "{author}/{title}")
    SettingsService.set(:ebook_filename_template, "{author} - {title} ({year})")
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, "Michael Crichton", "Jurassic Park")
    assert File.exist?(File.join(expected_dest, "Michael Crichton - Jurassic Park (1990).epub"))
    assert File.exist?(File.join(expected_dest, "cover.jpg"))
    assert_not File.exist?(File.join(expected_dest, "Calibre Export"))
  end

  test "hardlinks only the ebook and recognized cover from a release folder" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    epub = File.join(@temp_source, "Thud!.epub")
    cover = File.join(@temp_source, "cover.jpg")
    folder_cover = File.join(@temp_source, "folder.jpg")
    banner = File.join(@temp_source, "banner.jpg")
    promo = File.join(@temp_source, "_ DOWNLOAD free audiobook version.txt")
    nfo = File.join(@temp_source, "release.nfo")
    opf = File.join(@temp_source, "metadata.opf")
    write_valid_ebook_file(epub)
    File.binwrite(cover, "\xFF\xD8\xFFvalid cover content".b)
    File.binwrite(folder_cover, "\xFF\xD8\xFFvalid folder cover".b)
    File.binwrite(banner, "\xFF\xD8\xFFpromo image".b)
    File.write(promo, "promo")
    File.write(nfo, "scene notes")
    File.write(opf, "<package>not the book</package>")

    @book.update!(title: "Thud!", author: "Terry Pratchett", book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, "Terry Pratchett", "Thud!")
    imported_epub = File.join(expected_dest, "Terry Pratchett - Thud!.epub")
    imported_cover = File.join(expected_dest, "cover.jpg")
    imported_folder = File.join(expected_dest, "folder.jpg")
    assert @request.reload.completed?, @request.issue_description
    assert_equal [ "Terry Pratchett - Thud!.epub", "cover.jpg", "folder.jpg" ], Dir.children(expected_dest).sort
    assert_equal [ File.stat(epub).dev, File.stat(epub).ino ], [ File.stat(imported_epub).dev, File.stat(imported_epub).ino ]
    assert_equal [ File.stat(cover).dev, File.stat(cover).ino ], [ File.stat(imported_cover).dev, File.stat(imported_cover).ino ]
    assert_equal [ File.stat(folder_cover).dev, File.stat(folder_cover).ino ], [ File.stat(imported_folder).dev, File.stat(imported_folder).ino ]
    [ banner, promo, nfo, opf ].each do |extra|
      assert_not File.exist?(File.join(expected_dest, File.basename(extra)))
      assert File.exist?(extra)
    end
  end

  test "imports a UTF-8 ebook title and leaves unicode release notes in the download" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    title = "The Reverse Centaur’s Guide to Life After AI"
    sidecar = "Doctorow’s Notes.nfo"
    write_valid_ebook_file(File.join(@temp_source, "book.epub"))
    File.write(File.join(@temp_source, sidecar), "release notes")

    @book.update!(title: title, author: "Cory Doctorow", book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, title)
    assert @request.reload.completed?
    assert_not File.exist?(File.join(expected_dest, sidecar))
    assert_equal "release notes", File.read(File.join(@temp_source, sidecar))
    assert File.exist?(File.join(expected_dest, "Cory Doctorow - #{title}.epub"))
  end

  test "imports bundled DjVu ebooks" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "Bundled Book.djvu"))

    @book.update!(book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?
    assert File.exist?(File.join(expected_dest, "Test Author - Test Audiobook.djvu"))
  end

  test "imports an FB2-only ebook download without Grimmory configured" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "Russian Book.fb2"))

    @book.update!(book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:library_platform, "audiobookshelf")
    SettingsService.set(:grimmory_url, "")
    SettingsService.set(:grimmory_username, "")
    SettingsService.set(:grimmory_password, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?, @request.issue_description
    assert File.exist?(File.join(expected_dest, "Test Author - Test Audiobook.fb2"))
  end

  test "rejects an fb2 download that is not FictionBook content" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    File.binwrite(File.join(@temp_source, "Notes.fb2"), "<?xml version=\"1.0\"?><html><body>not a book</body></html>")

    @book.update!(book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    assert_not @request.reload.completed?
    assert_match(/invalid ebook content/i, @request.issue_description)
  end

  test "keeps an FB2 file when the release also contains other ebook formats" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "Book.epub"))
    write_valid_ebook_file(File.join(@temp_source, "Book.pdf"))
    write_valid_ebook_file(File.join(@temp_source, "Book.fb2"))
    File.write(File.join(@temp_source, "release.nfo"), "notes")

    @book.update!(book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?, @request.issue_description
    assert_equal [
      "Test Author - Test Audiobook.epub",
      "Test Author - Test Audiobook.fb2",
      "Test Author - Test Audiobook.pdf"
    ], Dir.children(expected_dest).sort
    assert_not File.exist?(File.join(expected_dest, "release.nfo"))
  end

  test "imports a UTF-16 LE FictionBook ebook" do
    import_fictionbook_download("utf-16le")

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    imported = File.join(expected_dest, "Test Author - Test Audiobook.fb2")
    assert @request.reload.completed?, @request.issue_description
    assert_equal "\xFF\xFE".b, File.binread(imported, 2)
  end

  test "imports a UTF-16 BE FictionBook ebook" do
    import_fictionbook_download("utf-16be")

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    imported = File.join(expected_dest, "Test Author - Test Audiobook.fb2")
    assert @request.reload.completed?, @request.issue_description
    assert_equal "\xFE\xFF".b, File.binread(imported, 2)
  end

  test "imports an EPUB and a UTF-16 FB2 from the same release" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "Book.epub"))
    write_fictionbook_file(File.join(@temp_source, "Book.fb2"), encoding: "utf-16le")

    @book.update!(book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?, @request.issue_description
    assert_equal [
      "Test Author - Test Audiobook.epub",
      "Test Author - Test Audiobook.fb2"
    ], Dir.children(expected_dest).sort
    assert_equal "\xFF\xFE".b, File.binread(File.join(expected_dest, "Test Author - Test Audiobook.fb2"), 2)
  end

  test "imports a windows-1251 FictionBook ebook" do
    import_fictionbook_download("windows-1251")

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    imported = File.join(expected_dest, "Test Author - Test Audiobook.fb2")
    assert @request.reload.completed?, @request.issue_description
    contents = File.binread(imported)
    assert_includes contents, "encoding=\"windows-1251\""
    assert_includes contents, "\xD2\xE5\xF1\xF2".b
  end

  test "imports other ebook formats when an FB2 file is not FictionBook content" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "Book.epub"))
    write_valid_ebook_file(File.join(@temp_source, "Book.pdf"))
    File.binwrite(File.join(@temp_source, "Notes.fb2"), "<?xml version=\"1.0\"?><html><body>not a book</body></html>")

    @book.update!(book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?, @request.issue_description
    assert_equal [
      "Test Author - Test Audiobook.epub",
      "Test Author - Test Audiobook.pdf"
    ], Dir.children(expected_dest).sort
    assert File.exist?(File.join(@temp_source, "Notes.fb2"))
  end

  test "imports an ebook when the release folder contains a non UTF-8 nfo" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "Valid Book.epub"))
    File.binwrite(File.join(@temp_source, "release.nfo"), "Release Info\n" + 0xB3.chr)

    @book.update!(book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?
    assert File.exist?(File.join(expected_dest, "Test Author - Test Audiobook.epub"))
    assert_not File.exist?(File.join(expected_dest, "release.nfo"))
    assert File.binread(File.join(@temp_source, "release.nfo")).bytes.include?(0xB3)
  end

  test "remaps Windows download path when remote path uses forward slashes" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "Forward Remote.mobi"))

    @book.update!(book_type: :ebook)
    @download.update!(download_path: "D:\\QbittorrentMove\\Forward Remote.mobi")

    SettingsService.set(:download_remote_path, "D:/QbittorrentMove")
    SettingsService.set(:download_local_path, @temp_source)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert File.exist?(File.join(expected_dest, "Test Author - Test Audiobook.mobi")),
      "Windows client paths should match normalized remote path mappings"
  end

  test "remaps a SABnzbd single-file storage path through the job folder" do
    job_dir = File.join(@temp_download_base, "books", "Cassandra Clare - City of Ashes")
    FileUtils.mkdir_p(job_dir)
    write_valid_ebook_file(File.join(
      job_dir,
      "Cassandra Clare - [Mortal Instruments 02] - City of Ashes (retail) (epub).epub"
    ))

    client = DownloadClient.create!(
      name: "SABnzbd File Path",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key",
      category: "books"
    )
    reported_file = "/Data/Downloads/Usenet/Books/Cassandra Clare - City of Ashes/" \
      "Cassandra Clare - [Mortal Instruments 02] - City of Ashes (retail) (epub).epub"
    @book.update!(book_type: :ebook)
    @download.update!(
      download_client: client,
      external_id: "SABnzbd_nzo_single_file",
      download_path: reported_file
    )

    SettingsService.set(:download_remote_path, "")
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    resolution = PostProcessingJob.new.send(:remap_download_path, reported_file, @download.reload)
    assert_equal File.join(job_dir, File.basename(reported_file)), resolution[:path]

    VCR.turned_off do
      stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "queue", "name" => "delete", "value" => "SABnzbd_nzo_single_file"))
        .to_return(status: 200, body: { "status" => true }.to_json, headers: { "Content-Type" => "application/json" })

      PostProcessingJob.perform_now(@download.id)
    end

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?, @request.issue_description
    assert_not @request.attention_needed?
    assert File.exist?(File.join(expected_dest, "Test Author - Test Audiobook.epub")),
      "A completed file path should remap through its job folder and import"
  end

  test "remaps every supported audiobook file without widening to its parent" do
    client = DownloadClient.create!(
      name: "SABnzbd Audio Formats", client_type: :sabnzbd,
      url: "http://localhost:8080", api_key: "test-api-key", category: "books"
    )
    @download.update!(download_client: client)
    SettingsService.set(:download_remote_path, "")
    job_dir = File.join(@temp_download_base, "books", "Audio job")
    FileUtils.mkdir_p(job_dir)

    AudiobookBundleImportPlanner::KNOWN_AUDIO_EXTENSIONS.each do |extension|
      source = File.join(job_dir, "Book.#{extension}")
      File.write(source, "audio")
      resolution = PostProcessingJob.new.send(
        :remap_download_path, "/host/books/Audio job/Book.#{extension}", @download
      )
      assert_equal source, resolution[:path], "Failed to preserve the .#{extension} source file"
    end
  end

  test "does not import sibling ebooks when the reported single file is missing" do
    client = DownloadClient.create!(
      name: "SABnzbd Missing File", client_type: :sabnzbd,
      url: "http://localhost:8080", api_key: "test-api-key", category: "books"
    )
    SettingsService.set(:download_remote_path, "")
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:remove_completed_usenet_downloads, false)
    job_dir = File.join(@temp_download_base, "books", "Book job")
    FileUtils.mkdir_p(job_dir)
    sibling = File.join(job_dir, "Other Book.epub")
    write_valid_ebook_file(sibling)
    @book.update!(book_type: :ebook)
    @download.update!(
      download_client: client, external_id: "nzo_missing_file",
      download_path: "/host/books/Book job/Missing Book.epub"
    )

    PostProcessingJob.perform_now(@download.id)

    assert_not @request.reload.completed?
    assert_nil @book.reload.file_path
    assert File.exist?(sibling)
    assert_empty Dir.children(@temp_dest_base)
  end

  test "imports when a remapped SABnzbd storage path exists as a file" do
    job_dir = File.join(@temp_download_base, "books", "Single File Job")
    FileUtils.mkdir_p(job_dir)
    source_file = File.join(job_dir, "City of Ashes.epub")
    write_valid_ebook_file(source_file)

    client = DownloadClient.create!(
      name: "SABnzbd Visible File",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key",
      category: "books"
    )
    @book.update!(book_type: :ebook)
    @download.update!(
      download_client: client,
      external_id: "SABnzbd_nzo_visible_file",
      download_path: source_file
    )

    SettingsService.set(:download_remote_path, "")
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    VCR.turned_off do
      stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "queue", "name" => "delete", "value" => "SABnzbd_nzo_visible_file"))
        .to_return(status: 200, body: { "status" => true }.to_json, headers: { "Content-Type" => "application/json" })

      PostProcessingJob.perform_now(@download.id)
    end

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?, @request.issue_description
    assert File.exist?(File.join(expected_dest, "Test Author - Test Audiobook.epub"))
  end

  test "preserves a visible per-client path when the global mount has a matching release" do
    client_root = Dir.mktmpdir("client-download-root")
    relative = File.join("completed", "release", "Book.epub")
    client_file = File.join(client_root, relative)
    global_file = File.join(@temp_download_base, relative)
    FileUtils.mkdir_p(File.dirname(client_file))
    FileUtils.mkdir_p(File.dirname(global_file))
    write_valid_ebook_file(client_file)
    write_valid_ebook_file(global_file)
    client = DownloadClient.create!(
      name: "Separate Local Client", client_type: :transmission,
      url: "http://localhost:9091", download_path: client_root
    )
    @download.update!(download_client: client, download_path: client_file)
    SettingsService.set(:download_remote_path, "")

    resolution = PostProcessingJob.new.send(:remap_download_path, client_file, @download.reload)

    assert_equal client_file, resolution[:path]
    assert_includes resolution[:authorized_roots], client_root
  ensure
    FileUtils.rm_rf(client_root) if client_root
  end

  test "does not infer a host prefix for a missing local client directory" do
    client_root = File.join(@temp_download_base, "missing-client")
    relative = File.join("completed", "release", "Book.epub")
    global_file = File.join(@temp_download_base, relative)
    FileUtils.mkdir_p(File.dirname(global_file))
    write_valid_ebook_file(global_file)
    reported_file = File.join(client_root, relative)
    client = DownloadClient.create!(
      name: "Missing Local Client", client_type: :transmission,
      url: "http://localhost:9091", download_path: client_root
    )
    @download.update!(download_client: client, download_path: reported_file)
    SettingsService.set(:download_remote_path, "")

    resolution = PostProcessingJob.new.send(:remap_download_path, reported_file, @download.reload)

    assert_not_equal global_file, resolution[:path]
    assert_not File.exist?(resolution[:path])
  end

  test "does not remap a single-file path up to the shared category folder" do
    category_dir = File.join(@temp_download_base, "books")
    FileUtils.mkdir_p(category_dir)
    write_valid_ebook_file(File.join(category_dir, "other-release.epub"))

    client = DownloadClient.create!(
      name: "SABnzbd Category Guard",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key",
      category: "books"
    )
    @download.update!(
      download_client: client,
      download_path: "/Data/Downloads/Usenet/Books/missing-release.epub"
    )

    SettingsService.set(:download_remote_path, "")
    resolution = PostProcessingJob.new.send(
      :remap_download_path,
      @download.download_path,
      @download.reload
    )

    assert_not_equal category_dir, resolution[:path]
    assert_not File.exist?(resolution[:path].to_s)
  end

  test "remaps path using client download_path with category" do
    # Scenario: client has a download_path and category, global remote doesn't match
    category_dir = File.join(@temp_source, "Test Audiobook")
    FileUtils.mkdir_p(category_dir)
    File.write(File.join(category_dir, "audiobook.mp3"), "test audio content")

    client = DownloadClient.create!(
      name: "qBit DlPath Test",
      client_type: :qbittorrent,
      url: "http://localhost:8080",
      category: "shelfarr",
      download_path: @temp_source
    )

    @download.update!(
      download_client: client,
      download_path: "/mnt/torrents/shelfarr/Test Audiobook"
    )

    SettingsService.set(:download_remote_path, "")
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert File.exist?(File.join(expected_dest, "audiobook.mp3")),
      "File should be copied using client download_path + category extraction"
  end

  test "retries later when source path is not visible yet" do
    FileUtils.rm_rf(@temp_source)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:post_processing_source_path_retries, 2)

    retry_args = ->(args) { args.first(2) == [ @download.id, 1 ] && args.third.present? }
    retry_job = assert_enqueued_with(job: PostProcessingJob, args: retry_args) do
      PostProcessingJob.perform_now(@download.id)
    end

    @request.reload
    assert @request.processing?
    assert_nil @request.issue_description
    assert_equal retry_job.arguments.third, @download.reload.post_processing_job_id
  end

  test "retries later when a reference target is not visible yet" do
    FileUtils.rm_rf(@temp_source)
    debrid_root = Dir.mktmpdir("delayed-reference-target")
    staging = File.join(@temp_download_base, "delayed-audiobook.m4b")
    target = File.join(debrid_root, "delayed-audiobook.m4b")
    File.symlink(target, staging)
    @download.update!(download_path: staging)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "reference")
    SettingsService.set(:download_remote_path, debrid_root)
    SettingsService.set(:post_processing_source_path_retries, 2)

    retry_args = ->(args) { args.first(2) == [ @download.id, 1 ] && args.third.present? }
    retry_job = assert_enqueued_with(job: PostProcessingJob, args: retry_args) do
      PostProcessingJob.perform_now(@download.id)
    end

    assert @request.reload.processing?
    assert_nil @request.issue_description
    File.binwrite(target, "delayed debrid audio")
    retry_job.perform_now

    assert @request.reload.completed?, @request.issue_description
    referenced = Dir.glob(File.join(@temp_dest_base, "**", "*.m4b")).sole
    assert_equal Pathname(target).realpath.to_s, File.readlink(referenced)
    assert_equal "delayed debrid audio", File.binread(referenced)
  ensure
    FileUtils.rm_rf(debrid_root)
  end

  test "retries later when a reference target disappears after authorization" do
    FileUtils.rm_rf(@temp_source)
    debrid_root = Dir.mktmpdir("vanished-reference-target")
    staging = File.join(@temp_download_base, "vanished-audiobook.m4b")
    target = File.join(debrid_root, "vanished-audiobook.m4b")
    File.binwrite(target, "temporary debrid audio")
    File.symlink(target, staging)
    @download.update!(download_path: staging)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "reference")
    SettingsService.set(:download_remote_path, debrid_root)
    SettingsService.set(:post_processing_source_path_retries, 2)

    job = PostProcessingJob.new(@download.id)
    authorize = job.method(:validate_download_specific_source_path!)
    authorize_then_hide = lambda do |*arguments|
      authorization = authorize.call(*arguments)
      File.unlink(target)
      authorization
    end
    retry_args = ->(args) { args.first(2) == [ @download.id, 1 ] && args.third.present? }

    retry_job = assert_enqueued_with(job: PostProcessingJob, args: retry_args) do
      job.stub(:validate_download_specific_source_path!, authorize_then_hide) { job.perform_now }
    end

    assert @request.reload.processing?
    assert_nil @request.issue_description
    assert_empty Dir.glob(File.join(@temp_dest_base, "**", "*.m4b"))

    File.binwrite(target, "restored debrid audio")
    retry_job.perform_now

    assert @request.reload.completed?, @request.issue_description
    referenced = Dir.glob(File.join(@temp_dest_base, "**", "*.m4b")).sole
    assert_equal Pathname(target).realpath.to_s, File.readlink(referenced)
    assert_equal "restored debrid audio", File.binread(referenced)
  ensure
    FileUtils.rm_rf(debrid_root)
  end

  test "retries later when the library publication lock stays busy" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:post_processing_source_path_retries, 2)
    busy = ->(*) { raise FileCopyService::PublicationBusyError, "library busy" }
    retry_args = ->(args) { args.first(2) == [ @download.id, 1 ] && args.third.present? }

    retry_job = FileCopyService.stub(:cp_noreplace, busy) do
      assert_enqueued_with(job: PostProcessingJob, args: retry_args) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.processing?
    assert_nil @request.issue_description
    assert_equal retry_job.arguments.third, @download.reload.post_processing_job_id
  end

  test "non-reference acquisition clears stale reference target provenance" do
    SettingsService.set(:audiobookshelf_url, "")
    root_stat = File.lstat(@temp_download_base)
    @book.update!(reference_target_roots: [
      {
        path: Pathname(@temp_download_base).realpath.to_s,
        device: root_stat.dev,
        inode: root_stat.ino
      }
    ])

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.completed?, @request.issue_description
    assert_empty @book.reload.reference_target_roots
  end

  test "copies when source path appears on a later retry" do
    FileUtils.rm_rf(@temp_source)
    SettingsService.set(:audiobookshelf_url, "")

    retry_args = ->(args) { args.first(2) == [ @download.id, 1 ] && args.third.present? }
    retry_job = assert_enqueued_with(job: PostProcessingJob, args: retry_args) do
      PostProcessingJob.perform_now(@download.id)
    end

    FileUtils.mkdir_p(@temp_source)
    File.write(File.join(@temp_source, "audiobook.mp3"), "test audio content")
    retry_job.perform_now

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?
    assert File.exist?(File.join(expected_dest, "audiobook.mp3"))
  end

  test "duplicate retry chains import an ebook only once" do
    FileUtils.rm_rf(@temp_source)
    @book.update!(book_type: :ebook)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:post_processing_source_path_retries, 2)
    SettingsService.set(:audiobookshelf_ebook_library_id, "ebook-library")
    completed_notifications = []
    library_scans = []

    LibraryPlatformClient.stub(:configured?, true) do
      LibraryPlatformClient.stub(:scan_library, ->(library_id) { library_scans << library_id }) do
        NotificationService.stub(:request_completed, ->(request) { completed_notifications << request.id }) do
          3.times { PostProcessingJob.perform_now(@download.id) }

          retry_jobs = enqueued_jobs.select { |job| job[:job] == PostProcessingJob }
          waiting_events = @request.request_events.where(event_type: "post_processing_waiting", download_id: @download.id)

          assert_equal 1, retry_jobs.count
          assert_equal 1, waiting_events.count

          retry_args = ->(args) { args.first(2) == [ @download.id, 1 ] && args.third.present? }
          retry_job = assert_enqueued_with(job: PostProcessingJob, args: retry_args)
          assert_equal retry_job.arguments.third, @download.reload.post_processing_job_id

          FileUtils.mkdir_p(@temp_source)
          write_valid_ebook_file(File.join(@temp_source, "Original.epub"))
          retry_job.perform_now

          2.times { PostProcessingJob.perform_now(@download.id, 1) }
        end
      end
    end

    imported_files = Dir.glob(File.join(@temp_dest_base, "**", "*.epub"))

    assert_equal [ "Test Author - Test Audiobook.epub" ], imported_files.map { |path| File.basename(path) }
    assert_equal [ @request.id ], completed_notifications
    assert_equal [ "ebook-library" ], library_scans
    assert @request.reload.completed?
  end

  test "post-processing ownership is stable for one job and rejects another" do
    owner = PostProcessingJob.new(@download.id)
    duplicate = PostProcessingJob.new(@download.id)

    assert @download.claim_post_processing!(owner.job_id)
    assert @download.claim_post_processing!(owner.job_id)
    assert_not @download.claim_post_processing!(duplicate.job_id)
    assert_equal owner.job_id, @download.reload.post_processing_job_id

    assert duplicate.job_id.present?
    assert @download.claim_post_processing!(duplicate.job_id, expected_owner_job_id: owner.job_id)
    assert_equal duplicate.job_id, @download.reload.post_processing_job_id
  end

  test "duplicate delivery of one job cannot import concurrently" do
    SettingsService.set(:audiobookshelf_url, "")
    original_job = PostProcessingJob.new(@download.id)
    duplicate_job = PostProcessingJob.deserialize(original_job.serialize)
    real_copy = FileCopyService.method(:copy_source_io)
    entered_copy = Queue.new
    release_copy = Queue.new
    paused = false
    errors = Queue.new
    first = nil
    duplicate = nil

    pausing_copy = lambda do |source, target, heartbeat: nil|
      unless paused
        paused = true
        entered_copy << true
        release_copy.pop
      end
      real_copy.call(source, target, heartbeat: heartbeat)
    end

    FileCopyService.stub(:copy_source_io, pausing_copy) do
      first = Thread.new do
        original_job.perform_now
      rescue => error
        errors << error
      end
      entered_copy.pop
      duplicate = Thread.new do
        duplicate_job.perform_now
      rescue => error
        errors << error
      end

      sleep 0.05
      assert duplicate.alive?
      release_copy << true
      first.join
      duplicate.join
    end

    expected_directory = File.join(@temp_dest_base, @book.author, @book.title)
    flunk errors.pop.full_message unless errors.empty?
    assert @request.reload.completed?
    assert_equal [ "audiobook.mp3" ], Dir.children(expected_directory)
  ensure
    release_copy << true if release_copy && first&.alive?
    first&.join
    duplicate&.join
  end

  test "scheduled retry owns durable recovery and blocks cancellation" do
    FileUtils.rm_rf(@temp_source)
    SettingsService.set(:audiobookshelf_url, "")

    retry_args = ->(args) { args.first(2) == [ @download.id, 1 ] && args.third.present? }
    retry_job = assert_enqueued_with(job: PostProcessingJob, args: retry_args) do
      PostProcessingJob.perform_now(@download.id)
    end

    error = assert_raises(Request::CancellationBlockedError) { @request.cancel! }
    FileUtils.mkdir_p(@temp_source)
    File.write(File.join(@temp_source, "audiobook.mp3"), "test audio content")
    retry_job.perform_now

    expected_file = File.join(@temp_dest_base, @book.author, @book.title, "audiobook.mp3")
    assert_match(/post-processing recovery/i, error.message)
    assert @request.reload.completed?
    assert File.exist?(expected_file)
  end

  test "cancellation cannot interleave after post-processing claims the request" do
    SettingsService.set(:audiobookshelf_url, "")
    job = PostProcessingJob.new(@download.id)
    real_import = job.method(:import_files)
    cancellation_error = nil

    job.stub(:import_files, ->(*args, **kwargs) {
      cancellation_error = assert_raises(Request::CancellationBlockedError) do
        @request.reload.cancel!
      end
      real_import.call(*args, **kwargs)
    }) do
      job.perform_now
    end

    assert_match(/post-processing recovery/i, cancellation_error.message)
    assert @request.reload.completed?
    assert_nil @download.reload.post_processing_job_id
  end

  test "a hard kill during atomic finalization retains owner and retries idempotently" do
    SettingsService.set(:audiobookshelf_url, "")
    first_job = PostProcessingJob.new(@download.id)
    real_track = ActivityTracker.method(:track)
    kill_during_completion = lambda do |action, **options|
      raise Interrupt, "simulated hard kill" if action == "request.completed"

      real_track.call(action, **options)
    end

    ActivityTracker.stub(:track, kill_during_completion) do
      assert_raises(Interrupt) { first_job.perform_now }
    end

    imported_file = File.join(
      @temp_dest_base,
      @book.author,
      @book.title,
      "audiobook.mp3"
    )
    assert File.exist?(imported_file)
    assert_nil @book.reload.file_path
    assert @request.reload.processing?
    assert_equal first_job.job_id, @download.reload.post_processing_job_id

    retry_job = PostProcessingJob.new(@download.id, 0, first_job.job_id)
    retry_job.perform_now

    assert_equal imported_file.sub(%r{/audiobook\.mp3\z}, ""), @book.reload.file_path
    assert @request.reload.completed?
    assert_nil @download.reload.post_processing_job_id
    assert_equal "test audio content", File.binread(imported_file)
  end

  test "recovers a legacy crash after Book path attachment but before Request completion" do
    SettingsService.set(:audiobookshelf_url, "")
    imported_path = File.join(@temp_dest_base, "legacy-import.m4b")
    File.binwrite(imported_path, "legacy imported bytes")
    @book.update!(file_path: imported_path)
    @request.update!(status: :processing)
    @download.update!(post_processing_job_id: "legacy-post-processing-owner")
    retry_job = PostProcessingJob.new(
      @download.id,
      0,
      "legacy-post-processing-owner"
    )

    retry_job.perform_now

    assert @request.reload.completed?
    assert_nil @download.reload.post_processing_job_id
    assert_equal imported_path, @book.reload.file_path
    assert_equal "legacy imported bytes", File.binread(imported_path)
    assert File.exist?(@temp_source), "legacy recovery must not remove an unverified source"
  end

  test "retry recovers when an existing library entry cannot be verified" do
    SettingsService.set(:audiobookshelf_url, "")
    stale_path = File.join(@temp_dest_base, "unmapped-host-library", @book.title)
    @book.update!(file_path: stale_path)
    @request.update!(
      status: :processing,
      attention_needed: true,
      issue_description: "Post-processing failed: The existing library entry could not be verified; its database state was preserved for review"
    )
    @download.update!(post_processing_job_id: "unverified-library-owner")

    assert_equal :post_processing_queued, @request.retry_now!
    perform_enqueued_jobs only: PostProcessingJob

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?, @request.issue_description
    assert_not @request.attention_needed?
    assert_nil @request.issue_description
    assert_nil @download.reload.post_processing_job_id
    assert File.exist?(File.join(expected_dest, "audiobook.mp3"))
    assert_equal expected_dest, @book.reload.file_path
    assert File.exist?(@temp_source), "copy-mode recovery must retain the download source"
  end

  test "recovery preserves an existing library entry when access is denied" do
    SettingsService.set(:audiobookshelf_url, "")
    existing_path = File.join(@temp_dest_base, "existing.m4b")
    File.binwrite(existing_path, "existing library bytes")
    @book.update!(file_path: existing_path)
    real_lstat = File.method(:lstat)
    denied_lstat = lambda do |path|
      raise Errno::EACCES, "library temporarily inaccessible" if path.to_s == existing_path

      real_lstat.call(path)
    end

    File.stub(:lstat, denied_lstat) { PostProcessingJob.perform_now(@download.id) }

    assert_not @request.reload.completed?
    assert @request.attention_needed?
    assert_equal existing_path, @book.reload.file_path
    assert_equal "existing library bytes", File.binread(existing_path)
    assert_not File.exist?(File.join(@temp_dest_base, @book.author, @book.title))
    assert File.exist?(@temp_source)
  end

  test "reimport at the stale path replaces obsolete reference provenance" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "reference")
    stale_path = File.join(@temp_dest_base, @book.author, @book.title)
    @book.update!(file_path: stale_path, reference_target_roots: [
      { "path" => "/obsolete-download-mount", "device" => 1, "inode" => 2 }
    ])

    PostProcessingJob.perform_now(@download.id)

    assert @request.reload.completed?, @request.issue_description
    assert_equal stale_path, @book.reload.file_path
    assert_equal [ File.realpath(@temp_download_base) ], @book.reference_target_roots.map { |root| root.path.to_s }
    assert File.symlink?(File.join(stale_path, "audiobook.mp3"))
  end

  test "a late completion-side-effect failure cannot reopen a completed request" do
    SettingsService.set(:audiobookshelf_url, "")
    job = PostProcessingJob.new(@download.id)

    job.stub(:run_completion_side_effects, ->(*) { raise IOError, "late failure" }) do
      job.perform_now
    end

    assert @request.reload.completed?
    assert_not @request.attention_needed?
    assert_nil @download.reload.post_processing_job_id
    assert @book.reload.file_path.present?
  end

  test "logs and attention state do not expose titles paths raw errors or backtraces" do
    secret_title = "PRIVATE TITLE #{SecureRandom.hex(8)}"
    secret_path = "/private/library/#{SecureRandom.hex(8)}/#{secret_title}"
    @book.update!(title: secret_title)
    @download.update!(download_path: secret_path)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:post_processing_source_path_retries, 0)

    output = capture_private_post_processing_logs do
      PostProcessingJob.perform_now(@download.id)
    end

    issue = @request.reload.issue_description
    assert_includes output, "Download ##{@download.id} failed: RuntimeError"
    refute_includes output, secret_title
    refute_includes output, secret_path
    refute_includes output, "post_processing_job.rb:"
    refute_includes issue, secret_title
    refute_includes issue, secret_path
    assert_match(/source path not found/i, issue)
  end

  test "debug SQL around successful finalization does not expose library path binds" do
    secret_title = "PRIVATE BIND TITLE #{SecureRandom.hex(8)}"
    secret_root = File.join(@temp_dest_base, "private-bind-#{SecureRandom.hex(8)}")
    FileUtils.mkdir_p(secret_root)
    @book.update!(title: secret_title)
    SettingsService.set(:audiobook_output_path, secret_root)
    SettingsService.set(:audiobookshelf_url, "")

    output = capture_private_post_processing_logs do
      NotificationService.stub(:request_completed, true) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.completed?
    refute_includes output, secret_title
    refute_includes output, secret_root
    refute_match(/Book Update.*file_path/i, output)
  end

  test "marks request for attention when source path is blank" do
    @download.update!(download_path: "")

    PostProcessingJob.perform_now(@download.id)
    @request.reload

    assert @request.attention_needed?
    assert_match /source path is blank/i, @request.issue_description
  end

  test "a download client outage while re-reading a blank path reports the missing path" do
    client = DownloadClient.create!(
      name: "Unavailable Deluge",
      client_type: :deluge,
      url: "http://localhost:8112",
      password: "adminadmin"
    )
    Thread.current[:deluge_sessions] = { client.id => { cookie: "sessionid=cached" } }
    @download.update!(download_client: client, download_type: "torrent", external_id: "b" * 40, download_path: "")

    VCR.turned_off do
      stub_request(:post, "http://localhost:8112/json")
        .with(body: /"core.get_torrents_status"/)
        .to_return(status: 503, headers: { "Content-Type" => "application/json" }, body: {}.to_json)

      PostProcessingJob.perform_now(@download.id)
    end

    assert_match(/did not report/, @request.reload.issue_description)
    assert_no_match(/TypeError|safe filesystem operation/, @request.issue_description)
  ensure
    Thread.current[:deluge_sessions] = {}
  end

  test "re-reads a blank download path from SABnzbd so a post-processing retry can recover" do
    client = DownloadClient.create!(
      name: "Retry SABnzbd",
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(
      download_client: client,
      external_id: "SABnzbd_nzo_retry_blank",
      download_path: "",
      post_processing_job_id: "failed-blank-path-job"
    )
    @request.update!(
      status: :processing,
      attention_needed: true,
      issue_description: "Post-processing failed: Source path is blank because the download client did not report one"
    )
    SettingsService.set(:audiobookshelf_url, "")

    VCR.turned_off do
      stub_request(:get, %r{localhost:8080/api.*mode=queue})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: { "queue" => { "slots" => [] } }.to_json
        )
      stub_request(:get, %r{localhost:8080/api.*mode=history})
        .to_return(
          status: 200,
          headers: { "Content-Type" => "application/json" },
          body: {
            "history" => {
              "slots" => [
                {
                  "nzo_id" => "SABnzbd_nzo_retry_blank",
                  "name" => "Recovered Download",
                  "status" => "Completed",
                  "bytes" => 1024,
                  "storage" => @temp_source
                }
              ]
            }
          }.to_json
        )
      stub_request(:get, "http://localhost:8080/api")
        .with(query: hash_including("mode" => "queue", "name" => "delete", "value" => "SABnzbd_nzo_retry_blank"))
        .to_return(status: 200, body: { "status" => true }.to_json, headers: { "Content-Type" => "application/json" })

      assert_equal :post_processing_queued, @request.retry_post_processing_now!
      perform_enqueued_jobs only: PostProcessingJob
    end

    assert_equal @temp_source, @download.reload.download_path
    assert @request.reload.completed?, @request.issue_description
    assert_not @request.attention_needed?
  end

  %w[Extracting Moving Failed].each do |client_status|
    test "blank-path retry does not import or delete a #{client_status} SABnzbd job" do
      client = DownloadClient.create!(
        name: "Retry #{client_status}", client_type: :sabnzbd,
        url: "http://localhost:8080", api_key: "test-api-key"
      )
      @download.update!(
        download_client: client, external_id: "nzo_retry_blank", download_path: "",
        post_processing_job_id: "failed-blank-job"
      )
      @request.update!(status: :processing, attention_needed: true, issue_description: "Source path is blank")
      SettingsService.set(:audiobookshelf_url, "")

      VCR.turned_off do
        stub_request(:get, %r{localhost:8080/api.*mode=queue})
          .to_return(status: 200, headers: { "Content-Type" => "application/json" },
            body: { queue: { slots: [] } }.to_json)
        stub_request(:get, %r{localhost:8080/api.*mode=history})
          .to_return(status: 200, headers: { "Content-Type" => "application/json" },
            body: { history: { slots: [ {
              nzo_id: "nzo_retry_blank", name: "Partial download", status: client_status,
              bytes: 1024, storage: @temp_source
            } ] } }.to_json)
        deletion = stub_request(:get, "http://localhost:8080/api")
          .with(query: hash_including("mode" => "queue", "name" => "delete", "value" => "nzo_retry_blank"))
          .to_return(status: 200, body: { status: true }.to_json, headers: { "Content-Type" => "application/json" })

        assert_equal :post_processing_queued, @request.retry_post_processing_now!
        perform_enqueued_jobs only: PostProcessingJob

        assert_not @request.reload.completed?
        assert @request.attention_needed?
        assert_equal "", @download.reload.download_path
        assert_nil @book.reload.file_path
        assert_empty Dir.children(@temp_dest_base)
        assert_not_requested deletion
      end
    end
  end

  test "sends attention notification when post-processing fails" do
    @download.update!(download_path: "")
    attention_requests = []

    NotificationService.stub :request_attention, ->(req) { attention_requests << req } do
      PostProcessingJob.perform_now(@download.id)
    end

    assert_equal [ @request ], attention_requests
  end

  test "marks request for attention when source path does not exist" do
    @download.update!(download_path: "/nonexistent/path/that/does/not/exist")
    SettingsService.set(:post_processing_source_path_retries, 1)

    PostProcessingJob.perform_now(@download.id, 1)

    @request.reload

    assert @request.attention_needed?
    assert_match /source path not found/i, @request.issue_description
  end

  test "imports supported ebook files and skips unsupported files in the directory" do
    FileUtils.rm_rf(@temp_source)
    nested_source = File.join(@temp_source, "Nested")
    FileUtils.mkdir_p(nested_source)
    write_valid_ebook_file(File.join(@temp_source, "Valid Book.epub"))
    File.write(File.join(nested_source, "alternate.rtf"), "unsupported alternate format")

    @book.update!(book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    @request.reload
    assert @request.completed?
    assert_not @request.attention_needed?
    assert File.exist?(File.join(expected_dest, "Test Author - Test Audiobook.epub"))
    assert_not File.exist?(File.join(expected_dest, "alternate.rtf"))
  end

  test "marks ebook directory import for attention when it has no supported ebook files" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    File.write(File.join(@temp_source, "alternate.rtf"), "unsupported alternate format")

    @book.update!(book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    @request.reload
    assert @request.attention_needed?
    assert_match /no supported ebook files found/i, @request.issue_description
    assert_not File.exist?(File.join(expected_dest, "alternate.rtf"))
  end

  test "archive-only torrent fails closed and auto-select grabs the next release" do
    info_hash = "a" * 40
    other_hash = "b" * 40
    prepare_ebook_import!
    zip_path = write_scene_archive_release!(@temp_source)
    zip_bytes = File.binread(zip_path)
    selected = create_torrent_result!(status: :selected, seeders: 40, info_hash: info_hash)
    duplicate = create_torrent_result!(
      status: :rejected, seeders: 90, info_hash: info_hash, indexer: "OtherIndexer"
    )
    fallback = create_torrent_result!(
      status: :rejected, seeders: 12, info_hash: other_hash, indexer: "FallbackIndexer"
    )
    attach_torrent_download!(info_hash: info_hash, search_result: selected)
    enable_auto_select!
    clear_enqueued_jobs

    refute_archive_extraction { PostProcessingJob.perform_now(@download.id) }

    assert_equal "failed", @download.reload.status
    assert_nil @download.post_processing_job_id
    assert_equal info_hash, @download.blocklisted_info_hash
    assert_archive_only_message selected.reload.blocklist_reason
    assert selected.blocklisted?
    assert duplicate.reload.blocklisted?
    assert fallback.reload.selected?
    assert @request.reload.downloading?
    assert_not @request.attention_needed?
    queued = @request.downloads.order(:id).last
    assert_equal fallback.id, queued.search_result_id
    assert queued.queued?
    assert_enqueued_with(job: DownloadJob)
    assert_not File.exist?(ebook_import_directory)
    assert_equal zip_bytes, File.binread(zip_path)
  end

  test "archive-only torrent with auto-select disabled stays failed until Retry imports the unpacked book" do
    prepare_ebook_import!
    zip_path = write_scene_archive_release!(@temp_source)
    zip_bytes = File.binread(zip_path)
    selected = create_torrent_result!(status: :selected, seeders: 20, info_hash: "c" * 40)
    attach_torrent_download!(info_hash: "c" * 40, search_result: selected)
    SettingsService.set(:auto_select_enabled, false)
    clear_enqueued_jobs

    refute_archive_extraction { PostProcessingJob.perform_now(@download.id) }

    assert_equal "failed", @download.reload.status
    assert @download.post_processing_job_id.present?
    assert_not selected.reload.blocklisted?
    assert @request.reload.attention_needed?
    assert @request.processing?
    assert @request.post_processing_recovery_pending?
    assert @request.can_retry?
    assert_archive_only_message @request.issue_description
    assert_no_enqueued_jobs only: DownloadJob
    assert_not File.exist?(ebook_import_directory)

    write_valid_ebook_file(File.join(@temp_source, "Unpacked Book.epub"))

    assert_equal :post_processing_queued, @request.retry_now!
    refute_archive_extraction { perform_enqueued_jobs only: PostProcessingJob }

    assert @request.reload.completed?, @request.issue_description
    assert_equal "completed", @download.reload.status
    assert File.exist?(File.join(ebook_import_directory, "Test Author - Test Audiobook.epub"))
    assert_not File.exist?(File.join(ebook_import_directory, "Book Title.epub"))
    assert_not File.exist?(File.join(ebook_import_directory, "Book.Title.zip"))
    assert_equal zip_bytes, File.binread(zip_path)
  end

  test "archive-only torrent with no alternate release is blocklisted for manual review" do
    prepare_ebook_import!
    write_scene_archive_release!(@temp_source)
    selected = create_torrent_result!(status: :selected, seeders: 30, info_hash: "d" * 40)
    attach_torrent_download!(info_hash: "d" * 40, search_result: selected)
    enable_auto_select!
    clear_enqueued_jobs

    refute_archive_extraction { PostProcessingJob.perform_now(@download.id) }

    assert_equal "failed", @download.reload.status
    assert_nil @download.post_processing_job_id
    assert_archive_only_message selected.reload.blocklist_reason
    assert selected.blocklisted?
    assert @request.reload.not_found?
    assert @request.attention_needed?
    assert_archive_only_message @request.issue_description
    assert_match(/no suitable alternative/i, @request.issue_description)
    assert_no_enqueued_jobs only: DownloadJob
    assert_not File.exist?(ebook_import_directory)
  end

  test "audiobook torrent that only contains an archive is not imported" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:auto_select_enabled, false)
    FileUtils.rm_rf(@temp_source)
    write_scene_archive_release!(@temp_source)
    attach_torrent_download!(info_hash: "e" * 40)

    refute_archive_extraction { PostProcessingJob.perform_now(@download.id) }

    assert_equal "failed", @download.reload.status
    assert @request.reload.attention_needed?
    assert_archive_only_message @request.issue_description
    assert_not File.exist?(File.join(@temp_dest_base, @book.author, @book.title))
  end

  test "single-file archive torrent is not imported as the audiobook" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:auto_select_enabled, false)
    FileUtils.rm_rf(@temp_source)
    zip_path = write_packed_ebook_zip(File.join(@temp_download_base, "packed-audiobook.zip"))
    @download.update!(download_path: zip_path)
    attach_torrent_download!(info_hash: "f" * 40)

    refute_archive_extraction { PostProcessingJob.perform_now(@download.id) }

    assert_equal "failed", @download.reload.status
    assert_archive_only_message @request.reload.issue_description
    assert_not File.exist?(File.join(@temp_dest_base, @book.author, @book.title))
    assert_equal File.binread(zip_path).bytesize, File.size(zip_path)
  end

  test "torrent ebook with a loose epub imports that file and leaves the archive packed" do
    prepare_ebook_import!
    zip_path = write_scene_archive_release!(@temp_source)
    zip_bytes = File.binread(zip_path)
    write_valid_ebook_file(File.join(@temp_source, "Loose Book.epub"))
    attach_torrent_download!(info_hash: "1" * 40)

    refute_archive_extraction { PostProcessingJob.perform_now(@download.id) }

    assert @request.reload.completed?, @request.issue_description
    assert_equal "completed", @download.reload.status
    assert File.exist?(File.join(ebook_import_directory, "Test Author - Test Audiobook.epub"))
    assert_not File.exist?(File.join(ebook_import_directory, "Book.Title.zip"))
    assert_not File.exist?(File.join(ebook_import_directory, "Book Title.epub"))
    assert_equal zip_bytes, File.binread(zip_path)
  end

  test "usenet download that only contains an archive keeps the generic import failure" do
    prepare_ebook_import!
    write_scene_archive_release!(@temp_source)
    client = DownloadClient.create!(
      name: "Archive SABnzbd #{SecureRandom.hex(4)}",
      client_type: :sabnzbd,
      url: "http://sabnzbd.test:8080",
      api_key: "test-api-key"
    )
    @download.update!(download_client: client, download_type: "usenet", external_id: "nzo_archive_only")

    PostProcessingJob.perform_now(@download.id)

    assert_equal "completed", @download.reload.status
    assert @request.reload.attention_needed?
    assert_match(/no supported ebook files found/i, @request.issue_description)
    assert_no_match(/only contains archives/i, @request.issue_description)
    assert_not File.exist?(ebook_import_directory)
  end

  test "torrent with no archive and no ebook keeps the generic import failure" do
    prepare_ebook_import!
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    File.write(File.join(@temp_source, "notes.rtf"), "not an ebook")
    attach_torrent_download!(info_hash: "2" * 40)

    PostProcessingJob.perform_now(@download.id)

    assert_equal "completed", @download.reload.status
    assert @request.reload.attention_needed?
    assert_match(/no supported ebook files found/i, @request.issue_description)
    assert_no_match(/only contains archives/i, @request.issue_description)
  end

  test "torrent with an archive plus another unsupported file keeps the generic import failure" do
    prepare_ebook_import!
    write_scene_archive_release!(@temp_source)
    File.write(File.join(@temp_source, "notes.rtf"), "not an ebook")
    attach_torrent_download!(info_hash: "3" * 40)

    PostProcessingJob.perform_now(@download.id)

    assert_equal "completed", @download.reload.status
    assert @request.reload.attention_needed?
    assert_match(/no supported ebook files found/i, @request.issue_description)
    assert_no_match(/only contains archives/i, @request.issue_description)
    assert_not File.exist?(ebook_import_directory)
  end

  test "marks single file ebook import for attention when extension is unsupported" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    source_file = File.join(@temp_source, "payload.exe")
    File.write(source_file, "bad executable content")

    @book.update!(book_type: :ebook)
    @download.update!(download_path: source_file)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    @request.reload
    assert @request.attention_needed?
    assert_match /unsupported ebook import file type/i, @request.issue_description
    assert_not File.exist?(File.join(expected_dest, "Test Author - Test Audiobook.exe"))
  end

  test "marks ebook import for attention when allowed ebook extension has invalid content" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    source_file = File.join(@temp_source, "payload.epub")
    File.binwrite(source_file, "MZ bad executable content")

    @book.update!(book_type: :ebook)
    @download.update!(download_path: source_file)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    @request.reload
    assert @request.attention_needed?
    assert_match /unsupported ebook import file type/i, @request.issue_description
    assert_not File.exist?(File.join(expected_dest, "Test Author - Test Audiobook.epub"))
  end

  test "marks ebook directory import for attention when image sidecar has invalid content" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "Valid Book.epub"))
    File.binwrite(File.join(@temp_source, "cover.jpg"), "MZ bad executable content")

    @book.update!(book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)

    expected_dest = File.join(@temp_dest_base, @book.author, @book.title)
    @request.reload
    assert @request.attention_needed?
    assert_match /unsupported ebook import file type/i, @request.issue_description
    assert_not File.exist?(File.join(expected_dest, "cover.jpg"))
    assert_not File.exist?(File.join(expected_dest, "Test Author - Test Audiobook.epub"))
  end

  test "trigger_library_scan schedules a delayed inventory refresh after scan" do
    SettingsService.set(:audiobookshelf_url, "http://localhost:13378")
    SettingsService.set(:audiobookshelf_api_key, "test-api-key")
    SettingsService.set(:audiobookshelf_audiobook_library_id, "audio-lib")
    scanned = []
    clear_enqueued_jobs

    LibraryPlatformClient.stub(:scan_library, ->(library_id) { scanned << library_id }) do
      assert_enqueued_with(
        job: AudiobookshelfLibrarySyncJob,
        args: [ { post_scan: true } ]
      ) do
        PostProcessingJob.new.send(:trigger_library_scan, @book)
      end
    end

    assert_equal [ "audio-lib" ], scanned
  end

  test "copy import completes a chapter-per-file audiobook past the old publication journal cap" do
    SettingsService.set(:audiobookshelf_url, "")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    file_count = 1_001
    file_count.times do |index|
      File.binwrite(File.join(@temp_source, format("chapter-%04d.mp3", index)), "x")
    end

    LibraryPlatformClient.stub(:configured?, false) do
      NotificationService.stub(:request_completed, ->(_request) { true }) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    imported_dir = File.join(@temp_dest_base, @book.author, @book.title)
    assert @request.reload.completed?, @request.issue_description
    assert_equal file_count, Dir.children(imported_dir).size
    assert_nil @download.reload.library_replacement_state
  end

  test "retry completes a copy import whose publication journal already holds a thousand reused files" do
    SettingsService.set(:audiobookshelf_url, "")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    imported_dir = File.join(@temp_dest_base, @book.author, @book.title)
    FileUtils.mkdir_p(imported_dir)
    reused_paths = Array.new(1_000) do |index|
      name = format("chapter-%04d.mp3", index)
      source = File.join(@temp_source, name)
      destination = File.join(imported_dir, name)
      File.binwrite(source, "x")
      File.binwrite(destination, "x")
      Pathname(destination).expand_path.to_s
    end
    new_name = "chapter-1000.mp3"
    File.binwrite(File.join(@temp_source, new_name), "y")
    @download.update!(library_replacement_state: JSON.generate("published_paths" => reused_paths))

    LibraryPlatformClient.stub(:configured?, false) do
      NotificationService.stub(:request_completed, ->(_request) { true }) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.completed?, @request.issue_description
    assert_equal "y", File.binread(File.join(@book.reload.file_path, new_name))
    assert_equal 1_001, Dir.children(@book.file_path).size
    assert_nil @download.reload.library_replacement_state
  end

  test "blank library import modes leave copy and folder permissions unchanged" do
    SettingsService.set(:audiobookshelf_url, "")
    root_mode = File.stat(@temp_dest_base).mode & 0o777
    source = File.join(@temp_source, "audiobook.mp3")
    File.chmod(0o604, source)

    PostProcessingJob.perform_now(@download.id)

    destination_dir = File.join(@temp_dest_base, @book.author, @book.title)
    destination = File.join(destination_dir, "audiobook.mp3")
    assert @request.reload.completed?, @request.issue_description
    assert_equal 0o604, File.stat(source).mode & 0o777
    assert_equal 0o640, File.stat(destination).mode & 0o777
    assert_equal 0o750, File.stat(destination_dir).mode & 0o777
    assert_equal 0o750, File.stat(File.dirname(destination_dir)).mode & 0o777
    assert_equal root_mode, File.stat(@temp_dest_base).mode & 0o777
  end

  test "copy and move imports apply configured file and folder modes without changing the library root" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:library_import_file_mode, "0664")
    SettingsService.set(:library_import_folder_mode, "0775")
    root_mode = File.stat(@temp_dest_base).mode & 0o777
    source = File.join(@temp_source, "audiobook.mp3")
    File.chmod(0o604, source)

    PostProcessingJob.perform_now(@download.id)

    destination_dir = File.join(@temp_dest_base, @book.author, @book.title)
    destination = File.join(destination_dir, "audiobook.mp3")
    assert @request.reload.completed?, @request.issue_description
    assert_equal 0o604, File.stat(source).mode & 0o777
    assert_equal 0o664, File.stat(destination).mode & 0o777
    assert_equal 0o775, File.stat(destination_dir).mode & 0o777
    assert_equal 0o775, File.stat(File.dirname(destination_dir)).mode & 0o777
    assert_equal root_mode, File.stat(@temp_dest_base).mode & 0o777

    FileUtils.rm_rf(destination_dir)
    move_source = File.join(@temp_download_base, "move-source")
    FileUtils.mkdir_p(move_source)
    File.write(File.join(move_source, "audiobook.mp3"), "moved audio")
    File.chmod(0o604, File.join(move_source, "audiobook.mp3"))
    @request.update!(status: :downloading, issue_description: nil)
    @download.update!(status: :completed, download_path: move_source, post_processing_job_id: nil)
    SettingsService.set(:completed_download_import_mode, "move")

    PostProcessingJob.perform_now(@download.id)

    moved = File.join(destination_dir, "audiobook.mp3")
    assert @request.reload.completed?, @request.issue_description
    assert_not File.exist?(File.join(move_source, "audiobook.mp3"))
    assert_equal 0o664, File.stat(moved).mode & 0o777
    assert_equal 0o775, File.stat(destination_dir).mode & 0o777
    assert_equal root_mode, File.stat(@temp_dest_base).mode & 0o777
  end

  test "hardlinked imports keep the shared inode mode and still apply the folder mode" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")
    SettingsService.set(:library_import_file_mode, "0664")
    SettingsService.set(:library_import_folder_mode, "0775")
    source = File.join(@temp_source, "audiobook.mp3")
    File.chmod(0o604, source)
    root_mode = File.stat(@temp_dest_base).mode & 0o777

    PostProcessingJob.perform_now(@download.id)

    destination_dir = File.join(@temp_dest_base, @book.author, @book.title)
    destination = File.join(destination_dir, "audiobook.mp3")
    assert @request.reload.completed?, @request.issue_description
    assert_equal [ File.stat(source).dev, File.stat(source).ino ],
      [ File.stat(destination).dev, File.stat(destination).ino ]
    assert_equal 0o604, File.stat(source).mode & 0o777
    assert_equal 0o604, File.stat(destination).mode & 0o777
    assert_equal 0o775, File.stat(destination_dir).mode & 0o777
    assert_equal root_mode, File.stat(@temp_dest_base).mode & 0o777
  end

  test "hardlink fallback copies receive the configured file mode" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")
    SettingsService.set(:library_import_file_mode, "0664")
    SettingsService.set(:library_import_folder_mode, "0775")
    source = File.join(@temp_source, "audiobook.mp3")
    File.chmod(0o604, source)

    FileCopyService.stub(:hardlink_noreplace, ->(*) { raise FileCopyService::HardlinkUnsupportedError, "unsupported" }) do
      PostProcessingJob.perform_now(@download.id)
    end

    destination = File.join(@temp_dest_base, @book.author, @book.title, "audiobook.mp3")
    assert @request.reload.completed?, @request.issue_description
    assert_equal 0o604, File.stat(source).mode & 0o777
    refute_equal [ File.stat(source).dev, File.stat(source).ino ],
      [ File.stat(destination).dev, File.stat(destination).ino ]
    assert_equal 0o664, File.stat(destination).mode & 0o777
  end

  test "a library import chmod failure is a warning and does not fail the import" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:library_import_file_mode, "0664")
    SettingsService.set(:library_import_folder_mode, "0775")
    real_fchmod = FileCopyService.method(:native_fchmod)
    denying_fchmod = lambda do |descriptor, mode|
      raise Errno::EPERM, "nfs" if [ 0o664, 0o775 ].include?(mode)

      real_fchmod.call(descriptor, mode)
    end

    output = FileCopyService.stub(:native_fchmod, denying_fchmod) do
      capture_private_post_processing_logs do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    destination_dir = File.join(@temp_dest_base, @book.author, @book.title)
    destination = File.join(destination_dir, "audiobook.mp3")
    assert @request.reload.completed?, @request.issue_description
    assert_equal 0o640, File.stat(destination).mode & 0o777
    assert_equal 0o750, File.stat(destination_dir).mode & 0o777
    assert_includes output, "Could not apply the configured library import mode (Errno::EPERM)"
    refute_includes output, @temp_dest_base
    refute_includes output, @temp_source
  end

  test "reference imports do not chmod the download target" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "reference")
    SettingsService.set(:library_import_file_mode, "0664")
    SettingsService.set(:library_import_folder_mode, "0775")
    source = File.join(@temp_source, "audiobook.mp3")
    File.chmod(0o604, source)

    PostProcessingJob.perform_now(@download.id)

    destination_dir = File.join(@temp_dest_base, @book.author, @book.title)
    destination = File.join(destination_dir, "audiobook.mp3")
    assert @request.reload.completed?, @request.issue_description
    assert File.symlink?(destination)
    assert_equal 0o604, File.stat(source).mode & 0o777
    assert_equal 0o775, File.stat(destination_dir).mode & 0o777
  end

  test "folder modes are applied after the imported file exists" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:library_import_folder_mode, "0775")
    destination_dir = File.join(@temp_dest_base, @book.author, @book.title)
    file_present = []
    real_apply = LibraryImportPermissions.method(:apply_directory!)

    LibraryImportPermissions.stub(:apply_directory!, ->(path, root:) {
      file_present << File.exist?(File.join(destination_dir, "audiobook.mp3"))
      real_apply.call(path, root: root)
    }) do
      PostProcessingJob.perform_now(@download.id)
    end

    assert @request.reload.completed?, @request.issue_description
    assert_equal [ true ], file_present
    assert_equal 0o775, File.stat(destination_dir).mode & 0o777
    assert_equal 0o775, File.stat(File.dirname(destination_dir)).mode & 0o777
  end

  test "a failed import does not chmod library folders before publication finishes" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:library_import_file_mode, "0664")
    SettingsService.set(:library_import_folder_mode, "0775")
    author = File.join(@temp_dest_base, @book.author)
    sibling = File.join(author, "Sibling Title")
    FileUtils.mkdir_p(sibling)
    File.chmod(0o750, author)
    File.chmod(0o750, sibling)
    File.binwrite(File.join(sibling, "kept.mp3"), "kept")

    FileCopyService.stub(:cp_noreplace, ->(*) { raise Errno::ENOSPC, "library" }) do
      PostProcessingJob.perform_now(@download.id)
    end

    destination_dir = File.join(author, @book.title)
    assert @request.reload.attention_needed?
    assert_match(/out of space/, @request.issue_description)
    assert_equal 0o750, File.stat(author).mode & 0o777
    assert_equal 0o750, File.stat(sibling).mode & 0o777
    assert_equal "kept", File.binread(File.join(sibling, "kept.mp3"))
    assert_not File.exist?(File.join(destination_dir, "audiobook.mp3"))
    if File.directory?(destination_dir)
      assert_equal 0o750, File.stat(destination_dir).mode & 0o777
    end
  end

  test "hardlink fallback retry reuses chapters published with the configured file mode" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "hardlink")
    SettingsService.set(:library_import_file_mode, "0664")
    source_file = File.join(@temp_source, "audiobook.mp3")
    chapter = File.join(@temp_source, "chapter.mp3")
    File.chmod(0o604, source_file)
    File.write(chapter, "second chapter")
    File.chmod(0o604, chapter)
    destination = File.join(@temp_dest_base, @book.author, @book.title)
    state = { copies: 0, fail: true }
    real_copy = FileCopyService.method(:cp_noreplace)
    first_job = PostProcessingJob.new(@download.id)

    output = FileCopyService.stub(:hardlink_noreplace, ->(*) {
      raise FileCopyService::HardlinkUnsupportedError, "cross-filesystem"
    }) do
      FileCopyService.stub(:cp_noreplace, ->(*args, **kwargs) {
        state[:copies] += 1
        raise Errno::ENOSPC, "library" if state[:fail] && state[:copies] > 1

        real_copy.call(*args, **kwargs)
      }) do
        first_job.perform_now

        assert @request.reload.attention_needed?
        assert @request.processing?
        assert_equal [ "audiobook.mp3" ], Dir.children(destination).sort
        assert_equal 0o664, File.stat(File.join(destination, "audiobook.mp3")).mode & 0o777
        assert_equal 0o604, File.stat(source_file).mode & 0o777

        state[:fail] = false
        retry_job = PostProcessingJob.new(@download.id, 0, first_job.job_id)
        capture_private_post_processing_logs do
          retry_job.perform_now
        end
      end
    end

    assert @request.reload.completed?, @request.issue_description
    assert_equal [ "audiobook.mp3", "chapter.mp3" ], Dir.children(destination).sort
    assert_equal "test audio content", File.binread(File.join(destination, "audiobook.mp3"))
    assert_equal "second chapter", File.binread(File.join(destination, "chapter.mp3"))
    assert_equal 0o664, File.stat(File.join(destination, "audiobook.mp3")).mode & 0o777
    assert_equal 0o664, File.stat(File.join(destination, "chapter.mp3")).mode & 0o777
    assert_equal 0o604, File.stat(source_file).mode & 0o777
    assert_equal 0o604, File.stat(chapter).mode & 0o777
    refute_equal [ File.stat(source_file).dev, File.stat(source_file).ino ],
      [ File.stat(File.join(destination, "audiobook.mp3")).dev, File.stat(File.join(destination, "audiobook.mp3")).ino ]
    assert_includes output, "0 hardlinked, 1 copied after unsupported fallback, 1 reused"
  end

  test "flat copy imports chmod the file and leave the library root unchanged" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_path_template, "")
    SettingsService.set(:library_import_file_mode, "0664")
    SettingsService.set(:library_import_folder_mode, "0777")
    root_mode = File.stat(@temp_dest_base).mode & 0o777

    PostProcessingJob.perform_now(@download.id)

    destination = File.join(@temp_dest_base, "audiobook.mp3")
    assert @request.reload.completed?, @request.issue_description
    assert_equal 0o664, File.stat(destination).mode & 0o777
    assert_equal root_mode, File.stat(@temp_dest_base).mode & 0o777
  end

  private

  def post_processing_lock_busy?(download_id)
    slot = download_id % PostProcessingJob::POST_PROCESSING_LOCK_SLOTS
    path = Rails.root.join("tmp/post-processing-locks/#{slot}.lock")
    return false unless File.exist?(path)

    File.open(path, File::RDWR) do |file|
      acquired = file.flock(File::LOCK_EX | File::LOCK_NB)
      return true unless acquired

      file.flock(File::LOCK_UN)
      false
    end
  end

  def files_under(directory)
    Dir.children(directory).flat_map do |entry|
      path = File.join(directory, entry)
      if File.directory?(path)
        files_under(path)
      elsif File.file?(path)
        [ path ]
      else
        []
      end
    end
  end

  def interrupt_directory_move_before_source_deletion(external_id:)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    nested = File.join(@temp_source, "Disc One")
    FileUtils.mkdir_p(nested)
    File.write(File.join(nested, "chapter.mp3"), "chapter audio")
    client = DownloadClient.create!(
      name: "Directory move interruption #{external_id}",
      client_type: "transmission",
      url: "http://localhost:9091",
      username: "transmission",
      password: "transmission"
    )
    @download.update!(
      download_client: client,
      download_type: "torrent",
      external_id: external_id
    )
    job = PostProcessingJob.new(@download.id)
    job.stub(:remove_import_source, ->(*) { raise Interrupt, "simulated post-commit interruption" }) do
      assert_raises(Interrupt) { job.perform_now }
    end

    assert @request.reload.completed?
    assert File.exist?(@temp_source)
    assert @download.reload.post_processing_cleanup_state.present?
    assert_nil @download.external_id_released_at
    client
  end

  def crash_during_partial_move_quarantine!(external_id:, client_name:)
    source_epub, source_pdf, source_extra = prepare_ebook_download_with_two_books_and_repair_file
    pdf_bytes = File.binread(source_pdf)
    client = DownloadClient.create!(
      name: client_name,
      client_type: :sabnzbd,
      url: "http://localhost:8080",
      api_key: "test-api-key"
    )
    @download.update!(download_client: client, external_id: external_id)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:completed_download_import_mode, "move")
    SettingsService.set(:remove_completed_usenet_downloads, true)
    job = PostProcessingJob.new(@download.id)
    real_remove = FileCopyService.method(:remove_source_file)
    real_unlink = FileCopyService.method(:native_unlinkat)
    removing = lambda do |source_snapshot, destination_snapshot: nil, destination_snapshots: nil|
      destination_snapshot ||= Array(destination_snapshots).first
      basename = source_snapshot.path.basename.to_s
      if basename == "a.epub"
        return real_remove.call(source_snapshot, destination_snapshot: destination_snapshot)
      end

      flunk "unexpected imported source #{basename}" unless basename == "b.pdf"

      unlinking = lambda do |directory_fd, name, flags = 0|
        raise Interrupt, "killed during quarantine" if name == FileCopyService::COPY_QUARANTINE_ENTRY

        real_unlink.call(directory_fd, name, flags)
      end
      FileCopyService.stub(:native_unlinkat, unlinking) do
        real_remove.call(source_snapshot, destination_snapshot: destination_snapshot)
      end
    end

    FileCopyService.stub(:remove_source_file, removing) do
      assert_raises(Interrupt) { job.perform_now }
    end

    assert @request.reload.completed?
    assert_not File.exist?(source_epub)
    assert_not File.exist?(source_pdf)
    assert File.exist?(source_extra)
    assert_equal pdf_bytes, File.binread(Dir.glob(File.join(@temp_source, ".shelfarr-source-quarantine-*", "entry")).sole)
    assert @download.reload.post_processing_cleanup_state.present?

    {
      source_epub: source_epub,
      source_pdf: source_pdf,
      source_extra: source_extra,
      pdf_bytes: pdf_bytes,
      library: File.join(@temp_dest_base, @book.author, @book.title)
    }
  end

  def prepare_ebook_download_with_unimported_repair_file
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    source_ebook = File.join(@temp_source, "Valid Book.epub")
    source_extra = File.join(@temp_source, "release.par2")
    write_valid_ebook_file(source_ebook)
    File.binwrite(source_extra, "PAR2\nrepair data")
    @book.update!(book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    [ source_ebook, source_extra ]
  end

  def prepare_ebook_download_with_two_books_and_repair_file
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    source_epub = File.join(@temp_source, "a.epub")
    source_pdf = File.join(@temp_source, "b.pdf")
    source_extra = File.join(@temp_source, "release.par2")
    write_valid_ebook_file(source_epub)
    write_valid_ebook_file(source_pdf)
    File.binwrite(source_extra, "PAR2\nrepair data")
    @book.update!(book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:ebook_filename_template, "{author} - {title}")
    [ source_epub, source_pdf, source_extra ]
  end

  def stub_partial_move_usenet_history(external_id)
    stub_request(:get, "http://localhost:8080/api")
      .with(query: hash_including(
        "mode" => "queue",
        "name" => "delete",
        "value" => external_id
      ))
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: { "status" => false, "nzo_ids" => [] }.to_json
      )
    stub_request(:get, "http://localhost:8080/api")
      .with(query: hash_including(
        "mode" => "history",
        "name" => "delete",
        "value" => external_id,
        "del_files" => "1"
      ))
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: { "status" => true }.to_json
      )
  end

  test "a confirmed replacement removes the old library directory only after import succeeds" do
    SettingsService.set(:audiobookshelf_url, "")
    old_dir = File.join(@temp_dest_base, "old-copy")
    FileUtils.mkdir_p(old_dir)
    File.binwrite(File.join(old_dir, "old.mp3"), "old audio")
    @book.update!(file_path: old_dir)
    @download.update!(replace_library_file: true)

    LibraryPlatformClient.stub(:configured?, false) do
      NotificationService.stub(:request_completed, ->(_request) { true }) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    @book.reload
    assert @request.reload.completed?, @request.issue_description
    assert_not_equal old_dir, @book.file_path
    assert_equal "test audio content", File.binread(File.join(@book.file_path, "audiobook.mp3"))
    assert_not File.exist?(old_dir)
  end

  test "a failed replacement import does not change the existing library directory" do
    SettingsService.set(:audiobookshelf_url, "")
    old_dir = File.join(@temp_dest_base, "old-copy")
    FileUtils.mkdir_p(old_dir)
    File.binwrite(File.join(old_dir, "old.mp3"), "old audio")
    @book.update!(file_path: old_dir)
    @download.update!(replace_library_file: true)

    FileCopyService.stub(:cp_noreplace, ->(*) { raise "import failed" }) do
      LibraryPlatformClient.stub(:configured?, false) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert_equal old_dir, @book.reload.file_path
    assert_equal "old audio", File.binread(File.join(old_dir, "old.mp3"))
    assert_not @request.reload.completed?
  end

  test "a retried replacement reuses the isolated directory and removes the old copy" do
    SettingsService.set(:audiobookshelf_url, "")
    @book.update!(title: "Title", author: "Ada")
    old_dir = File.join(@temp_dest_base, "Ada", "Title")
    isolated = File.join(@temp_dest_base, "Ada", "Title (2)")
    third = File.join(@temp_dest_base, "Ada", "Title (3)")
    FileUtils.mkdir_p(old_dir)
    File.binwrite(File.join(old_dir, "old.mp3"), "old audio")
    @book.update!(file_path: old_dir)
    @download.update!(replace_library_file: true)
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.binwrite(File.join(@temp_source, "01.mp3"), "track one")
    File.binwrite(File.join(@temp_source, "02.mp3"), "track two")
    copied = 0
    real_copy = FileCopyService.method(:cp_noreplace)

    FileCopyService.stub(:cp_noreplace, ->(source, destination, **kwargs) {
      copied += 1
      if copied == 1
        state = @download.reload.library_replacement_state.to_s
        assert_includes state, old_dir
        assert_includes state, "Title (2)"
        real_copy.call(source, destination, **kwargs)
        raise Errno::ENOSPC
      end

      real_copy.call(source, destination, **kwargs)
    }) do
      LibraryPlatformClient.stub(:configured?, false) do
        NotificationService.stub(:request_completed, ->(_request) { true }) do
          PostProcessingJob.perform_now(@download.id)
          assert @request.reload.attention_needed?
          assert_equal old_dir, @book.reload.file_path
          assert File.directory?(isolated)
          assert_not File.exist?(third)
          assert_includes @download.reload.library_replacement_state.to_s, old_dir

          @request.clear_attention!
          PostProcessingJob.new(@download.id, 0, @download.post_processing_job_id).perform_now
        end
      end
    end

    assert @request.reload.completed?, @request.issue_description
    assert_equal isolated, @book.reload.file_path
    assert_equal "track one", File.binread(File.join(isolated, "01.mp3"))
    assert_equal "track two", File.binread(File.join(isolated, "02.mp3"))
    assert_not File.exist?(old_dir)
    assert_not File.exist?(third)
    assert_nil @download.reload.library_replacement_state
  end

  test "replacement cleanup survives a crash after the new file is attached" do
    SettingsService.set(:audiobookshelf_url, "")
    @book.update!(title: "Title", author: "Ada")
    old_dir = File.join(@temp_dest_base, "Ada", "Title")
    FileUtils.mkdir_p(old_dir)
    File.binwrite(File.join(old_dir, "old.mp3"), "old audio")
    @book.update!(file_path: old_dir)
    @download.update!(replace_library_file: true)

    SafeLibraryDeletionService.stub(:delete_previous_library_file!, ->(*) {
      RemoteResult::Failed.new(Errno::EIO.new("previous library file"))
    }) do
      LibraryPlatformClient.stub(:configured?, false) do
        NotificationService.stub(:request_completed, ->(_request) { true }) do
          PostProcessingJob.perform_now(@download.id)
        end
      end
    end

    assert @request.reload.completed?, @request.issue_description
    assert_not_equal old_dir, @book.reload.file_path
    assert_equal "old audio", File.binread(File.join(old_dir, "old.mp3"))
    assert_includes @download.reload.library_replacement_state.to_s, old_dir

    LibraryPlatformClient.stub(:configured?, false) do
      PostProcessingRecoveryJob.perform_now
    end

    assert_not File.exist?(old_dir)
    assert_nil @download.reload.library_replacement_state
    assert_equal "test audio content", File.binread(File.join(@book.reload.file_path, "audiobook.mp3"))
  end

  test "cancelling an import that published nothing leaves a pre-existing library copy" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_path_template, "{author}/{title}")
    @book.update!(title: "Title", author: "Ada", file_path: nil)
    library = File.join(@temp_dest_base, "Ada", "Title")
    FileUtils.mkdir_p(library)
    manual = File.join(library, "01.mp3")
    File.binwrite(manual, "manual copy")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.binwrite(File.join(@temp_source, "01.mp3"), "downloaded track")
    File.binwrite(File.join(@temp_source, "02.mp3"), "second track")

    FileCopyService.stub(:cp_noreplace, ->(*) { raise Errno::ENOSPC }) do
      LibraryPlatformClient.stub(:configured?, false) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.attention_needed?
    assert_nil @book.reload.file_path
    assert_equal "manual copy", File.binread(manual)

    @request.remove_as_admin!

    assert_not Request.exists?(@request.id)
    assert_equal "manual copy", File.binread(manual)
    assert File.directory?(library)
  end

  test "cancelling a failed flat replacement removes every file that import published" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "a.epub"))
    write_valid_ebook_file(File.join(@temp_source, "b.pdf"))
    File.binwrite(File.join(@temp_source, "cover.jpg"), "\xFF\xD8\xFFcover".b)
    @book.update!(title: "Dune", author: "Frank Herbert", book_type: :ebook)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:ebook_path_template, "")
    SettingsService.set(:ebook_filename_template, "{author} - {title}")
    existing = File.join(@temp_dest_base, "Frank Herbert - Dune.epub")
    folder = File.join(@temp_dest_base, "Frank Herbert - Dune")
    published_epub = File.join(folder, "Frank Herbert - Dune.epub")
    published_pdf = File.join(folder, "Frank Herbert - Dune.pdf")
    published_cover = File.join(folder, "cover.jpg")
    File.binwrite(existing, "PK\x03\x04old ebook")
    @book.update!(file_path: existing)
    @download.update!(replace_library_file: true)
    real_copy = FileCopyService.method(:cp_noreplace)

    FileCopyService.stub(:cp_noreplace, lambda { |source, destination, **kwargs|
      raise Errno::ENOSPC if File.extname(source) == ".jpg"

      real_copy.call(source, destination, **kwargs)
    }) do
      LibraryPlatformClient.stub(:configured?, false) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.attention_needed?
    assert_equal existing, @book.reload.file_path
    assert File.exist?(published_epub)
    assert File.exist?(published_pdf)
    assert_not File.exist?(published_cover)

    @request.remove_as_admin!

    assert_not Request.exists?(@request.id)
    assert_not File.exist?(published_epub)
    assert_not File.exist?(published_pdf)
    assert_not File.exist?(published_cover)
    assert_equal "PK\x03\x04old ebook", File.binread(existing)
  end

  test "a flat replacement of a track folder does not reuse the old single-file shape" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_path_template, "")
    SettingsService.set(:audiobook_filename_template, "{author} - {title}")
    @book.update!(title: "Title", author: "Ada")
    existing = File.join(@temp_dest_base, "Ada - Title.m4b")
    folder = File.join(@temp_dest_base, "Ada - Title")
    File.binwrite(existing, "old audio")
    @book.update!(file_path: existing)
    @download.update!(replace_library_file: true)
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.binwrite(File.join(@temp_source, "01.mp3"), "track one")
    File.binwrite(File.join(@temp_source, "02.mp3"), "track two")

    LibraryPlatformClient.stub(:configured?, false) do
      NotificationService.stub(:request_completed, ->(_request) { true }) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.completed?, @request.issue_description
    assert_equal folder, @book.reload.file_path
    assert_equal "track one", File.binread(File.join(folder, "01.mp3"))
    assert_equal "track two", File.binread(File.join(folder, "02.mp3"))
    assert_not File.exist?(existing)
    assert_not File.exist?(File.join(@temp_dest_base, "01.mp3"))
    assert_not File.exist?(File.join(@temp_dest_base, "02.mp3"))
    assert_not File.exist?(File.join(@temp_dest_base, "Ada - Title (2).m4b"))
  end

  test "a flat ebook replacement uses the downloaded file extension" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "Dune.pdf"))
    @book.update!(title: "Dune", author: "Frank Herbert", book_type: :ebook)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:ebook_path_template, "")
    SettingsService.set(:ebook_filename_template, "{author} - {title}")
    existing = File.join(@temp_dest_base, "Frank Herbert - Dune.epub")
    replacement = File.join(@temp_dest_base, "Frank Herbert - Dune.pdf")
    File.binwrite(existing, "PK\x03\x04old ebook")
    @book.update!(file_path: existing)
    @download.update!(replace_library_file: true)

    LibraryPlatformClient.stub(:configured?, false) do
      NotificationService.stub(:request_completed, ->(_request) { true }) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.completed?, @request.issue_description
    assert_equal replacement, @book.reload.file_path
    assert File.binread(replacement).start_with?("%PDF")
    assert_not File.exist?(existing)
    assert_not Dir.children(@temp_dest_base).any? { |name| name.end_with?(".epub") }
  end

  test "a replacement keeps the old library file when the new artifact is missing" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "Dune.epub"))
    @book.update!(title: "Dune", author: "Frank Herbert", book_type: :ebook)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:ebook_path_template, "")
    SettingsService.set(:ebook_filename_template, "{author} - {title}")
    existing = File.join(@temp_dest_base, "Frank Herbert - Dune.epub")
    replacement = File.join(@temp_dest_base, "Frank Herbert - Dune (2).epub")
    File.binwrite(existing, "PK\x03\x04old ebook")
    @book.update!(file_path: existing)
    @download.update!(replace_library_file: true)
    real_finish = LibraryReplacement.method(:finish_cleanup!)

    LibraryReplacement.stub(:finish_cleanup!, lambda { |download|
      FileUtils.rm_f(replacement)
      real_finish.call(download)
    }) do
      LibraryPlatformClient.stub(:configured?, false) do
        NotificationService.stub(:request_completed, ->(_request) { true }) do
          PostProcessingJob.perform_now(@download.id)
        end
      end
    end

    assert @request.reload.completed?, @request.issue_description
    assert_equal "PK\x03\x04old ebook", File.binread(existing)
    assert_not File.exist?(replacement)
    assert_includes @download.reload.library_replacement_state.to_s, existing
  end

  test "a flat ebook replacement ignores an unrecognized FB2 and attaches a sibling file" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "Dune.epub"))
    File.binwrite(File.join(@temp_source, "Dune.fb2"), "Unrecognized ebook")
    @book.update!(title: "Dune", author: "Frank Herbert", book_type: :ebook)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:ebook_path_template, "")
    SettingsService.set(:ebook_filename_template, "{author} - {title}")
    existing = File.join(@temp_dest_base, "Frank Herbert - Dune.epub")
    replacement = File.join(@temp_dest_base, "Frank Herbert - Dune (2).epub")
    File.binwrite(existing, "PK\x03\x04old ebook")
    @book.update!(file_path: existing)
    @download.update!(replace_library_file: true)

    LibraryPlatformClient.stub(:configured?, false) do
      NotificationService.stub(:request_completed, ->(_request) { true }) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.completed?, @request.issue_description
    assert_equal replacement, @book.reload.file_path
    assert File.exist?(replacement)
    assert_not File.exist?(existing)
    assert_not File.exist?("#{@temp_dest_base} (2)")
    assert_nil @download.reload.library_replacement_state
  end

  test "a flat replacement of several ebook formats keeps every file with the book" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "a.epub"))
    write_valid_ebook_file(File.join(@temp_source, "b.pdf"))
    @book.update!(title: "Title", author: "Ada", book_type: :ebook)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:ebook_path_template, "")
    SettingsService.set(:ebook_filename_template, "{author} - {title}")
    existing = File.join(@temp_dest_base, "Ada - Title.epub")
    File.binwrite(existing, "PK\x03\x04old ebook")
    @book.update!(file_path: existing)
    @download.update!(replace_library_file: true)

    LibraryPlatformClient.stub(:configured?, false) do
      NotificationService.stub(:request_completed, ->(_request) { true }) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    @book.reload
    folder = @book.file_path
    published_epub = File.join(folder, "Ada - Title.epub")
    published_pdf = File.join(folder, "Ada - Title.pdf")

    assert @request.reload.completed?, @request.issue_description
    assert File.directory?(folder)
    assert_equal "Ada - Title", File.basename(folder)
    assert File.binread(published_epub).start_with?("PK\x03\x04")
    assert File.binread(published_pdf).start_with?("%PDF")
    assert_not File.exist?(existing)
    assert_nil @download.reload.library_replacement_state
    assert_not Dir.children(@temp_dest_base).any? { |name| name.end_with?(".pdf", ".epub") }

    assert SafeLibraryDeletionService.new(@book).delete!
    assert_not File.exist?(published_epub)
    assert_not File.exist?(published_pdf)
    assert_not File.exist?(folder)
  end

  test "a split audiobook replacement imports the tracked book into the isolated folder" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    @book.update!(title: "Book Two", author: "Ada")
    old_dir = File.join(@temp_dest_base, "Ada", "Book Two")
    isolated = File.join(@temp_dest_base, "Ada", "Book Two (2)")
    book_one = File.join(@temp_dest_base, "Ada", "Book One")
    FileUtils.mkdir_p(old_dir)
    File.binwrite(File.join(old_dir, "old.m4b"), "old audio")
    @book.update!(file_path: old_dir)
    @download.update!(replace_library_file: true)
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.binwrite(File.join(@temp_source, "Book One.m4b"), "book one audio")
    File.binwrite(File.join(@temp_source, "Book Two.m4b"), "book two audio")

    LibraryPlatformClient.stub(:configured?, false) do
      NotificationService.stub(:request_completed, ->(_request) { true }) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.completed?, @request.issue_description
    assert_equal isolated, @book.reload.file_path
    assert_equal "book two audio", File.binread(File.join(isolated, "Book Two.m4b"))
    assert_equal "book one audio", File.binread(File.join(book_one, "Book One.m4b"))
    assert_not File.exist?(old_dir)
    assert_not File.exist?(File.join(old_dir, "Book Two.m4b"))
    assert_not File.exist?(File.join(isolated, "Book One.m4b"))
  end

  test "cancelling a failed split replacement keeps a file another acquired book owns" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    SettingsService.set(:audiobook_path_template, "{author}/{title}")
    @book.update!(title: "Book Two", author: "Ada")
    old_dir = File.join(@temp_dest_base, "Ada", "Book Two")
    book_one_dir = File.join(@temp_dest_base, "Ada", "Book One")
    book_one_file = File.join(book_one_dir, "Book One.m4b")
    FileUtils.mkdir_p(old_dir)
    File.binwrite(File.join(old_dir, "old.m4b"), "old audio")
    @book.update!(file_path: old_dir)
    @download.update!(replace_library_file: true)
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.binwrite(File.join(@temp_source, "Book One.m4b"), "book one audio")
    File.binwrite(File.join(@temp_source, "Book Two.m4b"), "book two audio")
    real_copy = FileCopyService.method(:cp_noreplace)

    FileCopyService.stub(:cp_noreplace, lambda { |source, destination, **kwargs|
      raise Errno::EIO if File.basename(source) == "Book Two.m4b"

      real_copy.call(source, destination, **kwargs)
    }) do
      LibraryPlatformClient.stub(:configured?, false) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.attention_needed?
    assert_equal old_dir, @book.reload.file_path
    assert_equal "book one audio", File.binread(book_one_file)
    assert_includes @download.reload.library_replacement_state.to_s, book_one_file

    book_one = Book.create!(title: "Book One", author: "Ada", book_type: :audiobook)
    solo = File.join(@temp_download_base, "book-one-solo")
    FileUtils.mkdir_p(solo)
    File.binwrite(File.join(solo, "Book One.m4b"), "book one audio")
    solo_request = Request.create!(book: book_one, user: users(:one), status: :downloading)
    solo_download = solo_request.downloads.create!(
      name: "Book One",
      status: :completed,
      download_path: solo,
      progress: 100
    )
    LibraryPlatformClient.stub(:configured?, false) do
      NotificationService.stub(:request_completed, ->(_request) { true }) do
        PostProcessingJob.perform_now(solo_download.id)
      end
    end

    assert solo_request.reload.completed?, solo_request.issue_description
    assert_equal book_one_dir, book_one.reload.file_path
    assert_equal "book one audio", File.binread(book_one_file)

    intruder = Book.find(@book.id)
    intruder.file_path = book_one_file
    assert_raises(SafeLibraryDeletionService::Error) do
      SafeLibraryDeletionService.new(intruder).delete!
    end
    assert_equal "book one audio", File.binread(book_one_file)

    @request.remove_as_admin!

    assert_not Request.exists?(@request.id)
    assert_equal book_one_dir, book_one.reload.file_path
    assert_equal "book one audio", File.binread(book_one_file)
    assert_equal "old audio", File.binread(File.join(old_dir, "old.m4b"))
  end

  test "deleting completed history keeps tracks an earlier failed import published" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_path_template, "{author}/{title}")
    @book.update!(title: "Title", author: "Ada")
    library = File.join(@temp_dest_base, "Ada", "Title")
    track_one = File.join(library, "01.mp3")
    track_two = File.join(library, "02.mp3")
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.binwrite(File.join(@temp_source, "01.mp3"), "track one")
    File.binwrite(File.join(@temp_source, "02.mp3"), "track two")
    real_copy = FileCopyService.method(:cp_noreplace)

    FileCopyService.stub(:cp_noreplace, lambda { |source, destination, **kwargs|
      raise Errno::ENOSPC if File.basename(source) == "02.mp3"

      real_copy.call(source, destination, **kwargs)
    }) do
      LibraryPlatformClient.stub(:configured?, false) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.attention_needed?
    assert_nil @book.reload.file_path
    assert_equal "track one", File.binread(track_one)
    assert @download.reload.post_processing_job_id.present?
    assert_includes @download.library_replacement_state.to_s, track_one

    result = @request.search_results.create!(
      guid: "other-release",
      title: "Other release",
      indexer: "Test",
      download_url: "https://example.com/other.torrent",
      status: :pending
    )
    LibraryPlatformClient.stub(:configured?, false) do
      NotificationService.stub(:request_completed, ->(_request) { true }) do
        replacement = @request.select_result!(result)
        replacement.update!(status: :completed, download_path: @temp_source, progress: 100)
        PostProcessingJob.perform_now(replacement.id)
      end
    end

    assert @request.reload.completed?, @request.issue_description
    assert_equal library, @book.reload.file_path
    assert_equal "track one", File.binread(track_one)
    assert_equal "track two", File.binread(track_two)
    assert @download.reload.post_processing_job_id.present?
    assert_includes @download.library_replacement_state.to_s, track_one

    @request.remove_as_admin!

    assert_not Request.exists?(@request.id)
    assert_equal library, @book.reload.file_path
    assert File.exist?(track_one), "completed history deletion removed a track the book still uses"
    assert_equal "track one", File.binread(track_one)
    assert_equal "track two", File.binread(track_two)
  end

  test "a later release replaces using its own format and removes the abandoned copy" do
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_valid_ebook_file(File.join(@temp_source, "a.epub"))
    File.binwrite(File.join(@temp_source, "cover.jpg"), "\xFF\xD8\xFFcover".b)
    @book.update!(title: "Title", author: "Ada", book_type: :ebook)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:ebook_path_template, "")
    SettingsService.set(:ebook_filename_template, "{author} - {title}")
    existing = File.join(@temp_dest_base, "Ada - Title.epub")
    abandoned = File.join(@temp_dest_base, "Ada - Title (2).epub")
    pdf_path = File.join(@temp_dest_base, "Ada - Title.pdf")
    mismatched = File.join(@temp_dest_base, "Ada - Title (3).epub")
    File.binwrite(existing, "PK\x03\x04old ebook")
    @book.update!(file_path: existing)
    @download.update!(replace_library_file: true)
    real_copy = FileCopyService.method(:cp_noreplace)

    FileCopyService.stub(:cp_noreplace, lambda { |source, destination, **kwargs|
      raise Errno::ENOSPC if File.extname(source) == ".jpg"

      real_copy.call(source, destination, **kwargs)
    }) do
      LibraryPlatformClient.stub(:configured?, false) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.attention_needed?
    assert_equal existing, @book.reload.file_path
    assert File.exist?(abandoned)
    assert_equal "PK\x03\x04old ebook", File.binread(existing)

    pdf_source = File.join(@temp_download_base, "pdf-release")
    FileUtils.mkdir_p(pdf_source)
    write_valid_ebook_file(File.join(pdf_source, "Title.pdf"))
    result = @request.search_results.create!(
      guid: "pdf-release",
      title: "Title [PDF]",
      indexer: "Test",
      download_url: "https://example.com/title.pdf",
      status: :pending
    )
    LibraryPlatformClient.stub(:configured?, false) do
      NotificationService.stub(:request_completed, ->(_request) { true }) do
        replacement = @request.select_result!(result, replace_library_file: true)
        replacement.update!(status: :completed, download_path: pdf_source, progress: 100)
        PostProcessingJob.perform_now(replacement.id)
      end
    end

    assert @request.reload.completed?, @request.issue_description
    assert_equal pdf_path, @book.reload.file_path
    assert File.binread(pdf_path).start_with?("%PDF")
    assert_not File.exist?(existing)
    assert_not File.exist?(abandoned)
    assert_not File.exist?(mismatched)
  end

  test "cancelling a replacement removes a file published before a later copy error" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_path_template, "{author}/{title}")
    @book.update!(title: "Title", author: "Ada")
    old_dir = File.join(@temp_dest_base, "Ada", "Title")
    isolated = File.join(@temp_dest_base, "Ada", "Title (2)")
    FileUtils.mkdir_p(old_dir)
    File.binwrite(File.join(old_dir, "old.mp3"), "old audio")
    @book.update!(file_path: old_dir)
    @download.update!(replace_library_file: true)
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.binwrite(File.join(@temp_source, "01.mp3"), "track one")
    File.binwrite(File.join(@temp_source, "02.mp3"), "track two")
    second = File.join(isolated, "02.mp3")
    real_copy = FileCopyService.method(:cp_noreplace)

    FileCopyService.stub(:cp_noreplace, lambda { |source, destination, **kwargs|
      real_copy.call(source, destination, **kwargs)
      raise Errno::EIO if File.basename(source) == "02.mp3"
    }) do
      LibraryPlatformClient.stub(:configured?, false) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.attention_needed?
    assert_equal old_dir, @book.reload.file_path
    assert_equal "old audio", File.binread(File.join(old_dir, "old.mp3"))
    assert File.exist?(second)

    @request.remove_as_admin!

    assert_not Request.exists?(@request.id)
    assert_not File.exist?(second)
    assert_not File.exist?(File.join(isolated, "01.mp3"))
    assert_equal "old audio", File.binread(File.join(old_dir, "old.mp3"))
  end

  test "selecting another replacement does not retire a live importer on the same book" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:audiobook_path_template, "{author}/{title}")
    @book.update!(title: "Title", author: "Ada")
    old_dir = File.join(@temp_dest_base, "Ada", "Title")
    isolated = File.join(@temp_dest_base, "Ada", "Title (2)")
    track_one = File.join(isolated, "01.mp3")
    track_two = File.join(isolated, "02.mp3")
    FileUtils.mkdir_p(old_dir)
    File.binwrite(File.join(old_dir, "old.mp3"), "old audio")
    @book.update!(file_path: old_dir)
    @download.update!(replace_library_file: true)
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.binwrite(File.join(@temp_source, "01.mp3"), "track one")
    File.binwrite(File.join(@temp_source, "02.mp3"), "track two")
    earlier = Request.create!(
      book: @book,
      user: users(:one),
      status: :failed,
      created_at: 1.hour.ago
    )
    other = earlier.search_results.create!(
      guid: "earlier-other-release",
      title: "Other release",
      indexer: "Test",
      download_url: "https://example.com/other.torrent",
      status: :pending
    )
    queue_job = nil
    original_queue_config = SolidQueue::Record.connection_db_config
    real_copy = FileCopyService.method(:cp_noreplace)

    FileCopyService.stub(:cp_noreplace, lambda { |source, destination, **kwargs|
      if File.basename(source) == "02.mp3"
        owner_id = @download.reload.post_processing_job_id
        assert owner_id.present?
        assert_equal "track one", File.binread(track_one)
        SolidQueue::Record.establish_connection(:queue)
        queue_job = SolidQueue::Job.create!(
          active_job_id: owner_id,
          class_name: "PostProcessingJob",
          queue_name: "default",
          arguments: { "job_class" => "PostProcessingJob", "arguments" => [] },
          priority: 0,
          scheduled_at: Time.current
        )

        error = assert_raises(ArgumentError) do
          earlier.select_result!(other, replace_library_file: true)
        end
        assert_match(/library file/i, error.message)
        assert_equal "track one", File.binread(track_one)
        assert_includes @download.reload.library_replacement_state.to_s, track_one
        assert_equal owner_id, @download.post_processing_job_id
      end

      real_copy.call(source, destination, **kwargs)
    }) do
      LibraryPlatformClient.stub(:configured?, false) do
        NotificationService.stub(:request_completed, ->(_request) { true }) do
          PostProcessingJob.perform_now(@download.id)
        end
      end
    end

    assert @request.reload.completed?, @request.issue_description
    assert_equal isolated, @book.reload.file_path
    assert_equal "track one", File.binread(track_one)
    assert_equal "track two", File.binread(track_two)
    assert_not File.exist?(old_dir)
    assert earlier.reload.failed?
    assert_equal 0, earlier.downloads.count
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

  test "cancelling a failed bundle import keeps a file a live import has reused" do
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:split_audiobook_bundle_imports, true)
    SettingsService.set(:audiobook_path_template, "{author}/{title}")
    @book.update!(title: "Book Two", author: "Ada")
    old_dir = File.join(@temp_dest_base, "Ada", "Book Two")
    book_one_dir = File.join(@temp_dest_base, "Ada", "Book One")
    book_one_file = File.join(book_one_dir, "Book One.m4b")
    book_three_dir = File.join(@temp_dest_base, "Ada", "Book Three")
    book_three_file = File.join(book_three_dir, "Book Three.m4b")
    FileUtils.mkdir_p(old_dir)
    File.binwrite(File.join(old_dir, "old.m4b"), "old audio")
    @book.update!(file_path: old_dir)
    @download.update!(replace_library_file: true)
    FileUtils.rm_f(File.join(@temp_source, "audiobook.mp3"))
    File.binwrite(File.join(@temp_source, "Book One.m4b"), "book one audio")
    File.binwrite(File.join(@temp_source, "Book Two.m4b"), "book two audio")
    real_copy = FileCopyService.method(:cp_noreplace)

    FileCopyService.stub(:cp_noreplace, lambda { |source, destination, **kwargs|
      raise Errno::EIO if File.basename(source) == "Book Two.m4b"

      real_copy.call(source, destination, **kwargs)
    }) do
      LibraryPlatformClient.stub(:configured?, false) do
        PostProcessingJob.perform_now(@download.id)
      end
    end

    assert @request.reload.attention_needed?
    assert_equal "book one audio", File.binread(book_one_file)
    assert_includes @download.reload.library_replacement_state.to_s, book_one_file

    book_one = Book.create!(title: "Book One", author: "Ada", book_type: :audiobook)
    bundle = File.join(@temp_download_base, "book-one-and-three")
    FileUtils.mkdir_p(bundle)
    File.binwrite(File.join(bundle, "Book One.m4b"), "book one audio")
    File.binwrite(File.join(bundle, "Book Three.m4b"), "book three audio")
    live_request = Request.create!(book: book_one, user: users(:one), status: :downloading)
    live_download = live_request.downloads.create!(
      name: "Book One",
      status: :completed,
      download_path: bundle,
      progress: 100
    )
    cancelled_during_copy = false

    FileCopyService.stub(:cp_noreplace, lambda { |source, destination, **kwargs|
      if File.basename(source) == "Book Three.m4b"
        cancelled_during_copy = true
        assert_equal "book one audio", File.binread(book_one_file)
        @request.remove_as_admin!
        assert_not Request.exists?(@request.id)
        assert_equal "book one audio", File.binread(book_one_file)
        assert File.directory?(book_one_dir)
      end

      real_copy.call(source, destination, **kwargs)
    }) do
      LibraryPlatformClient.stub(:configured?, false) do
        NotificationService.stub(:request_completed, ->(_request) { true }) do
          PostProcessingJob.perform_now(live_download.id)
        end
      end
    end

    assert cancelled_during_copy
    assert live_request.reload.completed?, live_request.issue_description
    assert_equal book_one_dir, book_one.reload.file_path
    assert_equal "book one audio", File.binread(book_one_file)
    assert_equal "book three audio", File.binread(book_three_file)
    assert File.directory?(book_one_dir)
  end

  def without_atomic_file_publication(&operation)
    FileCopyService.stub(:native_linkat, ->(*) { raise Errno::EOPNOTSUPP }) do
      FileCopyService.stub(:native_rename_noreplace, false, &operation)
    end
  end

  def with_nfs_rejecting_source_quarantine_renames(&operation)
    real_rename = FileCopyService.method(:native_rename_noreplace)
    FileCopyService.stub(:native_rename_noreplace, lambda { |source_fd, source_name, destination_fd, destination_name|
      if destination_name.to_s.start_with?(".shelfarr-remove")
        raise Errno::EINVAL, "renameat2"
      end

      real_rename.call(source_fd, source_name, destination_fd, destination_name)
    }, &operation)
  end

  def capture_private_post_processing_logs
    output = StringIO.new
    logger = ActiveSupport::Logger.new(output)
    logger.level = Logger::DEBUG
    original_active_record_logger = ActiveRecord::Base.logger
    ActiveRecord::Base.logger = logger

    Rails.stub(:logger, logger) { yield }
    output.string
  ensure
    ActiveRecord::Base.logger = original_active_record_logger
  end

  def write_valid_ebook_file(path)
    case File.extname(path).delete_prefix(".").downcase
    when "epub", "cbz"
      File.binwrite(path, "PK\x03\x04valid ebook content")
    when "mobi", "azw", "azw3"
      File.binwrite(path, ("\0" * 60) + "BOOKMOBI")
    when "pdf"
      File.binwrite(path, "%PDF-1.7\n")
    when "djvu"
      File.binwrite(path, "AT&TFORM\0\0\0\0DJVM")
    when "fb2"
      File.binwrite(path, "\xEF\xBB\xBF".b + <<~XML)
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0">
          <description><title-info><book-title>Test</book-title></title-info></description>
        </FictionBook>
      XML
    else
      raise "Unsupported test ebook extension: #{path}"
    end
  end

  def import_fictionbook_download(encoding)
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    write_fictionbook_file(File.join(@temp_source, "Russian Book.fb2"), encoding: encoding)

    @book.update!(book_type: :ebook)
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")

    PostProcessingJob.perform_now(@download.id)
  end

  def write_fictionbook_file(path, encoding:)
    declared = encoding == "windows-1251" ? "windows-1251" : "utf-16"
    xml = <<~XML
      <?xml version="1.0" encoding="#{declared}"?>
      <FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0">
        <description><title-info><book-title>Тест</book-title></title-info></description>
      </FictionBook>
    XML
    bytes = case encoding
    when "utf-16le"
      "\xFF\xFE".b + xml.encode(Encoding::UTF_16LE).b
    when "utf-16be"
      "\xFE\xFF".b + xml.encode(Encoding::UTF_16BE).b
    when "windows-1251"
      xml.encode(Encoding::Windows_1251).b
    else
      raise "Unsupported FictionBook test encoding: #{encoding}"
    end
    File.binwrite(path, bytes)
  end

  def stub_audiobookshelf_library(base_path)
    stub_request(:get, "http://localhost:13378/api/libraries/lib-123")
      .with(headers: { "Authorization" => "Bearer test-api-key" })
      .to_return(
        status: 200,
        headers: { "Content-Type" => "application/json" },
        body: {
          "id" => "lib-123",
          "name" => "Audiobooks",
          "mediaType" => "book",
          "folders" => [
            { "id" => "folder1", "fullPath" => base_path }
          ]
        }.to_json
      )
  end

  # ffmpeg's audio-only MP4 uses the isom brand and puts moov after mdat.
  def write_audio_only_mp4(path)
    FileUtils.cp(file_fixture("audio_only_isom.mp4"), path)
  end

  def write_video_mp4(path)
    File.binwrite(path, [ 24 ].pack("N") + "ftypisom" + ("\0" * 12))
  end

  def stub_audiobookshelf_scan
    stub_request(:post, "http://localhost:13378/api/libraries/lib-123/scan")
      .with(headers: { "Authorization" => "Bearer test-api-key" })
      .to_return(status: 200)
  end

  def prepare_ebook_import!
    FileUtils.rm_rf(@temp_source)
    FileUtils.mkdir_p(@temp_source)
    @book.update!(book_type: :ebook)
    @request.update!(language: "en")
    SettingsService.set(:ebook_output_path, @temp_dest_base)
    SettingsService.set(:audiobookshelf_url, "")
    SettingsService.set(:auto_select_enabled, false)
  end

  def ebook_import_directory
    File.join(@temp_dest_base, @book.author, @book.title)
  end

  def enable_auto_select!
    SettingsService.set(:auto_select_enabled, true)
    SettingsService.set(:auto_select_confidence_threshold, 50)
    SettingsService.set(:auto_select_min_seeders, 1)
    SettingsService.set(:ebook_approved_formats, [])
    SettingsService.set(:ebook_rejected_formats, [])
    SettingsService.set(:ebook_preferred_formats, [])
    SettingsService.set(:audiobook_approved_formats, [])
    SettingsService.set(:audiobook_rejected_formats, [])
    SettingsService.set(:audiobook_preferred_formats, [])
    SettingsService.set(:preferred_download_types, %w[torrent usenet direct])
  end

  def create_torrent_result!(status:, seeders:, info_hash:, indexer: "Prowlarr")
    @request.search_results.create!(
      guid: "archive-#{indexer}-#{info_hash}-#{status}",
      title: "#{@book.title} #{@book.author} EPUB",
      indexer: indexer,
      status: status,
      confidence_score: 95,
      detected_language: "en",
      seeders: seeders,
      magnet_url: "magnet:?xt=urn:btih:#{info_hash}"
    )
  end

  def attach_torrent_download!(info_hash:, search_result: nil)
    client = DownloadClient.create!(
      name: "Archive qBittorrent #{SecureRandom.hex(4)}",
      client_type: :qbittorrent,
      url: "http://qbittorrent.test:8080",
      password: "secret"
    )
    @download.update!(
      download_client: client,
      download_type: "torrent",
      external_id: info_hash,
      search_result: search_result,
      name: search_result&.title || @book.title
    )
    client
  end

  def write_scene_archive_release!(directory)
    FileUtils.mkdir_p(directory)
    zip_path = write_packed_ebook_zip(File.join(directory, "Book.Title.zip"))
    File.write(File.join(directory, "NODE.nfo"), "nfo")
    File.write(File.join(directory, "file_id.diz"), "diz")
    zip_path
  end

  def write_packed_ebook_zip(path)
    require "zip"

    FileUtils.mkdir_p(File.dirname(path))
    Zip::File.open(path, create: true) do |archive|
      archive.get_output_stream("Book Title.epub") { |entry| entry.write("PK\x03\x04packed epub") }
    end
    path
  end

  def refute_archive_extraction
    refusal = lambda { |*_args, **_kwargs, &_block|
      flunk "torrent post-processing opened an archive"
    }
    Zip::File.stub(:open, refusal) do
      Zip::File.stub(:open_buffer, refusal) do
        ZipArchivePreflightService.stub(:validate!, refusal) do
          DownloadClients::Qbittorrent.stub(:new, refusal) do
            yield
          end
        end
      end
    end
  end

  def assert_archive_only_message(text)
    assert_match(/only contains archives/i, text)
    assert_match(/does not extract/i, text)
    assert_match(/unpack it by hand/i, text)
    assert_match(/press retry/i, text)
  end
end
