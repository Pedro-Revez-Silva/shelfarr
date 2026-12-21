# frozen_string_literal: true

require "test_helper"

class KindleMobiPersonalDocumentServiceTest < ActiveSupport::TestCase
  test "changes only the EBOK CDEType in an existing MOBI" do
    original = fake_mobi("EBOK")
    Dir.mktmpdir do |directory|
      path = File.join(directory, "test.mobi")
      File.binwrite(path, original)

      assert KindleMobiPersonalDocumentService.mark_personal_document!(path)
      changed = File.binread(path)
      assert_equal original.bytesize, changed.bytesize
      assert_equal original.sub("EBOK", "PDOC"), changed
      assert KindleMobiPersonalDocumentService.mark_personal_document!(path)
      assert_equal changed, File.binread(path)
    end
  end

  test "does not modify an unsupported or malformed MOBI" do
    [ "not a MOBI", fake_mobi("EBOK", invalid_exth: true), fake_mobi("SAMP") ].each do |content|
      Dir.mktmpdir do |directory|
        path = File.join(directory, "test.mobi")
        File.binwrite(path, content)

        refute KindleMobiPersonalDocumentService.mark_personal_document!(path)
        assert_equal content, File.binread(path)
      end
    end
  end

  test "returns a patched temporary copy without altering the library original" do
    Dir.mktmpdir do |directory|
      source = File.join(directory, "original.mobi")
      original = fake_mobi("EBOK")
      File.binwrite(source, original)
      stat = File.stat(source)
      boundary = LibraryFileDownload::DownloadBoundary.new(
        target: source, root: directory, device: stat.dev, inode: stat.ino, kind: :file
      )

      copy = KindleMobiPersonalDocumentService.call(boundary: boundary)
      assert_equal original, File.binread(source)
      assert_equal original.sub("EBOK", "PDOC"), copy.read
      copy.close
    end
  end

  private

  # Minimal Palm database containing a MOBI header and one EXTH 501 record.
  def fake_mobi(cde_type, invalid_exth: false)
    data = "\x00".b * 512
    data[60, 8] = "BOOKMOBI"
    data[76, 2] = [ 2 ].pack("n")
    data[78, 4] = [ 96 ].pack("N")
    data[86, 4] = [ 480 ].pack("N")
    data[112, 4] = "MOBI"
    data[116, 4] = [ 232 ].pack("N")
    data[344, 4] = invalid_exth ? "XXXX" : "EXTH"
    data[348, 8] = [ 24, 1 ].pack("NN")
    data[356, 8] = [ 501, 12 ].pack("NN")
    data[364, 4] = cde_type
    data
  end
end
