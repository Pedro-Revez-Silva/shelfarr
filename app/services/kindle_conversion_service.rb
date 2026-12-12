# frozen_string_literal: true

require "tmpdir"
require "timeout"

# Convert an authorized, pinned library file into a temporary MOBI attachment.
# The source is copied from its descriptor before invoking Calibre so a later
# pathname swap cannot change what the external converter reads.
class KindleConversionService
  INPUT_FORMATS = %w[epub pdf fb2 djvu docx rtf html odt].freeze
  MAX_SOURCE_BYTES = 256 * 1024 * 1024
  MAX_OUTPUT_BYTES = 256 * 1024 * 1024
  MAX_SECONDS = 120

  class Error < StandardError; end

  def self.call(boundary:, input_format:)
    new(boundary, input_format).call
  end

  def initialize(boundary, input_format)
    @boundary = boundary
    @input_format = input_format
  end

  def call
    unless INPUT_FORMATS.include?(@input_format)
      raise Error, "unsupported input format"
    end

    Dir.mktmpdir("shelfarr-kindle-") do |directory|
      input_path = File.join(directory, "input.#{@input_format}")
      output_path = File.join(directory, "output.mobi")
      copy_input(input_path)
      convert(input_path, output_path, directory)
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

  def convert(input_path, output_path, directory)
    pid = Process.spawn({ "HOME" => directory, "TMPDIR" => directory,
      "QT_QPA_PLATFORM" => "offscreen" },
      "ebook-convert", input_path, output_path, "--output-profile", "kindle",
      out: File::NULL, err: File::NULL, pgroup: true,
      rlimit_fsize: MAX_OUTPUT_BYTES)
    status = Timeout.timeout(MAX_SECONDS) { Process.waitpid2(pid).last }
    raise Error, "ebook-convert exited with status #{status.exitstatus}" unless status.success?
  rescue Timeout::Error
    if pid
      begin
        Process.kill("KILL", -pid)
      rescue Errno::ESRCH
        nil
      end
      begin
        Process.waitpid(pid)
      rescue Errno::ECHILD
        nil
      end
    end
    raise Error, "ebook-convert timed out"
  rescue Errno::ENOENT
    raise Error, "ebook-convert is not installed"
  end
end
