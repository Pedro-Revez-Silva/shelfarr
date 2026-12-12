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
    get new_session_path, headers: { "User-Agent" => "Mozilla/5.0 (Kindle/3.0)" }
    assert_response :success
    assert_select "form[action='#{session_path}']"
  end

  test "plain catalog lists direct and convertible ebook formats" do
    mobi = Book.create!(title: "A Kindle Book", author: "Jane", book_type: :ebook,
      file_path: "/ebooks/a.mobi")
    epub = Book.create!(title: "An EPUB Book", author: "Jane", book_type: :ebook,
      file_path: "/ebooks/b.epub")
    Book.create!(title: "An Audio Book", author: "Jane", book_type: :audiobook,
      file_path: "/ebooks/c.mobi")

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

  test "catalog recommends one copy per title and prefers MOBI over conversion" do
    epub = Book.create!(title: "Same Title", author: "Same Author", book_type: :ebook,
      file_path: "/ebooks/same.epub")
    mobi = Book.create!(title: " same title ", author: "same author", book_type: :ebook,
      file_path: "/ebooks/same.mobi")
    other_author = Book.create!(title: "Same Title", author: "Other Author", book_type: :ebook,
      file_path: "/ebooks/other.epub")

    get kindle_path

    assert_response :success
    assert_select "a[href='#{kindle_download_path(mobi)}']", text: "Download book"
    assert_select "a[href='#{kindle_download_path(epub)}']", count: 0
    assert_select "a[href='#{kindle_download_path(other_author)}']", text: "Download book"
  end

  test "download returns a direct file attachment and rejects unsupported formats" do
    original_output_path = SettingsService.get(:ebook_output_path)
    Dir.mktmpdir do |dir|
      SettingsService.set(:ebook_output_path, dir)
      mobi_path = File.join(dir, "book.mobi")
      File.binwrite(mobi_path, "kindle bytes")
      mobi = Book.create!(title: "A Kindle Book", book_type: :ebook, file_path: mobi_path)
      unsupported = Book.create!(title: "An Unsupported Book", book_type: :ebook,
        file_path: File.join(dir, "book.xyz"))

      get kindle_download_path(mobi)
      assert_response :success
      assert_includes response.headers.fetch("Content-Disposition"), "book.mobi"

      get kindle_download_path(unsupported)
      assert_response :not_found
    end
  ensure
    SettingsService.set(:ebook_output_path, original_output_path) if defined?(original_output_path)
  end

  test "EPUB download calls converter and returns MOBI" do
    original_output_path = SettingsService.get(:ebook_output_path)
    Dir.mktmpdir do |dir|
      SettingsService.set(:ebook_output_path, dir)
      source_path = File.join(dir, "book.epub")
      File.binwrite(source_path, "epub bytes")
      book = Book.create!(title: "An EPUB Book", book_type: :ebook, file_path: source_path)
      converted_path = File.join(dir, "converted.mobi")
      File.binwrite(converted_path, "converted bytes")
      converted = false

      KindleConversionService.stub(:call, ->(boundary:, input_format:) {
        assert_equal "epub", input_format
        assert_equal source_path, boundary.target
        converted = true
        File.open(converted_path, "rb")
      }) do
        get kindle_download_path(book)
      end

      assert converted
      assert_response :success
      assert_includes response.headers.fetch("Content-Disposition"), "book-#{book.id}.mobi"
    end
  ensure
    SettingsService.set(:ebook_output_path, original_output_path) if defined?(original_output_path)
  end

  test "a real EPUB can be converted into a MOBI attachment" do
    skip "Calibre is not installed" unless system("which", "ebook-convert", out: File::NULL)

    original_output_path = SettingsService.get(:ebook_output_path)
    Dir.mktmpdir do |dir|
      SettingsService.set(:ebook_output_path, dir)
      source_path = File.join(dir, "sample.epub")
      FileUtils.cp(Rails.root.join("test/fixtures/files/kindle_sample.epub"), source_path)
      book = Book.create!(title: "Conversion Sample", book_type: :ebook, file_path: source_path)

      get kindle_download_path(book)

      assert_response :success
      assert_includes response.headers.fetch("Content-Disposition"), ".mobi"
      assert_operator response.headers.fetch("Content-Length").to_i, :>, 0
    end
  ensure
    SettingsService.set(:ebook_output_path, original_output_path) if defined?(original_output_path)
  end
end
