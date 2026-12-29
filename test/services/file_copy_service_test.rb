# frozen_string_literal: true

require "test_helper"
require "fiddle"
require "fcntl"

class FileCopyServiceTest < ActiveSupport::TestCase
  include SyntheticLibraryModesTestHelper

  setup do
    @tmp_dir = Dir.mktmpdir
    @src_file = File.join(@tmp_dir, "source.txt")
    @dest_dir = File.join(@tmp_dir, "dest")
    FileUtils.mkdir_p(@dest_dir)
    File.write(@src_file, "test content")
    @source_snapshot = FileCopyService.snapshot_source_file(@src_file)
  end

  teardown do
    FileUtils.rm_rf(@tmp_dir)
  end

  test "cp copies a file normally" do
    dest_file = File.join(@dest_dir, "output.txt")
    FileCopyService.cp(@src_file, dest_file)

    assert File.exist?(dest_file)
    assert_equal "test content", File.read(dest_file)
  end

  test "cp_noreplace never overwrites an occupied destination" do
    dest_file = File.join(@dest_dir, "output.txt")
    File.write(dest_file, "existing library bytes")

    assert_raises(Errno::EEXIST) do
      FileCopyService.cp_noreplace(@src_file, dest_file)
    end

    assert_equal "existing library bytes", File.read(dest_file)
    assert_equal "test content", File.read(@src_file)
  end

  test "cp_noreplace preserves a destination replacement made during the copy" do
    dest_file = File.join(@dest_dir, "output.txt")

    FileCopyService.stub(:publish_private_child_atomically_noreplace!, ->(_parent, _source, destination) {
      File.binwrite(dest_file, "concurrent replacement")
      raise Errno::EEXIST, destination
    }) do
      assert_raises(Errno::EEXIST) do
        FileCopyService.cp_noreplace(@src_file, dest_file)
      end
    end

    assert_equal "concurrent replacement", File.binread(dest_file)
    assert_equal "test content", File.binread(@src_file)
  end

  test "cp_noreplace never exposes or retains a partial final file" do
    dest_file = File.join(@dest_dir, "output.txt")

    FileCopyService.stub(:copy_source_io, ->(_source, temporary) {
      temporary.write("partial bytes")
      temporary.flush
      raise IOError, "simulated interrupted copy"
    }) do
      assert_raises(IOError) { FileCopyService.cp_noreplace(@src_file, dest_file) }
    end

    assert_not File.exist?(dest_file)
    assert_empty Dir.children(@dest_dir)
  end

  test "cp_noreplace forces a non-executable private library mode" do
    dest_file = File.join(@dest_dir, "output.txt")
    File.chmod(0o777, @src_file)

    FileCopyService.cp_noreplace(@src_file, dest_file)

    assert_equal 0o640, File.stat(dest_file).mode & 0o777
    assert_equal 0o777, File.stat(@src_file).mode & 0o777
  end

  test "cp_noreplace accepts safe effective mode when chmod is ignored" do
    destination = File.join(@dest_dir, "safe-mode.txt")

    FileCopyService.stub(:native_fchmod, ->(*) { }) do
      FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    end

    assert_equal "test content", File.binread(destination)
    assert_equal 0o600, File.stat(destination).mode & 0o777
  end

  test "cp_noreplace accepts safe effective modes when fchmod is unsupported" do
    destination = File.join(@dest_dir, "unsupported-fchmod.txt")

    FileCopyService.stub(:native_fchmod, ->(*) { raise Errno::EOPNOTSUPP }) do
      FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    end

    assert_equal "test content", File.binread(destination)
    assert_equal 0o600, File.stat(destination).mode & 0o777
    assert_empty Dir.children(@dest_dir) - [ "unsupported-fchmod.txt" ]
  end

  test "hardlink fallback copy accepts owner-only mode when fchmod is unsupported" do
    destination = File.join(@dest_dir, "hardlink-fallback-mode.txt")

    FileCopyService.stub(:native_fchmod, ->(*) { raise Errno::EOPNOTSUPP }) do
      FileCopyService.cp_noreplace(
        @src_file,
        destination,
        root: @dest_dir,
        hardlink_mode: true
      )
    end

    assert_equal "test content", File.binread(destination)
    assert_equal 0o600, File.stat(destination).mode & 0o777
    assert FileCopyService.secure_library_file_mode?(destination, root: @dest_dir)
  end

  test "ensure_directory accepts a safe effective mode when fchmod is unsupported" do
    directory = File.join(@dest_dir, "safe-directory")

    FileCopyService.stub(:native_fchmod, ->(*) { raise Errno::EOPNOTSUPP }) do
      FileCopyService.ensure_directory(directory, root: @dest_dir)
    end

    assert File.directory?(directory)
    assert_includes FileCopyService::LIBRARY_DIRECTORY_MODES,
      File.stat(directory).mode & 0o777
  end

  test "ensure_directory accepts a synthetic Windows ACL mode" do
    directory = File.join(@dest_dir, "windows-mode-directory")

    with_synthetic_library_modes(root: @dest_dir, file_mode: 0o666, directory_mode: 0o777) do
      FileCopyService.ensure_directory(directory, root: @dest_dir)
    end

    assert File.directory?(directory)
    assert_equal 0o777, File.stat(directory).mode & 0o7777
  end

  test "ensure_directory restores shared access bits on every component after a restrictive umask" do
    parent = File.join(@dest_dir, "restrictive-umask-parent")
    directory = File.join(parent, "restrictive-umask-child")
    previous_umask = File.umask(0o077)

    begin
      FileCopyService.ensure_directory(directory, root: @dest_dir)
    ensure
      File.umask(previous_umask)
    end

    assert_equal 0o750, File.stat(parent).mode & 0o777
    assert_equal 0o750, File.stat(directory).mode & 0o777
  end

  test "ensure_directory rejects a created directory that cannot recover shared access bits" do
    directory = File.join(@dest_dir, "unrepairable-umask-directory")
    previous_umask = File.umask(0o077)

    begin
      error = FileCopyService.stub(:native_fchmod, ->(*) { raise Errno::EOPNOTSUPP }) do
        assert_raises(FileCopyService::UnsafeFilePermissionsError) do
          FileCopyService.ensure_directory(directory, root: @dest_dir)
        end
      end
    ensure
      File.umask(previous_umask)
    end

    assert_equal directory, error.path
    assert_equal @dest_dir, error.root
    assert_equal 0o700, File.stat(directory).mode & 0o777
  end

  test "ensure_directory retains special bits on a newly created shared directory" do
    directory = File.join(@dest_dir, "setgid-directory")
    real_mkdirat = FileCopyService.method(:native_mkdirat)
    setgid_mkdirat = lambda do |directory_fd, basename, mode|
      result = real_mkdirat.call(directory_fd, basename, mode)
      parent_path = synthetic_mode_descriptor_path(directory_fd)
      File.chmod(0o2700, File.join(parent_path, basename))
      result
    end

    FileCopyService.stub(:native_mkdirat, setgid_mkdirat) do
      FileCopyService.ensure_directory(directory, root: @dest_dir)
    end

    assert_equal 0o2750, File.stat(directory).mode & 0o7777
  end

  test "ensure_directory does not chmod pre-existing shared directories" do
    shared_parent = File.join(@dest_dir, "shared-author")
    directory = File.join(shared_parent, "existing-title")
    FileUtils.mkdir_p(directory)
    File.chmod(0o2775, shared_parent)
    File.chmod(0o777, directory)
    parent_mode = File.stat(shared_parent).mode & 0o7777
    skip "host filesystem does not retain setgid directory modes" unless parent_mode == 0o2775

    FileCopyService.ensure_directory(directory, root: @dest_dir)

    assert_equal 0o2775, File.stat(shared_parent).mode & 0o7777
    assert_equal 0o777, File.stat(directory).mode & 0o7777
  end

  test "ensure_directory preserves a shared parent when creating a child" do
    shared_parent = File.join(@dest_dir, "shared-author")
    directory = File.join(shared_parent, "new-title")
    FileUtils.mkdir_p(shared_parent)
    File.chmod(0o2775, shared_parent)
    parent_mode = File.stat(shared_parent).mode & 0o7777
    skip "host filesystem does not retain setgid directory modes" unless parent_mode == 0o2775

    FileCopyService.ensure_directory(directory, root: @dest_dir)

    assert_equal 0o2775, File.stat(shared_parent).mode & 0o7777
    assert_equal 0o750, File.stat(directory).mode & 0o777
  end

  test "ensure_directory reports a path-aware error when an existing directory is not writable" do
    directory = File.join(@dest_dir, "shared-author")
    FileUtils.mkdir_p(directory)

    error = File.stub(:writable?, ->(path) { path != directory }) do
      assert_raises(FileCopyService::DirectoryNotWritableError) do
        FileCopyService.ensure_directory(directory, root: @dest_dir)
      end
    end

    assert_equal directory, error.path
    assert_equal @dest_dir, error.root
    assert_equal "library directory is not writable", error.message
    refute_includes error.message, @dest_dir
  end

  test "ensure_directory checks access after creating a directory" do
    directory = File.join(@dest_dir, "new-shared-author")

    error = File.stub(:writable?, ->(path) { path != directory }) do
      assert_raises(FileCopyService::DirectoryNotWritableError) do
        FileCopyService.ensure_directory(directory, root: @dest_dir)
      end
    end

    assert File.directory?(directory)
    assert_equal directory, error.path
    assert_equal @dest_dir, error.root
  end

  test "ensure_directory reports a path-aware creation permission error" do
    directory = File.join(@dest_dir, "denied-directory")
    real_mkdir = FileCopyService.method(:native_mkdirat)
    denied_mkdir = lambda do |directory_fd, basename, mode|
      raise Errno::EACCES, "simulated ACL denial" if basename == "denied-directory"

      real_mkdir.call(directory_fd, basename, mode)
    end

    error = FileCopyService.stub(:native_mkdirat, denied_mkdir) do
      assert_raises(FileCopyService::DirectoryNotWritableError) do
        FileCopyService.ensure_directory(directory, root: @dest_dir)
      end
    end

    assert_equal directory, error.path
    assert_equal @dest_dir, error.root
    assert_instance_of Errno::EACCES, error.cause
  end

  test "ensure_directory keeps strict chmod behavior for explicit private modes" do
    directory = File.join(@dest_dir, "private-directory")
    FileUtils.mkdir_p(directory)
    File.chmod(0o755, directory)

    FileCopyService.ensure_directory(directory, root: @dest_dir, mode: 0o700)

    assert_equal 0o700, File.stat(directory).mode & 0o7777
  end

  test "ensure_directory ignores unrelated entries with invalid UTF-8 names" do
    directory = File.join(@dest_dir, "shared-author")
    FileUtils.mkdir_p(directory)
    invalid_entry = File.join(directory.b, "invalid-\xFF".b)
    begin
      File.binwrite(invalid_entry, "unrelated")
    rescue Errno::EILSEQ
      skip "host filesystem does not accept invalid UTF-8 filenames"
    end

    FileCopyService.ensure_directory(directory, root: @dest_dir)

    assert_equal "unrelated", File.binread(invalid_entry)
  end

  test "cp_noreplace supports fixed CIFS 0775 modes" do
    directory = File.join(@dest_dir, "cifs-directory")
    destination = File.join(directory, "cifs-file.txt")

    with_synthetic_library_modes(
      root: @dest_dir,
      file_mode: 0o775,
      directory_mode: 0o775,
      fchmod_error: Errno::EOPNOTSUPP
    ) do
      FileCopyService.ensure_directory(directory, root: @dest_dir)
      FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    end

    assert_equal "test content", File.binread(destination)
    assert_equal 0o775, File.stat(directory).mode & 0o7777
    assert_equal 0o775, File.stat(destination).mode & 0o7777
  end

  test "cp_noreplace supports synthetic Windows ACL modes" do
    destination = File.join(@dest_dir, "windows-mode.txt")

    with_synthetic_library_modes(
      root: @dest_dir,
      file_mode: 0o666,
      directory_mode: 0o777,
      fchmod_error: Errno::EOPNOTSUPP
    ) do
      FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    end

    assert_equal "test content", File.binread(destination)
    assert_equal 0o666, File.stat(destination).mode & 0o7777
    assert_empty Dir.children(@dest_dir) - [ "windows-mode.txt" ]
  end

  test "private directories still reject synthetic broad modes" do
    directory = File.join(@dest_dir, "private-directory")

    with_synthetic_library_modes(root: @dest_dir, file_mode: 0o666, directory_mode: 0o777) do
      assert_raises(FileCopyService::UnsafeFilePermissionsError) do
        FileCopyService.secure_private_directory!(directory, root: @dest_dir)
      end
    end
  end

  test "private_directory_modes_exact? reports exact 0700 trees and flags unsafe existing ancestors" do
    directory = File.join(@dest_dir, "exact-modes", "a", "b")
    FileCopyService.secure_private_directory!(directory, root: @dest_dir)

    assert FileCopyService.private_directory_modes_exact?(directory, root: @dest_dir)

    File.chmod(0o770, File.dirname(directory))
    assert_not FileCopyService.private_directory_modes_exact?(directory, root: @dest_dir)

    File.chmod(0o700, File.dirname(directory))
    File.chmod(0o770, directory)
    assert_not FileCopyService.private_directory_modes_exact?(directory, root: @dest_dir)

    assert_raises(Errno::ENOENT) do
      FileCopyService.private_directory_modes_exact?(File.join(@dest_dir, "absent", "leaf"), root: @dest_dir)
    end

    partial = File.join(@dest_dir, "unsafe-partial")
    Dir.mkdir(partial)
    File.chmod(0o770, partial)
    assert_not FileCopyService.private_directory_modes_exact?(File.join(partial, "missing"), root: @dest_dir)

    malformed = File.join(partial, "not-a-dir")
    File.binwrite(malformed, "file")
    assert_not FileCopyService.private_directory_modes_exact?(File.join(malformed, "leaf"), root: @dest_dir)
  end

  test "library publication rejects synthetic modes with special bits" do
    destination = File.join(@dest_dir, "special-mode.txt")

    with_synthetic_library_modes(root: @dest_dir, file_mode: 0o4777, directory_mode: 0o1777) do
      assert_raises(FileCopyService::UnsafeFilePermissionsError) do
        FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
      end
    end

    assert_not File.exist?(destination)
    assert_equal "test content", File.binread(@src_file)
  end

  test "ensure_directory does not chmod the caller-provided root" do
    File.chmod(0o1777, @dest_dir)

    FileCopyService.stub(:native_fchmod, ->(*) { raise Errno::EPERM }) do
      FileCopyService.ensure_directory(@dest_dir, root: @dest_dir)
    end

    assert_equal 0o1777, File.stat(@dest_dir).mode & 0o7777
  end

  test "cp_noreplace rejects unsafe effective mode when chmod is ignored" do
    destination = File.join(@dest_dir, "unsafe-mode.txt")
    real_fchmod = FileCopyService.method(:native_fchmod)
    unsafe_fchmod = lambda do |descriptor, mode|
      handle = File.for_fd(descriptor, "rb", autoclose: false)
      if handle.stat.file? && mode == FileCopyService::LIBRARY_FILE_MODE
        handle.chmod(0o444)
      else
        real_fchmod.call(descriptor, mode)
      end
    end

    FileCopyService.stub(:native_fchmod, unsafe_fchmod) do
      assert_raises(FileCopyService::UnsafeFilePermissionsError) do
        FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
      end
    end

    assert_not File.exist?(destination)
    assert_equal "test content", File.binread(@src_file)
  end

  test "cp_noreplace rejects a source modified while its private copy is written" do
    destination = File.join(@dest_dir, "changed-source.txt")
    real_copy = FileCopyService.method(:copy_source_io)
    mutating_copy = lambda do |source, target, heartbeat: nil|
      real_copy.call(source, target, heartbeat: heartbeat)
      File.binwrite(@src_file, "changed source contents")
    end

    FileCopyService.stub(:copy_source_io, mutating_copy) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
      end
    end
    assert_not File.exist?(destination)
    assert_equal "changed source contents", File.binread(@src_file)
  end

  test "cp_noreplace rejects a same-size rewrite that leaves file_manifest_entry unchanged" do
    assert_cp_noreplace_rejects_same_size_rewrite!(@src_file, "other bytes!")
  end

  test "cp_noreplace rejects a source snapshot whose same-size rewrite leaves file_manifest_entry unchanged" do
    destination = File.join(@dest_dir, "snapshotted-rewrite.txt")
    replacement = "other bytes!"
    snapshot = nil
    with_unchanged_source_metadata(@src_file) do
      snapshot = FileCopyService.snapshot_source_file(@src_file)
      rewrite_in_place!(@src_file, replacement)
      assert_equal snapshot.manifest, file_stat_manifest(@src_file)

      assert_raises(Errno::ESTALE) do
        FileCopyService.cp_noreplace(
          @src_file,
          destination,
          root: @dest_dir,
          source_snapshot: snapshot
        )
      end
    end
    assert_not File.exist?(destination)
    assert_equal replacement, File.binread(@src_file)
    assert_equal Digest::SHA256.hexdigest("test content"), snapshot.content_digest
  end

  test "cp_noreplace fails closed when atomic publication is unsupported" do
    destination = File.join(@dest_dir, "compatible.txt")

    without_atomic_file_publication do
      assert_raises(FileCopyService::AtomicPublicationUnsupportedError) do
        FileCopyService.cp_noreplace(
          @src_file,
          destination,
          root: @dest_dir
        )
      end
    end

    assert_not File.exist?(destination)
    assert_equal "test content", File.binread(@src_file)
    assert_empty Dir.children(@dest_dir)
  end

  test "cp_noreplace verifies the bytes written by the kernel copy" do
    destination = File.join(@dest_dir, "corrupted-kernel-copy.txt")
    real_copy = IO.method(:copy_stream)
    corrupting_copy = lambda do |source, target, *arguments|
      result = real_copy.call(source, target, *arguments)
      target.rewind
      target.write("wrong bytes!")
      target.flush
      result
    end

    IO.stub(:copy_stream, corrupting_copy) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
      end
    end

    assert_not File.exist?(destination)
    assert_equal "test content", File.binread(@src_file)
    assert_empty Dir.children(@dest_dir)
  end

  test "cp_noreplace rejects a transient source rewrite even when the original bytes return" do
    destination = File.join(@dest_dir, "transient-rewrite.txt")
    real_copy = IO.method(:copy_stream)
    changed_copy = lambda do |source, target, *arguments|
      rewrite_in_place!(@src_file, "other bytes!")
      result = real_copy.call(source, target, *arguments)
      rewrite_in_place!(@src_file, "test content")
      result
    end

    with_unchanged_source_metadata(@src_file) do
      IO.stub(:copy_stream, changed_copy) do
        assert_raises(Errno::ESTALE) do
          FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
        end
      end
    end

    assert_not File.exist?(destination)
    assert_equal "test content", File.binread(@src_file)
    assert_empty Dir.children(@dest_dir)
  end

  test "cp_noreplace resets a partial kernel copy before the NFS buffered fallback" do
    destination = File.join(@dest_dir, "nfs-kernel-copy.txt")
    failed_copy = lambda do |source, target, *|
      target.write("partial kernel output beyond EOF")
      source.read(4)
      raise Errno::EACCES, "copy_file_range"
    end

    IO.stub(:copy_stream, failed_copy) do
      FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    end

    assert_equal "test content", File.binread(destination)
    assert_equal "test content", File.binread(@src_file)
    assert_equal [ "nfs-kernel-copy.txt" ], Dir.children(@dest_dir)
  end

  test "cp_noreplace forwards its heartbeat through source and private destination verification" do
    destination = File.join(@dest_dir, "heartbeat-copy.txt")
    File.binwrite(@src_file, "a" * (FileCopyService::BUFFER_SIZE * 2 + 1))
    heartbeats = 0
    heartbeat = -> { heartbeats += 1 }
    real_identity = FileCopyService.method(:io_content_identity)
    real_comparison = FileCopyService.method(:compare_io)
    verifications = 0
    comparisons = 0
    checking_identity = lambda do |io, **options|
      assert_same heartbeat, options.fetch(:heartbeat)
      verifications += 1
      real_identity.call(io, **options)
    end
    checking_comparison = lambda do |left, right, **options|
      assert_same heartbeat, options.fetch(:heartbeat)
      comparisons += 1
      real_comparison.call(left, right, **options)
    end

    FileCopyService.stub(:io_content_identity, checking_identity) do
      FileCopyService.stub(:compare_io, checking_comparison) do
        FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir, heartbeat: heartbeat)
      end
    end

    assert_operator verifications, :>, 0
    assert_operator comparisons, :>, 0
    assert_operator heartbeats, :>, 6
    assert_equal File.binread(@src_file), File.binread(destination)
  end

  test "mv_directory_noreplace renews its heartbeat while revalidating file contents" do
    source_directory = File.join(@tmp_dir, "heartbeat-source")
    source = File.join(source_directory, "chapter.mp3")
    destination = File.join(@dest_dir, "heartbeat-directory")
    FileUtils.mkdir_p(source_directory)
    File.binwrite(source, "a" * (FileCopyService::BUFFER_SIZE + 1))
    snapshot = FileCopyService.snapshot_source_root(source_directory)
    heartbeats = 0
    heartbeat = -> { heartbeats += 1 }
    real_identity = FileCopyService.method(:io_content_identity)
    verifications = 0
    checking_identity = lambda do |io, **options|
      assert_same heartbeat, options.fetch(:heartbeat)
      verifications += 1
      real_identity.call(io, **options)
    end

    FileCopyService.stub(:io_content_identity, checking_identity) do
      FileCopyService.mv_directory_noreplace(
        source_directory, destination,
        root: @dest_dir, source_root: snapshot, heartbeat: heartbeat
      )
    end

    assert_operator verifications, :>, 0
    assert_operator heartbeats, :>, 1
    assert_not File.exist?(source_directory)
    assert_equal "a" * (FileCopyService::BUFFER_SIZE + 1), File.binread(File.join(destination, "chapter.mp3"))
  end

  test "failed atomic publication never overwrites an occupied destination" do
    destination = File.join(@dest_dir, "occupied.txt")
    raced = false

    unsupported_link = lambda do |*|
      unless raced
        raced = true
        File.binwrite(destination, "concurrent library bytes")
      end
      raise Errno::EOPNOTSUPP
    end

    FileCopyService.stub(:native_linkat, unsupported_link) do
      FileCopyService.stub(:native_rename_noreplace, false) do
        assert_raises(FileCopyService::AtomicPublicationUnsupportedError) do
          FileCopyService.cp_noreplace(
            @src_file,
            destination,
            root: @dest_dir
          )
        end
      end
    end

    assert_equal "concurrent library bytes", File.binread(destination)
    assert_equal "test content", File.binread(@src_file)
    assert_equal [ "occupied.txt" ], Dir.children(@dest_dir)
  end

  test "failed atomic publication never starts a direct destination copy" do
    destination = File.join(@dest_dir, "partial.txt")
    real_copy = FileCopyService.method(:copy_source_io)
    copy_calls = 0
    interrupted_copy = lambda do |source, target, heartbeat: nil|
      copy_calls += 1
      if copy_calls == 2
        target.write("partial")
        target.flush
        raise IOError, "interrupted compatibility copy"
      end

      real_copy.call(source, target, heartbeat: heartbeat)
    end

    FileCopyService.stub(:copy_source_io, interrupted_copy) do
      without_atomic_file_publication do
        assert_raises(FileCopyService::AtomicPublicationUnsupportedError) do
          FileCopyService.cp_noreplace(
            @src_file,
            destination,
            root: @dest_dir
          )
        end
      end
    end

    assert_equal 1, copy_calls
    assert_not File.exist?(destination)
    assert_equal "test content", File.binread(@src_file)
    assert_empty Dir.children(@dest_dir)
  end

  test "mv_noreplace retains its source when atomic publication is unsupported" do
    destination = File.join(@dest_dir, "moved-compatible.txt")

    without_atomic_file_publication do
      assert_raises(FileCopyService::AtomicPublicationUnsupportedError) do
        FileCopyService.mv_noreplace(
          @src_file,
          destination,
          root: @dest_dir
        )
      end
    end

    assert_equal "test content", File.binread(@src_file)
    assert_not File.exist?(destination)
    assert_empty Dir.children(@dest_dir)
  end

  test "mv_noreplace retains its source when file fsync is unsupported" do
    destination = File.join(@dest_dir, "unsynced-file.txt")

    FileCopyService.stub(:flush_and_sync, false) do
      assert_raises(FileCopyService::DurabilityUnsupportedError) do
        FileCopyService.mv_noreplace(@src_file, destination, root: @dest_dir)
      end
    end

    assert File.exist?(@src_file)
    assert_not File.exist?(destination)
  end

  test "mv_noreplace retains its source when parent fsync is unsupported" do
    destination = File.join(@dest_dir, "unsynced-parent.txt")

    FileCopyService.stub(:sync_io, false) do
      assert_raises(FileCopyService::DurabilityUnsupportedError) do
        FileCopyService.mv_noreplace(@src_file, destination, root: @dest_dir)
      end
    end

    assert_equal "test content", File.binread(@src_file)
    assert_equal "test content", File.binread(destination)
  end

  test "mv_noreplace honors a supplied source root snapshot" do
    source_root_path = File.join(@tmp_dir, "authorized-source")
    FileUtils.mkdir_p(source_root_path)
    source = File.join(source_root_path, "book.epub")
    File.binwrite(source, "authorized bytes")
    source_root = FileCopyService.snapshot_source_root(source_root_path)
    displaced = File.join(@tmp_dir, "displaced-source")
    File.rename(source_root_path, displaced)
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(source, "replacement bytes")
    destination = File.join(@dest_dir, "book.epub")

    assert_raises(Errno::ESTALE) do
      FileCopyService.mv_noreplace(
        source,
        destination,
        root: @dest_dir,
        source_root: source_root
      )
    end

    assert_equal "replacement bytes", File.binread(source)
    assert_not File.exist?(destination)
  end

  test "hardlink_noreplace publishes the source inode without removing or chmodding it" do
    destination = File.join(@dest_dir, "hardlinked.txt")
    File.chmod(0o754, @src_file)

    FileCopyService.hardlink_noreplace(
      @src_file,
      destination,
      root: @dest_dir,
      source_root: nil
    )

    source_stat = File.stat(@src_file)
    destination_stat = File.stat(destination)
    assert_equal [ source_stat.dev, source_stat.ino ], [ destination_stat.dev, destination_stat.ino ]
    assert_equal 2, source_stat.nlink
    assert_equal 0o754, source_stat.mode & 0o7777
    assert_equal 0o754, destination_stat.mode & 0o7777
    assert_equal "test content", File.binread(@src_file)
    assert_empty Dir.children(@dest_dir) - [ "hardlinked.txt" ]
  end

  test "copy and hardlink publication allow root-squashed cleanup ownership" do
    copied = File.join(@dest_dir, "copied.txt")
    hardlinked = File.join(@dest_dir, "hardlinked.txt")

    with_root_squashed_creation(@dest_dir) do
      FileCopyService.cp_noreplace(@src_file, copied, root: @dest_dir)
      FileCopyService.hardlink_noreplace(
        @src_file,
        hardlinked,
        root: @dest_dir,
        source_root: nil
      )
    end

    assert_equal "test content", File.binread(copied)
    assert_equal [ File.stat(@src_file).dev, File.stat(@src_file).ino ],
      [ File.stat(hardlinked).dev, File.stat(hardlinked).ino ]
    assert_equal [ "copied.txt", "hardlinked.txt" ], Dir.children(@dest_dir).sort
  end

  test "first publication accepts a cleanup quarantine owned like other new directories" do
    destination = File.join(@dest_dir, "copied.txt")
    hardlinked = File.join(@dest_dir, "hardlinked.txt")
    # Share and download-client trees often stamp new directories with the
    # parent owner instead of Process.euid. The first import publishes the
    # file, then removes its private lock through one of these directories.
    share_owner = Process.uid + 25

    with_inherited_directory_owner(share_owner) do
      FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
      FileCopyService.hardlink_noreplace(
        @src_file,
        hardlinked,
        root: @dest_dir,
        source_root: nil
      )
      assert_equal [ File.stat(@src_file).dev, File.stat(@src_file).ino ],
        [ File.stat(hardlinked).dev, File.stat(hardlinked).ino ]
      assert FileCopyService.remove_source_file(FileCopyService.snapshot_source_file(@src_file))
    end

    assert_equal "test content", File.binread(destination)
    assert_equal "test content", File.binread(hardlinked)
    assert_not File.exist?(@src_file)
    assert_equal [ "copied.txt", "hardlinked.txt" ], Dir.children(@dest_dir).sort
  end

  test "cleanup quarantine still rejects a directory owned differently from new directories" do
    destination = File.join(@dest_dir, "copied.txt")
    foreign_uid = Process.uid + 70
    quarantine_inodes = []
    real_mkdir = FileCopyService.method(:native_mkdirat)

    with_directory_uids_for_inodes(quarantine_inodes, foreign_uid) do
      FileCopyService.stub(:native_mkdirat, lambda { |directory_fd, basename, mode|
        result = real_mkdir.call(directory_fd, basename, mode)
        if basename.start_with?(".shelfarr-copy-quarantine-", ".shelfarr-source-quarantine-")
          quarantine_inodes << File.stat(File.join(@dest_dir, basename)).ino
        end
        result
      }) do
        error = assert_raises(FileCopyService::UnsafePathError) do
          FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
        end

        assert_equal "cleanup quarantine is owned by another user", error.message
      end
    end

    assert_equal "test content", File.binread(@src_file)
    assert_not File.symlink?(destination)
    leftovers = Dir.children(@dest_dir)
    assert_empty leftovers.grep(/\A\.shelfarr-(?:copy|source)-quarantine-/)
    assert_empty leftovers.grep(/\A\.shelfarr-owner-probe-/)
  end

  test "hardlink_noreplace never overwrites an occupied destination" do
    destination = File.join(@dest_dir, "hardlinked.txt")
    File.binwrite(destination, "existing library bytes")

    error = assert_raises(Errno::EEXIST) do
      FileCopyService.hardlink_noreplace(
        @src_file,
        destination,
        root: @dest_dir,
        source_root: nil
      )
    end

    assert_instance_of Errno::EEXIST, error
    assert_equal "existing library bytes", File.binread(destination)
    assert_equal "test content", File.binread(@src_file)
    assert_equal 1, File.stat(@src_file).nlink
    assert_equal [ "hardlinked.txt" ], Dir.children(@dest_dir)
  end

  test "reference_noreplace creates a library symlink without copying bytes" do
    destination = File.join(@dest_dir, "referenced.txt")

    FileCopyService.reference_noreplace(
      @src_file,
      destination,
      root: @dest_dir,
      source_root: nil
    )

    assert File.symlink?(destination)
    assert_equal Pathname(@src_file).expand_path.to_s, File.readlink(destination)
    assert_equal "test content", File.binread(destination)
    assert_equal 1, File.stat(@src_file).nlink
    assert_equal [ "referenced.txt" ], Dir.children(@dest_dir)
  end

  test "reference_noreplace resolves an absolute source symlink to its final regular file" do
    staging = File.join(@tmp_dir, "staged-reference.txt")
    target = File.join(@tmp_dir, "content", "final-reference.txt")
    destination = File.join(@dest_dir, "absolute-reference.txt")
    FileUtils.mkdir_p(File.dirname(target))
    File.binwrite(target, "remote content")
    File.symlink(target, staging)
    snapshot = FileCopyService.snapshot_reference_source(staging, authorized_roots: [ @tmp_dir ])

    FileCopyService.reference_noreplace(
      staging,
      destination,
      root: @dest_dir,
      source_root: nil,
      source_snapshot: snapshot
    )

    assert File.symlink?(destination)
    assert_equal Pathname(target).realpath.to_s, File.readlink(destination)
    refute_equal Pathname(staging).expand_path.to_s, File.readlink(destination)
    assert FileCopyService.reference_target_matches?(
      staging,
      destination,
      root: @dest_dir,
      source_snapshot: snapshot
    )
    File.unlink(staging)
    assert_equal "remote content", File.binread(destination)
  end

  test "reference_noreplace resolves a relative source symlink against its pinned parent" do
    staging_directory = File.join(@tmp_dir, "staging")
    target = File.join(@tmp_dir, "content", "relative-reference.txt")
    staging = File.join(staging_directory, "relative-reference.txt")
    destination = File.join(@dest_dir, "relative-reference.txt")
    FileUtils.mkdir_p([ staging_directory, File.dirname(target) ])
    File.binwrite(target, "relative remote content")
    File.symlink(File.join("..", "content", "relative-reference.txt"), staging)

    FileCopyService.reference_noreplace(
      staging,
      destination,
      root: @dest_dir,
      source_root: nil,
      authorized_roots: [ @tmp_dir ]
    )

    assert_equal Pathname(target).realpath.to_s, File.readlink(destination)
    File.unlink(staging)
    assert_equal "relative remote content", File.binread(destination)
  end

  test "reference_noreplace rejects an immediate symlink target outside authorized roots" do
    authorized = File.join(@tmp_dir, "authorized")
    outside = File.join(@tmp_dir, "outside")
    staging = File.join(authorized, "escaped-reference.txt")
    target = File.join(outside, "private.txt")
    destination = File.join(@dest_dir, "escaped-reference.txt")
    FileUtils.mkdir_p([ authorized, outside ])
    File.binwrite(target, "private content")
    File.symlink(target, staging)

    assert_raises(FileCopyService::UnsafePathError) do
      FileCopyService.reference_noreplace(
        staging,
        destination,
        root: @dest_dir,
        source_root: nil,
        authorized_roots: [ authorized ]
      )
    end

    assert_not File.exist?(destination)
    assert_equal "private content", File.binread(target)
  end

  test "reference_noreplace rejects second-level links and non-regular final targets" do
    authorized = File.join(@tmp_dir, "authorized-reference-targets")
    FileUtils.mkdir_p(authorized)
    regular = File.join(authorized, "regular.txt")
    second_link = File.join(authorized, "second-link.txt")
    directory = File.join(authorized, "directory")
    fifo = File.join(authorized, "target.pipe")
    File.binwrite(regular, "regular content")
    File.symlink(regular, second_link)
    FileUtils.mkdir_p(directory)
    File.mkfifo(fifo)

    {
      "second-level" => second_link,
      "dangling" => File.join(authorized, "missing.txt"),
      "directory" => directory,
      "fifo" => fifo
    }.each do |name, target|
      staging = File.join(authorized, "#{name}-staging")
      destination = File.join(@dest_dir, "#{name}.txt")
      File.symlink(target, staging)

      assert_raises(SystemCallError, FileCopyService::UnsafePathError) do
        FileCopyService.reference_noreplace(
          staging,
          destination,
          root: @dest_dir,
          source_root: nil,
          authorized_roots: [ authorized ]
        )
      end
      assert_not File.exist?(destination)
    end
  end

  test "reference_noreplace rejects replacement of a snapshotted staging symlink" do
    staging = File.join(@tmp_dir, "raced-reference.txt")
    original = File.join(@tmp_dir, "original-reference.txt")
    replacement = File.join(@tmp_dir, "replacement-reference.txt")
    destination = File.join(@dest_dir, "raced-reference.txt")
    File.binwrite(original, "original content")
    File.binwrite(replacement, "replacement content")
    File.symlink(original, staging)
    snapshot = FileCopyService.snapshot_reference_source(staging, authorized_roots: [ @tmp_dir ])
    real_symlinkat = FileCopyService.method(:native_symlinkat)
    replacing_publication = lambda do |target, directory_fd, basename|
      File.unlink(staging)
      File.symlink(replacement, staging)
      real_symlinkat.call(target, directory_fd, basename)
    end

    FileCopyService.stub(:native_symlinkat, replacing_publication) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.reference_noreplace(
          staging,
          destination,
          root: @dest_dir,
          source_root: nil,
          source_snapshot: snapshot
        )
      end
    end

    assert_equal Pathname(original).realpath.to_s, File.readlink(destination)
    assert_equal "original content", File.binread(destination)
  end

  test "reference_noreplace rejects a target parent swapped before target snapshot" do
    authorized = File.join(@tmp_dir, "authorized-parent")
    original_parent = File.join(authorized, "content")
    displaced_parent = File.join(authorized, "content-original")
    outside = File.join(@tmp_dir, "outside-parent")
    staging = File.join(authorized, "staged-reference.txt")
    destination = File.join(@dest_dir, "parent-raced-reference.txt")
    FileUtils.mkdir_p([ original_parent, outside ])
    File.binwrite(File.join(original_parent, "book.txt"), "authorized content")
    File.binwrite(File.join(outside, "book.txt"), "outside content")
    File.symlink(File.join(original_parent, "book.txt"), staging)
    original_snapshot = FileCopyService.method(:snapshot_reference_target)
    swapped = false
    swap_parent = lambda do |target|
      unless swapped
        File.rename(original_parent, displaced_parent)
        File.symlink(outside, original_parent)
        swapped = true
      end
      original_snapshot.call(target)
    end

    FileCopyService.stub(:snapshot_reference_target, swap_parent) do
      assert_raises(FileCopyService::UnsafePathError) do
        snapshot = FileCopyService.snapshot_reference_source(
          staging,
          authorized_roots: [ authorized ]
        )
        FileCopyService.reference_noreplace(
          staging,
          destination,
          root: @dest_dir,
          source_root: nil,
          source_snapshot: snapshot
        )
      end
    end

    assert swapped
    assert_not File.exist?(destination)
    assert_equal "outside content", File.binread(File.join(outside, "book.txt"))
  end

  test "reference_noreplace rejects an authorized root replaced during publication" do
    authorized = File.join(@tmp_dir, "authorized-root")
    displaced = File.join(@tmp_dir, "authorized-root-original")
    content = File.join(authorized, "content")
    staging = File.join(@tmp_dir, "root-raced-reference.txt")
    target = File.join(content, "book.txt")
    destination = File.join(@dest_dir, "root-raced-reference.txt")
    FileUtils.mkdir_p(content)
    File.binwrite(target, "authorized content")
    File.symlink(target, staging)
    snapshot = FileCopyService.snapshot_reference_source(staging, authorized_roots: [ authorized ])
    real_symlinkat = FileCopyService.method(:native_symlinkat)
    swapped = false
    swap_root = lambda do |link_target, directory_fd, basename|
      File.rename(authorized, displaced)
      FileUtils.mkdir_p(authorized)
      File.rename(File.join(displaced, "content"), content)
      swapped = true
      real_symlinkat.call(link_target, directory_fd, basename)
    end

    FileCopyService.stub(:native_symlinkat, swap_root) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.reference_noreplace(
          staging,
          destination,
          root: @dest_dir,
          source_root: nil,
          source_snapshot: snapshot
        )
      end
    end

    assert swapped
    assert_equal "authorized content", File.binread(destination)
  end

  test "reference_noreplace revalidates a regular source root during publication and retry" do
    authorized = File.join(@tmp_dir, "regular-authorized-root")
    content = File.join(authorized, "content")
    displaced = File.join(@tmp_dir, "regular-authorized-root-original")
    source = File.join(content, "book.txt")
    destination = File.join(@dest_dir, "regular-root-raced-reference.txt")
    FileUtils.mkdir_p(content)
    File.binwrite(source, "authorized regular content")
    source_snapshot = FileCopyService.snapshot_source_file(source)
    root_snapshot = FileCopyService.snapshot_reference_root(authorized)
    real_symlinkat = FileCopyService.method(:native_symlinkat)
    swapped = false
    swap_root = lambda do |link_target, directory_fd, basename|
      File.rename(authorized, displaced)
      FileUtils.mkdir_p(authorized)
      File.rename(File.join(displaced, "content"), content)
      swapped = true
      real_symlinkat.call(link_target, directory_fd, basename)
    end

    FileCopyService.stub(:native_symlinkat, swap_root) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.reference_noreplace(
          source,
          destination,
          root: @dest_dir,
          source_root: nil,
          source_snapshot: source_snapshot,
          authorized_root_snapshot: root_snapshot
        )
      end
    end

    assert swapped
    assert_equal "authorized regular content", File.binread(destination)
    assert_raises(Errno::ESTALE) do
      FileCopyService.reference_target_matches?(
        source,
        destination,
        root: @dest_dir,
        source_snapshot: source_snapshot,
        authorized_root_snapshot: root_snapshot
      )
    end
  end

  test "reference source root snapshots and publishes immediate symlink leaves" do
    source_root = File.join(@tmp_dir, "decypharr-release")
    nested = File.join(source_root, "disc")
    target = File.join(@tmp_dir, "debrid-content", "chapter.m4b")
    source = File.join(nested, "chapter.m4b")
    destination = File.join(@dest_dir, "chapter.m4b")
    FileUtils.mkdir_p([ nested, File.dirname(target) ])
    File.binwrite(target, "mounted chapter")
    File.symlink(File.join("..", "..", "debrid-content", "chapter.m4b"), source)

    root_snapshot = FileCopyService.snapshot_reference_source_root(
      source_root,
      authorized_roots: [ @tmp_dir ]
    )
    source_snapshot = root_snapshot.reference_snapshots.fetch("disc/chapter.m4b")
    FileCopyService.reference_noreplace(
      source,
      destination,
      root: @dest_dir,
      source_root: nil,
      source_snapshot: source_snapshot
    )

    assert_equal :reference, root_snapshot.entries.fetch("disc/chapter.m4b")[2]
    assert_equal Pathname(target).realpath.to_s, File.readlink(destination)
    assert_equal "mounted chapter", File.binread(destination)
  end

  test "reference source root rejects a changed snapshotted leaf" do
    source_root = File.join(@tmp_dir, "raced-reference-release")
    original = File.join(@tmp_dir, "original-leaf.m4b")
    replacement = File.join(@tmp_dir, "replacement-leaf.m4b")
    source = File.join(source_root, "book.m4b")
    destination = File.join(@dest_dir, "book.m4b")
    FileUtils.mkdir_p(source_root)
    File.binwrite(original, "original")
    File.binwrite(replacement, "replacement")
    File.symlink(original, source)
    root_snapshot = FileCopyService.snapshot_reference_source_root(
      source_root,
      authorized_roots: [ @tmp_dir ]
    )
    File.unlink(source)
    File.symlink(replacement, source)

    assert_raises(Errno::ESTALE) do
      FileCopyService.reference_noreplace(
        source,
        destination,
        root: @dest_dir,
        source_root: nil,
        source_snapshot: root_snapshot.reference_snapshots.fetch("book.m4b")
      )
    end
    assert_not File.exist?(destination)
  end

  test "copy move and hardlink modes continue to reject an immediate source symlink" do
    staging = File.join(@tmp_dir, "mode-staging.txt")
    target = File.join(@tmp_dir, "mode-target.txt")
    File.binwrite(target, "mode content")
    File.symlink(target, staging)

    {
      "copy" => ->(destination) { FileCopyService.cp_noreplace(staging, destination, root: @dest_dir) },
      "move" => ->(destination) { FileCopyService.mv_noreplace(staging, destination, root: @dest_dir) },
      "hardlink" => lambda do |destination|
        FileCopyService.hardlink_noreplace(
          staging,
          destination,
          root: @dest_dir,
          source_root: nil
        )
      end
    }.each do |mode, operation|
      destination = File.join(@dest_dir, "#{mode}-symlink.txt")
      assert_raises(FileCopyService::UnsafePathError) { operation.call(destination) }
      assert_not File.exist?(destination)
    end

    assert File.symlink?(staging)
    assert_equal "mode content", File.binread(target)
  end

  test "reference_target_matches compares the exact normalized symlink target" do
    destination = File.join(@dest_dir, "referenced.txt")
    source_alias = File.join(@tmp_dir, "missing", "..", "source.txt")
    File.symlink(Pathname(source_alias).expand_path.to_s, destination)

    assert FileCopyService.reference_target_matches?(
      source_alias, destination, root: @dest_dir, source_snapshot: @source_snapshot
    )

    [ File.join(@tmp_dir, "other.txt"), "../source.txt" ].each do |target|
      File.unlink(destination)
      File.symlink(target, destination)
      assert_not RemoteResult.succeeded?(FileCopyService.reference_target_matches?(
        @src_file, destination, root: @dest_dir, source_snapshot: @source_snapshot
      ))
    end

    File.unlink(destination)
    File.binwrite(destination, "not a symlink")
    assert_not RemoteResult.succeeded?(FileCopyService.reference_target_matches?(
      @src_file, destination, root: @dest_dir, source_snapshot: @source_snapshot
    ))
    assert_raises(ArgumentError) do
      FileCopyService.reference_target_matches?(@src_file, destination, root: @dest_dir)
    end
  end

  test "reference_target_matches rejects source replacement and ancestry changes" do
    destination = File.join(@dest_dir, "snapshot-reference.txt")
    File.symlink(@src_file, destination)
    real_readlink = FileCopyService.method(:native_readlinkat)
    replacing_readlink = lambda do |*arguments|
      target = real_readlink.call(*arguments)
      File.rename(@src_file, File.join(@tmp_dir, "original-source.txt"))
      File.binwrite(@src_file, "replacement")
      target
    end
    FileCopyService.stub(:native_readlinkat, replacing_readlink) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.reference_target_matches?(
          @src_file, destination, root: @dest_dir, source_snapshot: @source_snapshot
        )
      end
    end

    source_root_path = File.join(@tmp_dir, "authorized-source")
    source = File.join(source_root_path, "book.mp3")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(source, "authorized")
    source_root = FileCopyService.snapshot_source_root(source_root_path)
    rooted_destination = File.join(@dest_dir, "root-reference.txt")
    File.symlink(source, rooted_destination)
    File.rename(source_root_path, File.join(@tmp_dir, "displaced-source"))
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(source, "replacement")
    assert_raises(Errno::ESTALE) do
      FileCopyService.reference_target_matches?(
        source, rooted_destination, root: @dest_dir, source_root: source_root
      )
    end
  end

  test "reference_target_matches fails closed for destination and filesystem races" do
    outside = File.join(@tmp_dir, "outside-reference.txt")
    File.symlink(@src_file, outside)
    assert_raises(FileCopyService::UnsafePathError) do
      FileCopyService.reference_target_matches?(
        @src_file, outside, root: @dest_dir, source_snapshot: @source_snapshot
      )
    end
    assert_raises(Errno::ENOENT) do
      FileCopyService.reference_target_matches?(
        @src_file, File.join(@dest_dir, "missing"), root: @dest_dir, source_snapshot: @source_snapshot
      )
    end

    nested = File.join(@dest_dir, "nested")
    displaced = File.join(@dest_dir, "displaced")
    destination = File.join(nested, "referenced.txt")
    FileUtils.mkdir_p(nested)
    File.symlink(@src_file, destination)
    real_readlink = FileCopyService.method(:native_readlinkat)
    replacing_readlink = lambda do |*arguments|
      target = real_readlink.call(*arguments)
      File.rename(nested, displaced)
      FileUtils.mkdir_p(nested)
      target
    end
    FileCopyService.stub(:native_readlinkat, replacing_readlink) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.reference_target_matches?(
          @src_file, destination, root: @dest_dir, source_snapshot: @source_snapshot
        )
      end
    end
    FileCopyService.stub(:native_readlinkat, ->(*) { raise Errno::ESTALE }) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.reference_target_matches?(
          @src_file, File.join(displaced, "referenced.txt"),
          root: @dest_dir, source_snapshot: @source_snapshot
        )
      end
    end
  end

  test "reference_noreplace never overwrites an occupied destination" do
    destination = File.join(@dest_dir, "referenced.txt")
    File.binwrite(destination, "existing library bytes")

    assert_raises(Errno::EEXIST) do
      FileCopyService.reference_noreplace(
        @src_file,
        destination,
        root: @dest_dir,
        source_root: nil
      )
    end

    assert_not File.symlink?(destination)
    assert_equal "existing library bytes", File.binread(destination)
  end

  test "reference_noreplace refuses destinations outside the library root" do
    outside_dest = File.join(@tmp_dir, "outside-dest.txt")

    assert_raises(FileCopyService::UnsafePathError) do
      FileCopyService.reference_noreplace(
        @src_file,
        outside_dest,
        root: @dest_dir,
        source_root: nil
      )
    end

    assert_not File.exist?(outside_dest)
  end

  test "cp_noreplace fails closed when rename is unavailable and linkat returns EINVAL" do
    # CIFS/SMB often returns EINVAL for unsupported hardlinks instead of
    # EOPNOTSUPP. It must still fail without exposing a partial destination.
    destination = File.join(@dest_dir, "cifs-einval.txt")

    FileCopyService.stub(:native_rename_noreplace, false) do
      FileCopyService.stub(:native_linkat, ->(*) { raise Errno::EINVAL }) do
        assert_raises(FileCopyService::AtomicPublicationUnsupportedError) do
          FileCopyService.cp_noreplace(
            @src_file,
            destination,
            root: @dest_dir
          )
        end
      end
    end

    assert_not File.exist?(destination)
    assert_equal "test content", File.binread(@src_file)
    assert_empty Dir.children(@dest_dir)
  end

  test "cp_noreplace publishes a missing file when renameat2 returns EINVAL" do
    destination_dir = File.join(@dest_dir, "Author", "Title")
    destination = File.join(destination_dir, "Author - Title.epub")
    FileCopyService.ensure_directory(destination_dir, root: @dest_dir)
    assert_not File.exist?(destination)

    FileCopyService.stub(:native_rename_noreplace, ->(*) { raise Errno::EINVAL, "renameat2" }) do
      FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    end

    assert_equal "test content", File.binread(destination)
    assert_equal 0o640, File.stat(destination).mode & 0o777
  end

  test "cp_noreplace leaves an occupied file untouched when renameat2 returns EINVAL" do
    destination = File.join(@dest_dir, "occupied.epub")
    File.binwrite(destination, "existing library bytes")

    FileCopyService.stub(:native_rename_noreplace, ->(*) { raise Errno::EINVAL, "renameat2" }) do
      assert_raises(Errno::EEXIST) do
        FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
      end
    end

    assert_equal "existing library bytes", File.binread(destination)
    assert_equal "test content", File.binread(@src_file)
  end

  test "cp_noreplace fails closed when an unreliable filesystem cannot rename" do
    destination = File.join(@dest_dir, "cifs-false-success.txt")

    error = FileCopyService.stub(:hardlink_identity_unreliable?, true) do
      FileCopyService.stub(:native_rename_noreplace, false) do
        FileCopyService.stub(:native_linkat, ->(*) { flunk "An unreliable mount must not publish by link" }) do
          assert_raises(FileCopyService::AtomicPublicationUnsupportedError) do
            FileCopyService.cp_noreplace(
              @src_file,
              destination,
              root: @dest_dir
            )
          end
        end
      end
    end

    assert_match(/cannot atomically publish/, error.message)
    assert_not File.exist?(destination)
    assert_equal "test content", File.binread(@src_file)
    assert_empty Dir.children(@dest_dir)
  end

  test "detects only 9p mounts explicitly backed by DrvFS" do
    skip "Linux mountinfo is required" unless RUBY_PLATFORM.include?("linux")

    stat = File.stat(@dest_dir)
    device = "#{stat.dev_major}:#{stat.dev_minor}"
    mountpoint = @tmp_dir.gsub(" ", "\\040")
    drvfs_mountinfo =
      "2286 2276 #{device} / #{mountpoint} rw,noatime - 9p D:\\\\134 " \
      "rw,aname=drvfs;path=D:\\\\;uid=1000;gid=1000;metadata,cache=5\n"
    ordinary_9p_mountinfo =
      "2286 2276 #{device} / #{mountpoint} rw,noatime - 9p hostshare rw,trans=virtio\n"
    misleading_mountinfo =
      "2286 2276 #{device} / #{mountpoint} rw,noatime - ext4 /dev/test rw,aname=drvfs\n"

    File.stub(:binread, drvfs_mountinfo.b) do
      assert FileCopyService.send(:drvfs_mount?, @dest_dir)
      assert FileCopyService.send(:hardlink_identity_unreliable?, @dest_dir)
    end
    [ ordinary_9p_mountinfo, misleading_mountinfo ].each do |mountinfo|
      File.stub(:binread, mountinfo.b) do
        assert_not FileCopyService.send(:drvfs_mount?, @dest_dir)
      end
    end
  end

  test "Btrfs mounts are recognized when stat device differs from mountinfo device" do
    skip "Linux mountinfo is required" unless RUBY_PLATFORM.include?("linux")

    stat = File.stat(@dest_dir)
    mountinfo_device = "#{stat.dev_major}:#{stat.dev_minor}"
    descriptor_device_major = 0
    descriptor_device_minor = stat.dev_minor + 2
    mountpoint = @tmp_dir.gsub(" ", "\\040")
    mount_id = 1452
    btrfs_mountinfo =
      "#{mount_id} 2192 #{mountinfo_device} /Audiobooks #{mountpoint} rw,relatime - btrfs " \
      "/dev/mapper/ug_A9FF7B_1786012497_pool2-volume1 rw,ugacl,space_cache=v2,subvolid=5,subvol=/\n"

    descriptor_wrapper = Class.new do
      attr_reader :fileno, :path

      def initialize(dir, custom_stat_result)
        @dir = dir
        @fileno = dir.fileno
        @path = dir.path
        @custom_stat_result = custom_stat_result
      end

      def stat
        @custom_stat_result
      end

      def respond_to?(method, include_private = false)
        method.in?([ :fileno, :stat ]) || super
      end
    end

    Dir.open(@dest_dir) do |directory|
      real_stat = File.stat(@dest_dir)
      custom_stat_result = Class.new do
        def initialize(stat, major, minor)
          @stat = stat
          @major = major
          @minor = minor
        end

        def dev_major
          @major
        end

        def dev_minor
          @minor
        end

        def method_missing(name, *args, &block)
          @stat.send(name, *args, &block)
        end

        def respond_to_missing?(name, include_private = false)
          @stat.respond_to?(name, include_private) || super
        end
      end.new(real_stat, descriptor_device_major, descriptor_device_minor)

      wrapped_directory = descriptor_wrapper.new(directory, custom_stat_result)
      fdinfo_content = "pos:\t0\nflags:\t018000\nmnt_id:\t#{mount_id}\n"

      real_binread = File.method(:binread)
      custom_binread = lambda do |path, *args|
        case path.to_s
        when "/proc/self/mountinfo"
          btrfs_mountinfo.b
        when "/proc/self/fdinfo/#{directory.fileno}"
          fdinfo_content.b
        else
          real_binread.call(path, *args)
        end
      end

      File.stub(:binread, custom_binread) do
        assert_not FileCopyService.send(:hardlink_identity_unreliable?, wrapped_directory)
      end
    end
  end

  test "DrvFS cleanup never quarantines an entry whose rename can change identity" do
    target = File.join(@dest_dir, "drvfs-cleanup-target")
    File.binwrite(target, "retain me")
    identity = [ File.stat(target).dev, File.stat(target).ino ]

    result = FileCopyService.stub(:drvfs_mount?, true) do
      FileCopyService.stub(:native_renameat, ->(*) { flunk "DrvFS cleanup must not move an identity-ambiguous entry" }) do
        FileCopyService.send(:with_pinned_destination_parent, target, root: @dest_dir) do |parent, basename, _|
          FileCopyService.send(:remove_pinned_child_if_identity, parent, basename, identity)
        end
      end
    end

    assert_equal :retained, result
    assert_equal "retain me", File.binread(target)
    assert_empty Dir.glob(File.join(@dest_dir, ".shelfarr-copy-quarantine-*"))
  end

  test "publication preserves its primary atomic error when quarantine identity changes" do
    destination = File.join(@dest_dir, "primary-error.txt")
    real_rename = FileCopyService.method(:native_renameat)
    real_identity = FileCopyService.method(:file_identity)
    quarantined = false
    moving_to_quarantine = lambda do |source_fd, source_name, destination_fd, destination_name|
      result = real_rename.call(source_fd, source_name, destination_fd, destination_name)
      quarantined = true if destination_name == FileCopyService::COPY_QUARANTINE_ENTRY
      result
    end
    changed_after_rename = lambda do |stat|
      identity = real_identity.call(stat)
      quarantined && stat.file? ? [ identity.first, identity.last + 1 ] : identity
    end
    primary = FileCopyService::AtomicPublicationUnsupportedError.new("atomic publication unavailable")

    error = FileCopyService.stub(:drvfs_mount?, false) do
      FileCopyService.stub(:publish_private_child_atomically_noreplace!, ->(*) { raise primary }) do
        FileCopyService.stub(:native_renameat, moving_to_quarantine) do
          FileCopyService.stub(:native_rename_noreplace, false) do
            FileCopyService.stub(:file_identity, changed_after_rename) do
              assert_raises(FileCopyService::AtomicPublicationUnsupportedError) do
                FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
              end
            end
          end
        end
      end
    end

    assert_same primary, error
    assert quarantined
    quarantine = Dir.glob(File.join(@dest_dir, ".shelfarr-copy-quarantine-*")).sole
    assert_equal "test content",
      File.binread(File.join(quarantine, FileCopyService::COPY_QUARANTINE_ENTRY))
    assert_not File.exist?(destination)
  end

  test "DrvFS publication uses an exclusive verified direct copy" do
    destination = File.join(@dest_dir, "drvfs-compatible.txt")

    FileCopyService.stub(:drvfs_mount?, true) do
      FileCopyService.stub(:native_rename_noreplace, ->(*) { flunk "DrvFS publication must not rename" }) do
        FileCopyService.stub(:native_linkat, ->(*) { flunk "DrvFS publication must not hardlink" }) do
          FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
        end
      end
    end

    assert_equal "test content", File.binread(destination)
    assert_includes FileCopyService::LIBRARY_FILE_MODES, File.stat(destination).mode & 0o7777
    journal = File.join(@dest_dir, FileCopyService::DRVFS_COPY_JOURNAL_BASENAME)
    assert File.file?(journal)
    assert_match(/drvfs:complete/, File.binread(journal))
  end

  test "DrvFS publications serialize on one journal instead of rejecting an active worker" do
    destinations = [ "first", "second" ].map do |name|
      directory = File.join(@dest_dir, name)
      FileUtils.mkdir_p(directory)
      File.join(directory, "book.txt")
    end
    copy_started = Queue.new
    release_copy = Queue.new
    second_started = Queue.new
    first_copy = true
    real_copy = FileCopyService.method(:copy_source_io)
    blocking_copy = lambda do |source, target, heartbeat: nil|
      block_this_copy = first_copy
      first_copy = false
      if block_this_copy
        copy_started << true
        release_copy.pop
      end
      real_copy.call(source, target, heartbeat: heartbeat)
    end
    first = nil
    second = nil

    FileCopyService.stub(:drvfs_mount?, true) do
      FileCopyService.stub(:hardlink_identity_unreliable?, true) do
        FileCopyService.stub(:copy_source_io, blocking_copy) do
          first = Thread.new do
            FileCopyService.cp_noreplace(@src_file, destinations.first, root: @dest_dir)
            :published
          rescue => error
            error
          end
          copy_started.pop
          second = Thread.new do
            second_started << true
            FileCopyService.cp_noreplace(@src_file, destinations.second, root: @dest_dir)
            :published
          rescue => error
            error
          end
          second_started.pop
          sleep 0.1
          assert second.alive?, "the second publication should wait for the active journal"

          release_copy << true
          assert_equal :published, first.value
          assert_equal :published, second.value
        end
      end
    end

    assert_equal [ "test content", "test content" ], destinations.map { |path| File.binread(path) }
  ensure
    release_copy << true if first&.alive?
    first&.join
    second&.join
  end

  test "DrvFS publication stops waiting after the journal lock deadline" do
    destination = File.join(@dest_dir, "timed-out.txt")
    journal_path = File.join(@dest_dir, FileCopyService::DRVFS_COPY_JOURNAL_BASENAME)

    File.open(journal_path, File::RDWR | File::CREAT, 0o600) do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)

      error = FileCopyService.stub(:drvfs_mount?, true) do
        FileCopyService.stub(:drvfs_copy_lock_timeout, 0) do
          assert_raises(FileCopyService::PublicationBusyError) do
            FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
          end
        end
      end

      assert_match(/retry this import later/, error.message)
    end

    assert_not File.exist?(destination)
  end

  test "DrvFS publication with a heartbeat keeps waiting past the worker deadline" do
    destination = File.join(@dest_dir, "heartbeat-waiter.txt")
    journal_path = File.join(@dest_dir, FileCopyService::DRVFS_COPY_JOURNAL_BASENAME)
    heartbeat_count = 0
    result = nil

    File.open(journal_path, File::RDWR | File::CREAT, 0o600) do |holder|
      assert holder.flock(File::LOCK_EX | File::LOCK_NB)

      waiter = Thread.new do
        FileCopyService.stub(:drvfs_mount?, true) do
          FileCopyService.stub(:drvfs_copy_lock_timeout, 0) do
            FileCopyService.cp_noreplace(
              @src_file,
              destination,
              root: @dest_dir,
              heartbeat: -> { heartbeat_count += 1 }
            )
          end
        end
      rescue => error
        error
      end

      Timeout.timeout(1) { sleep 0.01 until heartbeat_count.positive? }
      assert waiter.alive?, "the heartbeat-aware publication should remain cancellably queued"
      holder.flock(File::LOCK_UN)
      result = waiter.value
    ensure
      holder.flock(File::LOCK_UN)
      waiter&.join
    end

    assert_equal destination, result
    assert_equal "test content", File.binread(destination)
  end

  test "DrvFS records aborted destination creation and permits a later publication" do
    failed_destination = File.join(@dest_dir, "failed.txt")
    retry_destination = File.join(@dest_dir, "retry.txt")
    real_open = FileCopyService.method(:native_openat)
    fail_creation = lambda do |directory_fd, basename, flags, mode|
      if basename == File.basename(failed_destination) && (flags & File::CREAT) != 0
        raise Errno::ENOSPC, "simulated full destination"
      end

      real_open.call(directory_fd, basename, flags, mode)
    end

    FileCopyService.stub(:drvfs_mount?, true) do
      FileCopyService.stub(:hardlink_identity_unreliable?, true) do
        FileCopyService.stub(:native_openat, fail_creation) do
          assert_raises(Errno::ENOSPC) do
            FileCopyService.cp_noreplace(@src_file, failed_destination, root: @dest_dir)
          end
        end

        journal = File.join(@dest_dir, FileCopyService::DRVFS_COPY_JOURNAL_BASENAME)
        assert_match(/drvfs:aborted/, File.binread(journal))
        assert_not File.exist?(failed_destination)

        FileCopyService.cp_noreplace(@src_file, retry_destination, root: @dest_dir)
      end
    end

    assert_equal "test content", File.binread(retry_destination)
  end

  test "DrvFS reuses one bounded journal across completed publications" do
    FileCopyService.stub(:drvfs_mount?, true) do
      FileCopyService.stub(:hardlink_identity_unreliable?, true) do
        3.times do |index|
          FileCopyService.cp_noreplace(
            @src_file,
            File.join(@dest_dir, "completed-#{index}.txt"),
            root: @dest_dir
          )
        end
      end
    end

    internal_entries = Dir.children(@dest_dir).grep(/\A\.shelfarr/)
    assert_equal [ FileCopyService::DRVFS_COPY_JOURNAL_BASENAME ], internal_entries
    journal = File.join(@dest_dir, internal_entries.sole)
    assert_match(/drvfs:complete/, File.binread(journal))
    assert_operator File.size(journal), :<, 4096
  end

  test "DrvFS publication never overwrites an occupied destination" do
    destination = File.join(@dest_dir, "drvfs-occupied.txt")
    File.binwrite(destination, "existing library bytes")

    FileCopyService.stub(:drvfs_mount?, true) do
      assert_raises(Errno::EEXIST) do
        FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
      end
    end

    assert_equal "existing library bytes", File.binread(destination)
    assert_equal "test content", File.binread(@src_file)
    journal = File.join(@dest_dir, FileCopyService::DRVFS_COPY_JOURNAL_BASENAME)
    assert_match(/drvfs:conflict/, File.binread(journal))
  end

  test "DrvFS interruption retains the partial destination and blocks unsafe retry cleanup" do
    destination = File.join(@dest_dir, "drvfs-partial.txt")

    error = FileCopyService.stub(:drvfs_mount?, true) do
      FileCopyService.stub(:copy_source_io, lambda { |_source, target, **|
        target.write("partial")
        target.flush
        raise IOError, "simulated interrupted direct copy"
      }) do
        assert_raises(FileCopyService::AmbiguousPublicationError) do
          FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
        end
      end
    end

    assert_instance_of IOError, error.cause
    assert_match(/manual review/, error.message)
    assert_equal "partial", File.binread(destination)
    journal = File.join(@dest_dir, FileCopyService::DRVFS_COPY_JOURNAL_BASENAME)
    assert File.file?(journal)
    assert_match(/drvfs:copying/, File.binread(journal))
    retry_error = FileCopyService.stub(:hardlink_identity_unreliable?, true) do
      FileCopyService.stub(:drvfs_mount?, true) do
        assert_raises(FileCopyService::AtomicPublicationUnsupportedError) do
          FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
        end
      end
    end
    assert_match(/manual cleanup/, retry_error.message)
    assert_equal "partial", File.binread(destination)
  end

  test "DrvFS direct-copy publication validates mount and source" do
    destination = File.join(@dest_dir, "drvfs-direct.txt")
    journal = File.join(@dest_dir, FileCopyService::DRVFS_COPY_JOURNAL_BASENAME)

    File.open(@src_file, "rb") do |source|
      FileCopyService.stub(:drvfs_mount?, false) do
        assert_raises(FileCopyService::AtomicPublicationUnsupportedError) do
          FileCopyService.publish_pinned_io_on_drvfs!(
            source,
            destination_parent: @dest_dir,
            destination_basename: File.basename(destination),
            destination_path: destination,
            root: @dest_dir,
            journal_parent: @dest_dir,
            destination_parent_validator: -> { true }
          )
        end
      end
    end
    assert_not File.exist?(destination)
    assert_not File.exist?(journal)

    File.open(@dest_dir, "rb") do |source|
      assert_raises(Errno::EINVAL) do
        FileCopyService.publish_pinned_io_on_drvfs!(
          source,
          destination_parent: @dest_dir,
          destination_basename: File.basename(destination),
          destination_path: destination,
          root: @dest_dir,
          journal_parent: @dest_dir,
          destination_parent_validator: -> { true }
        )
      end
    end
    assert_not File.exist?(destination)
    assert_not File.exist?(journal)
  end

  test "DrvFS journal status classifies recovery evidence and requires a DrvFS mount" do
    destination = File.join(@dest_dir, "journal-book.txt")
    other_destination = File.join(@dest_dir, "journal-other.txt")
    journal = File.join(@dest_dir, FileCopyService::DRVFS_COPY_JOURNAL_BASENAME)

    FileCopyService.stub(:drvfs_mount?, true) do
      assert_equal :clean, FileCopyService.drvfs_journal_status(@dest_dir, destination_path: destination)

      write_drvfs_journal(:copying, File.basename(destination))
      assert_equal :interrupted_destination,
        FileCopyService.drvfs_journal_status(@dest_dir, destination_path: destination)
      assert_equal :interrupted_other,
        FileCopyService.drvfs_journal_status(@dest_dir, destination_path: other_destination)

      write_drvfs_journal(:conflict, File.basename(destination))
      assert_equal :conflict_destination,
        FileCopyService.drvfs_journal_status(@dest_dir, destination_path: destination)
      assert_equal :clean,
        FileCopyService.drvfs_journal_status(@dest_dir, destination_path: other_destination)

      write_drvfs_journal(:complete, File.basename(destination))
      assert_equal :clean, FileCopyService.drvfs_journal_status(@dest_dir, destination_path: destination)

      File.binwrite(journal, "malformed journal evidence\n")
      assert_equal :malformed,
        FileCopyService.drvfs_journal_status(@dest_dir, destination_path: destination)

      FileUtils.rm_f(journal)
      File.symlink(other_destination, journal)
      assert_equal :malformed,
        FileCopyService.drvfs_journal_status(@dest_dir, destination_path: destination)
    end

    FileUtils.rm_f(journal)
    File.binwrite(destination, "existing journal bytes")
    states = []
    real_persist = FileCopyService.method(:persist_drvfs_copy_lock!)
    observing_persist = lambda do |lock, token, state, source_size, source_digest, entry|
      states << state
      real_persist.call(lock, token, state, source_size, source_digest, entry)
    end
    publish_conflict = lambda do |on_conflict|
      File.open(@dest_dir, "rb") do |directory|
        File.open(@src_file, "rb") do |source|
          FileCopyService.stub(:drvfs_mount?, true) do
            FileCopyService.stub(:persist_drvfs_copy_lock!, observing_persist) do
              FileCopyService.publish_pinned_io_on_drvfs!(
                source,
                destination_parent: directory,
                destination_basename: File.basename(destination),
                destination_path: destination,
                root: @dest_dir,
                journal_parent: directory,
                destination_parent_validator: -> { true },
                on_conflict: on_conflict
              )
            end
          end
        end
      end
    end

    assert_raises(Errno::EEXIST) do
      publish_conflict.call(-> { states << :on_conflict })
    end
    assert_equal [ :prepared, :on_conflict, :conflict ], states
    assert_match(/drvfs:conflict/, File.binread(journal))

    states.clear
    assert_raises(RuntimeError) do
      publish_conflict.call(-> { raise "simulated conflict callback failure" })
    end
    assert_equal [ :prepared ], states
    assert_match(/drvfs:prepared/, File.binread(journal))
    assert_no_match(/drvfs:conflict/, File.binread(journal))
  end

  test "DrvFS verification retains both pathname entries after destination replacement" do
    destination = File.join(@dest_dir, "drvfs-replaced.txt")
    displaced = File.join(@dest_dir, "drvfs-created-entry.txt")
    real_copy = FileCopyService.method(:copy_source_io)
    replaced = false
    replacing_copy = lambda do |source, target, heartbeat: nil|
      real_copy.call(source, target, heartbeat: heartbeat)
      File.rename(destination, displaced)
      File.binwrite(destination, "replacement bytes")
      replaced = true
    end

    error = FileCopyService.stub(:drvfs_mount?, true) do
      FileCopyService.stub(:copy_source_io, replacing_copy) do
        assert_raises(FileCopyService::AmbiguousPublicationError) do
          FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
        end
      end
    end

    assert replaced
    assert_match(/manual review/, error.message)
    assert_equal "replacement bytes", File.binread(destination)
    assert_equal "test content", File.binread(displaced)
    assert_equal "test content", File.binread(@src_file)
  end

  test "cp_noreplace classifies an unusable linked destination as ambiguous" do
    destination = File.join(@dest_dir, "ambiguous-link.txt")
    destination_basename = File.basename(destination)
    real_link = FileCopyService.method(:native_linkat)
    real_open = FileCopyService.method(:native_openat)
    linked = false
    rejected_open = false
    linking = lambda do |source_fd, source_name, destination_fd, destination_name|
      real_link.call(source_fd, source_name, destination_fd, destination_name).tap do
        linked = true if destination_name == destination_basename
      end
    end
    opening = lambda do |directory_fd, basename, flags, mode|
      if linked && !rejected_open && basename == destination_basename
        rejected_open = true
        raise Errno::EINVAL, "simulated CIFS reopen failure"
      end

      real_open.call(directory_fd, basename, flags, mode)
    end

    error = FileCopyService.stub(:hardlink_identity_unreliable?, false) do
      FileCopyService.stub(:native_rename_noreplace, false) do
        FileCopyService.stub(:native_linkat, linking) do
          FileCopyService.stub(:native_openat, opening) do
            assert_raises(FileCopyService::AmbiguousPublicationError) do
              FileCopyService.cp_noreplace(
                @src_file,
                destination,
                root: @dest_dir
              )
            end
          end
        end
      end
    end

    assert linked
    assert rejected_open
    assert_match(/could not be verified after publication/, error.message)
    assert_equal "test content", File.binread(destination)
    assert_empty Dir.children(@dest_dir) - [ destination_basename ]
  end

  test "hardlink_noreplace classifies only initial unsupported link errors" do
    unsupported_errors = [
      Errno::EXDEV,
      Errno::EPERM,
      Errno::EOPNOTSUPP,
      Errno::ENOTSUP,
      Errno::ENOSYS,
      Errno::EMLINK,
      Errno::EINVAL,
      Fiddle::DLError,
      NotImplementedError
    ]

    unsupported_errors.each_with_index do |error_class, index|
      destination = File.join(@dest_dir, "unsupported-#{index}.txt")
      error = FileCopyService.stub(:native_linkat, ->(*) { raise error_class }) do
        assert_raises(FileCopyService::HardlinkUnsupportedError) do
          FileCopyService.hardlink_noreplace(
            @src_file,
            destination,
            root: @dest_dir,
            source_root: nil
          )
        end
      end

      assert_instance_of error_class, error.cause
      assert_not File.exist?(destination)
      FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)
      assert_empty Dir.children(@dest_dir)
    end
  end

  test "hardlink_noreplace rejects CIFS mounts without stable server inodes before linking" do
    skip "Linux mountinfo is required" unless RUBY_PLATFORM.include?("linux")

    stat = File.stat(@tmp_dir)
    device = "#{stat.dev_major}:#{stat.dev_minor}"
    mountpoint = @tmp_dir.gsub(" ", "\\040")
    unrelated = "9 0 0:9 / /tmp/invalid-".b + "\xFF".b +
      " rw,relatime - ext4 /dev/test rw\n".b
    mountinfo = unrelated +
      "1 0 #{device} / #{mountpoint} rw,relatime - cifs //server/share rw,noserverino\n".b

    File.stub(:binread, mountinfo) do
      FileCopyService.stub(:native_linkat, ->(*) { flunk "An unreliable mount must not attempt a hardlink" }) do
        error = assert_raises(FileCopyService::HardlinkUnsupportedError) do
          FileCopyService.hardlink_noreplace(
            @src_file,
            File.join(@dest_dir, "hardlinked.txt"),
            root: @dest_dir,
            source_root: nil
          )
        end

        assert_match(/safely verify hardlink identities/, error.message)
      end
    end
  end

  test "hardlink_noreplace fails closed when Linux mount metadata is unavailable" do
    skip "Linux mountinfo is required" unless RUBY_PLATFORM.include?("linux")

    File.stub(:binread, ->(*) { raise Errno::ENOENT }) do
      FileCopyService.stub(:native_linkat, ->(*) { flunk "Unknown mounts must not attempt a hardlink" }) do
        error = assert_raises(FileCopyService::HardlinkUnsupportedError) do
          FileCopyService.hardlink_noreplace(
            @src_file,
            File.join(@dest_dir, "hardlinked.txt"),
            root: @dest_dir,
            source_root: nil
          )
        end

        assert_match(/safely verify hardlink identities/, error.message)
      end
    end
  end

  test "hardlink_noreplace classifies an unstable linked identity as unsupported" do
    destination = File.join(@dest_dir, "hardlinked.txt")
    real_identity = FileCopyService.method(:file_identity)
    linked = false
    linked_identity_calls = 0

    unstable_identity = lambda do |stat|
      identity = real_identity.call(stat)
      if linked && stat.file? && stat.nlink > 1
        linked_identity_calls += 1
        [ identity.first, identity.last + [ linked_identity_calls, 2 ].min ]
      else
        identity
      end
    end
    real_link = FileCopyService.method(:native_hardlink_probe)
    linking = lambda do |*arguments|
      real_link.call(*arguments).tap { linked = true }
    end

    FileCopyService.stub(:native_hardlink_probe, linking) do
      FileCopyService.stub(:file_identity, unstable_identity) do
        error = assert_raises(FileCopyService::HardlinkUnsupportedError) do
          FileCopyService.hardlink_noreplace(
            @src_file,
            destination,
            root: @dest_dir,
            source_root: nil
          )
        end

        assert_match(/stable hardlink identities/, error.message)
        assert_empty Dir.glob(File.join(@dest_dir, ".shelfarr-hardlink-probe-*.tmp"))
        assert_equal 1, Dir.glob(File.join(@dest_dir, ".shelfarr-copy-*.lock")).size
      end
    end

    assert_not File.exist?(destination)
    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)
    assert_empty Dir.children(@dest_dir)
  end

  test "hardlink_noreplace cleans a probe after the lock descriptor reports a provisional identity" do
    destination = File.join(@dest_dir, "hardlinked.txt")
    real_identity = FileCopyService.method(:file_identity)
    real_link = FileCopyService.method(:native_hardlink_probe)
    linked = false
    linked_identity_calls = 0

    provisional_descriptor_identity = lambda do |stat|
      identity = real_identity.call(stat)
      if linked && stat.file? && stat.nlink > 1
        linked_identity_calls += 1
        return [ identity.first, identity.last + 1 ] if linked_identity_calls == 2
      end
      identity
    end
    linking = lambda do |*arguments|
      real_link.call(*arguments).tap { linked = true }
    end

    FileCopyService.stub(:native_hardlink_probe, linking) do
      FileCopyService.stub(:file_identity, provisional_descriptor_identity) do
        error = assert_raises(FileCopyService::HardlinkUnsupportedError) do
          FileCopyService.hardlink_noreplace(
            @src_file,
            destination,
            root: @dest_dir,
            source_root: nil
          )
        end

        assert_match(/stable hardlink identities/, error.message)
      end
    end

    assert_not File.exist?(destination)
    assert_empty Dir.children(@dest_dir)
  end

  test "hardlink identity probe cleanup names a mismatched probe" do
    real_remove = FileCopyService.method(:remove_pinned_child_if_identity)
    FileCopyService.stub(:remove_pinned_child_if_identity, lambda { |*arguments, **keywords|
      _parent, basename, = arguments
      replace_hardlink_probe(basename) { |path| File.write(path, "replacement probe") }
      real_remove.call(*arguments, **keywords)
    }) do
      error = assert_hardlink_probe_removal_error("mismatch")

      assert_instance_of FileCopyService::UnsafePathError, error
      assert_nil error.cause
    end
  end

  test "hardlink identity probe cleanup names a retained probe" do
    real_remove = FileCopyService.method(:remove_pinned_child_if_identity)
    FileCopyService.stub(:remove_pinned_child_if_identity, lambda { |*arguments, **keywords|
      _parent, basename, = arguments
      replace_hardlink_probe(basename) { |path| File.symlink(@src_file, path) }
      real_remove.call(*arguments, **keywords)
    }) do
      error = assert_hardlink_probe_removal_error("retained")

      assert_instance_of FileCopyService::UnsafePathError, error
      assert_nil error.cause
    end
  end

  test "hardlink identity probe cleanup names quarantine ownership and keeps its cause" do
    FileCopyService.stub(:private_entry_owned_by_process?, ->(*) { false }) do
      error = assert_hardlink_probe_removal_error("ownership")

      assert_instance_of FileCopyService::UnsafePathError, error
      assert_instance_of FileCopyService::UnsafePathError, error.cause
      assert_equal "cleanup quarantine is owned by another user", error.cause.message
    end
  end

  test "hardlink identity probe cleanup names an unsafe quarantine mode and keeps its cause" do
    with_synthetic_library_modes(root: @dest_dir, file_mode: 0o600, directory_mode: 0o600) do
      error = assert_hardlink_probe_removal_error("mode")

      assert_instance_of FileCopyService::UnsafeFilePermissionsError, error
      assert_instance_of FileCopyService::UnsafeFilePermissionsError, error.cause
      assert_equal "filesystem did not preserve safe directory permissions", error.cause.message
    end
  end

  test "hardlink identity probe cleanup names a non-directory quarantine and keeps its cause" do
    real_mkdir = FileCopyService.method(:native_mkdirat)
    FileCopyService.stub(:native_mkdirat, lambda { |directory_fd, basename, mode|
      result = real_mkdir.call(directory_fd, basename, mode)
      next result unless basename.start_with?(".shelfarr-copy-quarantine-")

      path = File.join(@dest_dir, basename)
      FileUtils.rm_rf(path)
      File.write(path, "not a directory")
      result
    }) do
      error = assert_hardlink_probe_removal_error("symlink/non-directory")

      assert_instance_of FileCopyService::UnsafePathError, error
      assert_equal "destination contains a symbolic link or non-directory component", error.cause.message
    end
  end

  test "hardlink identity probe cleanup names a cross-device removal failure and keeps its cause" do
    FileCopyService.stub(:native_renameat, ->(*) { raise Errno::EXDEV, "cross-device link" }) do
      error = assert_hardlink_probe_removal_error("Errno::EXDEV")

      assert_instance_of Errno::EXDEV, error
      assert_instance_of Errno::EXDEV, error.cause
      assert_match(/cross-device link/, error.cause.message)
    end
  end

  test "hardlink identity probe cleanup names a retained mismatched cleanup entry and keeps its cause" do
    with_replaced_quarantine_entry do
      FileCopyService.stub(:native_rename_noreplace, ->(*) { false }) do
        error = assert_hardlink_probe_removal_error("retained cleanup entry")

        assert_instance_of FileCopyService::UnsafePathError, error
        assert_equal "mismatched cleanup entry was retained in quarantine", error.cause.message
      end
    end
  end

  test "hardlink identity probe cleanup names an occupied retained cleanup entry and keeps its cause" do
    with_replaced_quarantine_entry do
      FileCopyService.stub(:native_rename_noreplace, ->(*) { raise Errno::EEXIST }) do
        error = assert_hardlink_probe_removal_error("retained cleanup entry")

        assert_instance_of FileCopyService::UnsafePathError, error
        assert_equal(
          "mismatched cleanup entry was retained because its original path is occupied",
          error.cause.message
        )
      end
    end
  end

  test "hardlink_noreplace preserves its typed fallback error when teardown is deferred" do
    destination = File.join(@dest_dir, "hardlinked.txt")
    capability_failure = lambda do |*|
      raise FileCopyService::HardlinkUnsupportedError, "hardlink capability unavailable"
    end
    teardown_failure = lambda do |*|
      raise FileCopyService::UnsafePathError, "cleanup identity unavailable"
    end

    FileCopyService.stub(:verify_hardlink_identity_support!, capability_failure) do
      FileCopyService.stub(:cleanup_interrupted_copy, teardown_failure) do
        error = assert_raises(FileCopyService::HardlinkUnsupportedError) do
          FileCopyService.hardlink_noreplace(
            @src_file,
            destination,
            root: @dest_dir,
            source_root: nil
          )
        end

        assert_equal "hardlink capability unavailable", error.message
      end
    end

    assert_not File.exist?(destination)
  end

  test "hardlink_noreplace uses the visible SMB3 mount when mounts are stacked" do
    skip "Linux mountinfo is required" unless RUBY_PLATFORM.include?("linux")

    stat = File.stat(@tmp_dir)
    device = "#{stat.dev_major}:#{stat.dev_minor}"
    mountpoint = @tmp_dir.gsub(" ", "\\040")
    mountinfo = [
      "1 0 #{device} / #{mountpoint} rw,relatime - smb3 //server/share rw,serverino",
      "2 1 #{device} / #{mountpoint} rw,relatime - smb3 //server/share rw"
    ].join("\n")

    File.stub(:binread, "#{mountinfo}\n".b) do
      FileCopyService.stub(:native_linkat, ->(*) { flunk "The hidden serverino mount must not be selected" }) do
        assert_raises(FileCopyService::HardlinkUnsupportedError) do
          FileCopyService.hardlink_noreplace(
            @src_file,
            File.join(@dest_dir, "hardlinked.txt"),
            root: @dest_dir,
            source_root: nil
          )
        end
      end
    end
  end

  test "hardlink_noreplace does not classify a post-publication error as unsupported" do
    destination = File.join(@dest_dir, "hardlinked.txt")
    real_validate = FileCopyService.method(:validate_published_child!)

    error = FileCopyService.stub(:validate_published_child!, lambda { |*args, **kwargs|
      real_validate.call(*args, **kwargs)
      raise Errno::EXDEV
    }) do
      assert_raises(Errno::EXDEV) do
        FileCopyService.hardlink_noreplace(
          @src_file,
          destination,
          root: @dest_dir,
          source_root: nil
        )
      end
    end

    assert_instance_of Errno::EXDEV, error
    assert_equal [ File.stat(@src_file).dev, File.stat(@src_file).ino ],
      [ File.stat(destination).dev, File.stat(destination).ino ]
    assert_equal [ "hardlinked.txt" ], Dir.children(@dest_dir)
  end

  test "hardlink_noreplace cleans its verified temp and lock after publication failure" do
    destination = File.join(@dest_dir, "hardlinked.txt")

    FileCopyService.stub(:publish_private_child_atomically_noreplace!, ->(*) { raise IOError, "publication failed" }) do
      assert_raises(IOError) do
        FileCopyService.hardlink_noreplace(
          @src_file,
          destination,
          root: @dest_dir,
          source_root: nil
        )
      end
    end

    assert_not File.exist?(destination)
    assert_equal 1, File.stat(@src_file).nlink
    assert_empty Dir.children(@dest_dir)
  end

  test "hardlink_noreplace cleanup preserves a replacement at its temp path" do
    destination = File.join(@dest_dir, "hardlinked.txt")
    displaced = File.join(@dest_dir, "displaced-private-link")
    replacement = nil

    publish = lambda do |_parent, temporary_basename, _destination_basename|
      temporary = File.join(@dest_dir, temporary_basename)
      File.rename(temporary, displaced)
      File.binwrite(temporary, "replacement temp")
      replacement = temporary
      raise IOError, "publication failed"
    end

    FileCopyService.stub(:publish_private_child_atomically_noreplace!, publish) do
      assert_raises(IOError) do
        FileCopyService.hardlink_noreplace(
          @src_file,
          destination,
          root: @dest_dir,
          source_root: nil
        )
      end
    end

    assert_equal "replacement temp", File.binread(replacement)
    assert_equal "test content", File.binread(displaced)
    assert_equal 2, File.stat(@src_file).nlink
    assert_equal 1, Dir.glob(File.join(@dest_dir, ".shelfarr-copy-*.lock")).size
  end

  test "hardlink_noreplace cleanup restores a temp replacement swapped after initial verification" do
    destination = File.join(@dest_dir, "hardlinked.txt")
    displaced = File.join(@dest_dir, "displaced-verified-link")
    replacement = nil
    real_rename = FileCopyService.method(:native_renameat)
    swapped = false

    racing_rename = lambda do |source_fd, source_name, destination_fd, destination_name|
      if !swapped && source_name.match?(/\A\.shelfarr-copy-.*\.tmp\z/) &&
          destination_name == FileCopyService::COPY_QUARANTINE_ENTRY
        swapped = true
        temporary = File.join(@dest_dir, source_name)
        File.rename(temporary, displaced)
        File.binwrite(temporary, "replacement after verification")
        replacement = temporary
      end
      real_rename.call(source_fd, source_name, destination_fd, destination_name)
    end

    with_link_publication_fallback(destination) do
      FileCopyService.stub(:native_renameat, racing_rename) do
        FileCopyService.hardlink_noreplace(
          @src_file,
          destination,
          root: @dest_dir,
          source_root: nil
        )
      end
    end

    assert swapped
    assert_equal "replacement after verification", File.binread(replacement)
    assert_equal "test content", File.binread(displaced)
    assert_equal 3, File.stat(@src_file).nlink
    assert_empty Dir.glob(File.join(@dest_dir, ".shelfarr-copy-quarantine-*"))
    assert_equal 1, Dir.glob(File.join(@dest_dir, ".shelfarr-copy-*.lock")).size
  end

  test "hardlink_noreplace cleanup does not require no-replace rename support" do
    destination = File.join(@dest_dir, "hardlinked.txt")

    FileCopyService.stub(:native_rename_noreplace, false) do
      FileCopyService.hardlink_noreplace(
        @src_file,
        destination,
        root: @dest_dir,
        source_root: nil
      )
    end

    assert_equal [ File.stat(@src_file).dev, File.stat(@src_file).ino ],
      [ File.stat(destination).dev, File.stat(destination).ino ]
    assert_equal [ "hardlinked.txt" ], Dir.children(@dest_dir)
  end

  test "destination-local EMLINK becomes a typed hardlink fallback when rename is unavailable" do
    destination = File.join(@dest_dir, "hardlinked.txt")
    real_link = FileCopyService.method(:native_linkat)
    link_calls = 0

    linking = lambda do |source_fd, source_name, destination_fd, destination_name|
      link_calls += 1
      raise Errno::EMLINK if link_calls == 2

      real_link.call(source_fd, source_name, destination_fd, destination_name)
    end

    error = with_link_publication_fallback(destination) do
      FileCopyService.stub(:native_linkat, linking) do
        assert_raises(FileCopyService::HardlinkUnsupportedError) do
          FileCopyService.hardlink_noreplace(
            @src_file,
            destination,
            root: @dest_dir,
            source_root: nil
          )
        end
      end
    end

    assert_equal 2, link_calls
    assert_instance_of FileCopyService::AtomicPublicationUnsupportedError, error.cause
    assert_not File.exist?(destination)
    assert_empty Dir.children(@dest_dir)
  end

  test "destination-local low-level link failures become typed hardlink fallbacks" do
    [ Errno::EXDEV, Fiddle::DLError, NotImplementedError ].each_with_index do |error_class, index|
      destination = File.join(@dest_dir, "hardlinked-#{index}.txt")
      real_link = FileCopyService.method(:native_linkat)
      link_calls = 0

      linking = lambda do |source_fd, source_name, destination_fd, destination_name|
        link_calls += 1
        raise error_class if link_calls == 2

        real_link.call(source_fd, source_name, destination_fd, destination_name)
      end

      error = with_link_publication_fallback(destination) do
        FileCopyService.stub(:native_linkat, linking) do
          assert_raises(FileCopyService::HardlinkUnsupportedError) do
            FileCopyService.hardlink_noreplace(
              @src_file,
              destination,
              root: @dest_dir,
              source_root: nil
            )
          end
        end
      end

      assert_equal 2, link_calls
      assert_instance_of FileCopyService::AtomicPublicationUnsupportedError, error.cause
      assert_not File.exist?(destination)
      assert_empty Dir.children(@dest_dir)
    end
  end

  test "copy and hardlink locks persist their verified temp identity" do
    copy_destination = File.join(@dest_dir, "copied.txt")
    hardlink_destination = File.join(@dest_dir, "hardlinked.txt")
    real_copy = FileCopyService.method(:copy_source_io)
    real_publish = FileCopyService.method(:publish_private_child_atomically_noreplace!)
    verified_copy_lock = false
    verified_hardlink_lock = false

    inspecting_copy = lambda do |source, temporary, heartbeat: nil|
      lock_path = Dir.glob(File.join(@dest_dir, ".shelfarr-copy-*.lock")).sole
      record = FileCopyService::COPY_LOCK_RECORD_PATTERN.match(File.binread(lock_path))
      assert record
      assert_equal [ temporary.stat.dev, temporary.stat.ino ], [ record[2].to_i, record[3].to_i ]
      verified_copy_lock = true
      real_copy.call(source, temporary, heartbeat: heartbeat)
    end
    FileCopyService.stub(:copy_source_io, inspecting_copy) do
      FileCopyService.cp_noreplace(@src_file, copy_destination, root: @dest_dir)
    end

    inspecting_publish = lambda do |parent, temporary_basename, destination_basename|
      lock_path = Dir.glob(File.join(@dest_dir, ".shelfarr-copy-*.lock")).sole
      record = FileCopyService::COPY_LOCK_RECORD_PATTERN.match(File.binread(lock_path))
      assert record
      temporary = File.stat(File.join(@dest_dir, temporary_basename))
      assert_equal [ temporary.dev, temporary.ino ], [ record[2].to_i, record[3].to_i ]
      verified_hardlink_lock = true
      real_publish.call(parent, temporary_basename, destination_basename)
    end
    FileCopyService.stub(:publish_private_child_atomically_noreplace!, inspecting_publish) do
      FileCopyService.hardlink_noreplace(
        @src_file,
        hardlink_destination,
        root: @dest_dir,
        source_root: nil
      )
    end

    assert verified_copy_lock
    assert verified_hardlink_lock
  end

  test "copy fsyncs a v2 pending lock before temp creation" do
    destination = File.join(@dest_dir, "copied.txt")
    real_create = FileCopyService.method(:with_created_regular_child)
    verified_pending = false

    inspecting_create = lambda do |parent, basename, mode, &operation|
      if basename.end_with?(".tmp")
        lock_path = Dir.glob(File.join(@dest_dir, ".shelfarr-copy-*.lock")).sole
        record = FileCopyService::COPY_LOCK_PENDING_PATTERN.match(File.binread(lock_path))
        assert record
        verified_pending = true
      end
      real_create.call(parent, basename, mode, &operation)
    end

    FileCopyService.stub(:with_created_regular_child, inspecting_create) do
      FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    end

    assert verified_pending
    assert_equal "test content", File.binread(destination)
  end

  test "hardlink lock persists expected source identity before the initial link" do
    destination = File.join(@dest_dir, "unsupported.txt")
    source_identity = [ File.stat(@src_file).dev, File.stat(@src_file).ino ]
    verified_lock = false

    unsupported_link = lambda do |*|
      lock_path = Dir.glob(File.join(@dest_dir, ".shelfarr-copy-*.lock")).sole
      record = FileCopyService::COPY_LOCK_RECORD_PATTERN.match(File.binread(lock_path))
      assert record
      assert_equal source_identity, [ record[2].to_i, record[3].to_i ]
      verified_lock = true
      raise Errno::EXDEV
    end

    FileCopyService.stub(:native_linkat, unsupported_link) do
      assert_raises(FileCopyService::HardlinkUnsupportedError) do
        FileCopyService.hardlink_noreplace(
          @src_file,
          destination,
          root: @dest_dir,
          source_root: nil
        )
      end
    end

    assert verified_lock
    assert_empty Dir.children(@dest_dir)
  end

  test "cleanup_interrupted_copies recovers a synthetic-mode copy lock" do
    token = "f" * 32
    temporary = File.join(@dest_dir, ".shelfarr-copy-#{token}.tmp")
    File.binwrite(temporary, "interrupted bytes")
    temporary_stat = File.stat(temporary)
    lock = write_copy_lock(token, temporary_stat)
    File.chmod(0o666, temporary)
    File.chmod(0o666, lock)

    with_synthetic_library_modes(
      root: @dest_dir,
      file_mode: 0o666,
      directory_mode: 0o777
    ) do
      FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)
    end

    assert_not File.exist?(temporary)
    assert_not File.exist?(lock)
    assert_empty Dir.children(@dest_dir)
  end

  test "cleanup_interrupted_copies recovers a crash-left private quarantine" do
    token = "a" * 32
    temporary = File.join(@dest_dir, ".shelfarr-copy-#{token}.tmp")
    File.binwrite(temporary, "interrupted bytes")
    temporary_stat = File.stat(temporary)
    lock = write_copy_lock(token, temporary_stat)
    quarantine = copy_quarantine_path(temporary_stat, "b" * 32)
    Dir.mkdir(quarantine, 0o700)
    File.rename(temporary, File.join(quarantine, FileCopyService::COPY_QUARANTINE_ENTRY))

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_not File.exist?(temporary)
    assert_not File.exist?(lock)
    assert_not File.exist?(quarantine)
  end

  test "cleanup_interrupted_copies retains quarantines when mount identities are unreliable" do
    token = "f" * 32
    temporary = File.join(@dest_dir, ".shelfarr-copy-#{token}.tmp")
    File.binwrite(temporary, "interrupted bytes")
    temporary_stat = File.stat(temporary)
    lock = write_copy_lock(token, temporary_stat)
    File.chmod(0o644, lock)
    quarantine = copy_quarantine_path(temporary_stat, "a" * 32)
    Dir.mkdir(quarantine, 0o700)
    entry = File.join(quarantine, FileCopyService::COPY_QUARANTINE_ENTRY)
    File.rename(temporary, entry)

    output = StringIO.new
    logger = ActiveSupport::Logger.new(output)
    Rails.stub(:logger, logger) do
      FileCopyService.stub(:hardlink_identity_unreliable?, true) do
        assert_raises(FileCopyService::AtomicPublicationUnsupportedError) do
          FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)
        end
      end
    end

    assert_equal "interrupted bytes", File.binread(entry)
    assert File.exist?(quarantine)
    assert File.exist?(lock)
    assert_equal 0o644, File.stat(lock).mode & 0o777
    assert_match(/require manual cleanup/, output.string)
  end

  test "cleanup_interrupted_copies does not block retry for an empty CIFS quarantine" do
    expected_stat = File.stat(@src_file)
    quarantine = copy_quarantine_path(expected_stat, "9" * 32)
    Dir.mkdir(quarantine, 0o700)
    destination = File.join(@dest_dir, "retry-after-empty-quarantine.txt")

    FileCopyService.stub(:hardlink_identity_unreliable?, true) do
      FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)
      FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    end

    assert File.directory?(quarantine)
    assert_empty Dir.children(quarantine)
    assert_equal "test content", File.binread(destination)
  end

  test "cleanup_interrupted_copies still blocks retry for a non-empty CIFS quarantine" do
    expected_stat = File.stat(@src_file)
    quarantine = copy_quarantine_path(expected_stat, "8" * 32)
    Dir.mkdir(quarantine, 0o700)
    entry = File.join(quarantine, FileCopyService::COPY_QUARANTINE_ENTRY)
    File.binwrite(entry, "displaced bytes")

    FileCopyService.stub(:hardlink_identity_unreliable?, true) do
      assert_raises(FileCopyService::AtomicPublicationUnsupportedError) do
        FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)
      end
    end

    assert_equal "displaced bytes", File.binread(entry)
  end

  test "cleanup_interrupted_copies still blocks retry for a symlinked CIFS quarantine" do
    target = File.join(@tmp_dir, "empty-quarantine-target")
    Dir.mkdir(target)
    quarantine = copy_quarantine_path(File.stat(@src_file), "7" * 32)
    File.symlink(target, quarantine)

    FileCopyService.stub(:hardlink_identity_unreliable?, true) do
      assert_raises(FileCopyService::AtomicPublicationUnsupportedError) do
        FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)
      end
    end

    assert File.symlink?(quarantine)
  end

  test "cleanup_interrupted_copies reclaims an identity-tagged discard" do
    discarded = File.join(@dest_dir, ".shelfarr-discard-placeholder.tmp")
    File.binwrite(discarded, "discarded bytes")
    stat = File.stat(discarded)
    tagged = File.join(
      @dest_dir,
      ".shelfarr-discard-#{stat.dev.to_s(16)}-#{stat.ino.to_s(16)}-#{"a" * 32}.tmp"
    )
    File.rename(discarded, tagged)

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_not File.exist?(tagged)
    assert_empty Dir.children(@dest_dir)
  end

  test "cleanup_interrupted_copies recovers a synthetic-mode quarantine" do
    token = "d" * 32
    temporary = File.join(@dest_dir, ".shelfarr-copy-#{token}.tmp")
    File.binwrite(temporary, "interrupted bytes")
    temporary_stat = File.stat(temporary)
    quarantine = copy_quarantine_path(temporary_stat, "e" * 32)
    Dir.mkdir(quarantine, 0o700)
    entry = File.join(quarantine, FileCopyService::COPY_QUARANTINE_ENTRY)
    File.rename(temporary, entry)
    File.chmod(0o666, entry)
    File.chmod(0o777, quarantine)

    with_synthetic_library_modes(
      root: @dest_dir,
      file_mode: 0o666,
      directory_mode: 0o777
    ) do
      FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)
    end

    assert_not File.exist?(entry)
    assert_not File.exist?(quarantine)
    assert_empty Dir.children(@dest_dir)
  end

  test "cleanup_interrupted_copies retains a fresh empty quarantine" do
    expected_stat = File.stat(@src_file)
    quarantine = copy_quarantine_path(expected_stat, "5" * 32)
    Dir.mkdir(quarantine, 0o700)

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert File.directory?(quarantine)
    assert_empty Dir.children(quarantine)
  end

  test "cleanup_interrupted_copies removes a stale empty private quarantine" do
    expected_stat = File.stat(@src_file)
    quarantine = copy_quarantine_path(expected_stat, "6" * 32)
    Dir.mkdir(quarantine, 0o700)
    stale_time = Time.now - FileCopyService::COPY_QUARANTINE_STALE_AGE - 60
    File.utime(stale_time, stale_time, quarantine)

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_not File.exist?(quarantine)
  end

  test "cleanup_interrupted_copies retains stale empty quarantines with wrong owner or mode" do
    expected_stat = File.stat(@src_file)
    owner_quarantine = copy_quarantine_path(expected_stat, "7" * 32)
    mode_quarantine = copy_quarantine_path(expected_stat, "8" * 32)
    Dir.mkdir(owner_quarantine, 0o700)
    Dir.mkdir(mode_quarantine, 0o700)
    File.chmod(0o1777, mode_quarantine)
    stale_time = Time.now - FileCopyService::COPY_QUARANTINE_STALE_AGE - 60
    File.utime(stale_time, stale_time, owner_quarantine)
    File.utime(stale_time, stale_time, mode_quarantine)

    Process.stub(:euid, Process.euid + 1) do
      FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)
    end
    assert File.directory?(owner_quarantine)

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_not File.exist?(owner_quarantine)
    assert File.directory?(mode_quarantine)
  end

  test "concurrent interrupted cleanup leaves an active empty quarantine in place" do
    target = File.join(@dest_dir, "cleanup-target")
    File.binwrite(target, "cleanup bytes")
    identity = [ File.stat(target).dev, File.stat(target).ino ]
    entered = Queue.new
    release = Queue.new
    real_rename = FileCopyService.method(:native_renameat)
    paused = false
    worker = nil

    pausing_rename = lambda do |source_fd, source_name, destination_fd, destination_name|
      if !paused && source_name == File.basename(target) &&
          destination_name == FileCopyService::COPY_QUARANTINE_ENTRY
        paused = true
        entered << true
        release.pop
      end
      real_rename.call(source_fd, source_name, destination_fd, destination_name)
    end

    FileCopyService.stub(:native_renameat, pausing_rename) do
      FileCopyService.send(
        :with_pinned_destination_parent,
        target,
        root: @dest_dir
      ) do |parent, basename, _parent_path|
        worker = Thread.new do
          FileCopyService.send(:remove_pinned_child_if_identity, parent, basename, identity)
        end
        entered.pop
        quarantine = Dir.glob(File.join(@dest_dir, ".shelfarr-copy-quarantine-*")).sole

        FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

        assert File.directory?(quarantine)
        assert_empty Dir.children(quarantine)
        release << true
        assert_equal :removed, worker.value
      end
    end

    assert_not File.exist?(target)
    assert_empty Dir.glob(File.join(@dest_dir, ".shelfarr-copy-quarantine-*"))
  ensure
    release << true if release && worker&.alive?
    worker&.join
  end

  test "interrupted cleanup removes an identity-bearing lock when no temp was created" do
    token = "f" * 32
    lock = write_copy_lock(token, File.stat(@src_file))

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_not File.exist?(lock)
    assert_empty Dir.children(@dest_dir)
  end

  test "interrupted cleanup uses a writable descriptor for NFS exclusive locks" do
    token = "e" * 32
    temporary = File.join(@dest_dir, ".shelfarr-copy-#{token}.tmp")
    File.binwrite(temporary, "interrupted bytes")
    lock = write_copy_lock(token, File.stat(temporary))
    lock_basename = File.basename(lock)
    opened_files = {}
    lock_access_modes = []
    flock_operations = []
    real_openat = FileCopyService.method(:native_openat)
    real_for_fd = File.method(:for_fd)
    nfs_openat = lambda do |directory_fd, basename, flags, mode|
      descriptor = real_openat.call(directory_fd, basename, flags, mode)
      access_mode = flags & Fcntl::O_ACCMODE
      opened_files[descriptor] = [ basename, access_mode ]
      lock_access_modes << access_mode if basename == lock_basename
      descriptor
    end
    nfs_for_fd = lambda do |*arguments, **options|
      file = real_for_fd.call(*arguments, **options)
      basename, access_mode = opened_files.fetch(file.fileno)
      if basename == lock_basename
        real_flock = file.method(:flock)
        file.define_singleton_method(:flock) do |operation|
          flock_operations << operation
          if access_mode == File::RDONLY && (operation & File::LOCK_EX).positive?
            raise Errno::EBADF
          end

          real_flock.call(operation)
        end
      end
      file
    end

    FileCopyService.stub(:native_openat, nfs_openat) do
      File.stub(:for_fd, nfs_for_fd) do
        FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)
      end
    end

    assert_equal File::RDWR, lock_access_modes.shift
    assert_not_empty lock_access_modes
    assert lock_access_modes.all? { |access_mode| access_mode == File::RDONLY }
    assert_equal [ File::LOCK_EX | File::LOCK_NB ], flock_operations
    assert_not File.exist?(temporary)
    assert_not File.exist?(lock)
    assert_empty Dir.children(@dest_dir)
  end

  test "private locks and interrupted cleanup allow root-squashed ownership" do
    private_lock = File.join(@dest_dir, ".archive-build-slot-00")
    File.binwrite(private_lock, "")
    chown_for_root_squash(private_lock)
    acquired = false

    with_root_squashed_creation(@dest_dir) do
      FileCopyService.with_private_lock(private_lock, root: @dest_dir) do
        acquired = true
      end
    end
    assert acquired

    FileUtils.rm_f(private_lock)
    token = "a" * 32
    temporary = File.join(@dest_dir, ".shelfarr-copy-#{token}.tmp")
    File.binwrite(temporary, "interrupted bytes")
    lock = write_copy_lock(token, File.stat(temporary))
    chown_for_root_squash(temporary)
    chown_for_root_squash(lock)

    with_root_squashed_creation(@dest_dir) do
      FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)
    end

    assert_not File.exist?(temporary)
    assert_not File.exist?(lock)
    assert_empty Dir.children(@dest_dir)

    abandoned_probe = File.join(@dest_dir, ".shelfarr-owner-probe-#{'b' * 32}.tmp")
    File.binwrite(abandoned_probe, "")
    chown_for_root_squash(abandoned_probe)

    with_root_squashed_creation(@dest_dir) do
      FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)
    end

    assert_not File.exist?(abandoned_probe)
    assert_empty Dir.children(@dest_dir)
  end

  test "interrupted cleanup removes a compatibility partial by recorded identity" do
    token = "9" * 32
    temporary = File.join(@dest_dir, ".shelfarr-copy-#{token}.tmp")
    destination = File.join(@dest_dir, "partial-compatible.txt")
    File.binwrite(temporary, "complete private bytes")
    File.binwrite(destination, "partial")
    lock = write_compatibility_copy_lock(
      token,
      File.stat(temporary),
      destination,
      File.stat(destination)
    )

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_not File.exist?(temporary)
    assert_not File.exist?(destination)
    assert_not File.exist?(lock)
    assert_empty Dir.children(@dest_dir)
  end

  test "interrupted cleanup retains an unverified prepared compatibility destination" do
    token = "7" * 32
    temporary = File.join(@dest_dir, ".shelfarr-copy-#{token}.tmp")
    destination = File.join(@dest_dir, "prepared-compatible.txt")
    File.binwrite(temporary, "complete private bytes")
    File.binwrite(destination, "")
    File.chmod(0o600, destination)
    lock = write_compatibility_copy_lock(
      token,
      File.stat(temporary),
      destination,
      File.stat(destination),
      state: :prepared
    )

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_equal "", File.binread(destination)
    assert File.exist?(temporary)
    assert File.exist?(lock)
  end

  test "prepared compatibility cleanup retains a nonempty destination" do
    token = "5" * 32
    temporary = File.join(@dest_dir, ".shelfarr-copy-#{token}.tmp")
    destination = File.join(@dest_dir, "prepared-nonempty.txt")
    File.binwrite(temporary, "complete private bytes")
    File.binwrite(destination, "legitimate bytes")
    File.chmod(0o600, destination)
    lock = write_compatibility_copy_lock(
      token,
      File.stat(temporary),
      destination,
      File.stat(destination),
      state: :prepared
    )

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_equal "legitimate bytes", File.binread(destination)
    assert File.exist?(temporary)
    assert File.exist?(lock)
  end

  test "interrupted compatibility cleanup retains a destination replacement" do
    token = "0" * 32
    temporary = File.join(@dest_dir, ".shelfarr-copy-#{token}.tmp")
    destination = File.join(@dest_dir, "replaced-compatible.txt")
    displaced = File.join(@dest_dir, "original-partial")
    File.binwrite(temporary, "complete private bytes")
    File.binwrite(destination, "owned partial")
    destination_stat = File.stat(destination)
    lock = write_compatibility_copy_lock(
      token,
      File.stat(temporary),
      destination,
      destination_stat
    )
    File.rename(destination, displaced)
    File.binwrite(destination, "replacement bytes")

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_equal "replacement bytes", File.binread(destination)
    assert_equal "owned partial", File.binread(displaced)
    assert File.exist?(temporary)
    assert File.exist?(lock)
  end

  test "interrupted compatibility cleanup retains a completed destination" do
    token = "8" * 32
    temporary = File.join(@dest_dir, ".shelfarr-copy-#{token}.tmp")
    destination = File.join(@dest_dir, "complete-compatible.txt")
    File.binwrite(temporary, "complete bytes")
    File.binwrite(destination, "complete bytes")
    lock = write_compatibility_copy_lock(
      token,
      File.stat(temporary),
      destination,
      File.stat(destination),
      state: :complete
    )

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_equal "complete bytes", File.binread(destination)
    assert_not File.exist?(temporary)
    assert_not File.exist?(lock)
    assert_equal [ "complete-compatible.txt" ], Dir.children(@dest_dir)
  end

  test "interrupted compatibility cleanup uses the last valid journal record" do
    token = "6" * 32
    temporary = File.join(@dest_dir, ".shelfarr-copy-#{token}.tmp")
    destination = File.join(@dest_dir, "torn-compatible.txt")
    File.binwrite(temporary, "complete private bytes")
    File.binwrite(destination, "complete private bytes")
    lock = write_compatibility_copy_lock(
      token,
      File.stat(temporary),
      destination,
      File.stat(destination)
    )
    File.open(lock, "ab") do |file|
      file.write(
        "\n#{FileCopyService::COPY_LOCK_MAGIC}:#{token}:compatibility:complete:" \
          "1:2:3:4:746f726e"
      )
    end

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_not File.exist?(temporary)
    assert_not File.exist?(destination)
    assert_not File.exist?(lock)
    assert_empty Dir.children(@dest_dir)
  end

  test "interrupted cleanup retains a replacement temp not matching the lock identity" do
    token = "c" * 32
    temporary = File.join(@dest_dir, ".shelfarr-copy-#{token}.tmp")
    displaced = File.join(@dest_dir, "expected-temp")
    File.binwrite(temporary, "expected temp")
    temporary_stat = File.stat(temporary)
    lock = write_copy_lock(token, temporary_stat)
    File.rename(temporary, displaced)
    File.binwrite(temporary, "replacement temp")

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_equal "replacement temp", File.binread(temporary)
    assert_equal "expected temp", File.binread(displaced)
    assert File.exist?(lock)
    assert_empty Dir.glob(File.join(@dest_dir, ".shelfarr-copy-quarantine-*"))
  end

  test "hardlink ensure removes a verified temp after transient post-link open failure" do
    destination = File.join(@dest_dir, "hardlinked.txt")
    real_open = FileCopyService.method(:with_pinned_regular_child)
    failed = false

    transient_open = lambda do |parent, basename, **options, &operation|
      if !failed && basename.match?(/\A\.shelfarr-copy-.*\.tmp\z/)
        failed = true
        raise Errno::EIO
      end
      real_open.call(parent, basename, **options, &operation)
    end

    FileCopyService.stub(:with_pinned_regular_child, transient_open) do
      assert_raises(Errno::EIO) do
        FileCopyService.hardlink_noreplace(
          @src_file,
          destination,
          root: @dest_dir,
          source_root: nil
        )
      end
    end

    assert failed
    assert_not File.exist?(destination)
    assert_equal 1, File.stat(@src_file).nlink
    assert_empty Dir.children(@dest_dir)
  end

  test "interrupted cleanup removes a hardlink identity probe before its lock" do
    token = "d" * 32
    lock = write_copy_lock(token, File.stat(@src_file))
    probe = File.join(@dest_dir, ".shelfarr-hardlink-probe-#{token}.tmp")
    File.link(lock, probe)

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_not File.exist?(probe)
    assert_not File.exist?(lock)
    assert_empty Dir.children(@dest_dir)
  end

  test "interrupted cleanup retains a hardlink probe that is not the validated lock" do
    token = "e" * 32
    lock = write_copy_lock(token, File.stat(@src_file))
    probe = File.join(@dest_dir, ".shelfarr-hardlink-probe-#{token}.tmp")
    File.binwrite(probe, "replacement probe")

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_equal "replacement probe", File.binread(probe)
    assert File.exist?(lock)
  end

  test "completed hardlink cleanup retains symlink and directory temp replacements" do
    [ :symlink, :directory ].each do |replacement_type|
      case_directory = File.join(@dest_dir, replacement_type.to_s)
      destination = File.join(case_directory, "hardlinked.txt")
      FileUtils.mkdir_p(case_directory)
      real_validate = FileCopyService.method(:validate_published_child!)
      replacement = nil

      replacing_validate = lambda do |*args, **kwargs|
        result = real_validate.call(*args, **kwargs)
        replacement = Dir.glob(File.join(case_directory, ".shelfarr-copy-*.tmp")).sole
        File.unlink(replacement)
        if replacement_type == :symlink
          File.symlink(@src_file, replacement)
        else
          FileUtils.mkdir_p(replacement)
        end
        result
      end

      with_link_publication_fallback(destination) do
        FileCopyService.stub(:validate_published_child!, replacing_validate) do
          FileCopyService.hardlink_noreplace(
            @src_file,
            destination,
            root: @dest_dir,
            source_root: nil
          )
        end
      end

      assert_equal [ File.stat(@src_file).dev, File.stat(@src_file).ino ],
        [ File.stat(destination).dev, File.stat(destination).ino ]
      if replacement_type == :symlink
        assert File.symlink?(replacement)
      else
        assert File.directory?(replacement)
      end
      assert_equal 1, Dir.glob(File.join(case_directory, ".shelfarr-copy-*.lock")).size
    end
  end

  test "interrupted cleanup retains unverified v2 pending and legacy v1 regular temps" do
    pending_token = "d" * 32
    legacy_token = "e" * 32
    pending_temporary = File.join(@dest_dir, ".shelfarr-copy-#{pending_token}.tmp")
    pending_lock = File.join(@dest_dir, ".shelfarr-copy-#{pending_token}.lock")
    legacy_temporary = File.join(@dest_dir, ".shelfarr-copy-#{legacy_token}.tmp")
    legacy_lock = File.join(@dest_dir, ".shelfarr-copy-#{legacy_token}.lock")
    File.binwrite(pending_temporary, "pending temp")
    File.binwrite(pending_lock, "#{FileCopyService::COPY_LOCK_MAGIC}:#{pending_token}:pending")
    File.binwrite(legacy_temporary, "legacy temp")
    File.binwrite(legacy_lock, "#{FileCopyService::COPY_LOCK_LEGACY_MAGIC}:#{legacy_token}")

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_equal "pending temp", File.binread(pending_temporary)
    assert File.exist?(pending_lock)
    assert_equal "legacy temp", File.binread(legacy_temporary)
    assert File.exist?(legacy_lock)
  end

  test "pending and legacy cleanup retain non-regular token replacements" do
    pending_token = "3" * 32
    legacy_token = "4" * 32
    pending_temporary = File.join(@dest_dir, ".shelfarr-copy-#{pending_token}.tmp")
    pending_lock = File.join(@dest_dir, ".shelfarr-copy-#{pending_token}.lock")
    legacy_temporary = File.join(@dest_dir, ".shelfarr-copy-#{legacy_token}.tmp")
    legacy_lock = File.join(@dest_dir, ".shelfarr-copy-#{legacy_token}.lock")
    File.symlink(@src_file, pending_temporary)
    File.binwrite(pending_lock, "#{FileCopyService::COPY_LOCK_MAGIC}:#{pending_token}:pending")
    FileUtils.mkdir_p(legacy_temporary)
    File.binwrite(legacy_lock, "#{FileCopyService::COPY_LOCK_LEGACY_MAGIC}:#{legacy_token}")

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert File.symlink?(pending_temporary)
    assert File.exist?(pending_lock)
    assert File.directory?(legacy_temporary)
    assert File.exist?(legacy_lock)
  end

  test "interrupted cleanup retains malformed locks with temps and removes empty malformed locks" do
    malformed_token = "1" * 32
    empty_token = "2" * 32
    malformed_temporary = File.join(@dest_dir, ".shelfarr-copy-#{malformed_token}.tmp")
    malformed_lock = File.join(@dest_dir, ".shelfarr-copy-#{malformed_token}.lock")
    empty_lock = File.join(@dest_dir, ".shelfarr-copy-#{empty_token}.lock")
    File.binwrite(malformed_temporary, "malformed temp")
    File.binwrite(malformed_lock, "not a copy lock record")
    File.binwrite(empty_lock, "")

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert_equal "malformed temp", File.binread(malformed_temporary)
    assert File.exist?(malformed_lock)
    assert_not File.exist?(empty_lock)
  end

  test "interrupted cleanup retains a mismatched quarantined entry" do
    expected = File.join(@dest_dir, "expected-temp")
    File.binwrite(expected, "expected")
    expected_stat = File.stat(expected)
    quarantine = copy_quarantine_path(expected_stat, "e" * 32)
    Dir.mkdir(quarantine, 0o700)
    entry = File.join(quarantine, FileCopyService::COPY_QUARANTINE_ENTRY)
    File.binwrite(entry, "replacement")
    stale_time = Time.now - FileCopyService::COPY_QUARANTINE_STALE_AGE - 60
    File.utime(stale_time, stale_time, quarantine)

    FileCopyService.cleanup_interrupted_copies(@dest_dir, root: @dest_dir)

    assert File.directory?(quarantine)
    assert_equal "replacement", File.binread(entry)
    assert_equal "expected", File.binread(expected)
  end

  test "cleanup raises and retains a mismatch when no-replace restoration is unsupported" do
    destination = File.join(@dest_dir, "hardlinked.txt")
    displaced = File.join(@dest_dir, "displaced-verified-link")
    real_rename = FileCopyService.method(:native_renameat)
    swapped = false

    racing_rename = lambda do |source_fd, source_name, destination_fd, destination_name|
      if !swapped && source_name.match?(/\A\.shelfarr-copy-.*\.tmp\z/) &&
          destination_name == FileCopyService::COPY_QUARANTINE_ENTRY
        swapped = true
        temporary = File.join(@dest_dir, source_name)
        File.rename(temporary, displaced)
        File.binwrite(temporary, "retained replacement")
      end
      real_rename.call(source_fd, source_name, destination_fd, destination_name)
    end

    error = FileCopyService.stub(:native_renameat, racing_rename) do
      FileCopyService.stub(:native_rename_noreplace, false) do
        assert_raises(FileCopyService::UnsafePathError) do
          FileCopyService.hardlink_noreplace(
            @src_file,
            destination,
            root: @dest_dir,
            source_root: nil
          )
        end
      end
    end

    quarantine = Dir.glob(File.join(@dest_dir, ".shelfarr-copy-quarantine-*"))
    assert_match(/retained in quarantine/, error.message)
    assert_equal 1, quarantine.size
    assert_equal "retained replacement",
      File.binread(File.join(quarantine.sole, FileCopyService::COPY_QUARANTINE_ENTRY))
    assert_equal "test content", File.binread(displaced)
  end

  test "cleanup raises and retains a mismatch when the original path becomes occupied" do
    destination = File.join(@dest_dir, "hardlinked.txt")
    displaced = File.join(@dest_dir, "displaced-verified-link")
    occupied = nil
    real_rename = FileCopyService.method(:native_renameat)
    swapped = false

    racing_rename = lambda do |source_fd, source_name, destination_fd, destination_name|
      if !swapped && source_name.match?(/\A\.shelfarr-copy-.*\.tmp\z/) &&
          destination_name == FileCopyService::COPY_QUARANTINE_ENTRY
        swapped = true
        temporary = File.join(@dest_dir, source_name)
        File.rename(temporary, displaced)
        File.binwrite(temporary, "quarantined replacement")
        result = real_rename.call(source_fd, source_name, destination_fd, destination_name)
        File.binwrite(temporary, "original-path winner")
        occupied = temporary
        result
      else
        real_rename.call(source_fd, source_name, destination_fd, destination_name)
      end
    end

    error = with_link_publication_fallback(destination) do
      FileCopyService.stub(:native_renameat, racing_rename) do
        assert_raises(FileCopyService::UnsafePathError) do
          FileCopyService.hardlink_noreplace(
            @src_file,
            destination,
            root: @dest_dir,
            source_root: nil
          )
        end
      end
    end

    quarantine = Dir.glob(File.join(@dest_dir, ".shelfarr-copy-quarantine-*"))
    assert_match(/original path is occupied/, error.message)
    assert_equal "original-path winner", File.binread(occupied)
    assert_equal 1, quarantine.size
    assert_equal "quarantined replacement",
      File.binread(File.join(quarantine.sole, FileCopyService::COPY_QUARANTINE_ENTRY))
    assert_equal "test content", File.binread(displaced)
  end

  test "hardlink_noreplace rejects a source pathname swap before final publication" do
    destination = File.join(@dest_dir, "hardlinked.txt")
    displaced_source = File.join(@tmp_dir, "pinned-source.txt")
    real_linkat = FileCopyService.method(:native_linkat)
    first_link = true

    racing_link = lambda do |source_fd, source_name, destination_fd, destination_name|
      if first_link
        first_link = false
        File.rename(@src_file, displaced_source)
        File.binwrite(@src_file, "replacement source")
      end
      real_linkat.call(source_fd, source_name, destination_fd, destination_name)
    end

    FileCopyService.stub(:native_linkat, racing_link) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.hardlink_noreplace(
          @src_file,
          destination,
          root: @dest_dir,
          source_root: nil
        )
      end
    end

    assert_not File.exist?(destination)
    assert_equal "replacement source", File.binread(@src_file)
    assert_equal "test content", File.binread(displaced_source)
    retained_temp = Dir.glob(File.join(@dest_dir, ".shelfarr-copy-*.tmp")).sole
    assert_equal "replacement source", File.binread(retained_temp)
    assert_equal 1, Dir.glob(File.join(@dest_dir, ".shelfarr-copy-*.lock")).size
  end

  test "hardlink_noreplace detects a destination ancestor swap before final publication" do
    nested = File.join(@dest_dir, "nested")
    moved = File.join(@dest_dir, "pinned-nested")
    outside = File.join(@tmp_dir, "outside")
    destination = File.join(nested, "hardlinked.txt")
    FileUtils.mkdir_p(nested)
    FileUtils.mkdir_p(outside)
    real_linkat = FileCopyService.method(:native_linkat)
    first_link = true

    racing_link = lambda do |source_fd, source_name, destination_fd, destination_name|
      if first_link
        first_link = false
        File.rename(nested, moved)
        File.symlink(outside, nested)
      end
      real_linkat.call(source_fd, source_name, destination_fd, destination_name)
    end

    FileCopyService.stub(:native_linkat, racing_link) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.hardlink_noreplace(
          @src_file,
          destination,
          root: @dest_dir,
          source_root: nil
        )
      end
    end

    assert_empty Dir.children(moved)
    assert_empty Dir.children(outside)
    assert_equal 1, File.stat(@src_file).nlink
  end

  test "hardlink_noreplace preserves the stable manifest of a snapshotted source" do
    source_root_path = File.join(@tmp_dir, "download")
    source = File.join(source_root_path, "chapter.mp3")
    destination = File.join(@dest_dir, "chapter.mp3")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(source, "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    expected_manifest = snapshot.entries.fetch("chapter.mp3")

    FileCopyService.hardlink_noreplace(
      source,
      destination,
      root: @dest_dir,
      source_root: snapshot
    )

    current_stat = File.stat(source)
    current_stable_manifest = [
      current_stat.dev,
      current_stat.ino,
      :file,
      current_stat.size,
      current_stat.mtime.to_r,
      current_stat.mode & 0o7777
    ]
    expected_stable_manifest = [ *expected_manifest.first(5), expected_manifest.fetch(6) ]
    assert_equal expected_stable_manifest, current_stable_manifest
    assert_equal [ current_stat.dev, current_stat.ino ],
      [ File.stat(destination).dev, File.stat(destination).ino ]
    assert_equal 2, current_stat.nlink
  end

  test "hardlink_noreplace imports two snapshotted source names for one inode" do
    source_root_path = File.join(@tmp_dir, "download")
    first_source = File.join(source_root_path, "chapter-one.mp3")
    second_source = File.join(source_root_path, "chapter-two.mp3")
    first_destination = File.join(@dest_dir, "chapter-one.mp3")
    second_destination = File.join(@dest_dir, "chapter-two.mp3")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(first_source, "shared chapter")
    File.link(first_source, second_source)
    snapshot = FileCopyService.snapshot_source_root(source_root_path)

    FileCopyService.hardlink_noreplace(
      first_source,
      first_destination,
      root: @dest_dir,
      source_root: snapshot
    )
    FileCopyService.hardlink_noreplace(
      second_source,
      second_destination,
      root: @dest_dir,
      source_root: snapshot
    )

    identities = [ first_source, second_source, first_destination, second_destination ].map do |path|
      stat = File.stat(path)
      [ stat.dev, stat.ino ]
    end
    assert_equal 1, identities.uniq.size
    assert_equal 4, File.stat(first_source).nlink
  end

  test "hardlink_noreplace imports one snapshotted source path more than once" do
    source_root_path = File.join(@tmp_dir, "download")
    source = File.join(source_root_path, "chapter.mp3")
    first_destination = File.join(@dest_dir, "chapter-one.mp3")
    second_destination = File.join(@dest_dir, "chapter-two.mp3")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(source, "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)

    [ first_destination, second_destination ].each do |destination|
      FileCopyService.hardlink_noreplace(
        source,
        destination,
        root: @dest_dir,
        source_root: snapshot
      )
    end

    source_identity = [ File.stat(source).dev, File.stat(source).ino ]
    assert_equal source_identity, [ File.stat(first_destination).dev, File.stat(first_destination).ino ]
    assert_equal source_identity, [ File.stat(second_destination).dev, File.stat(second_destination).ino ]
    assert_equal 3, File.stat(source).nlink
  end

  test "hardlink reconciliation remains valid after EEXIST temp cleanup" do
    source_root_path = File.join(@tmp_dir, "download")
    source = File.join(source_root_path, "chapter.mp3")
    occupied = File.join(@dest_dir, "occupied.mp3")
    fallback_destination = File.join(@dest_dir, "fallback-copy.mp3")
    retry_destination = File.join(@dest_dir, "retry.mp3")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(source, "chapter")
    File.binwrite(occupied, "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)

    assert_raises(Errno::EEXIST) do
      FileCopyService.hardlink_noreplace(
        source,
        occupied,
        root: @dest_dir,
        source_root: snapshot
      )
    end
    assert FileCopyService.same_file_content?(
      source,
      occupied,
      root: @dest_dir,
      source_root: snapshot,
      hardlink_mode: true
    )
    FileCopyService.cp_noreplace(
      source,
      fallback_destination,
      root: @dest_dir,
      source_root: snapshot,
      hardlink_mode: true
    )

    FileCopyService.hardlink_noreplace(
      source,
      retry_destination,
      root: @dest_dir,
      source_root: snapshot
    )

    assert_equal "chapter", File.binread(occupied)
    assert_equal "chapter", File.binread(fallback_destination)
    assert_not_equal [ File.stat(source).dev, File.stat(source).ino ],
      [ File.stat(fallback_destination).dev, File.stat(fallback_destination).ino ]
    assert_equal [ File.stat(source).dev, File.stat(source).ino ],
      [ File.stat(retry_destination).dev, File.stat(retry_destination).ino ]
    assert_equal 2, File.stat(source).nlink
  end

  test "cp_noreplace keeps strict snapshots by default and permits hardlink fallback validation" do
    source_root_path = File.join(@tmp_dir, "download")
    source = File.join(source_root_path, "chapter.mp3")
    strict_destination = File.join(@dest_dir, "strict.mp3")
    fallback_destination = File.join(@dest_dir, "fallback.mp3")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(source, "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    entries = snapshot.entries.transform_values(&:dup)
    entries.fetch("chapter.mp3")[5] -= 1
    stale_ctime_snapshot = FileCopyService::SourceRoot.new(
      **snapshot.to_h.merge(entries: entries.freeze)
    ).freeze

    assert_raises(Errno::ESTALE) do
      FileCopyService.cp_noreplace(
        source,
        strict_destination,
        root: @dest_dir,
        source_root: stale_ctime_snapshot
      )
    end
    FileCopyService.cp_noreplace(
      source,
      fallback_destination,
      root: @dest_dir,
      source_root: stale_ctime_snapshot,
      hardlink_mode: true
    )

    assert_not File.exist?(strict_destination)
    assert_equal "chapter", File.binread(fallback_destination)
    assert_not_equal [ File.stat(source).dev, File.stat(source).ino ],
      [ File.stat(fallback_destination).dev, File.stat(fallback_destination).ino ]
  end

  test "hardlink_noreplace rejects source mode mutation from its stable snapshot" do
    source_root_path = File.join(@tmp_dir, "download")
    source = File.join(source_root_path, "chapter.mp3")
    first_destination = File.join(@dest_dir, "chapter-one.mp3")
    second_destination = File.join(@dest_dir, "chapter-two.mp3")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(source, "chapter")
    File.chmod(0o644, source)
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    FileCopyService.hardlink_noreplace(
      source,
      first_destination,
      root: @dest_dir,
      source_root: snapshot
    )
    File.chmod(0o600, source)

    assert_raises(Errno::ESTALE) do
      FileCopyService.hardlink_noreplace(
        source,
        second_destination,
        root: @dest_dir,
        source_root: snapshot
      )
    end

    assert_not File.exist?(second_destination)
    assert_equal 0o600, File.stat(first_destination).mode & 0o7777
    assert_equal [ "chapter-one.mp3" ], Dir.children(@dest_dir)
  end

  test "hardlink_noreplace detects stable source fields changed after publication" do
    destination = File.join(@dest_dir, "hardlinked.txt")
    real_validate = FileCopyService.method(:validate_published_child!)

    mutating_validate = lambda do |*args, **kwargs|
      result = real_validate.call(*args, **kwargs)
      stat = File.stat(@src_file)
      File.binwrite(@src_file, "mutated source bytes")
      File.utime(stat.atime, stat.mtime + 2, @src_file)
      result
    end

    FileCopyService.stub(:validate_published_child!, mutating_validate) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.hardlink_noreplace(
          @src_file,
          destination,
          root: @dest_dir,
          source_root: nil
        )
      end
    end

    assert_equal [ File.stat(@src_file).dev, File.stat(@src_file).ino ],
      [ File.stat(destination).dev, File.stat(destination).ino ]
    assert_equal "mutated source bytes", File.binread(destination)
    assert_equal [ "hardlinked.txt" ], Dir.children(@dest_dir)
  end

  test "cp_io_noreplace publishes from the caller's pinned descriptor" do
    destination = File.join(@dest_dir, "descriptor-output.txt")

    File.open(@src_file, File::RDONLY | File::NOFOLLOW) do |source|
      FileCopyService.cp_io_noreplace(source, destination, root: @dest_dir)
    end

    assert_equal "test content", File.binread(destination)
    assert_equal 0o640, File.stat(destination).mode & 0o777
  end

  test "same_file_identity returns true for the same inode" do
    destination = File.join(@dest_dir, "hardlink.txt")
    File.link(@src_file, destination)

    assert FileCopyService.same_file_identity?(
      @src_file,
      destination,
      root: @dest_dir,
      source_root: nil
    )
  end

  test "same_file_identity returns false for independent identical content" do
    destination = File.join(@dest_dir, "copy.txt")
    File.binwrite(destination, "test content")

    assert_not FileCopyService.same_file_identity?(
      @src_file,
      destination,
      root: @dest_dir,
      source_root: nil
    )
  end

  test "same_file_identity returns false for missing symlink and unsafe destinations" do
    missing = File.join(@dest_dir, "missing.txt")
    symlink = File.join(@dest_dir, "symlink.txt")
    directory = File.join(@dest_dir, "directory")
    File.symlink(@src_file, symlink)
    FileUtils.mkdir_p(directory)

    [ missing, symlink, directory ].each do |destination|
      assert_not RemoteResult.succeeded?(FileCopyService.same_file_identity?(
        @src_file,
        destination,
        root: @dest_dir,
        source_root: nil
      ))
    end
  end

  test "same_file_identity uses hardlink-stable snapshot validation after link-count changes" do
    source_root_path = File.join(@tmp_dir, "download")
    source = File.join(source_root_path, "chapter.mp3")
    destination = File.join(@dest_dir, "chapter.mp3")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(source, "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    File.link(source, destination)

    assert FileCopyService.same_file_identity?(
      source,
      destination,
      root: @dest_dir,
      source_root: snapshot,
      hardlink_mode: true
    )
  end

  test "same_file_identity rejects a destination pathname swap during revalidation" do
    destination = File.join(@dest_dir, "hardlink.txt")
    displaced = File.join(@dest_dir, "displaced-hardlink.txt")
    File.link(@src_file, destination)
    real_open = FileCopyService.method(:with_pinned_regular_child)
    destination_opens = 0

    swapping_open = lambda do |parent, basename, &operation|
      result = real_open.call(parent, basename, &operation)
      if basename == File.basename(destination)
        destination_opens += 1
        if destination_opens == 1
          File.rename(destination, displaced)
          File.binwrite(destination, "replacement")
        end
      end
      result
    end

    FileCopyService.stub(:with_pinned_regular_child, swapping_open) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.same_file_identity?(
          @src_file,
          destination,
          root: @dest_dir,
          source_root: nil
        )
      end
    end

    assert_equal "replacement", File.binread(destination)
    assert_equal "test content", File.binread(displaced)
  end

  test "secure_library_file_mode accepts a private copy at the configured mode" do
    SettingsService.set(:library_import_file_mode, "0664")
    destination = File.join(@dest_dir, "chapter.mp3")
    File.binwrite(destination, "chapter")
    File.chmod(0o664, destination)

    assert FileCopyService.secure_library_file_mode?(destination, root: @dest_dir)

    linked = File.join(@dest_dir, "chapter-link.mp3")
    File.link(destination, linked)
    assert_not RemoteResult.succeeded?(
      FileCopyService.secure_library_file_mode?(destination, root: @dest_dir)
    )
    assert_equal 0o664, File.stat(destination).mode & 0o777

    File.unlink(linked)
    File.chmod(0o640, destination)
    assert FileCopyService.secure_library_file_mode?(destination, root: @dest_dir)

    File.chmod(0o644, destination)
    assert_not RemoteResult.succeeded?(
      FileCopyService.secure_library_file_mode?(destination, root: @dest_dir)
    )
  end

  test "hardlink verification accepts a private copy at the configured mode" do
    SettingsService.set(:library_import_file_mode, "0664")
    destination = File.join(@dest_dir, "chapter.mp3")
    FileUtils.cp(@src_file, destination)
    File.chmod(0o664, destination)
    source_mode = File.stat(@src_file).mode & 0o777

    snapshot = FileCopyService.verified_library_file_snapshot(
      @src_file,
      destination,
      root: @dest_dir,
      hardlink_mode: true
    )

    assert snapshot
    assert_equal 0o664, File.stat(destination).mode & 0o777
    assert_equal source_mode, File.stat(@src_file).mode & 0o777

    File.link(destination, File.join(@dest_dir, "chapter-link.mp3"))
    shared = FileCopyService.verified_library_file_snapshot(
      @src_file,
      destination,
      root: @dest_dir,
      hardlink_mode: true
    )

    assert_nil shared
    assert_equal 0o664, File.stat(destination).mode & 0o777
    assert_equal source_mode, File.stat(@src_file).mode & 0o777
  end

  test "secure_library_file_mode checks a pinned revalidated regular file" do
    destination = File.join(@dest_dir, "library.txt")
    symlink = File.join(@dest_dir, "library-link.txt")
    File.binwrite(destination, "library")
    File.chmod(FileCopyService::LIBRARY_FILE_MODE, destination)
    File.symlink(destination, symlink)

    assert FileCopyService.secure_library_file_mode?(destination, root: @dest_dir)
    assert_not RemoteResult.succeeded?(FileCopyService.secure_library_file_mode?(symlink, root: @dest_dir))
    File.chmod(0o644, destination)
    assert_not RemoteResult.succeeded?(FileCopyService.secure_library_file_mode?(destination, root: @dest_dir))
  end

  test "secure_library_file_mode rejects a broad collision when a mode probe remains private" do
    destination = File.join(@dest_dir, "independent-copy.txt")
    File.binwrite(destination, "independent bytes")
    File.chmod(0o644, destination)

    FileCopyService.stub(:native_fchmod, ->(*) { raise Errno::EOPNOTSUPP }) do
      assert_not FileCopyService.secure_library_file_mode?(destination, root: @dest_dir)
    end

    assert_equal 0o644, File.stat(destination).mode & 0o7777
    assert_empty Dir.children(@dest_dir) - [ "independent-copy.txt" ]
  end

  test "hardlink verification rejects a broad collision when a mode probe remains private" do
    destination = File.join(@dest_dir, "independent-copy.txt")
    FileUtils.cp(@src_file, destination)
    File.chmod(0o644, destination)

    snapshot = FileCopyService.stub(:native_fchmod, ->(*) { raise Errno::EOPNOTSUPP }) do
      FileCopyService.verified_library_file_snapshot(
        @src_file,
        destination,
        root: @dest_dir,
        hardlink_mode: true
      )
    end

    assert_nil snapshot
    assert_equal 0o644, File.stat(destination).mode & 0o7777
    assert_empty Dir.children(@dest_dir) - [ "independent-copy.txt" ]
  end

  test "secure_library_file_mode rejects a destination swap during revalidation" do
    destination = File.join(@dest_dir, "library.txt")
    displaced = File.join(@dest_dir, "displaced-library.txt")
    File.binwrite(destination, "library")
    File.chmod(FileCopyService::LIBRARY_FILE_MODE, destination)
    real_open = FileCopyService.method(:with_pinned_regular_child)
    destination_opens = 0

    swapping_open = lambda do |parent, basename, &operation|
      result = real_open.call(parent, basename, &operation)
      if basename == File.basename(destination)
        destination_opens += 1
        if destination_opens == 1
          File.rename(destination, displaced)
          File.binwrite(destination, "replacement")
          File.chmod(FileCopyService::LIBRARY_FILE_MODE, destination)
        end
      end
      result
    end

    FileCopyService.stub(:with_pinned_regular_child, swapping_open) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.secure_library_file_mode?(destination, root: @dest_dir)
      end
    end

    assert_equal "replacement", File.binread(destination)
    assert_equal "library", File.binread(displaced)
  end

  test "same_io_content compares against a pinned destination and restores source position" do
    destination = File.join(@dest_dir, "descriptor-output.txt")
    File.binwrite(destination, "test content")

    File.open(@src_file, "rb") do |source|
      source.seek(3)
      assert FileCopyService.same_io_content?(source, destination, root: @dest_dir)
      assert_equal 3, source.pos

      File.binwrite(destination, "other content")
      assert_not FileCopyService.same_io_content?(source, destination, root: @dest_dir)
      assert_equal 3, source.pos
    end
  end

  test "open_pinned_regular_file retains the authorized descriptor after pathname replacement" do
    stat = File.stat(@src_file)
    pinned = FileCopyService.open_pinned_regular_file(
      @src_file,
      root: @tmp_dir,
      expected_device: stat.dev,
      expected_inode: stat.ino
    )
    displaced = File.join(@tmp_dir, "authorized-source.txt")
    outside = File.join(@tmp_dir, "outside.txt")
    File.binwrite(outside, "replacement bytes")
    File.rename(@src_file, displaced)
    File.symlink(outside, @src_file)

    assert_equal "test content", pinned.read
  ensure
    pinned&.close
  end

  test "open_pinned_regular_file rejects a replacement installed before open" do
    stat = File.stat(@src_file)
    replacement = File.join(@tmp_dir, "replacement-source.txt")
    File.binwrite(replacement, "replacement bytes")
    replacement_stat = File.stat(replacement)
    assert_not_equal [ stat.dev, stat.ino ], [ replacement_stat.dev, replacement_stat.ino ]
    File.rename(replacement, @src_file)

    assert_raises(Errno::ESTALE) do
      FileCopyService.open_pinned_regular_file(
        @src_file,
        root: @tmp_dir,
        expected_device: stat.dev,
        expected_inode: stat.ino
      )
    end
  end

  test "nonblocking private lock admission returns without changing persistent lock identity" do
    lock_path = File.join(@dest_dir, ".archive-build-slot-00")
    entered = Queue.new
    release = Queue.new
    holder = Thread.new do
      FileCopyService.with_private_lock(lock_path, root: @dest_dir) do
        entered << true
        release.pop
      end
    end
    entered.pop
    identity = File.stat(lock_path)

    acquired = FileCopyService.with_private_lock(lock_path, root: @dest_dir, nonblock: true) do
      flunk "occupied admission slot must not run the operation"
    end

    assert_equal false, acquired
    assert_equal [ identity.dev, identity.ino ], [ File.stat(lock_path).dev, File.stat(lock_path).ino ]
  ensure
    release << true if release && holder&.alive?
    holder&.join
  end

  test "cp_noreplace rejects symbolic link and fifo sources without creating a final" do
    destination = File.join(@dest_dir, "output.txt")
    symlink = File.join(@tmp_dir, "source-link")
    fifo = File.join(@tmp_dir, "source-fifo")
    File.symlink(@src_file, symlink)
    File.mkfifo(fifo)

    assert_raises(FileCopyService::UnsafePathError) do
      FileCopyService.cp_noreplace(symlink, destination)
    end
    assert_raises(FileCopyService::UnsafePathError) do
      FileCopyService.cp_noreplace(fifo, destination)
    end
    assert_not File.exist?(destination)
  end

  test "cp_noreplace detects an ancestor swap and never publishes outside the pinned directory" do
    nested = File.join(@dest_dir, "nested")
    moved = File.join(@dest_dir, "pinned-original")
    outside = File.join(@tmp_dir, "outside")
    FileUtils.mkdir_p(nested)
    FileUtils.mkdir_p(outside)
    destination = File.join(nested, "output.txt")
    real_copy = FileCopyService.method(:copy_source_io)
    swapped = false

    FileCopyService.stub(:copy_source_io, ->(source, temporary) {
      real_copy.call(source, temporary)
      unless swapped
        swapped = true
        File.rename(nested, moved)
        File.symlink(outside, nested)
      end
    }) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
      end
    end

    assert_not File.exist?(File.join(outside, "output.txt"))
    assert_equal "test content", File.binread(File.join(moved, "output.txt"))
    assert_equal [ "output.txt" ], Dir.children(moved)
  end

  test "snapshotted source root rejects a swapped nested symlink" do
    source_root_path = File.join(@tmp_dir, "download")
    nested = File.join(source_root_path, "disc-one")
    moved = File.join(source_root_path, "original-disc-one")
    outside = File.join(@tmp_dir, "outside-source")
    FileUtils.mkdir_p(nested)
    FileUtils.mkdir_p(outside)
    File.binwrite(File.join(nested, "chapter.mp3"), "expected chapter")
    File.binwrite(File.join(outside, "chapter.mp3"), "outside bytes")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    File.rename(nested, moved)
    File.symlink(outside, nested)
    destination = File.join(@dest_dir, "chapter.mp3")

    assert_raises(FileCopyService::UnsafePathError, Errno::ESTALE) do
      FileCopyService.cp_noreplace(
        File.join(nested, "chapter.mp3"),
        destination,
        root: @dest_dir,
        source_root: snapshot
      )
    end

    assert_not File.exist?(destination)
    assert_equal "outside bytes", File.binread(File.join(outside, "chapter.mp3"))
  end

  test "source snapshots bound both entry count and directory depth" do
    source_root_path = File.join(@tmp_dir, "bounded-download")
    nested = File.join(source_root_path, "nested")
    FileUtils.mkdir_p(nested)
    File.binwrite(File.join(source_root_path, "one.mp3"), "one")
    File.binwrite(File.join(nested, "two.mp3"), "two")

    assert_raises(FileCopyService::UnsafePathError) do
      FileCopyService.snapshot_source_root(source_root_path, max_entries: 1)
    end
    assert_raises(FileCopyService::UnsafePathError) do
      FileCopyService.snapshot_source_root(source_root_path, max_depth: 0)
    end
  end

  test "source snapshots retain UTF-8 encoding for UTF-8 entry names" do
    source_root_path = File.join(@tmp_dir, "unicode-download")
    filename = "The Reverse Centaur’s Guide.mp3"
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(File.join(source_root_path, filename), "chapter")

    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    snapshotted_name = snapshot.entries.keys.fetch(0)

    assert_equal filename, snapshotted_name
    assert_equal Encoding::UTF_8, snapshotted_name.encoding
  end

  test "source snapshots reject invalid UTF-8 names in nested directories" do
    source_root_path = File.join(@tmp_dir, "invalid-name-download")
    nested = File.join(source_root_path, "nested")
    invalid_filename = "chapter-\xFF.mp3".b
    FileUtils.mkdir_p(nested)
    begin
      File.binwrite(File.join(nested, invalid_filename), "chapter")
    rescue Errno::EILSEQ
      skip "host filesystem rejects invalid UTF-8 filenames"
    end

    error = assert_raises(FileCopyService::UnsafePathError) do
      FileCopyService.snapshot_source_root(source_root_path)
    end

    assert_match(/not valid UTF-8/, error.message)
  end

  test "snapshotted source root rejects a same-path file replacement" do
    source_root_path = File.join(@tmp_dir, "download")
    FileUtils.mkdir_p(source_root_path)
    source_file = File.join(source_root_path, "chapter.mp3")
    File.binwrite(source_file, "expected chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    original_stat = File.stat(source_file)
    replacement = File.join(source_root_path, "replacement-chapter.mp3")
    File.binwrite(replacement, "replacement bytes")
    replacement_stat = File.stat(replacement)
    assert_not_equal [ original_stat.dev, original_stat.ino ], [ replacement_stat.dev, replacement_stat.ino ]
    File.rename(replacement, source_file)
    destination = File.join(@dest_dir, "chapter.mp3")

    assert_raises(Errno::ESTALE) do
      FileCopyService.cp_noreplace(
        source_file,
        destination,
        root: @dest_dir,
        source_root: snapshot
      )
    end
    assert_not File.exist?(destination)
  end

  test "snapshotted source root rejects in-place content mutation" do
    source_root_path = File.join(@tmp_dir, "download")
    FileUtils.mkdir_p(source_root_path)
    source_file = File.join(source_root_path, "chapter.mp3")
    File.binwrite(source_file, "original chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    snapshotted_stat = File.stat(source_file)
    File.open(source_file, "r+b") { |file| file.write("mutated chapter") }
    File.utime(snapshotted_stat.atime, snapshotted_stat.mtime + 1, source_file)
    destination = File.join(@dest_dir, "chapter.mp3")

    assert_raises(Errno::ESTALE) do
      FileCopyService.cp_noreplace(
        source_file,
        destination,
        root: @dest_dir,
        source_root: snapshot
      )
    end
    assert_not File.exist?(destination)
  end

  test "remove_source_file retains an in-place mutation after snapshot" do
    snapshot = FileCopyService.snapshot_source_file(@src_file)
    File.binwrite(@src_file, "changed source contents")

    assert_not FileCopyService.remove_source_file(snapshot)
    assert_equal "changed source contents", File.binread(@src_file)
  end

  test "remove_source_file retains a same-size rewrite that leaves file_manifest_entry unchanged" do
    assert_remove_source_file_retains_same_size_rewrite!(@src_file, "other bytes!")
  end

  test "cp_noreplace rejects a snapshotted source root same-size rewrite when file_manifest_entry is unchanged" do
    source_root_path = File.join(@tmp_dir, "download")
    source = File.join(source_root_path, "chapter.mp3")
    destination = File.join(@dest_dir, "chapter.mp3")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(source, "chapter-bytes")
    replacement = "mutated-bytes"
    snapshot = nil

    with_unchanged_source_metadata(source) do
      snapshot = FileCopyService.snapshot_source_root(source_root_path)
      rewrite_in_place!(source, replacement)
      assert_equal snapshot.entries.fetch("chapter.mp3").first(7), file_stat_manifest(source)

      assert_raises(Errno::ESTALE) do
        FileCopyService.cp_noreplace(
          source,
          destination,
          root: @dest_dir,
          source_root: snapshot
        )
      end
    end
    assert_not File.exist?(destination)
    assert_equal replacement, File.binread(source)
  end

  test "remove_source_tree retains a same-size rewrite that leaves file_manifest_entry unchanged" do
    source_root_path = File.join(@tmp_dir, "download")
    source = File.join(source_root_path, "chapter.mp3")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(source, "chapter-bytes")
    replacement = "mutated-bytes"
    snapshot = nil

    with_unchanged_source_metadata(source) do
      snapshot = FileCopyService.snapshot_source_root(source_root_path)
      rewrite_in_place!(source, replacement)
      assert_equal snapshot.entries.fetch("chapter.mp3").first(7), file_stat_manifest(source)

      assert_not FileCopyService.remove_source_tree(snapshot)
    end
    assert_equal replacement, File.binread(source)
    assert_equal Digest::SHA256.hexdigest("chapter-bytes"), snapshot.entries.fetch("chapter.mp3")[7]
  end

  test "hardlink_noreplace rejects a same-size rewrite that leaves file_manifest_entry unchanged" do
    source_root_path = File.join(@tmp_dir, "download")
    source = File.join(source_root_path, "chapter.mp3")
    destination = File.join(@dest_dir, "chapter.mp3")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(source, "chapter-bytes")
    replacement = "mutated-bytes"
    snapshot = nil

    with_unchanged_source_metadata(source) do
      snapshot = FileCopyService.snapshot_source_root(source_root_path)
      rewrite_in_place!(source, replacement)
      assert_equal snapshot.entries.fetch("chapter.mp3").first(7), file_stat_manifest(source)

      assert_raises(Errno::ESTALE) do
        FileCopyService.hardlink_noreplace(
          source,
          destination,
          root: @dest_dir,
          source_root: snapshot
        )
      end
    end
    assert_not File.exist?(destination)
    assert_equal replacement, File.binread(source)
    assert_equal 1, File.stat(source).nlink
  end

  test "remove_source_file restores a replacement that wins before quarantine" do
    snapshot = FileCopyService.snapshot_source_file(@src_file)
    displaced = File.join(@tmp_dir, "original-source")
    real_rename = FileCopyService.method(:native_renameat)
    swapped = false

    racing_rename = lambda do |source_fd, source_name, destination_fd, destination_name|
      if !swapped && source_name == File.basename(@src_file) &&
          destination_name == FileCopyService::COPY_QUARANTINE_ENTRY
        swapped = true
        File.rename(@src_file, displaced)
        File.binwrite(@src_file, "replacement bytes")
      end
      real_rename.call(source_fd, source_name, destination_fd, destination_name)
    end

    FileCopyService.stub(:native_renameat, racing_rename) do
      assert_not FileCopyService.remove_source_file(snapshot)
    end

    assert_equal "replacement bytes", File.binread(@src_file)
    assert_equal "test content", File.binread(displaced)
  end

  test "remove_source_file restores its source when quarantine unlink fails" do
    snapshot = FileCopyService.snapshot_source_file(@src_file)
    real_unlink = FileCopyService.method(:native_unlinkat)

    unlinking = lambda do |directory_fd, basename, flags = 0|
      raise Errno::EIO if basename == FileCopyService::COPY_QUARANTINE_ENTRY

      real_unlink.call(directory_fd, basename, flags)
    end

    FileCopyService.stub(:native_unlinkat, unlinking) do
      assert_raises(Errno::EIO) { FileCopyService.remove_source_file(snapshot) }
    end

    assert_equal "test content", File.binread(@src_file)
    assert_empty Dir.glob(File.join(@tmp_dir, ".shelfarr-source-quarantine-*"))
  end

  test "remove_source_file recovers a root-squashed source quarantine after a hard interruption" do
    snapshot = FileCopyService.snapshot_source_file(@src_file)
    real_unlink = FileCopyService.method(:native_unlinkat)
    interrupted = false

    unlinking = lambda do |directory_fd, basename, flags = 0|
      if !interrupted && basename == FileCopyService::COPY_QUARANTINE_ENTRY
        interrupted = true
        raise Interrupt, "simulated hard interruption"
      end

      real_unlink.call(directory_fd, basename, flags)
    end

    FileCopyService.stub(:native_unlinkat, unlinking) do
      assert_raises(Interrupt) { FileCopyService.remove_source_file(snapshot) }
    end
    assert_not File.exist?(@src_file)
    quarantine = Dir.glob(File.join(@tmp_dir, ".shelfarr-source-quarantine-*")).sole
    chown_for_root_squash(quarantine)

    with_root_squashed_creation(@tmp_dir) do
      assert FileCopyService.remove_source_file(snapshot)
    end
    assert_empty Dir.glob(File.join(@tmp_dir, ".shelfarr-source-quarantine-*"))
  end

  test "remove_source_file reports a source retained in quarantine behind a replacement" do
    destination = File.join(@dest_dir, "verified-quarantine.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    destination_snapshot = FileCopyService.verified_library_file_snapshot(
      @src_file,
      destination,
      root: @dest_dir,
      require_durable: true
    )
    source_snapshot = FileCopyService.snapshot_source_file(@src_file)
    real_unlink = FileCopyService.method(:native_unlinkat)
    interrupted = false

    unlinking = lambda do |directory_fd, basename, flags = 0|
      if !interrupted && basename == FileCopyService::COPY_QUARANTINE_ENTRY
        interrupted = true
        raise Interrupt, "simulated hard interruption"
      end

      real_unlink.call(directory_fd, basename, flags)
    end
    FileCopyService.stub(:native_unlinkat, unlinking) do
      assert_raises(Interrupt) do
        FileCopyService.remove_source_file(
          source_snapshot,
          destination_snapshot: destination_snapshot
        )
      end
    end

    replacement = File.join(@tmp_dir, "replacement.txt")
    File.binwrite(replacement, "replacement source")
    File.symlink(replacement, @src_file)
    File.binwrite(destination, "changed destination")
    quarantine = Dir.glob(File.join(@tmp_dir, ".shelfarr-source-quarantine-*")).sole
    chown_for_root_squash(quarantine)

    with_root_squashed_creation(@tmp_dir) do
      assert_not FileCopyService.remove_source_file(
        source_snapshot,
        destination_snapshot: destination_snapshot
      )
      assert FileCopyService.source_file_quarantined?(source_snapshot)
    end
    assert_equal "replacement source", File.binread(@src_file)
  end

  test "remove_source_file does not report success when its snapshotted parent moved" do
    parent = File.join(@tmp_dir, "source-parent")
    displaced = File.join(@tmp_dir, "displaced-source-parent")
    FileUtils.mkdir_p(parent)
    source = File.join(parent, "book.epub")
    File.binwrite(source, "source bytes")
    snapshot = FileCopyService.snapshot_source_file(source)
    File.rename(parent, displaced)

    assert_not RemoteResult.succeeded?(FileCopyService.remove_source_file(snapshot))
    assert_equal "source bytes", File.binread(File.join(displaced, "book.epub"))
  end

  test "remove_source_file restores a quarantined source when its destination changed" do
    destination = File.join(@dest_dir, "verified.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    destination_snapshot = FileCopyService.verified_library_file_snapshot(
      @src_file,
      destination,
      root: @dest_dir,
      require_durable: true
    )
    source_snapshot = FileCopyService.snapshot_source_file(@src_file)
    File.binwrite(destination, "changed bytes")

    assert_not FileCopyService.remove_source_file(
      source_snapshot,
      destination_snapshot: destination_snapshot
    )

    assert_equal "test content", File.binread(@src_file)
    assert_equal "changed bytes", File.binread(destination)
  end

  test "remove_source_file retains its source when the verified destination disappears" do
    destination = File.join(@dest_dir, "published-missing.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    destination_snapshot = FileCopyService.verified_library_file_snapshot(
      @src_file,
      destination,
      root: @dest_dir,
      require_durable: true
    )
    source_snapshot = FileCopyService.snapshot_source_file(@src_file)
    File.unlink(destination)

    assert_not FileCopyService.remove_source_file(
      source_snapshot,
      destination_snapshot: destination_snapshot
    )
    assert_equal "test content", File.binread(@src_file)
    assert_not File.exist?(destination)
    assert_empty Dir.glob(File.join(@tmp_dir, ".shelfarr-source-quarantine-*"))
  end

  test "remove_source_file retains a quarantined source when its verified destination disappears" do
    destination = File.join(@dest_dir, "published-quarantine.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    destination_snapshot = FileCopyService.verified_library_file_snapshot(
      @src_file,
      destination,
      root: @dest_dir,
      require_durable: true
    )
    source_snapshot = FileCopyService.snapshot_source_file(@src_file)
    real_unlink = FileCopyService.method(:native_unlinkat)
    interrupted = false

    unlinking = lambda do |directory_fd, basename, flags = 0|
      if !interrupted && basename == FileCopyService::COPY_QUARANTINE_ENTRY
        interrupted = true
        raise Interrupt, "simulated hard interruption"
      end

      real_unlink.call(directory_fd, basename, flags)
    end

    FileCopyService.stub(:native_unlinkat, unlinking) do
      assert_raises(Interrupt) do
        FileCopyService.remove_source_file(
          source_snapshot,
          destination_snapshot: destination_snapshot
        )
      end
    end
    File.unlink(destination)

    assert_not FileCopyService.remove_source_file(
      source_snapshot,
      destination_snapshot: destination_snapshot
    )
    assert_equal "test content", File.binread(@src_file)
    assert_not File.exist?(destination)
    assert_empty Dir.glob(File.join(@tmp_dir, ".shelfarr-source-quarantine-*"))
  end

  test "remove_source_file validates the destination when the source is already missing" do
    destination = File.join(@dest_dir, "missing-source-destination.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    destination_snapshot = FileCopyService.verified_library_file_snapshot(
      @src_file,
      destination,
      root: @dest_dir,
      require_durable: true
    )
    source_snapshot = FileCopyService.snapshot_source_file(@src_file)
    File.unlink(@src_file)
    File.binwrite(destination, "changed destination")

    assert_not FileCopyService.remove_source_file(
      source_snapshot,
      destination_snapshot: destination_snapshot
    )
  end

  test "file snapshot validation rejects a destination replaced during fsync" do
    destination = File.join(@dest_dir, "sync-replaced-destination.txt")
    displaced = File.join(@dest_dir, "sync-displaced-destination.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    snapshot = FileCopyService.verified_library_file_snapshot(
      @src_file,
      destination,
      root: @dest_dir,
      require_durable: true
    )
    destination_identity = [ File.stat(destination).dev, File.stat(destination).ino ]
    real_sync = FileCopyService.method(:sync_io)
    replaced = false

    syncing = lambda do |io|
      result = real_sync.call(io)
      if !replaced && io.stat.file? && [ io.stat.dev, io.stat.ino ] == destination_identity
        replaced = true
        File.rename(destination, displaced)
        File.binwrite(destination, "replacement during fsync")
      end
      result
    end

    result = FileCopyService.stub(:sync_io, syncing) do
      FileCopyService.file_snapshot_current?(snapshot, require_durable: true)
    end

    assert replaced
    assert_not result
    assert_equal "replacement during fsync", File.binread(destination)
    assert_equal "test content", File.binread(displaced)
  end

  test "CIFS serverino mounts keep stable identities but treat timestamps as unstable" do
    skip "Linux mountinfo is required" unless RUBY_PLATFORM.include?("linux")

    with_mountinfo(cifs_serverino_mountinfo) do
      assert_not FileCopyService.send(:hardlink_identity_unreliable?, @dest_dir)
      assert FileCopyService.send(:unstable_file_timestamps?, @dest_dir)
    end
  end

  test "local filesystems keep strict timestamp identity checks" do
    assert_not FileCopyService.send(:unstable_file_timestamps?, @dest_dir)
  end

  test "unreadable mount metadata does not disable timestamp identity checks" do
    skip "Linux mountinfo is required" unless RUBY_PLATFORM.include?("linux")

    File.stub(:binread, ->(*) { raise Errno::ENOENT }) do
      assert FileCopyService.send(:hardlink_identity_unreliable?, @dest_dir)
      assert_not_equal true, FileCopyService.send(:unstable_file_timestamps?, @dest_dir)
    end
  end

  test "verified_library_file_snapshot rejects destination mtime/ctime settle on local filesystems" do
    destination = File.join(@dest_dir, "local-settling.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    destination_identity = [ File.stat(destination).dev, File.stat(destination).ino ]

    error = with_settling_destination_timestamps(destination) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.verified_library_file_snapshot(
          @src_file,
          destination,
          root: @dest_dir,
          require_durable: true
        )
      end
    end

    assert_match(/library file changed after content validation/, error.message)
    assert_equal destination_identity, [ File.stat(destination).dev, File.stat(destination).ino ]
    assert_equal "test content", File.binread(destination)
  end

  test "verified_library_file_snapshot tolerates CIFS mtime/ctime settle after content validation" do
    destination = File.join(@dest_dir, "cifs-settling.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    destination_stat = File.stat(destination)

    snapshot = FileCopyService.stub(:unstable_file_timestamps?, true) do
      with_settling_destination_timestamps(destination) do
        FileCopyService.verified_library_file_snapshot(
          @src_file,
          destination,
          root: @dest_dir,
          require_durable: true
        )
      end
    end

    settled = File.stat(destination)
    assert snapshot
    assert_equal [ destination_stat.dev, destination_stat.ino ], [ settled.dev, settled.ino ]
    assert_equal destination_stat.size, settled.size
    assert_not_equal destination_stat.mtime, settled.mtime
    assert_equal "test content", File.binread(destination)
    assert_equal FileCopyService.send(:file_manifest_entry, settled), snapshot.manifest
    assert_equal Digest::SHA256.hexdigest("test content"), snapshot.content_digest
    assert FileCopyService.file_snapshot_current?(snapshot, require_durable: true)
  end

  test "verified_library_file_snapshot rejects a same-size CIFS rewrite after content validation" do
    destination = File.join(@dest_dir, "cifs-rewritten.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    destination_identity = [ File.stat(destination).dev, File.stat(destination).ino ]

    error = FileCopyService.stub(:unstable_file_timestamps?, true) do
      with_settling_destination_timestamps(destination, rewrite: "TEST CONTENT") do
        assert_raises(Errno::ESTALE) do
          FileCopyService.verified_library_file_snapshot(
            @src_file,
            destination,
            root: @dest_dir,
            require_durable: true
          )
        end
      end
    end

    assert_match(/library file changed after content validation/, error.message)
    assert_equal destination_identity, [ File.stat(destination).dev, File.stat(destination).ino ]
    assert_equal "TEST CONTENT", File.binread(destination)
  end

  test "verified_library_file_snapshot still rejects a replaced destination on CIFS" do
    destination = File.join(@dest_dir, "cifs-replaced.txt")
    displaced = File.join(@dest_dir, "cifs-displaced.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    real_open = FileCopyService.method(:with_pinned_regular_child)
    destination_basename = File.basename(destination)
    destination_opens = 0

    replacing_open = lambda do |parent, basename, writable: false, &operation|
      result = real_open.call(parent, basename, writable: writable, &operation)
      if basename == destination_basename
        destination_opens += 1
        if destination_opens == 1
          File.rename(destination, displaced)
          File.binwrite(destination, "test content")
          File.chmod(FileCopyService::LIBRARY_FILE_MODE, destination)
        end
      end
      result
    end

    FileCopyService.stub(:unstable_file_timestamps?, true) do
      FileCopyService.stub(:with_pinned_regular_child, replacing_open) do
        assert_raises(Errno::ESTALE) do
          FileCopyService.verified_library_file_snapshot(
            @src_file,
            destination,
            root: @dest_dir,
            require_durable: true
          )
        end
      end
    end

    assert_equal "test content", File.binread(destination)
    assert_equal "test content", File.binread(displaced)
    assert_not_equal File.stat(displaced).ino, File.stat(destination).ino
  end

  test "file_snapshot_current? tolerates CIFS mtime/ctime settle after the snapshot" do
    destination = File.join(@dest_dir, "cifs-snapshot-settle.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    snapshot = FileCopyService.stub(:unstable_file_timestamps?, true) do
      FileCopyService.verified_library_file_snapshot(
        @src_file,
        destination,
        root: @dest_dir,
        require_durable: true
      )
    end
    snapshotted_mtime = snapshot.manifest.fetch(4)
    stat = File.stat(destination)
    File.utime(stat.atime, stat.mtime + 1, destination)

    assert FileCopyService.file_snapshot_current?(snapshot, require_durable: true)
    assert_not_equal snapshotted_mtime, File.stat(destination).mtime.to_r
    assert_equal "test content", File.binread(destination)
  end

  test "file_snapshot_current? rejects a same-size CIFS rewrite after the snapshot" do
    destination = File.join(@dest_dir, "cifs-snapshot-rewrite.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    snapshot = FileCopyService.stub(:unstable_file_timestamps?, true) do
      FileCopyService.verified_library_file_snapshot(
        @src_file,
        destination,
        root: @dest_dir,
        require_durable: true
      )
    end
    identity = [ File.stat(destination).dev, File.stat(destination).ino ]
    stat = File.stat(destination)
    File.open(destination, "r+b") { |file| file.write("TEST CONTENT") }
    File.utime(stat.atime, stat.mtime + 1, destination)

    assert_equal identity, [ File.stat(destination).dev, File.stat(destination).ino ]
    assert_equal File.stat(@src_file).size, File.stat(destination).size
    assert_not FileCopyService.file_snapshot_current?(snapshot, require_durable: true)
  end

  test "file_snapshot_current? rejects CIFS timestamps that keep changing during the re-read" do
    destination = File.join(@dest_dir, "cifs-snapshot-unsettled.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    snapshot = FileCopyService.stub(:unstable_file_timestamps?, true) do
      FileCopyService.verified_library_file_snapshot(
        @src_file,
        destination,
        root: @dest_dir,
        require_durable: true
      )
    end
    stat = File.stat(destination)
    File.utime(stat.atime, stat.mtime + 1, destination)
    real_identity = FileCopyService.method(:io_content_identity)
    reads = 0
    changing_identity = lambda do |io, **options|
      reads += 1
      identity = real_identity.call(io, **options)
      stat = File.stat(destination)
      File.utime(stat.atime, stat.mtime + 1, destination)
      identity
    end

    current = FileCopyService.stub(:io_content_identity, changing_identity) do
      FileCopyService.file_snapshot_current?(snapshot, require_durable: true)
    end

    assert_not current
    assert_equal FileCopyService::TIMESTAMP_SETTLE_ATTEMPTS, reads
    assert_equal "test content", File.binread(destination)
  end

  test "file_snapshot_current? keeps strict timestamps for snapshots without a content digest" do
    destination = File.join(@dest_dir, "local-snapshot-settle.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    snapshot = FileCopyService.verified_library_file_snapshot(
      @src_file,
      destination,
      root: @dest_dir,
      require_durable: true
    )
    snapshot = FileCopyService.deserialize_file_snapshot(
      FileCopyService.serialize_file_snapshot(snapshot).except("content_digest")
    )
    stat = File.stat(destination)
    File.utime(stat.atime, stat.mtime + 1, destination)

    assert_nil snapshot.content_digest
    assert_not FileCopyService.file_snapshot_current?(snapshot, require_durable: true)
  end

  test "verified library snapshots retain a digest and prevent cleanup after an unchanged-stat destination rewrite" do
    destination = File.join(@dest_dir, "rewritten-library.txt")
    source_snapshot = FileCopyService.snapshot_source_file(@src_file)
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir, source_snapshot: source_snapshot)
    snapshot = FileCopyService.verified_library_file_snapshot(
      @src_file, destination, root: @dest_dir, source_snapshot: source_snapshot, require_durable: true
    )
    assert_equal Digest::SHA256.hexdigest("test content"), snapshot.content_digest

    with_unchanged_source_metadata(destination) do
      rewrite_in_place!(destination, "other bytes!")
      assert_equal snapshot.manifest, file_stat_manifest(destination)
      assert_not FileCopyService.file_snapshot_current?(snapshot, require_durable: true)
      assert_not FileCopyService.remove_source_file(source_snapshot, destination_snapshot: snapshot)
    end

    assert_equal "test content", File.binread(@src_file)
    assert_equal "other bytes!", File.binread(destination)
  end

  test "library verification rejects matching source and destination bytes that differ from authorization" do
    destination = File.join(@dest_dir, "changed-authorization.txt")

    with_unchanged_source_metadata(@src_file) do
      source_snapshot = FileCopyService.snapshot_source_file(@src_file)
      rewrite_in_place!(@src_file, "other bytes!")
      File.binwrite(destination, "other bytes!")
      assert_equal source_snapshot.manifest, file_stat_manifest(@src_file)

      assert_raises(Errno::ESTALE) do
        FileCopyService.verified_library_file_snapshot(
          @src_file, destination, root: @dest_dir, source_snapshot: source_snapshot
        )
      end
    end

    assert_equal "other bytes!", File.binread(@src_file)
    assert_equal "other bytes!", File.binread(destination)
  end

  test "hardlink verification rechecks the source pathname after comparing its pinned descriptor" do
    source_directory = File.join(@tmp_dir, "hardlink-source")
    source = File.join(source_directory, "chapter.mp3")
    destination = File.join(@dest_dir, "hardlink-library.mp3")
    FileUtils.mkdir_p(source_directory)
    File.binwrite(source, "original bytes")
    File.link(source, destination)
    snapshot = FileCopyService.snapshot_source_root(source_directory)
    real_comparison = FileCopyService.method(:compare_io)
    replaced = false
    replacing_comparison = lambda do |left, right, **options|
      result = real_comparison.call(left, right, **options)
      unless replaced
        replaced = true
        File.rename(source, File.join(@tmp_dir, "previous-source.mp3"))
        File.binwrite(source, "replacement!!!")
      end
      result
    end

    FileCopyService.stub(:compare_io, replacing_comparison) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.verified_library_file_snapshot(
          source, destination, root: @dest_dir, source_root: snapshot, hardlink_mode: true
        )
      end
    end

    assert_equal "replacement!!!", File.binread(source)
    assert_equal "original bytes", File.binread(destination)
  end

  test "file snapshot serialization round-trips the CIFS content digest" do
    destination = File.join(@dest_dir, "cifs-serialized.txt")
    FileCopyService.cp_noreplace(@src_file, destination, root: @dest_dir)
    snapshot = FileCopyService.stub(:unstable_file_timestamps?, true) do
      FileCopyService.verified_library_file_snapshot(
        @src_file,
        destination,
        root: @dest_dir,
        require_durable: true
      )
    end

    attributes = JSON.parse(JSON.generate(FileCopyService.serialize_file_snapshot(snapshot)))
    restored = FileCopyService.deserialize_file_snapshot(attributes)
    legacy = FileCopyService.deserialize_file_snapshot(attributes.except("content_digest"))

    assert_equal snapshot, restored
    assert_nil legacy.content_digest
    assert_equal snapshot.manifest, legacy.manifest
    assert_raises(ArgumentError) do
      FileCopyService.deserialize_file_snapshot(attributes.merge("content_digest" => "not-a-digest"))
    end
  end

  test "remove_source_file is idempotent when the source is already missing" do
    snapshot = FileCopyService.snapshot_source_file(@src_file)
    File.unlink(@src_file)

    assert FileCopyService.remove_source_file(snapshot)
  end

  test "remove_source_file retains data when filesystem identities are unreliable" do
    snapshot = FileCopyService.snapshot_source_file(@src_file)

    removed = FileCopyService.stub(:hardlink_identity_unreliable?, true) do
      FileCopyService.remove_source_file(snapshot)
    end

    assert_not removed
    assert_equal "test content", File.binread(@src_file)
  end

  test "remove_source_tree only deletes the exact snapshotted directory" do
    source_root_path = File.join(@tmp_dir, "download")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(File.join(source_root_path, "chapter.mp3"), "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)

    assert FileCopyService.remove_source_tree(snapshot)
    assert_not File.exist?(source_root_path)
  end

  test "remove_source_tree safely retains the source when no-replace rename returns EINVAL" do
    source_root_path = File.join(@tmp_dir, "download")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(File.join(source_root_path, "chapter.mp3"), "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    messages = []

    removed = FileCopyService.stub(:native_rename_noreplace, ->(*) { raise Errno::EINVAL }) do
      FileCopyService.stub(:native_renameat, ->(*) { flunk "plain rename must require explicit opt-in" }) do
        Rails.logger.stub(:warn, ->(message) { messages << message }) do
          FileCopyService.remove_source_tree(snapshot, allow_nonatomic: false)
        end
      end
    end

    assert_not removed
    assert_equal "chapter", File.binread(File.join(source_root_path, "chapter.mp3"))
    assert messages.any? { |message| message.match?(/atomic source quarantine is unsupported/i) }
  end

  test "remove_source_tree uses the explicitly enabled non-atomic NFS fallback" do
    source_root_path = File.join(@tmp_dir, "download")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(File.join(source_root_path, "chapter.mp3"), "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)

    removed = FileCopyService.stub(:native_rename_noreplace, ->(*) { raise Errno::EINVAL, "renameat2" }) do
      FileCopyService.remove_source_tree(snapshot, allow_nonatomic: true)
    end

    assert removed
    assert_not File.exist?(source_root_path)
    assert_empty Dir.glob(File.join(@tmp_dir, ".shelfarr-remove-*"))
  end

  test "remove_source_tree non-atomic fallback preserves a quarantine name found before rename" do
    source_root_path = File.join(@tmp_dir, "download")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(File.join(source_root_path, "chapter.mp3"), "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    quarantine_path = File.join(
      @tmp_dir,
      ".shelfarr-remove-#{snapshot.device.to_s(16)}-#{snapshot.inode.to_s(16)}"
    )
    FileUtils.mkdir_p(quarantine_path)
    File.binwrite(File.join(quarantine_path, "other.mp3"), "other")

    FileCopyService.stub(:native_rename_noreplace, ->(*) { raise Errno::EINVAL, "renameat2" }) do
      FileCopyService.stub(:native_renameat, ->(*) { flunk "plain rename must not replace a present quarantine name" }) do
        assert_not FileCopyService.remove_source_tree(snapshot, allow_nonatomic: true)
      end
    end

    assert_equal "chapter", File.binread(File.join(source_root_path, "chapter.mp3"))
    assert_equal "other", File.binread(File.join(quarantine_path, "other.mp3"))
  end

  test "remove_source_tree retains data when filesystem identities are unreliable" do
    source_root_path = File.join(@tmp_dir, "download")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(File.join(source_root_path, "chapter.mp3"), "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)

    removed = FileCopyService.stub(:hardlink_identity_unreliable?, true) do
      FileCopyService.remove_source_tree(snapshot)
    end

    assert_not removed
    assert_equal "chapter", File.binread(File.join(source_root_path, "chapter.mp3"))
  end

  test "remove_source_tree restores a replacement that wins before quarantine" do
    source_root_path = File.join(@tmp_dir, "download")
    displaced_original = File.join(@tmp_dir, "displaced-original")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(File.join(source_root_path, "chapter.mp3"), "original chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    real_rename = FileCopyService.method(:native_rename_noreplace)
    swapped = false

    FileCopyService.stub(:native_rename_noreplace, ->(source_fd, source_name, destination_fd, destination_name) {
      unless swapped
        swapped = true
        File.rename(source_root_path, displaced_original)
        FileUtils.mkdir_p(source_root_path)
        File.binwrite(File.join(source_root_path, "replacement.mp3"), "replacement bytes")
      end
      real_rename.call(source_fd, source_name, destination_fd, destination_name)
    }) do
      assert_not FileCopyService.remove_source_tree(snapshot)
    end

    assert_equal "replacement bytes", File.binread(File.join(source_root_path, "replacement.mp3"))
    assert_equal "original chapter", File.binread(File.join(displaced_original, "chapter.mp3"))
    assert_empty Dir.glob(File.join(@tmp_dir, ".shelfarr-remove-*"))
  end

  test "remove_source_tree retains a snapshotted directory when its children changed" do
    source_root_path = File.join(@tmp_dir, "download")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(File.join(source_root_path, "chapter.mp3"), "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    File.binwrite(File.join(source_root_path, "late-file.mp3"), "late bytes")

    assert_not FileCopyService.remove_source_tree(snapshot)
    assert_equal "chapter", File.binread(File.join(source_root_path, "chapter.mp3"))
    assert_equal "late bytes", File.binread(File.join(source_root_path, "late-file.mp3"))
  end

  test "remove_source_tree preserves a quarantine-path replacement before final deletion" do
    source_root_path = File.join(@tmp_dir, "download")
    displaced = File.join(@tmp_dir, "verified-empty-original")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(File.join(source_root_path, "chapter.mp3"), "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    real_identity = FileCopyService.method(:pinned_child_identity)
    root_checks = 0

    FileCopyService.stub(:pinned_child_identity, lambda { |parent, basename, directory: false|
      if directory && basename.start_with?(".shelfarr-remove-") && !basename.start_with?(".shelfarr-remove-child-")
        root_checks += 1
        if root_checks == 2
          quarantine_path = File.join(@tmp_dir, basename)
          File.rename(quarantine_path, displaced)
          FileUtils.mkdir_p(quarantine_path)
          File.binwrite(File.join(quarantine_path, "replacement.mp3"), "replacement")
        end
      end
      real_identity.call(parent, basename, directory: directory)
    }) do
      assert_not FileCopyService.remove_source_tree(snapshot)
    end

    assert_equal "replacement", File.binread(File.join(source_root_path, "replacement.mp3"))
    assert File.directory?(displaced)
  end

  test "remove_source_tree resumes deletion interrupted after quarantine" do
    source_root_path = File.join(@tmp_dir, "download")
    FileUtils.mkdir_p(File.join(source_root_path, "Disc One"))
    File.binwrite(File.join(source_root_path, "audiobook.mp3"), "audio")
    File.binwrite(File.join(source_root_path, "Disc One", "chapter.mp3"), "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    quarantine_path = source_tree_quarantine_path(snapshot)
    File.rename(source_root_path, quarantine_path)
    File.unlink(File.join(quarantine_path, "Disc One", "chapter.mp3"))
    child_quarantine = ".shelfarr-remove-child-#{SecureRandom.hex(16)}"
    File.rename(
      File.join(quarantine_path, "audiobook.mp3"),
      File.join(quarantine_path, child_quarantine)
    )

    assert_equal true, FileCopyService.remove_source_tree(snapshot)
    assert_not File.exist?(source_root_path)
    assert_not File.exist?(quarantine_path)
    assert_empty Dir.glob(File.join(@tmp_dir, ".shelfarr-remove-*"))
  end

  test "remove_source_tree completes when the source and owned quarantine are already gone" do
    source_root_path = File.join(@tmp_dir, "download")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(File.join(source_root_path, "chapter.mp3"), "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    FileUtils.rm_rf(source_root_path)
    occupied = source_tree_quarantine_path(snapshot)
    FileUtils.mkdir_p(occupied)
    File.binwrite(File.join(occupied, "keep.mp3"), "keep")
    unrelated = File.join(@tmp_dir, ".shelfarr-remove-#{SecureRandom.hex(16)}")
    FileUtils.mkdir_p(unrelated)
    File.binwrite(File.join(unrelated, "other.mp3"), "other")

    assert_equal true, FileCopyService.remove_source_tree(snapshot)
    assert_equal true, FileCopyService.remove_source_tree(snapshot)
    assert_not File.exist?(source_root_path)
    assert_equal "keep", File.binread(File.join(occupied, "keep.mp3"))
    assert_equal "other", File.binread(File.join(unrelated, "other.mp3"))
  end

  test "remove_source_tree releases a finished source when a symlink replaces the original path" do
    source_root_path = File.join(@tmp_dir, "download")
    library = File.join(@tmp_dir, "library")
    FileUtils.mkdir_p(source_root_path)
    FileUtils.mkdir_p(library)
    File.binwrite(File.join(source_root_path, "chapter.mp3"), "chapter")
    File.binwrite(File.join(library, "chapter.mp3"), "library chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    FileUtils.rm_rf(source_root_path)
    File.symlink(library, source_root_path)

    assert_equal true, FileCopyService.remove_source_tree(snapshot)
    assert File.symlink?(source_root_path)
    assert_equal library, File.readlink(source_root_path)
    assert_equal "library chapter", File.binread(File.join(library, "chapter.mp3"))
  end

  test "remove_source_tree releases a finished source when a file replaces the original path" do
    source_root_path = File.join(@tmp_dir, "download")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(File.join(source_root_path, "chapter.mp3"), "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    FileUtils.rm_rf(source_root_path)
    File.binwrite(source_root_path, "replacement file")

    assert_equal true, FileCopyService.remove_source_tree(snapshot)
    assert File.file?(source_root_path)
    assert_equal "replacement file", File.binread(source_root_path)
  end

  test "remove_source_tree deletes an owned quarantine without following a symlink at the original path" do
    source_root_path = File.join(@tmp_dir, "download")
    library = File.join(@tmp_dir, "library")
    FileUtils.mkdir_p(File.join(source_root_path, "Disc One"))
    FileUtils.mkdir_p(library)
    File.binwrite(File.join(source_root_path, "audiobook.mp3"), "audio")
    File.binwrite(File.join(source_root_path, "Disc One", "chapter.mp3"), "chapter")
    File.binwrite(File.join(library, "keep.mp3"), "library")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    quarantine_path = source_tree_quarantine_path(snapshot)
    File.rename(source_root_path, quarantine_path)
    File.unlink(File.join(quarantine_path, "Disc One", "chapter.mp3"))
    File.symlink(library, source_root_path)

    assert_equal true, FileCopyService.remove_source_tree(snapshot)
    assert_not File.exist?(quarantine_path)
    assert File.symlink?(source_root_path)
    assert_equal library, File.readlink(source_root_path)
    assert_equal "library", File.binread(File.join(library, "keep.mp3"))
  end

  test "remove_source_tree keeps an owned quarantine when a child quarantine name does not match" do
    source_root_path = File.join(@tmp_dir, "download")
    FileUtils.mkdir_p(source_root_path)
    File.binwrite(File.join(source_root_path, "chapter.mp3"), "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    quarantine_path = source_tree_quarantine_path(snapshot)
    File.rename(source_root_path, quarantine_path)
    foreign_name = ".shelfarr-remove-child-#{SecureRandom.hex(16)}"
    File.binwrite(File.join(quarantine_path, foreign_name), "foreign")

    assert_equal false, FileCopyService.remove_source_tree(snapshot)
    assert_not File.exist?(source_root_path)
    assert_equal "chapter", File.binread(File.join(quarantine_path, "chapter.mp3"))
    assert_equal "foreign", File.binread(File.join(quarantine_path, foreign_name))
  end

  test "restore_owned_source_tree restores child quarantine names before publishing the root" do
    source_root_path = File.join(@tmp_dir, "download")
    FileUtils.mkdir_p(File.join(source_root_path, "Disc One"))
    File.binwrite(File.join(source_root_path, "book.epub"), "epub bytes")
    File.binwrite(File.join(source_root_path, "Disc One", "chapter.mp3"), "chapter")
    snapshot = FileCopyService.snapshot_source_root(source_root_path)
    quarantine_path = source_tree_quarantine_path(snapshot)
    File.rename(source_root_path, quarantine_path)
    nested_quarantine = File.join(quarantine_path, ".shelfarr-remove-child-#{SecureRandom.hex(16)}")
    File.rename(File.join(quarantine_path, "Disc One"), nested_quarantine)
    File.rename(
      File.join(nested_quarantine, "chapter.mp3"),
      File.join(nested_quarantine, ".shelfarr-remove-child-#{SecureRandom.hex(16)}")
    )
    File.rename(
      File.join(quarantine_path, "book.epub"),
      File.join(quarantine_path, ".shelfarr-remove-child-#{SecureRandom.hex(16)}")
    )
    real_rename = FileCopyService.method(:native_rename_noreplace)

    result = FileCopyService.stub(:native_rename_noreplace, lambda { |source_fd, source_name, destination_fd, destination_name|
      if source_name.to_s.start_with?(".shelfarr-remove-") &&
          !source_name.to_s.start_with?(".shelfarr-remove-child-")
        false
      else
        real_rename.call(source_fd, source_name, destination_fd, destination_name)
      end
    }) do
      FileCopyService.restore_owned_source_tree(snapshot, allow_nonatomic: false)
    end

    assert RemoteResult.failed?(result)
    assert File.directory?(quarantine_path)
    assert_not File.exist?(source_root_path)
    assert_equal [ "Disc One", "book.epub" ], Dir.children(quarantine_path).sort
    assert_equal [ "chapter.mp3" ], Dir.children(File.join(quarantine_path, "Disc One"))
    assert_equal "epub bytes", File.binread(File.join(quarantine_path, "book.epub"))
    assert_equal "chapter", File.binread(File.join(quarantine_path, "Disc One", "chapter.mp3"))
  end

  test "create_private_directory creates a pinned owner-only child" do
    parent = File.join(@dest_dir, "private-staging")

    created = FileCopyService.create_private_directory(
      parent,
      root: @dest_dir,
      prefix: "download-42-"
    )

    assert created.name.start_with?(File.join(parent, "download-42-"))
    assert_equal :directory, created.type
    assert_equal [ created.device, created.inode ],
      [ File.stat(created.name).dev, File.stat(created.name).ino ]
    assert_equal 0o700, File.stat(created.name).mode & 0o777
  end

  test "secure_private_directory! skips fchmod when directories are already 0700" do
    directory = File.join(@dest_dir, "private-nested", "a", "b", "c")
    real_fchmod = FileCopyService.method(:native_fchmod)
    real_sync = FileCopyService.method(:sync_io)
    synced_identities = []

    FileCopyService.stub(:sync_io, lambda { |io|
      synced_identities << [ io.stat.dev, io.stat.ino ]
      real_sync.call(io)
    }) do
      FileCopyService.secure_private_directory!(directory, root: @dest_dir)
    end

    assert_includes synced_identities, [ File.stat(directory).dev, File.stat(directory).ino ]

    fchmod_calls = 0

    FileCopyService.stub(:native_fchmod, lambda { |descriptor, mode|
      fchmod_calls += 1
      real_fchmod.call(descriptor, mode)
    }) do
      FileCopyService.secure_private_directory!(directory, root: @dest_dir)
    end

    assert_equal 0, fchmod_calls
    assert_equal 0o700, File.stat(directory).mode & 0o7777
  end

  test "secure_private_directory! with create false repairs existing ancestors without creating missing directories" do
    skip "root ignores 0400 directory traversal restrictions" if Process.euid.zero?

    ancestor = File.join(@dest_dir, "partial-private")
    Dir.mkdir(ancestor)
    File.chmod(0o400, ancestor)
    missing = File.join(ancestor, "nested", "leaf")

    begin
      assert_raises(Errno::ENOENT) do
        FileCopyService.secure_private_directory!(missing, root: @dest_dir, create: false)
      end
      assert_equal 0o700, File.stat(ancestor).mode & 0o7777
      assert_not File.exist?(File.join(ancestor, "nested"))
    ensure
      File.chmod(0o700, ancestor) if File.exist?(ancestor)
    end
  end

  test "secure_private_directory! tightens mode and fsyncs when a directory has broader permissions or special bits" do
    real_fchmod = FileCopyService.method(:native_fchmod)
    real_sync = FileCopyService.method(:sync_io)

    verify = lambda do |path, root_path, expected_modes|
      fchmod_calls = 0
      sync_calls = 0

      FileCopyService.stub(:native_fchmod, lambda { |descriptor, mode|
        fchmod_calls += 1
        real_fchmod.call(descriptor, mode)
      }) do
        FileCopyService.stub(:sync_io, lambda { |io|
          sync_calls += 1
          real_sync.call(io)
        }) do
          FileCopyService.secure_private_directory!(path, root: root_path)
        end
      end

      assert_operator fchmod_calls, :>, 0
      assert_operator sync_calls, :>, 0
      expected_modes.each do |expected_path, expected_mode|
        assert_equal expected_mode, File.stat(expected_path).mode & 0o7777
      end
    end

    leaf_case = File.join(@dest_dir, "leaf-case", "leaf")
    FileUtils.mkdir_p(leaf_case)
    File.chmod(0o700, File.dirname(leaf_case))
    File.chmod(0o755, leaf_case)
    verify.call(leaf_case, @dest_dir, [ [ leaf_case, 0o700 ] ])

    parent_case = File.join(@dest_dir, "parent-case", "middle")
    parent_leaf = File.join(parent_case, "leaf")
    FileUtils.mkdir_p(parent_leaf)
    File.chmod(0o700, File.dirname(parent_case))
    File.chmod(0o755, parent_case)
    File.chmod(0o700, parent_leaf)
    verify.call(parent_leaf, @dest_dir, [ [ parent_case, 0o700 ], [ parent_leaf, 0o700 ] ])

    special_case = File.join(@dest_dir, "special-case", "leaf")
    FileUtils.mkdir_p(special_case)
    File.chmod(0o700, File.dirname(special_case))
    File.chmod(0o1700, special_case)
    verify.call(special_case, @dest_dir, [ [ special_case, 0o700 ] ])

    root_case = File.join(@dest_dir, "root-case")
    FileUtils.mkdir_p(root_case)
    File.chmod(0o755, root_case)
    verify.call(root_case, root_case, [ [ root_case, 0o700 ] ])
  end

  test "private staging allows a root-squashed directory owner" do
    parent = File.join(@dest_dir, "private-staging")
    abandoned_probe = File.join(parent, ".shelfarr-owner-probe-#{'c' * 32}.tmp")
    FileUtils.mkdir_p(parent)
    chown_for_root_squash(parent)
    File.binwrite(abandoned_probe, "")
    chown_for_root_squash(abandoned_probe)

    with_root_squashed_creation(parent) do
      FileCopyService.secure_private_directory!(parent, root: @dest_dir)
      created = FileCopyService.create_private_directory(
        parent,
        root: @dest_dir,
        prefix: "download-42-"
      )
      private_file = FileCopyService.create_private_file(
        parent,
        root: @dest_dir,
        prefix: "archive-",
        suffix: ".zip"
      )

      private_file.io.close
      assert File.directory?(created.name)
      assert File.file?(private_file.name)
      assert_not File.exist?(abandoned_probe)
    end
  end

  test "private staging rejects an all-squashed directory for a non-root process without an explicit trust opt-in" do
    parent = File.join(@dest_dir, "private-staging")
    FileUtils.mkdir_p(parent)
    chown_for_root_squash(parent)

    # A matching probe under all_squash only proves the export remaps every
    # client's uid to the same anonymous identity -- not that this process
    # wrote the entry. Without TRUST_NFS_UID_SQUASH, a non-root process must
    # still fail closed here, exactly as it does for a genuinely different
    # owner.
    with_root_squashed_creation(parent, effective_uid: 65_535) do
      assert_raises(FileCopyService::UnsafePathError) do
        FileCopyService.secure_private_directory!(parent, root: @dest_dir)
      end
    end
  end

  test "private staging allows an all-squashed directory owner for a non-root PUID process with an explicit trust opt-in" do
    parent = File.join(@dest_dir, "private-staging")
    abandoned_probe = File.join(parent, ".shelfarr-owner-probe-#{'d' * 32}.tmp")
    FileUtils.mkdir_p(parent)
    chown_for_root_squash(parent)
    File.binwrite(abandoned_probe, "")
    chown_for_root_squash(abandoned_probe)

    with_env("TRUST_NFS_UID_SQUASH" => "true") do
      with_root_squashed_creation(parent, effective_uid: 65_535) do
        FileCopyService.secure_private_directory!(parent, root: @dest_dir)
        created = FileCopyService.create_private_directory(
          parent,
          root: @dest_dir,
          prefix: "download-42-"
        )
        private_file = FileCopyService.create_private_file(
          parent,
          root: @dest_dir,
          prefix: "archive-",
          suffix: ".zip"
        )

        private_file.io.close
        assert File.directory?(created.name)
        assert File.file?(private_file.name)
        assert_not File.exist?(abandoned_probe)
      end
    end
  end

  test "private staging rejects an unrelated owner when running as local root" do
    skip "requires root to create an unrelated owner" unless Process.uid.zero?

    parent = File.join(@dest_dir, "private-staging")
    FileUtils.mkdir_p(parent)
    chown_for_root_squash(parent)

    Process.stub(:euid, 0) do
      assert_raises(FileCopyService::UnsafePathError) do
        FileCopyService.secure_private_directory!(parent, root: @dest_dir)
      end
    end
  end

  test "private staging rejects a different owner for a non-root process" do
    parent = File.join(@dest_dir, "private-staging")
    FileUtils.mkdir_p(parent)

    Process.stub(:euid, File.stat(parent).uid + 1) do
      assert_raises(FileCopyService::UnsafePathError) do
        FileCopyService.secure_private_directory!(parent, root: @dest_dir)
      end
    end
  end

  test "create_private_directory detects a swapped staging parent" do
    parent = File.join(@dest_dir, "private-staging")
    moved = File.join(@dest_dir, "pinned-private-staging")
    outside = File.join(@tmp_dir, "outside-private-staging")
    FileUtils.mkdir_p(parent)
    FileUtils.mkdir_p(outside)
    real_mkdir = FileCopyService.method(:native_mkdirat)
    swapped = false

    FileCopyService.stub(:native_mkdirat, lambda { |directory_fd, basename, mode|
      result = real_mkdir.call(directory_fd, basename, mode)
      unless swapped
        swapped = true
        File.rename(parent, moved)
        File.symlink(outside, parent)
      end
      result
    }) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.create_private_directory(
          parent,
          root: @dest_dir,
          prefix: "download-42-"
        )
      end
    end

    assert_empty Dir.children(outside)
    assert_equal 1, Dir.children(moved).length
  end

  test "private staging file writes stay on its pinned descriptor after an ancestor swap" do
    parent = File.join(@dest_dir, "private-staging")
    moved = File.join(@dest_dir, "pinned-private-staging")
    outside = File.join(@tmp_dir, "outside-private-staging")
    FileUtils.mkdir_p(parent)
    FileUtils.mkdir_p(outside)
    created = FileCopyService.create_private_file(
      parent,
      root: @dest_dir,
      prefix: "archive-",
      suffix: ".zip"
    )

    File.rename(parent, moved)
    File.symlink(outside, parent)
    created.io.write("private bytes")
    created.io.flush
    created.io.fsync
    created.io.close

    assert_equal "private bytes", File.binread(File.join(moved, File.basename(created.name)))
    assert_equal 0o600, File.stat(File.join(moved, File.basename(created.name))).mode & 0o777
    assert_empty Dir.children(outside)
  end

  test "private file publication never falls back to link on an unreliable mount" do
    private_file = FileCopyService.create_private_file(
      @dest_dir,
      root: @dest_dir,
      prefix: "archive-",
      suffix: ".zip"
    )
    private_file.io.write("private bytes")
    destination = File.join(@dest_dir, "published.zip")

    FileCopyService.stub(:hardlink_identity_unreliable?, true) do
      FileCopyService.stub(:native_rename_noreplace, false) do
        FileCopyService.stub(:native_linkat, ->(*) { flunk "Unreliable identities must not use linkat" }) do
          assert_raises(FileCopyService::AtomicPublicationUnsupportedError) do
            FileCopyService.publish_private_file_noreplace(
              private_file,
              destination,
              root: @dest_dir
            )
          end
        end
      end
    end

    assert File.exist?(private_file.name)
    assert_not File.exist?(destination)
  ensure
    private_file&.io&.close unless private_file&.io&.closed?
  end

  test "identity-scoped directory cleanup preserves a same-path replacement" do
    parent = File.join(@dest_dir, "private-staging")
    FileUtils.mkdir_p(parent)
    child = File.join(parent, "download-old")
    displaced = File.join(parent, "download-old-original")
    FileUtils.mkdir_p(child)
    File.binwrite(File.join(child, "partial"), "original")
    identity = File.stat(child)
    File.rename(child, displaced)
    FileUtils.mkdir_p(child)
    File.binwrite(File.join(child, "replacement"), "preserve me")

    assert_not FileCopyService.remove_directory_child_if_identity(
      parent,
      "download-old",
      root: @dest_dir,
      device: identity.dev,
      inode: identity.ino
    )

    assert_equal "preserve me", File.binread(File.join(child, "replacement"))
    assert_equal "original", File.binread(File.join(displaced, "partial"))
  end

  test "mv_directory_noreplace atomically publishes a complete regular tree" do
    source = File.join(@tmp_dir, "staging-tree")
    destination = File.join(@dest_dir, "published-tree")
    FileUtils.mkdir_p(File.join(source, "disc"))
    File.binwrite(File.join(source, "chapter.mp3"), "one")
    File.binwrite(File.join(source, "disc", "chapter.mp3"), "two")
    expected_manifest = FileCopyService.directory_content_manifest(source, root: @tmp_dir)

    FileCopyService.mv_directory_noreplace(source, destination, root: @dest_dir)

    assert_not File.exist?(source)
    assert_equal expected_manifest,
      FileCopyService.directory_content_manifest(destination, root: @dest_dir)
    assert_equal 0o750, File.stat(destination).mode & 0o777
    assert_equal 0o640, File.stat(File.join(destination, "chapter.mp3")).mode & 0o777
  end

  test "mv_directory_noreplace never merges into an existing directory" do
    source = File.join(@tmp_dir, "staging-tree")
    destination = File.join(@dest_dir, "published-tree")
    FileUtils.mkdir_p(source)
    FileUtils.mkdir_p(destination)
    File.binwrite(File.join(source, "new.mp3"), "new")
    File.binwrite(File.join(destination, "winner.mp3"), "winner")

    assert_raises(Errno::EEXIST) do
      FileCopyService.mv_directory_noreplace(source, destination, root: @dest_dir)
    end

    assert_equal [ "winner.mp3" ], Dir.children(destination)
    assert_equal "winner", File.binread(File.join(destination, "winner.mp3"))
    assert_equal "new", File.binread(File.join(source, "new.mp3"))
  end

  test "mv_directory_noreplace fails closed on EINVAL unless the compatibility mode is enabled" do
    source = File.join(@tmp_dir, "staging-tree")
    destination = File.join(@dest_dir, "published-tree")
    FileUtils.mkdir_p(source)
    File.binwrite(File.join(source, "chapter.mp3"), "chapter")

    FileCopyService.stub(:native_rename_noreplace, ->(*) { raise Errno::EINVAL }) do
      FileCopyService.stub(:native_renameat, ->(*) { flunk "plain rename must require explicit opt-in" }) do
        assert_raises(FileCopyService::AtomicPublicationUnsupportedError) do
          FileCopyService.mv_directory_noreplace(source, destination, root: @dest_dir)
        end
      end
    end

    assert File.exist?(source)
    assert_not File.exist?(destination)
  end

  test "mv_directory_noreplace preserves invalid descendant topology errors" do
    source = File.join(@dest_dir, "staging-tree")
    destination = File.join(source, "nested-destination")
    FileUtils.mkdir_p(source)

    assert_raises(Errno::EINVAL) do
      FileCopyService.mv_directory_noreplace(source, destination, root: @dest_dir)
    end

    assert File.exist?(source)
    assert_not File.exist?(destination)
  end

  test "mv_directory_noreplace uses the explicitly enabled non-atomic NFS fallback" do
    source = File.join(@tmp_dir, "staging-tree")
    destination = File.join(@dest_dir, "published-tree")
    FileUtils.mkdir_p(source)
    File.binwrite(File.join(source, "chapter.mp3"), "chapter")
    expected_manifest = FileCopyService.directory_content_manifest(source, root: @tmp_dir)

    FileCopyService.stub(:native_rename_noreplace, ->(*) { raise Errno::EINVAL, "renameat2" }) do
      FileCopyService.mv_directory_noreplace(
        source,
        destination,
        root: @dest_dir,
        allow_nonatomic: true
      )
    end

    assert_not File.exist?(source)
    assert_equal expected_manifest,
      FileCopyService.directory_content_manifest(destination, root: @dest_dir)
  end

  test "mv_directory_noreplace non-atomic fallback preserves a destination found before rename" do
    source = File.join(@tmp_dir, "staging-tree")
    destination = File.join(@dest_dir, "published-tree")
    FileUtils.mkdir_p(source)
    FileUtils.mkdir_p(destination)
    File.binwrite(File.join(source, "new.mp3"), "new")
    File.binwrite(File.join(destination, "winner.mp3"), "winner")

    FileCopyService.stub(:native_rename_noreplace, ->(*) { raise Errno::EINVAL, "renameat2" }) do
      assert_raises(Errno::EEXIST) do
        FileCopyService.mv_directory_noreplace(
          source,
          destination,
          root: @dest_dir,
          allow_nonatomic: true
        )
      end
    end

    assert_equal [ "winner.mp3" ], Dir.children(destination)
  end

  test "mv_directory_noreplace retains publication when destination parent is swapped" do
    source = File.join(@tmp_dir, "staging-tree")
    nested = File.join(@dest_dir, "nested")
    moved = File.join(@dest_dir, "original-parent")
    outside = File.join(@tmp_dir, "outside")
    destination = File.join(nested, "published-tree")
    FileUtils.mkdir_p(source)
    FileUtils.mkdir_p(nested)
    FileUtils.mkdir_p(outside)
    File.binwrite(File.join(source, "chapter.mp3"), "complete")
    real_rename = FileCopyService.method(:native_rename_noreplace)
    swapped = false

    FileCopyService.stub(:native_rename_noreplace, lambda { |source_fd, source_name, destination_fd, destination_name|
      result = real_rename.call(source_fd, source_name, destination_fd, destination_name)
      unless swapped
        swapped = true
        File.rename(nested, moved)
        File.symlink(outside, nested)
      end
      result
    }) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.mv_directory_noreplace(source, destination, root: @dest_dir)
      end
    end

    assert_equal "complete", File.binread(File.join(moved, "published-tree", "chapter.mp3"))
    assert_empty Dir.children(outside)
  end

  test "pinned_directory_children enumerates through a separate open file description" do
    dir = File.join(@tmp_dir, "pinned-children")
    FileUtils.mkdir_p(dir)
    File.binwrite(File.join(dir, "02.mp3"), "two")
    File.binwrite(File.join(dir, "01.mp3"), "one")
    real_for_fd = Dir.method(:for_fd)

    File.open(dir, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |directory|
      assert_equal 0, directory.pos
      listing_fd = nil
      listing_close_on_exec = nil
      retained_listing = nil

      Dir.stub(:for_fd, lambda { |fd|
        listing_fd = fd
        listing_close_on_exec = IO.for_fd(fd, autoclose: false).close_on_exec?
        retained_listing = real_for_fd.call(fd)
      }) do
        entries = FileCopyService.send(:pinned_directory_children, directory)

        assert_equal [ "01.mp3", "02.mp3" ], entries
        assert_equal 0, directory.pos
        assert_not_equal directory.fileno, listing_fd
        assert listing_close_on_exec
        assert_not_nil retained_listing
        assert_raises(IOError) { retained_listing.fileno }
        assert_raises(Errno::EBADF) { IO.for_fd(listing_fd, autoclose: false).stat }
      end

      failed_fd = nil

      Dir.stub(:for_fd, lambda { |fd|
        failed_fd = fd
        raise Errno::EMFILE
      }) do
        assert_raises(Errno::EMFILE) do
          FileCopyService.send(:pinned_directory_children, directory)
        end
      end

      assert_raises(Errno::EBADF) { IO.for_fd(failed_fd, autoclose: false).stat }
    end
  end

  test "snapshot_source_root accepts a readable non-searchable empty subdirectory" do
    source = File.join(@tmp_dir, "source-with-nonsearchable")
    empty_subdir = File.join(source, "empty")
    FileUtils.mkdir_p(source)
    File.binwrite(File.join(source, "chapter.mp3"), "audio")
    Dir.mkdir(empty_subdir, 0o444)

    snapshot = FileCopyService.snapshot_source_root(source)

    assert_equal :directory, snapshot.entries.fetch("empty").fetch(2)
    assert_equal :file, snapshot.entries.fetch("chapter.mp3").fetch(2)
  ensure
    File.chmod(0o700, empty_subdir) if File.exist?(empty_subdir)
  end

  test "mv_directory_noreplace leaves source directory open file description untouched before rename" do
    source = File.join(@tmp_dir, "staging-tree")
    destination = File.join(@dest_dir, "published-tree")
    FileUtils.mkdir_p(File.join(source, "disc"))
    File.binwrite(File.join(source, "01.mp3"), "one")
    File.binwrite(File.join(source, "disc", "02.mp3"), "two")
    expected_manifest = FileCopyService.directory_content_manifest(source, root: @tmp_dir)
    real_open_child = FileCopyService.method(:open_pinned_directory_child)
    real_rename = FileCopyService.method(:native_rename_noreplace)
    real_for_fd = Dir.method(:for_fd)
    pinned_source = nil
    rename_source_pos = nil
    opened_listings = []
    open_listings_at_rename = nil

    Dir.stub(:for_fd, lambda { |fd|
      listing = real_for_fd.call(fd)
      opened_listings << listing
      listing
    }) do
      FileCopyService.stub(:open_pinned_directory_child, lambda { |parent, basename|
        opened = real_open_child.call(parent, basename)
        pinned_source = opened if basename == File.basename(source)
        opened
      }) do
        FileCopyService.stub(:native_rename_noreplace, lambda { |source_fd, source_name, destination_fd, destination_name|
          rename_source_pos = pinned_source.pos
          open_listings_at_rename = opened_listings.count do |listing|
            listing.fileno
            true
          rescue IOError
            false
          end
          raise Errno::EACCES, "renameat2" unless rename_source_pos.zero? && open_listings_at_rename.zero?

          real_rename.call(source_fd, source_name, destination_fd, destination_name)
        }) do
          FileCopyService.mv_directory_noreplace(source, destination, root: @dest_dir)
        end
      end
    end

    assert_not_nil pinned_source
    assert_not_empty opened_listings
    assert_equal 0, rename_source_pos
    assert_equal 0, open_listings_at_rename
    assert pinned_source.closed?
    assert_not File.exist?(source)
    assert_equal expected_manifest,
      FileCopyService.directory_content_manifest(destination, root: @dest_dir)
  end

  test "mv_noreplace publishes and removes the source" do
    dest_file = File.join(@dest_dir, "output.txt")

    FileCopyService.mv_noreplace(@src_file, dest_file)

    assert_equal "test content", File.read(dest_file)
    assert_not File.exist?(@src_file)
  end

  test "mv_noreplace never overwrites an occupied destination" do
    dest_file = File.join(@dest_dir, "output.txt")
    File.write(dest_file, "existing library bytes")

    assert_raises(Errno::EEXIST) do
      FileCopyService.mv_noreplace(@src_file, dest_file)
    end

    assert_equal "existing library bytes", File.read(dest_file)
    assert_equal "test content", File.read(@src_file)
  end

  test "mv_noreplace preserves a source replacement before source removal" do
    dest_file = File.join(@dest_dir, "output.txt")
    real_remove = FileCopyService.method(:remove_source_file)

    FileCopyService.stub(:remove_source_file, ->(source_snapshot, destination_snapshot:) {
      File.unlink(@src_file)
      File.binwrite(@src_file, "concurrent source replacement")
      real_remove.call(source_snapshot, destination_snapshot: destination_snapshot)
    }) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.mv_noreplace(@src_file, dest_file)
      end
    end

    assert_equal "test content", File.binread(dest_file)
    assert_equal "concurrent source replacement", File.binread(@src_file)
  end

  test "mv_noreplace retains its source when the destination changes before removal" do
    destination = File.join(@dest_dir, "replaced-output.txt")
    displaced = File.join(@dest_dir, "original-output.txt")
    real_remove = FileCopyService.method(:remove_source_file)

    FileCopyService.stub(:remove_source_file, ->(source_snapshot, destination_snapshot:) {
      File.rename(destination, displaced)
      File.binwrite(destination, "concurrent destination replacement")
      real_remove.call(source_snapshot, destination_snapshot: destination_snapshot)
    }) do
      assert_raises(Errno::ESTALE) do
        FileCopyService.mv_noreplace(@src_file, destination, root: @dest_dir)
      end
    end

    assert_equal "test content", File.binread(@src_file)
    assert_equal "concurrent destination replacement", File.binread(destination)
    assert_equal "test content", File.binread(displaced)
  end

  test "mv_noreplace uses private copy publication before removing the source" do
    dest_file = File.join(@dest_dir, "output.txt")

    FileCopyService.mv_noreplace(@src_file, dest_file)

    assert_equal "test content", File.read(dest_file)
    assert_not File.exist?(@src_file)
  end

  test "cp falls back to buffered copy on NFS copy_file_range EACCES" do
    dest_file = File.join(@dest_dir, "output.txt")

    FileUtils.stub(:cp, ->(_s, _d) { raise Errno::EACCES, "copy_file_range" }) do
      FileCopyService.cp(@src_file, dest_file)
    end

    assert File.exist?(dest_file)
    assert_equal "test content", File.read(dest_file)
  end

  test "cp re-raises EACCES when not from copy_file_range" do
    dest_file = File.join(@dest_dir, "output.txt")

    FileUtils.stub(:cp, ->(_s, _d) { raise Errno::EACCES, "some other permission error" }) do
      assert_raises(Errno::EACCES) do
        FileCopyService.cp(@src_file, dest_file)
      end
    end
  end

  test "cp_io copies from an already-open descriptor" do
    destination = File.join(@dest_dir, "descriptor.txt")
    File.chmod(0o777, @src_file)

    File.open(@src_file, "rb") do |source|
      FileCopyService.cp_io(source, destination)
    end

    assert_equal "test content", File.read(destination)
    assert_equal 0o600, File.stat(destination).mode & 0o7777
  end

  test "cp_io preserves the NFS buffered fallback" do
    destination = File.join(@dest_dir, "descriptor-nfs.txt")

    File.open(@src_file, "rb") do |source|
      IO.stub(:copy_stream, ->(*) { raise Errno::EACCES, "copy_file_range" }) do
        FileCopyService.cp_io(source, destination)
      end
    end

    assert_equal "test content", File.read(destination)
  end

  test "cp_r copies directory contents normally" do
    src_dir = File.join(@tmp_dir, "src_dir")
    FileUtils.mkdir_p(src_dir)
    File.write(File.join(src_dir, "a.txt"), "file a")
    File.write(File.join(src_dir, "b.txt"), "file b")

    FileCopyService.cp_r(src_dir, @dest_dir)

    copied_dir = File.join(@dest_dir, "src_dir")
    assert File.exist?(File.join(copied_dir, "a.txt"))
    assert_equal "file a", File.read(File.join(copied_dir, "a.txt"))
    assert_equal "file b", File.read(File.join(copied_dir, "b.txt"))
  end

  test "cp_r falls back to buffered copy on NFS copy_file_range EACCES" do
    src_dir = File.join(@tmp_dir, "src_dir")
    FileUtils.mkdir_p(src_dir)
    File.write(File.join(src_dir, "a.txt"), "file a")

    FileUtils.stub(:cp_r, ->(_s, _d) { raise Errno::EACCES, "copy_file_range" }) do
      FileCopyService.cp_r(src_dir, @dest_dir)
    end

    copied_dir = File.join(@dest_dir, "src_dir")
    assert File.exist?(File.join(copied_dir, "a.txt"))
    assert_equal "file a", File.read(File.join(copied_dir, "a.txt"))
  end

  test "cp into directory places file inside it" do
    FileUtils.stub(:cp, ->(_s, _d) { raise Errno::EACCES, "copy_file_range" }) do
      FileCopyService.cp(@src_file, @dest_dir)
    end

    assert File.exist?(File.join(@dest_dir, "source.txt"))
    assert_equal "test content", File.read(File.join(@dest_dir, "source.txt"))
  end

  test "cp_r re-raises EACCES when not from copy_file_range" do
    src_dir = File.join(@tmp_dir, "src_dir")
    FileUtils.mkdir_p(src_dir)

    FileUtils.stub(:cp_r, ->(_s, _d) { raise Errno::EACCES, "some other error" }) do
      assert_raises(Errno::EACCES) do
        FileCopyService.cp_r(src_dir, @dest_dir)
      end
    end
  end

  test "cp_r fallback handles nested directories" do
    src_dir = File.join(@tmp_dir, "src_dir")
    sub_dir = File.join(src_dir, "subdir")
    FileUtils.mkdir_p(sub_dir)
    File.write(File.join(src_dir, "root.txt"), "root file")
    File.write(File.join(sub_dir, "nested.txt"), "nested file")

    FileUtils.stub(:cp_r, ->(_s, _d) { raise Errno::EACCES, "copy_file_range" }) do
      FileCopyService.cp_r(src_dir, @dest_dir)
    end

    copied_dir = File.join(@dest_dir, "src_dir")
    assert File.exist?(File.join(copied_dir, "root.txt"))
    assert_equal "root file", File.read(File.join(copied_dir, "root.txt"))
    assert File.exist?(File.join(copied_dir, "subdir", "nested.txt"))
    assert_equal "nested file", File.read(File.join(copied_dir, "subdir", "nested.txt"))
  end

  test "mv moves a file normally" do
    dest_file = File.join(@dest_dir, "output.txt")
    FileCopyService.mv(@src_file, dest_file)

    assert File.exist?(dest_file)
    assert_equal "test content", File.read(dest_file)
    assert_not File.exist?(@src_file)
  end

  test "mv falls back to buffered copy on NFS copy_file_range EACCES" do
    dest_file = File.join(@dest_dir, "output.txt")

    FileUtils.stub(:mv, ->(_s, _d) { raise Errno::EACCES, "copy_file_range" }) do
      FileCopyService.mv(@src_file, dest_file)
    end

    assert File.exist?(dest_file)
    assert_equal "test content", File.read(dest_file)
    assert_not File.exist?(@src_file)
  end

  test "mv re-raises EACCES when not from copy_file_range" do
    dest_file = File.join(@dest_dir, "output.txt")

    FileUtils.stub(:mv, ->(_s, _d) { raise Errno::EACCES, "some other permission error" }) do
      assert_raises(Errno::EACCES) do
        FileCopyService.mv(@src_file, dest_file)
      end
    end

    assert File.exist?(@src_file)
  end

  test "mv tolerates source removal failure when destination copy exists" do
    dest_file = File.join(@dest_dir, "output.txt")

    FileUtils.stub(:mv, ->(_s, _d) { raise Errno::EACCES, "copy_file_range" }) do
      FileUtils.stub(:rm_f, ->(_path) { raise Errno::EACCES, "permission denied" }) do
        assert_nothing_raised do
          FileCopyService.mv(@src_file, dest_file)
        end
      end
    end

    assert File.exist?(dest_file)
    assert_equal "test content", File.read(dest_file)
    assert File.exist?(@src_file), "Source should remain when removal fails after a verified copy"
  end

  test "cp_r fallback copies hidden files" do
    src_dir = File.join(@tmp_dir, "src_dir")
    FileUtils.mkdir_p(src_dir)
    File.write(File.join(src_dir, ".hidden"), "hidden content")
    File.write(File.join(src_dir, "visible.txt"), "visible content")

    FileUtils.stub(:cp_r, ->(_s, _d) { raise Errno::EACCES, "copy_file_range" }) do
      FileCopyService.cp_r(src_dir, @dest_dir)
    end

    copied_dir = File.join(@dest_dir, "src_dir")
    assert File.exist?(File.join(copied_dir, ".hidden")), "Hidden file should be copied"
    assert_equal "hidden content", File.read(File.join(copied_dir, ".hidden"))
    assert_equal "visible content", File.read(File.join(copied_dir, "visible.txt"))
  end

  private

  def source_tree_quarantine_path(snapshot)
    File.join(
      snapshot.path.dirname.to_s,
      ".shelfarr-remove-#{snapshot.device.to_s(16)}-#{snapshot.inode.to_s(16)}"
    )
  end

  def write_copy_lock(token, temporary_stat)
    lock = File.join(@dest_dir, ".shelfarr-copy-#{token}.lock")
    File.binwrite(
      lock,
      "#{FileCopyService::COPY_LOCK_MAGIC}:#{token}:full:#{temporary_stat.dev}:#{temporary_stat.ino}"
    )
    lock
  end

  def write_compatibility_copy_lock(token, temporary_stat, destination, destination_stat, state: :copying)
    lock = File.join(@dest_dir, ".shelfarr-copy-#{token}.lock")
    encoded_basename = File.basename(destination).b.unpack1("H*")
    record = "#{FileCopyService::COPY_LOCK_MAGIC}:#{token}:compatibility:#{state}:" \
      "#{temporary_stat.dev}:#{temporary_stat.ino}:"
    unless state == :prepared
      record << "#{destination_stat.dev}:#{destination_stat.ino}:"
    end
    record << encoded_basename
    checksum = Digest::SHA256.hexdigest(record)
    File.binwrite(
      lock,
      "#{record}:#{checksum}\n"
    )
    lock
  end

  def without_atomic_file_publication(&operation)
    FileCopyService.stub(:native_linkat, ->(*) { raise Errno::EOPNOTSUPP }) do
      FileCopyService.stub(:native_rename_noreplace, false, &operation)
    end
  end

  def with_link_publication_fallback(destination, &operation)
    real_rename = FileCopyService.method(:native_rename_noreplace)
    destination_basename = File.basename(destination)
    fallback = lambda do |source_fd, source_name, destination_fd, destination_name|
      if source_name.match?(/\A\.shelfarr-copy-.*\.tmp\z/) && destination_name == destination_basename
        false
      else
        real_rename.call(source_fd, source_name, destination_fd, destination_name)
      end
    end

    FileCopyService.stub(:native_rename_noreplace, fallback, &operation)
  end

  def assert_hardlink_probe_removal_error(detail)
    destination = File.join(@dest_dir, "hardlinked.txt")
    error = FileCopyService.stub(:native_linkat, ->(*) {
      flunk "hardlink identity probe cleanup must fail before the source is linked"
    }) do
      assert_raises(StandardError) do
        FileCopyService.hardlink_noreplace(
          @src_file,
          destination,
          root: @dest_dir,
          source_root: nil
        )
      end
    end

    assert_equal "hardlink identity probe could not be removed safely: #{detail}", error.message
    assert_not File.exist?(destination)
    assert_equal 1, File.stat(@src_file).nlink
    error
  end

  def replace_hardlink_probe(basename)
    return unless basename.start_with?(".shelfarr-hardlink-probe-")

    path = File.join(@dest_dir, basename)
    return unless File.exist?(path) || File.symlink?(path)

    File.unlink(path)
    yield path
  end

  def with_replaced_quarantine_entry(&operation)
    real_renameat = FileCopyService.method(:native_renameat)
    FileCopyService.stub(:native_renameat, lambda { |source_fd, source_name, destination_fd, destination_name|
      real_renameat.call(source_fd, source_name, destination_fd, destination_name)
      next unless destination_name == FileCopyService::COPY_QUARANTINE_ENTRY

      quarantine = Dir.children(@dest_dir).grep(/\A\.shelfarr-copy-quarantine-/).sole
      entry = File.join(@dest_dir, quarantine, FileCopyService::COPY_QUARANTINE_ENTRY)
      File.unlink(entry)
      File.write(entry, "replacement quarantine entry")
    }, &operation)
  end

  def copy_quarantine_path(expected_stat, token)
    File.join(
      @dest_dir,
      ".shelfarr-copy-quarantine-#{expected_stat.dev.to_s(16)}-#{expected_stat.ino.to_s(16)}-#{token}"
    )
  end

  def cifs_serverino_mountinfo
    stat = File.stat(@tmp_dir)
    device = "#{stat.dev_major}:#{stat.dev_minor}"
    mountpoint = @tmp_dir.gsub(" ", "\\040")
    "1 0 #{device} / #{mountpoint} rw,relatime - cifs //server/share " \
      "rw,vers=3.1.1,cache=strict,serverino,actimeo=1\n"
  end

  def with_mountinfo(mountinfo, &operation)
    real_binread = File.method(:binread)
    File.stub(:binread, lambda { |path, *args|
      path.to_s == "/proc/self/mountinfo" ? mountinfo.b : real_binread.call(path, *args)
    }, &operation)
  end

  def with_settling_destination_timestamps(destination, rewrite: nil, &operation)
    real_open = FileCopyService.method(:with_pinned_regular_child)
    destination_basename = File.basename(destination)
    destination_opens = 0

    settling_open = lambda do |parent, basename, writable: false, &block|
      result = real_open.call(parent, basename, writable: writable, &block)
      if basename == destination_basename
        destination_opens += 1
        if destination_opens == 1 && File.exist?(destination)
          stat = File.stat(destination)
          File.open(destination, "r+b") { |file| file.write(rewrite) } if rewrite
          File.utime(stat.atime, stat.mtime + 1, destination)
        end
      end
      result
    end

    FileCopyService.stub(:with_pinned_regular_child, settling_open, &operation)
  end

  def with_inherited_directory_owner(owner_uid, &operation)
    with_directory_uids_for_inodes(nil, owner_uid, &operation)
  end

  def with_directory_uids_for_inodes(inodes, owner_uid)
    File::Stat.class_eval do
      alias_method :uid_before_owner_stub, :uid unless method_defined?(:uid_before_owner_stub)
      define_method(:uid) do
        if directory? && (inodes.nil? || inodes.include?(ino))
          owner_uid
        else
          uid_before_owner_stub
        end
      end
    end
    yield
  ensure
    File::Stat.class_eval do
      alias_method :uid, :uid_before_owner_stub if method_defined?(:uid_before_owner_stub)
    end
  end

  def with_root_squashed_creation(directory, effective_uid: 0, &operation)
    real_mkdir = FileCopyService.method(:native_mkdirat)
    real_open = FileCopyService.method(:native_openat)
    squashed_mkdir = lambda do |directory_fd, basename, mode|
      result = real_mkdir.call(directory_fd, basename, mode)
      chown_for_root_squash(File.join(directory, basename))
      result
    end
    squashed_open = lambda do |directory_fd, basename, flags, mode|
      descriptor = real_open.call(directory_fd, basename, flags, mode)
      chown_descriptor_for_root_squash(descriptor) if (flags & File::CREAT).positive?
      descriptor
    end

    FileCopyService.stub(:native_mkdirat, squashed_mkdir) do
      FileCopyService.stub(:native_openat, squashed_open) do
        Process.stub(:euid, effective_uid, &operation)
      end
    end
  end

  def chown_for_root_squash(path)
    File.chown(65_534, -1, path) if Process.uid.zero?
  end

  def chown_descriptor_for_root_squash(descriptor)
    return unless Process.uid.zero?

    File.for_fd(descriptor, "r+b", autoclose: false).chown(65_534, -1)
  end

  def file_stat_manifest(path)
    FileCopyService.send(:file_manifest_entry, File.stat(path))
  end

  # Model a filesystem whose timestamp granularity hides an in-place rewrite.
  # Keep real descriptor/inode/size/mode checks and real file bytes: only the
  # source inode's mtime/ctime observations are held constant. This also runs
  # on multigrain filesystems, which correctly expose every actual write.
  def with_unchanged_source_metadata(path)
    stat = File.stat(path)
    identity = [ stat.dev, stat.ino ]
    times = [ stat.mtime.to_r, stat.ctime.to_r ]
    real_manifest = FileCopyService.method(:file_manifest_entry)
    real_hardlink_manifest = FileCopyService.method(:stable_hardlink_manifest_entry)
    manifest = lambda do |observed|
      entry = real_manifest.call(observed)
      entry[4, 2] = times if entry.first(2) == identity
      entry
    end
    hardlink_manifest = lambda do |observed|
      entry = real_hardlink_manifest.call(observed)
      entry[4] = times.first if entry.first(2) == identity
      entry
    end
    FileCopyService.stub(:file_manifest_entry, manifest) do
      FileCopyService.stub(:stable_hardlink_manifest_entry, hardlink_manifest) { yield }
    end
  end

  def rewrite_in_place!(path, bytes)
    File.open(path, "r+b") do |file|
      file.rewind
      file.write(bytes)
      file.flush
    end
  end

  def write_drvfs_journal(state, destination)
    journal_path = File.join(@dest_dir, FileCopyService::DRVFS_COPY_JOURNAL_BASENAME)
    File.open(journal_path, File::RDWR | File::CREAT, 0o600) do |journal|
      FileCopyService.send(
        :reset_drvfs_copy_journal!,
        journal,
        SecureRandom.hex(16),
        state,
        File.size(@src_file),
        Digest::SHA256.hexdigest(File.binread(@src_file)),
        destination
      )
    end
  end

  def assert_cp_noreplace_rejects_same_size_rewrite!(path, replacement)
    destination = File.join(@dest_dir, "changed-source.txt")
    real_copy = FileCopyService.method(:copy_source_io)
    mutating_copy = lambda do |source, target, heartbeat: nil|
      real_copy.call(source, target, heartbeat: heartbeat)
      before = file_stat_manifest(path)
      rewrite_in_place!(path, replacement)
      assert_equal before, file_stat_manifest(path)
    end

    with_unchanged_source_metadata(path) do
      FileCopyService.stub(:copy_source_io, mutating_copy) do
        assert_raises(Errno::ESTALE) do
          FileCopyService.cp_noreplace(path, destination, root: @dest_dir)
        end
      end
    end
    assert_not File.exist?(destination)
    assert_equal replacement, File.binread(path)
  end

  def assert_remove_source_file_retains_same_size_rewrite!(path, replacement)
    original = File.binread(path)
    snapshot = nil
    with_unchanged_source_metadata(path) do
      snapshot = FileCopyService.snapshot_source_file(path)
      rewrite_in_place!(path, replacement)
      assert_equal file_stat_manifest(path), snapshot.manifest
      assert_not FileCopyService.remove_source_file(snapshot)
    end

    assert_equal replacement, File.binread(path)
    assert_equal Digest::SHA256.hexdigest(original), snapshot.content_digest
  end
end
