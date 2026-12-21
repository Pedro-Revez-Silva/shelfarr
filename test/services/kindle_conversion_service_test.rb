# frozen_string_literal: true

require "test_helper"

class KindleConversionServiceTest < ActiveSupport::TestCase
  test "downloads a bounded catalog cover for MOBI conversion" do
    book = Book.new(title: "The Storm Sister", cover_url: "https://covers.example.test/cover.jpg")
    service = KindleConversionService.new(nil, "epub", book)
    endpoint = OutboundUrlGuard::ValidatedUrl.new(
      uri: URI("https://covers.example.test/cover.jpg"), ipaddr: "203.0.113.10"
    )
    response = Net::HTTPOK.new("1.1", "200", "OK")
    response["Content-Type"] = "image/jpeg"
    response.define_singleton_method(:read_body) { |&block| block.call("\xFF\xD8cover".b) }
    http = Object.new
    http.define_singleton_method(:request) { |_request, &block| block.call(response) }

    Dir.mktmpdir do |directory|
      OutboundUrlGuard.stub(:validate!, endpoint) do
        Net::HTTP.stub(:start, ->(*_args, **_options, &block) { block.call(http) }) do
          cover_path = service.send(:fetch_cover, directory)

          assert_equal File.join(directory, "cover.jpg"), cover_path
          assert_equal "\xFF\xD8cover".b, File.binread(cover_path)
        end
      end
    end
  end

  test "rejects private cover URLs without contacting them" do
    book = Book.new(title: "Local", cover_url: "http://127.0.0.1/cover.jpg")
    service = KindleConversionService.new(nil, "epub", book)

    Dir.mktmpdir do |directory|
      assert RemoteResult.failed?(service.send(:fetch_cover, directory))
      assert_empty Dir.children(directory)
    end
  end

  test "passes the catalog cover and book metadata to Calibre" do
    book = Book.new(title: "The Storm Sister", author: "Lucinda Riley")
    service = KindleConversionService.new(nil, "epub", book)
    command = nil
    status = Object.new
    status.define_singleton_method(:success?) { true }

    Process.stub(:spawn, ->(*args) { command = args; 123 }) do
      Process.stub(:waitpid2, [ 123, status ]) do
        service.send(:convert, "/tmp/input.epub", "/tmp/output.mobi", "/tmp", "/tmp/cover.jpg")
      end
    end

    assert_includes command, "--share-not-sync"
    refute_includes command, "--personal-doc" # Does not affect conversion output.
    assert_includes command, "--title"
    assert_includes command, "The Storm Sister"
    assert_includes command, "--authors"
    assert_includes command, "Lucinda Riley"
    assert_includes command, "--cover"
    assert_includes command, "/tmp/cover.jpg"
  end
end
