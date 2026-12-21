# frozen_string_literal: true

require "tmpdir"
require "timeout"
require "net/http"

# Convert an authorized, pinned library file into a temporary MOBI attachment.
# The source is copied from its descriptor before invoking Calibre so a later
# pathname swap cannot change what the external converter reads.
class KindleConversionService
  INPUT_FORMATS = %w[epub pdf fb2 djvu docx rtf html odt].freeze
  MAX_SOURCE_BYTES = 256 * 1024 * 1024
  MAX_OUTPUT_BYTES = 256 * 1024 * 1024
  MAX_SECONDS = 120
  MAX_COVER_BYTES = 5 * 1024 * 1024

  class Error < StandardError; end

  def self.call(boundary:, input_format:, book:)
    new(boundary, input_format, book).call
  end

  def initialize(boundary, input_format, book)
    @boundary = boundary
    @input_format = input_format
    @book = book
  end

  def call
    unless INPUT_FORMATS.include?(@input_format)
      raise Error, "unsupported input format"
    end

    Dir.mktmpdir("shelfarr-kindle-") do |directory|
      input_path = File.join(directory, "input.#{@input_format}")
      output_path = File.join(directory, "output.mobi")
      copy_input(input_path)
      cover_path = fetch_cover(directory)
      cover_path = nil if RemoteResult.failed?(cover_path)
      convert(input_path, output_path, directory, cover_path)
      stat = File.lstat(output_path)
      raise Error, "conversion produced no usable output" unless stat.file? &&
        stat.size.positive? && stat.size <= MAX_OUTPUT_BYTES

      FileCopyService.open_pinned_regular_file(output_path, root: directory,
        expected_device: stat.dev, expected_inode: stat.ino)
    end
  rescue FileCopyService::UnsafePathError, Errno::ENOENT, SystemCallError,
    ArgumentError => error
    raise Error, "conversion input or output is unavailable (#{error.class})"
  end

  private

  def copy_input(destination)
    source = FileCopyService.open_pinned_regular_file(@boundary.target,
      root: @boundary.root, expected_device: @boundary.device,
      expected_inode: @boundary.inode)
    raise Error, "source file is too large" if source.stat.size > MAX_SOURCE_BYTES

    File.open(destination, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |target|
      copied = IO.copy_stream(source, target, MAX_SOURCE_BYTES + 1)
      raise Error, "source file is too large" if copied > MAX_SOURCE_BYTES
    end
  ensure
    source&.close
  end

  def fetch_cover(directory)
    return if @book.cover_url.blank?

    endpoint = OutboundUrlGuard.validate!(@book.cover_url)
    return unless endpoint.use_ssl? && endpoint.uri.userinfo.nil?

    cover_path = nil
    Net::HTTP.start(endpoint.host, endpoint.port, use_ssl: true,
      ipaddr: endpoint.ipaddr, open_timeout: 5, read_timeout: 10) do |http|
      http.request(Net::HTTP::Get.new(endpoint.uri)) do |incoming|
        next unless incoming.is_a?(Net::HTTPSuccess)
        next if incoming["Content-Length"].to_i > MAX_COVER_BYTES

        extension = { "image/jpeg" => "jpg", "image/png" => "png" }[incoming.content_type]
        next unless extension

        path = File.join(directory, "cover.#{extension}")
        bytes = 0
        File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
          file.binmode
          incoming.read_body do |chunk|
            bytes += chunk.bytesize
            raise Error, "cover is too large" if bytes > MAX_COVER_BYTES

            file.write(chunk)
          end
        end
        cover_path = path if valid_cover?(path, extension)
      end
    end
    cover_path
  rescue OutboundUrlGuard::BlockedUrlError, Error, Net::HTTPError, IOError,
    SystemCallError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError => error
    Rails.logger.info "[Kindle] Catalog cover unavailable (#{error.class})"
    RemoteResult::Failed.new(error)
  end

  def valid_cover?(path, extension)
    File.open(path, "rb") do |file|
      header = file.read(8)
      return header&.start_with?("\xFF\xD8".b) if extension == "jpg"

      header == "\x89PNG\r\n\x1A\n".b
    end
  end

  def convert(input_path, output_path, directory, cover_path)
    args = [ "ebook-convert", input_path, output_path, "--output-profile", "kindle", "--share-not-sync" ]
    args += [ "--title", @book.title.to_s.first(500) ] if @book.title.present?
    args += [ "--authors", @book.author.to_s.first(500) ] if @book.author.present?
    args += [ "--cover", cover_path ] if cover_path
    pid = Process.spawn({ "HOME" => directory, "TMPDIR" => directory,
      "QT_QPA_PLATFORM" => "offscreen" },
      *args,
      out: File::NULL, err: File::NULL, pgroup: true,
      rlimit_fsize: MAX_OUTPUT_BYTES)
    status = Timeout.timeout(MAX_SECONDS) { Process.waitpid2(pid).last }
    raise Error, "ebook-convert exited with status #{status.exitstatus}" unless status.success?
  rescue Timeout::Error
    if pid
      begin
        Process.kill("KILL", -pid)
      rescue Errno::ESRCH => error
        RemoteResult::Failed.new(error)
      end
      begin
        Process.waitpid(pid)
      rescue Errno::ECHILD => error
        RemoteResult::Failed.new(error)
      end
    end
    raise Error, "ebook-convert timed out"
  rescue Errno::ENOENT
    raise Error, "ebook-convert is not installed"
  end
end
