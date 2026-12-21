# frozen_string_literal: true

require "test_helper"

class KindleControllerTest < ActionDispatch::IntegrationTest
  setup { sign_in_as(users(:one)) }

  test "catalog requires a session" do
    sign_out
    get kindle_path, headers: { "User-Agent" => "Mozilla/5.0 (Kindle)" }
    assert_redirected_to new_session_path
  end

  test "older browser can load the sign in form" do
    sign_out
    get new_session_path(local: 1), headers: { "User-Agent" => "Mozilla/5.0 (Kindle/3.0)" }
    assert_response :success
    assert_select "form[action$='#{session_path}']"
  end

  test "plain catalog lists direct and convertible ebook formats" do
    with_ebook_root do |dir|
      mobi_path = File.join(dir, "a.mobi")
      epub_path = File.join(dir, "b.epub")
      File.binwrite(mobi_path, "mobi")
      File.binwrite(epub_path, "epub")
      mobi = requested_book!(title: "A Kindle Book", author: "Jane", book_type: :ebook,
        file_path: mobi_path)
      epub = requested_book!(title: "An EPUB Book", author: "Jane", book_type: :ebook,
        file_path: epub_path)
      requested_book!(title: "An Audio Book", author: "Jane", book_type: :audiobook,
        file_path: mobi_path)

      get kindle_path, headers: { "User-Agent" => "Mozilla/5.0 (Kindle)" }

      assert_response :success
      assert_select "h1", "Kindle Library"
      assert_select "a[href='#{kindle_download_path(mobi)}']", text: "Download book"
      assert_select "a[href='#{kindle_download_path(epub)}']", text: "Download book"
      assert_select "script", count: 0
      assert_select "link[rel='stylesheet']", count: 0
      assert_select "body", text: /An Audio Book/, count: 0

      get kindle_path(q: "Kindle")
      assert_select "a[href='#{kindle_download_path(epub)}']", count: 0
    end
  end

  test "catalog recommends one copy per title and prefers MOBI over conversion" do
    with_ebook_root do |dir|
      %w[same.epub same.mobi other.epub].each do |name|
        File.binwrite(File.join(dir, name), "book")
      end
      epub = requested_book!(title: "Same Title", author: "Same Author", book_type: :ebook,
        file_path: File.join(dir, "same.epub"))
      mobi = requested_book!(title: " same title ", author: "same author", book_type: :ebook,
        file_path: File.join(dir, "same.mobi"))
      other_author = requested_book!(title: "Same Title", author: "Other Author", book_type: :ebook,
        file_path: File.join(dir, "other.epub"))

      get kindle_path

      assert_response :success
      assert_select "a[href='#{kindle_download_path(mobi)}']", text: "Download book"
      assert_select "a[href='#{kindle_download_path(epub)}']", count: 0
      assert_select "a[href='#{kindle_download_path(other_author)}']", text: "Download book"
    end
  end

  test "newest acquired book appears first" do
    with_ebook_root do |dir|
      old_path = File.join(dir, "old.mobi")
      new_path = File.join(dir, "new.mobi")
      File.binwrite(old_path, "old")
      File.binwrite(new_path, "new")
      requested_book!(title: "Older Title", book_type: :ebook, file_path: old_path,
        created_at: 2.days.ago)
      requested_book!(title: "Newest Title", book_type: :ebook, file_path: new_path,
        created_at: Time.current)

      get kindle_path

      titles = css_select(".book h2").map(&:text)
      assert_operator titles.index("Newest Title"), :<, titles.index("Older Title")
    end
  end

  test "folder-backed book downloads its best ebook file without a zip" do
    with_ebook_root do |dir|
      folder = File.join(dir, "Folder Book")
      FileUtils.mkdir_p(folder)
      File.binwrite(File.join(folder, "book.epub"), "epub")
      File.binwrite(File.join(folder, "book.mobi"), "mobi")
      book = requested_book!(title: "Folder Book", book_type: :ebook, file_path: folder)

      get kindle_path(q: "Folder Book")
      assert_select "a[href='#{kindle_download_path(book)}']", text: "Download book"

      get kindle_download_path(book)
      assert_response :success
      assert_includes response.headers.fetch("Content-Disposition"), "Folder Book.mobi"
      assert_equal "mobi", response.body
    end
  end

  test "folder-backed EPUB is offered for conversion" do
    with_ebook_root do |dir|
      folder = File.join(dir, "EPUB Folder")
      chapter_folder = File.join(folder, "ebook")
      FileUtils.mkdir_p(chapter_folder)
      File.binwrite(File.join(chapter_folder, "book.epub"), "epub")
      book = requested_book!(title: "EPUB Folder", book_type: :ebook, file_path: folder)

      get kindle_path(q: "EPUB Folder")
      assert_select "a[href='#{kindle_download_path(book)}']", text: "Download book"
      assert_select ".book p", text: /MOBI \(from EPUB\)/

      mobi_path = File.join(dir, "converted.mobi")
      File.binwrite(mobi_path, "converted")
      expected_book = book
      KindleConversionService.stub(:call, ->(boundary:, input_format:, book:) {
        assert_equal expected_book, book
        assert_equal File.realpath(File.join(chapter_folder, "book.epub")), boundary.target
        assert_equal "epub", input_format
        File.open(mobi_path, "rb")
      }) do
        get kindle_download_path(book)
      end
      assert_response :success
      assert_includes response.headers.fetch("Content-Disposition"), ".mobi"
    end
  end

  test "a book pointing at the output root cannot download other books" do
    with_ebook_root do |dir|
      File.binwrite(File.join(dir, "someone-else.mobi"), "private")
      book = requested_book!(title: "Flat Import", book_type: :ebook, file_path: dir)

      get kindle_path(q: "Flat Import")
      assert_select "a[href='#{kindle_download_path(book)}']", count: 0

      get kindle_download_path(book)
      assert_response :not_found
    end
  end

  test "download returns a direct file attachment and rejects unsupported formats" do
    original_output_path = SettingsService.get(:ebook_output_path)
    Dir.mktmpdir do |dir|
      SettingsService.set(:ebook_output_path, dir)
      mobi_path = File.join(dir, "book.mobi")
      File.binwrite(mobi_path, "kindle bytes")
      mobi = requested_book!(title: "A Kindle Book", book_type: :ebook, file_path: mobi_path)
      unsupported = requested_book!(title: "An Unsupported Book", book_type: :ebook,
        file_path: File.join(dir, "book.xyz"))

      get kindle_download_path(mobi)
      assert_response :success
      assert_includes response.headers.fetch("Content-Disposition"), "A Kindle Book.mobi"

      get kindle_download_path(unsupported)
      assert_response :not_found
    end
  ensure
    SettingsService.set(:ebook_output_path, original_output_path) if defined?(original_output_path)
  end

  test "MOBI download prepares a temporary copy instead of serving its original bytes" do
    with_ebook_root do |dir|
      source_path = File.join(dir, "book.mobi")
      File.binwrite(source_path, "library original")
      book = requested_book!(title: "A Kindle Book", author: "Jane Doe",
        book_type: :ebook, file_path: source_path)
      patched_path = File.join(dir, "patched.mobi")
      File.binwrite(patched_path, "personal document")
      invoked = false

      KindleMobiPersonalDocumentService.stub(:call, ->(boundary:) {
        assert_equal File.realpath(source_path), boundary.target
        invoked = true
        File.open(patched_path, "rb")
      }) do
        get kindle_download_path(book)
      end

      assert invoked
      assert_response :success
      assert_equal "personal document", response.body
      assert_equal "library original", File.binread(source_path)
      assert_includes response.headers.fetch("Content-Disposition"), "A Kindle Book-Jane Doe.mobi"
    end
  end

  test "EPUB download calls converter and returns MOBI" do
    original_output_path = SettingsService.get(:ebook_output_path)
    Dir.mktmpdir do |dir|
      SettingsService.set(:ebook_output_path, dir)
      source_path = File.join(dir, "book.epub")
      File.binwrite(source_path, "epub bytes")
      book = requested_book!(title: "An EPUB Book", author: "Jane Doe",
        book_type: :ebook, file_path: source_path)
      converted_path = File.join(dir, "converted.mobi")
      File.binwrite(converted_path, "converted bytes")
      converted = false

      expected_book = book
      KindleConversionService.stub(:call, ->(boundary:, input_format:, book:) {
        assert_equal expected_book, book
        assert_equal "epub", input_format
        assert_equal File.realpath(source_path), boundary.target
        converted = true
        File.open(converted_path, "rb")
      }) do
        get kindle_download_path(book)
      end

      assert converted
      assert_response :success
      assert_includes response.headers.fetch("Content-Disposition"), "An EPUB Book-Jane Doe.mobi"
    end
  ensure
    SettingsService.set(:ebook_output_path, original_output_path) if defined?(original_output_path)
  end

  test "Kindle filename removes unsafe characters and preserves the MOBI extension" do
    with_ebook_root do |dir|
      source_path = File.join(dir, "book.mobi")
      File.binwrite(source_path, "book")
      book = requested_book!(title: "A/B: Test?", author: "Jane\\ Doe*", book_type: :ebook,
        file_path: source_path)

      get kindle_download_path(book)

      assert_response :success
      assert_includes response.headers.fetch("Content-Disposition"),
        "A_B_ Test_-Jane_ Doe_.mobi"
      assert_equal "book", response.body
    end
  end

  test "Kindle filenames are limited to 120 UTF-8 bytes including extension" do
    with_ebook_root do |dir|
      source_path = File.join(dir, "book.mobi")
      File.binwrite(source_path, "book")
      book = requested_book!(title: "a" * 200, author: "Long Author", book_type: :ebook,
        file_path: source_path)

      get kindle_download_path(book)

      assert_response :success
      assert_includes response.headers.fetch("Content-Disposition"), "#{'a' * 103}-Long Author.mobi"
      assert_equal "book", response.body
    end
  end

  test "a real EPUB can be converted into a MOBI attachment" do
    skip "Calibre is not installed" unless system("which", "ebook-convert", out: File::NULL)

    original_output_path = SettingsService.get(:ebook_output_path)
    Dir.mktmpdir do |dir|
      SettingsService.set(:ebook_output_path, dir)
      source_path = File.join(dir, "sample.epub")
      FileUtils.cp(Rails.root.join("test/fixtures/files/kindle_sample.epub"), source_path)
      book = requested_book!(title: "Conversion Sample", book_type: :ebook, file_path: source_path)

      get kindle_download_path(book)

      assert_response :success
      assert_includes response.headers.fetch("Content-Disposition"), ".mobi"
      assert_operator response.headers.fetch("Content-Length").to_i, :>, 0
    end
  ensure
    SettingsService.set(:ebook_output_path, original_output_path) if defined?(original_output_path)
  end

  test "catalog lists only ebooks requested by the signed-in user" do
    # The second fixture user is an admin by default; use two regular users
    # when verifying request ownership restrictions.
    users(:two).update!(role: :user)

    with_ebook_root do |dir|
      %w[mine theirs shared unrequested].each do |stem|
        File.binwrite(File.join(dir, "#{stem}.mobi"), stem)
      end
      mine = requested_book!(title: "My Kindle Title", book_type: :ebook,
        file_path: File.join(dir, "mine.mobi"))
      theirs = requested_book!(user: users(:two), title: "Another User Title",
        book_type: :ebook, file_path: File.join(dir, "theirs.mobi"))
      shared = requested_book!(title: "Shared Requested Title", book_type: :ebook,
        file_path: File.join(dir, "shared.mobi"))
      Request.create!(book: shared, user: users(:two), status: :completed)
      unrequested = Book.create!(title: "Uploaded Without Request", book_type: :ebook,
        file_path: File.join(dir, "unrequested.mobi"))

      get kindle_path
      assert_response :success
      assert_select "a[href='#{kindle_download_path(mine)}']", count: 1
      assert_select "a[href='#{kindle_download_path(shared)}']", count: 1
      assert_select "a[href='#{kindle_download_path(theirs)}']", count: 0
      assert_select "a[href='#{kindle_download_path(unrequested)}']", count: 0

      get kindle_path(q: "Another User Title")
      assert_select ".book", count: 0

      sign_out
      sign_in_as(users(:two))
      get kindle_path
      assert_response :success
      assert_select "a[href='#{kindle_download_path(theirs)}']", count: 1
      assert_select "a[href='#{kindle_download_path(shared)}']", count: 1
      assert_select "a[href='#{kindle_download_path(mine)}']", count: 0
      get kindle_download_path(mine)
      assert_response :not_found
    end
  end

  test "admin sees and can manage all acquired ebooks including other users and uploads" do
    with_ebook_root do |dir|
      %w[mine theirs uploaded audio].each do |stem|
        File.binwrite(File.join(dir, "#{stem}.txt"), "#{stem} bytes")
      end
      mine = requested_book!(title: "Admin Own Book", book_type: :ebook,
        file_path: File.join(dir, "mine.txt"))
      theirs = requested_book!(user: users(:two), title: "Admin Other User Book",
        book_type: :ebook, file_path: File.join(dir, "theirs.txt"))
      uploaded = Book.create!(title: "Admin Uploaded Book", book_type: :ebook,
        file_path: File.join(dir, "uploaded.txt"))
      audio = requested_book!(title: "Admin Audio Book", book_type: :audiobook,
        file_path: File.join(dir, "audio.txt"))

      sign_out
      sign_in_as(users(:two))
      get kindle_path
      assert_response :success
      assert_select "a[href='#{requests_path}']", text: "Manage all requests"
      assert_select "a[href='#{library_index_path}']", text: "Manage full library"
      [ mine, theirs, uploaded ].each do |book|
        assert_select "a[href='#{kindle_download_path(book)}']", count: 1
        assert_select "a[href='#{library_path(book)}']", text: "Manage in library"
      end
      assert_select "a[href='#{kindle_download_path(audio)}']", count: 0

      get kindle_path(q: "Uploaded")
      assert_select "a[href='#{kindle_download_path(uploaded)}']", count: 1
      assert_select "a[href='#{kindle_download_path(mine)}']", count: 0

      get kindle_download_path(mine)
      assert_response :success
      assert_equal "mine bytes", response.body
      get kindle_download_path(uploaded)
      assert_response :success
      assert_equal "uploaded bytes", response.body

      sign_out
      sign_in_as(users(:one))
      get kindle_path
      assert_select "a[href='#{kindle_download_path(mine)}']", count: 1
      assert_select "a[href='#{kindle_download_path(theirs)}']", count: 0
      assert_select "a[href='#{kindle_download_path(uploaded)}']", count: 0
      assert_select "a[href='#{library_path(mine)}']", count: 0
      assert_select "a[href='#{requests_path}']", text: "Manage all requests", count: 0
      get kindle_download_path(uploaded)
      assert_response :not_found
    end
  end

  test "admin duplicate titles prefer MOBI across all users while regular users keep their own copy" do
    with_ebook_root do |dir|
      epub_path = File.join(dir, "mine.epub")
      mobi_path = File.join(dir, "other.mobi")
      File.binwrite(epub_path, "epub")
      File.binwrite(mobi_path, "mobi")
      mine = requested_book!(title: "Cross User Duplicate", author: "Book Author",
        book_type: :ebook, file_path: epub_path)
      theirs = requested_book!(user: users(:two), title: "cross user duplicate",
        author: "book author", book_type: :ebook, file_path: mobi_path)

      get kindle_path
      assert_select "a[href='#{kindle_download_path(mine)}']", count: 1
      assert_select "a[href='#{kindle_download_path(theirs)}']", count: 0

      sign_out
      sign_in_as(users(:two))
      get kindle_path
      assert_select ".book", count: 1
      assert_select "a[href='#{kindle_download_path(theirs)}']", count: 1
      assert_select "a[href='#{kindle_download_path(mine)}']", count: 0
    end
  end

  test "download endpoint rejects other users and unrequested books" do
    # Admins intentionally have full download access. This test exercises
    # the restriction between two regular users instead.
    users(:two).update!(role: :user)

    with_ebook_root do |dir|
      path = File.join(dir, "other.epub")
      File.binwrite(path, "not an epub")
      other_user_book = requested_book!(user: users(:two), title: "Other User EPUB",
        book_type: :ebook, file_path: path)
      unrequested_book = Book.create!(title: "Unrequested EPUB", book_type: :ebook,
        file_path: path)
      KindleConversionService.stub(:call, ->(**) { flunk "must not convert unauthorised books" }) do
        get kindle_download_path(other_user_book)
        assert_response :not_found
        get kindle_download_path(unrequested_book)
        assert_response :not_found
      end

      sign_out
      sign_in_as(users(:two))
      get kindle_download_path(unrequested_book)
      assert_response :not_found
    end
  end

  test "user ownership is filtered before selecting the preferred duplicate format" do
    with_ebook_root do |dir|
      epub_path = File.join(dir, "mine.epub")
      mobi_path = File.join(dir, "theirs.mobi")
      File.binwrite(epub_path, "epub")
      File.binwrite(mobi_path, "mobi")
      mine = requested_book!(title: "Duplicate Book", author: "Same Author",
        book_type: :ebook, file_path: epub_path)
      theirs = requested_book!(user: users(:two), title: "duplicate book",
        author: "same author", book_type: :ebook, file_path: mobi_path)
      # More than one request for the same book must not duplicate catalog rows.
      Request.create!(book: mine, user: users(:one), status: :completed)

      get kindle_path
      assert_response :success
      assert_select ".book", count: 1
      assert_select "a[href='#{kindle_download_path(mine)}']", count: 1
      assert_select "a[href='#{kindle_download_path(theirs)}']", count: 0
    end
  end

  private

  def requested_book!(user: users(:one), **attributes)
    book = Book.create!(**attributes)
    Request.create!(book: book, user: user, status: :completed)
    book
  end

  def with_ebook_root
    original_output_path = SettingsService.get(:ebook_output_path)
    Dir.mktmpdir do |dir|
      SettingsService.set(:ebook_output_path, dir)
      yield dir
    end
  ensure
    SettingsService.set(:ebook_output_path, original_output_path) if defined?(original_output_path)
  end
end
