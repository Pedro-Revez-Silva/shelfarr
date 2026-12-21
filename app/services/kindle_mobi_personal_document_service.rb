# frozen_string_literal: true

require "tmpdir"

# Prepare a downloaded MOBI as a Kindle personal document without modifying the
# library original. Only its EXTH CDEType (501) metadata is changed; the book
# content, images and record offsets are left byte-for-byte intact.
class KindleMobiPersonalDocumentService
  MAX_SOURCE_BYTES = KindleConversionService::MAX_SOURCE_BYTES
  PALM_HEADER_BYTES = 78
  RECORD_DESCRIPTOR_BYTES = 8
  EXTH_CDE_TYPE = 501

  class Error < StandardError; end

  def self.call(boundary:)
    new(boundary).call
  end

  def initialize(boundary)
    @boundary = boundary
  end

  def call
    Dir.mktmpdir("shelfarr-kindle-mobi-") do |directory|
      path = File.join(directory, "download.mobi")
      copy_input(path)
      patched = self.class.mark_personal_document!(path)
      Rails.logger.info "[Kindle] MOBI has no editable personal-document marker" unless patched

      stat = File.lstat(path)
      FileCopyService.open_pinned_regular_file(path, root: directory,
        expected_device: stat.dev, expected_inode: stat.ino)
    end
  rescue FileCopyService::UnsafePathError, Errno::ENOENT, SystemCallError,
    ArgumentError => error
    raise Error, "MOBI input or output is unavailable (#{error.class})"
  end

  # Update only a structurally valid four-byte EXTH 501 value. Files lacking
  # the tag (or not using the Palm/MOBI layout) are copied as-is instead of
  # risking an edit to book content or an invalid record table.
  def self.mark_personal_document!(path)
    File.open(path, File::RDWR) do |file|
      length = file.stat.size
      return false if length < PALM_HEADER_BYTES + RECORD_DESCRIPTOR_BYTES + 16 + 8

      file.seek(60)
      return false unless file.read(8) == "BOOKMOBI"

      file.seek(76)
      record_count = read_uint16(file)
      return false if record_count.nil? || record_count < 1

      table_end = PALM_HEADER_BYTES + record_count * RECORD_DESCRIPTOR_BYTES
      return false if table_end > length

      file.seek(PALM_HEADER_BYTES)
      first_record = read_uint32(file)
      return false if first_record.nil? || first_record < table_end || first_record + 24 > length

      record_end = length
      if record_count > 1
        file.seek(PALM_HEADER_BYTES + RECORD_DESCRIPTOR_BYTES)
        record_end = read_uint32(file)
        return false if record_end.nil? || record_end <= first_record || record_end > length
      end

      mobi_start = first_record + 16
      file.seek(mobi_start)
      return false unless file.read(4) == "MOBI"

      mobi_length = read_uint32(file)
      return false if mobi_length.nil? || mobi_length < 8

      exth_start = mobi_start + mobi_length
      return false if exth_start + 12 > record_end

      file.seek(exth_start)
      return false unless file.read(4) == "EXTH"

      exth_size = read_uint32(file)
      exth_count = read_uint32(file)
      return false if exth_size.nil? || exth_size < 12 || exth_start + exth_size > record_end

      pos = exth_start + 12
      exth_end = exth_start + exth_size
      return false if exth_count.nil? || exth_count > (exth_size - 12) / 8

      exth_count.times do
        return false if pos + 8 > exth_end

        file.seek(pos)
        type = read_uint32(file)
        size = read_uint32(file)
        return false if size.nil? || size < 8 || pos + size > exth_end

        if type == EXTH_CDE_TYPE && size == 12
          value = file.read(4)
          return true if value == "PDOC"
          return false unless value == "EBOK"

          file.seek(pos + 8)
          file.write("PDOC")
          return true
        end

        pos += size
      end
      false
    end
  end

  def self.read_uint16(file)
    file.read(2)&.unpack1("n")
  end
  private_class_method :read_uint16

  def self.read_uint32(file)
    file.read(4)&.unpack1("N")
  end
  private_class_method :read_uint32

  private

  def copy_input(path)
    source = FileCopyService.open_pinned_regular_file(@boundary.target,
      root: @boundary.root, expected_device: @boundary.device,
      expected_inode: @boundary.inode)
    raise Error, "MOBI is too large" if source.stat.size > MAX_SOURCE_BYTES

    File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |target|
      copied = IO.copy_stream(source, target, MAX_SOURCE_BYTES + 1)
      raise Error, "MOBI is too large" if copied > MAX_SOURCE_BYTES
    end
  ensure
    source&.close
  end
end
