# frozen_string_literal: true

require "test_helper"
require "fiddle"

class FilesystemSyscallsTest < ActiveSupport::TestCase
  setup do
    @temporary_directory = Dir.mktmpdir("filesystem-syscalls-test")
    @directory = File.open(@temporary_directory, File::RDONLY | File::NONBLOCK)
  end

  teardown do
    @directory.close unless @directory.closed?
    FileUtils.remove_entry(@temporary_directory)
  end

  test "openat creates a file with the supplied mode" do
    descriptor = FilesystemSyscalls.openat(
      @directory.fileno,
      "created.txt",
      flags: File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW,
      mode: 0o600
    )
    file = IO.new(descriptor, "wb", autoclose: true)
    file.write("content")
    file.close

    path = File.join(@temporary_directory, "created.txt")
    assert_equal "content", File.binread(path)
    assert_equal 0o600, File.stat(path).mode & 0o777
  end

  test "openat passes the mode required by O_TMPFILE" do
    skip "O_TMPFILE is unavailable on this platform" unless File.const_defined?(:TMPFILE)

    descriptor = FilesystemSyscalls.openat(
      @directory.fileno,
      ".",
      flags: File::RDWR | File::TMPFILE,
      mode: 0o600
    )
    file = IO.new(descriptor, "w+b", autoclose: true)

    assert_equal 0o600, file.stat.mode & 0o777
  rescue Errno::EOPNOTSUPP, Errno::EINVAL
    skip "The test filesystem does not support O_TMPFILE"
  ensure
    file&.close unless file&.closed?
  end

  test "path operations reject embedded null bytes" do
    assert_raises(ArgumentError) do
      FilesystemSyscalls.openat(
        @directory.fileno,
        "prefix\0suffix",
        flags: File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW,
        mode: 0o600
      )
    end

    assert_not File.exist?(File.join(@temporary_directory, "prefix"))
  end

  test "rename_noreplace publishes once without replacing an existing path" do
    File.binwrite(File.join(@temporary_directory, "source.txt"), "source")

    published = FilesystemSyscalls.rename_noreplace(
      @directory.fileno,
      "source.txt",
      @directory.fileno,
      "destination.txt"
    )
    skip "No native no-replace rename is available on this platform" unless published

    File.binwrite(File.join(@temporary_directory, "second.txt"), "second")
    assert_raises(Errno::EEXIST) do
      FilesystemSyscalls.rename_noreplace(
        @directory.fileno,
        "second.txt",
        @directory.fileno,
        "destination.txt"
      )
    end
    assert_equal "source", File.binread(File.join(@temporary_directory, "destination.txt"))
    assert_equal "second", File.binread(File.join(@temporary_directory, "second.txt"))
  end

  test "rename_noreplace preserves invalid topology errors" do
    parent = File.join(@temporary_directory, "parent")
    child = File.join(parent, "child")
    FileUtils.mkdir_p(child)
    child_directory = File.open(child, File::RDONLY | File::NONBLOCK)

    assert_raises(Errno::EINVAL) do
      FilesystemSyscalls.rename_noreplace(
        @directory.fileno,
        "parent",
        child_directory.fileno,
        "moved"
      )
    end
  ensure
    child_directory&.close unless child_directory&.closed?
  end

  test "readlinkat raises when the symlink target is not valid UTF-8" do
    link_name = "bad-link"
    begin
      File.symlink("bad-\xFF".b, File.join(@temporary_directory, link_name))
    rescue Errno::EILSEQ, ArgumentError
      skip "host filesystem does not accept an invalid UTF-8 symlink target"
    end

    error = assert_raises(EncodingError) do
      FilesystemSyscalls.readlinkat(@directory.fileno, link_name)
    end

    assert_match(/UTF-8/, error.message)
  end

  test "ftruncate preserves lengths beyond a signed 32-bit offset" do
    skip "Shelfarr supports 64-bit filesystem offsets" if Fiddle::SIZEOF_LONG < 8

    descriptor = FilesystemSyscalls.openat(
      @directory.fileno,
      "sparse.bin",
      flags: File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW,
      mode: 0o600
    )
    file = IO.new(descriptor, "wb", autoclose: true)
    length = (2**31) + 1
    FilesystemSyscalls.ftruncate(file.fileno, length)

    assert_equal length, file.stat.size
  ensure
    file&.close unless file&.closed?
  end

  test "openat sets close-on-exec atomically" do
    expected_cloexec = FilesystemSyscalls.send(:cloexec_flag)
    assert expected_cloexec.positive? if RUBY_PLATFORM.include?("linux") || RUBY_PLATFORM.include?("darwin")
    real_native_function = FilesystemSyscalls.method(:native_function)
    captured_flags = {}
    wrapped_native_function = lambda do |name, *args, **kwargs|
      function = real_native_function.call(name, *args, **kwargs)
      if name == :openat || name == :openat_create
        lambda do |*call_args|
          captured_flags[name] = call_args[2]
          function.call(*call_args)
        end
      else
        function
      end
    end

    descriptor, created_descriptor = FilesystemSyscalls.stub(:native_function, wrapped_native_function) do
      [
        FilesystemSyscalls.openat(
          @directory.fileno,
          ".",
          flags: File::RDONLY | File::NOFOLLOW | File::NONBLOCK
        ),
        FilesystemSyscalls.openat(
          @directory.fileno,
          "cloexec-created.txt",
          flags: File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW,
          mode: 0o600
        )
      ]
    end
    handle = IO.new(descriptor, "rb", autoclose: true)
    created = IO.new(created_descriptor, "wb", autoclose: true)

    assert_equal expected_cloexec, captured_flags.fetch(:openat) & expected_cloexec
    assert_equal expected_cloexec, captured_flags.fetch(:openat_create) & expected_cloexec
    assert handle.close_on_exec?
    assert created.close_on_exec?
    probe = "print([#{descriptor}, #{created_descriptor}].map { |fd| begin; IO.for_fd(fd, autoclose: false).stat; 'open'; rescue Errno::EBADF; 'closed'; end }.join(','))"
    inherited = IO.popen([ RbConfig.ruby, "-e", probe ], close_others: false, &:read)
    assert $?.success?
    assert_equal "closed,closed", inherited
  ensure
    created&.close unless created&.closed?
    handle&.close unless handle&.closed?
  end

  test "with_directory_listing enumerates via a separate close-on-exec open file description and closes it" do
    File.binwrite(File.join(@temporary_directory, "chapter.mp3"), "audio")
    real_for_fd = Dir.method(:for_fd)
    retained_listing = nil
    listing_fd = nil
    listing_close_on_exec = nil

    assert_equal 0, @directory.pos

    entries = Dir.stub(:for_fd, lambda { |fd|
      listing_fd = fd
      listing_close_on_exec = IO.for_fd(fd, autoclose: false).close_on_exec?
      retained_listing = real_for_fd.call(fd)
    }) do
      FilesystemSyscalls.with_directory_listing(@directory) { |listing| listing.each_child.to_a }
    end

    assert_equal [ "chapter.mp3" ], entries
    assert_equal 0, @directory.pos
    assert_not_equal @directory.fileno, listing_fd
    assert listing_close_on_exec
    assert_not_nil retained_listing
    assert_raises(IOError) { retained_listing.fileno }
    assert_raises(Errno::EBADF) { IO.for_fd(listing_fd, autoclose: false).stat }
  end

  test "with_directory_listing lists a readable non-searchable empty directory without mutating the pinned descriptor" do
    empty_directory = File.join(@temporary_directory, "nonsearchable")
    Dir.mkdir(empty_directory, 0o444)
    directory = File.open(empty_directory, File::RDONLY | File::NOFOLLOW | File::NONBLOCK)
    real_for_fd = Dir.method(:for_fd)
    retained_listing = nil

    entries = Dir.stub(:for_fd, lambda { |fd| retained_listing = real_for_fd.call(fd) }) do
      FilesystemSyscalls.with_directory_listing(directory) { |listing| listing.each_child.to_a }
    end

    assert_empty entries
    assert_equal 0, directory.pos if RUBY_PLATFORM.include?("linux")
    assert_raises(IOError) { retained_listing.fileno }
  ensure
    directory&.close unless directory&.closed?
    File.chmod(0o700, empty_directory) if File.exist?(empty_directory)
  end
end
