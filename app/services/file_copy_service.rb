# frozen_string_literal: true

require "fiddle"
require "pathname"
require "digest"
require "openssl"
require "set"

# NFS-safe file copy operations.
#
# Ruby's IO.copy_stream (used by FileUtils.cp/cp_r) attempts the
# copy_file_range syscall for efficient file-to-file copies. This syscall
# fails with Errno::EACCES on NFS mounts even when the user has full
# read/write permissions. This service catches that specific failure and
# falls back to a buffered read/write copy.
#
# See: https://github.com/Pedro-Revez-Silva/shelfarr/issues/131
class FileCopyService
  BUFFER_SIZE = 1024 * 1024
  LIBRARY_FILE_MODE = 0o640
  DIRECTORY_MODE = 0o750
  # Windows ACL-backed mounts can ignore chmod and synthesize broad Unix mode
  # bits. Ordinary media and descriptor-pinned recovery artifacts remain usable
  # when the process retains owner control and no special bits are present;
  # application-private state still requires exact modes.
  LIBRARY_FILE_MODES = (0o600..0o777).select { |mode| (mode & 0o600) == 0o600 }.freeze
  LIBRARY_DIRECTORY_MODES = (0o700..0o777).freeze
  HARDLINK_FALLBACK_FILE_MODES = [ 0o600, LIBRARY_FILE_MODE ].freeze
  COPY_LOCK_LEGACY_MAGIC = "shelfarr-copy-v1"
  COPY_LOCK_MAGIC = "shelfarr-copy-v2"
  COPY_LOCK_PATTERN = /\A\.shelfarr-copy-([0-9a-f]{32})\.lock\z/
  COPY_LOCK_LEGACY_PATTERN = /\A#{Regexp.escape(COPY_LOCK_LEGACY_MAGIC)}:([0-9a-f]{32})\z/
  COPY_LOCK_PENDING_PATTERN = /\A#{Regexp.escape(COPY_LOCK_MAGIC)}:([0-9a-f]{32}):pending\z/
  COPY_LOCK_RECORD_PATTERN = /\A#{Regexp.escape(COPY_LOCK_MAGIC)}:([0-9a-f]{32}):full:([0-9]+):([0-9]+)\z/
  OWNER_PROBE_PATTERN = /\A\.shelfarr-owner-probe-[0-9a-f]{32}\.tmp\z/
  COPY_LOCK_COMPATIBILITY_PREPARED_PATTERN = /\A#{Regexp.escape(COPY_LOCK_MAGIC)}:([0-9a-f]{32}):compatibility:prepared:([0-9]+):([0-9]+):([0-9a-f]+)\z/
  COPY_LOCK_COMPATIBILITY_PATTERN = /\A#{Regexp.escape(COPY_LOCK_MAGIC)}:([0-9a-f]{32}):compatibility:(copying|complete):([0-9]+):([0-9]+):([0-9]+):([0-9]+):([0-9a-f]+)\z/
  COPY_LOCK_DRVFS_PATTERN = /\A#{Regexp.escape(COPY_LOCK_MAGIC)}:([0-9a-f]{32}):drvfs:(prepared|copying|complete|conflict|aborted):([0-9]+):([0-9a-f]{64}):([0-9a-f]+)\z/
  DRVFS_COPY_JOURNAL_BASENAME = ".shelfarr-drvfs-copy.journal"
  DRVFS_COPY_TERMINAL_STATES = [ :empty, :complete, :conflict, :aborted ].freeze
  DRVFS_COPY_LOCK_RETRY_INTERVAL = 0.05
  DRVFS_COPY_LOCK_TIMEOUT = 30.0
  DRVFS_PRIVATE_STAGING_FILE_MODES = [ 0o600, LIBRARY_FILE_MODE ].freeze
  DRVFS_PRIVATE_STAGING_DIRECTORY_MODES = [ 0o700, DIRECTORY_MODE ].freeze
  COPY_QUARANTINE_PATTERN = /\A\.shelfarr-copy-quarantine-([0-9a-f]+)-([0-9a-f]+)-([0-9a-f]{32})\z/
  DISCARD_PATTERN = /\A\.shelfarr-discard-([0-9a-f]+)-([0-9a-f]+)-[0-9a-f]{32}\.tmp\z/
  SOURCE_QUARANTINE_PATTERN = /\A\.shelfarr-source-quarantine-([0-9a-f]+)-([0-9a-f]+)-([0-9a-f]{32})\z/
  SOURCE_TREE_CHILD_QUARANTINE_PATTERN = /\A\.shelfarr-remove-child-[0-9a-f]{32}\z/
  COPY_QUARANTINE_ENTRY = "entry"
  COPY_QUARANTINE_STALE_AGE = 24 * 60 * 60
  TIMESTAMP_SETTLE_ATTEMPTS = 3
  AT_REMOVEDIR = RUBY_PLATFORM.include?("darwin") ? 0x80 : 0x200

  class UnsafePathError < StandardError
    attr_reader :path, :root

    def initialize(message = nil, path: nil, root: nil)
      @path = path&.to_s
      @root = root&.to_s
      super(message)
    end
  end

  class DirectoryNotWritableError < UnsafePathError; end
  class UnsafeFilePermissionsError < UnsafePathError; end
  class AtomicPublicationUnsupportedError < StandardError; end
  class AmbiguousPublicationError < StandardError; end
  class DurabilityUnsupportedError < StandardError; end
  class HardlinkUnsupportedError < StandardError; end
  class PublicationBusyError < StandardError; end
  class ReferenceTargetUnavailableError < UnsafePathError; end
  SourceFileSnapshot = Struct.new(
    :path,
    :parent_path,
    :canonical_parent_path,
    :parent_device,
    :parent_inode,
    :manifest,
    :content_digest,
    keyword_init: true
  )
  ReferenceRootSnapshot = Struct.new(:path, :device, :inode, keyword_init: true)
  ReferenceSourceSnapshot = Struct.new(
    :path,
    :parent_path,
    :canonical_parent_path,
    :parent_device,
    :parent_inode,
    :link_target,
    :target_snapshot,
    :canonical_target_path,
    :authorized_root,
    :authorized_root_device,
    :authorized_root_inode,
    keyword_init: true
  )
  SourceRoot = Struct.new(
    :path,
    :canonical_path,
    :device,
    :inode,
    :size,
    :mtime,
    :ctime,
    :parent_path,
    :canonical_parent_path,
    :parent_device,
    :parent_inode,
    :entries,
    :reference_snapshots,
    keyword_init: true
  )
  DirectoryChild = Struct.new(
    :name,
    :device,
    :inode,
    :type,
    :mtime,
    :parent_device,
    :parent_inode,
    keyword_init: true
  )
  PrivateFile = Struct.new(:io, :name, :device, :inode, keyword_init: true)

  class << self
    def cp(src, dest)
      FileUtils.cp(src, dest)
    rescue Errno::EACCES => e
      raise unless copy_file_range_error?(e)

      Rails.logger.info "[FileCopyService] copy_file_range failed on NFS, falling back to buffered copy for #{File.basename(src)}"
      buffered_copy(src, dest)
    end

    # Copy a regular file through a complete private file in the destination
    # directory. Publication uses an atomic no-replace operation and fails
    # closed when the destination filesystem cannot provide one. Every
    # destination component is opened from a pinned root descriptor with
    # O_NOFOLLOW. before_publish receives the private file's publication proof
    # and may raise to stop before the destination name exists.
    def cp_noreplace(
      src,
      dest,
      root: nil,
      source_root: nil,
      source_snapshot: nil,
      heartbeat: nil,
      hardlink_mode: false,
      require_durable: false,
      before_publish: nil
    )
      if hardlink_mode
        with_pinned_hardlink_source(src, source_root: source_root, validate_content: false, heartbeat: heartbeat) do |source, parent, basename, parent_path, manifest|
          validator = lambda do |validate_content: true|
            validate_hardlink_source!(source, parent, basename, parent_path, manifest, validate_content: validate_content, heartbeat: heartbeat)
          end
          publish_source_io_noreplace(
            source,
            dest,
            root: root,
            heartbeat: heartbeat,
            source_validator: validator,
            accepted_modes: LIBRARY_FILE_MODES,
            require_durable: require_durable,
            source_digest: file_manifest_digest(manifest),
            before_publish: before_publish
          )
        end
      else
        source_operation = if source_snapshot
          ->(&operation) { with_pinned_source_snapshot(source_snapshot, validate_content: false, heartbeat: heartbeat, &operation) }
        else
          ->(&operation) { with_pinned_source(src, source_root: source_root, validate_content: false, heartbeat: heartbeat, &operation) }
        end
        source_operation.call do |source, _parent, _basename, _parent_path, validator, source_digest|
          publish_source_io_noreplace(
            source,
            dest,
            root: root,
            heartbeat: heartbeat,
            source_validator: validator,
            accepted_modes: LIBRARY_FILE_MODES,
            require_durable: require_durable,
            source_digest: source_digest,
            before_publish: before_publish
          )
        end
      end
      dest
    end

    # Hardlink a regular source without exposing a pathname selected by a
    # source race. The source name is first linked to a private destination
    # entry, which must match the already-open source descriptor before the
    # existing no-replace publication protocol can make it final.
    def hardlink_noreplace(src, dest, root:, source_root:, require_durable: false, before_publish: nil)
      with_pinned_hardlink_source(src, source_root: source_root, validate_content: false) do |source, source_parent, source_basename, source_parent_path, source_manifest|
        publish_hardlink_noreplace(
          source,
          source_parent,
          source_basename,
          source_parent_path,
          source_manifest,
          dest,
          root: root,
          require_durable: require_durable,
          before_publish: before_publish
        )
      end
      dest
    end

    def stable_hardlink_identity?(*filesystem_entries)
      !hardlink_identity_unreliable?(*filesystem_entries)
    end

    def drvfs_mount?(*filesystem_entries)
      return false unless RUBY_PLATFORM.include?("linux")

      mounts, mount_parents = filesystem_mounts
      filesystem_entries.any? do |entry|
        mount = filesystem_mount_for(entry, mounts, mount_parents)
        mount && drvfs_mount_record?(mount)
      end
    rescue ArgumentError, Encoding::CompatibilityError, IOError, SystemCallError => error
      RemoteResult::Failed.new(error)
    end

    def publish_pinned_io_on_drvfs!(
      source,
      destination_parent:,
      destination_basename:,
      destination_path:,
      root:,
      journal_parent:,
      destination_parent_validator:,
      journal_root: nil,
      journal: nil,
      journal_destination: nil,
      source_validator: nil,
      expected_source_digest: nil,
      accepted_modes: LIBRARY_FILE_MODES,
      require_durable: false,
      heartbeat: nil
    )
      raise Errno::EINVAL, "source is not a regular file" unless source.stat.file?

      if journal
        unless drvfs_mount?(destination_parent) == true
          raise AtomicPublicationUnsupportedError,
            "DrvFS direct-copy publication is only permitted on DrvFS mounts"
        end
        resolved_journal_root = Pathname(
          journal_root.presence || root.presence || Pathname(destination_path).expand_path.dirname
        ).expand_path
        resolved_destination = journal_destination || Pathname(destination_path)
          .expand_path
          .relative_path_from(resolved_journal_root)
          .to_s
        publish_source_io_by_drvfs_exclusive_copy!(
          source,
          destination_parent,
          destination_basename,
          journal: journal,
          journal_destination: resolved_destination,
          destination_parent_validator: destination_parent_validator,
          heartbeat: heartbeat,
          source_validator: source_validator,
          accepted_modes: accepted_modes,
          require_durable: require_durable,
          path: destination_path,
          root: root,
          expected_source_digest: expected_source_digest
        )
        return
      end

      with_drvfs_publication_journal(
        destination_parent: destination_parent,
        destination_path: destination_path,
        root: root,
        journal_root: journal_root,
        journal_parent: journal_parent,
        heartbeat: heartbeat
      ) do |active_journal, active_destination, _journal_record|
        publish_source_io_by_drvfs_exclusive_copy!(
          source,
          destination_parent,
          destination_basename,
          journal: active_journal,
          journal_destination: active_destination,
          destination_parent_validator: destination_parent_validator,
          heartbeat: heartbeat,
          source_validator: source_validator,
          accepted_modes: accepted_modes,
          require_durable: require_durable,
          path: destination_path,
          root: root,
          expected_source_digest: expected_source_digest
        )
      end
    end

    def with_drvfs_publication_journal(
      destination_parent:,
      destination_path:,
      root:,
      journal_parent:,
      journal_root: nil,
      heartbeat: nil
    )
      unless drvfs_mount?(destination_parent) == true
        raise AtomicPublicationUnsupportedError,
          "DrvFS direct-copy publication is only permitted on DrvFS mounts"
      end

      resolved_journal_root = Pathname(
        journal_root.presence || root.presence || Pathname(destination_path).expand_path.dirname
      ).expand_path
      journal_destination = Pathname(destination_path)
        .expand_path
        .relative_path_from(resolved_journal_root)
        .to_s
      with_drvfs_copy_journal(
        journal_parent,
        heartbeat: heartbeat,
        path: destination_path,
        root: root
      ) do |journal, journal_record|
        yield journal, journal_destination, journal_record
      end
    end

    def drvfs_journal_status(root, destination_path:)
      journal_root = Pathname(root).expand_path
      journal_destination = Pathname(destination_path)
        .expand_path
        .relative_path_from(journal_root)
        .to_s
        .b
      status = :clean
      with_pinned_directory(
        journal_root,
        root: journal_root,
        create: false,
        mode: DIRECTORY_MODE
      ) do |journal_parent|
        begin
          descriptor = native_openat(
            journal_parent.fileno,
            DRVFS_COPY_JOURNAL_BASENAME,
            File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
            0
          )
        rescue Errno::ENOENT
          return :clean
        end
        journal = File.for_fd(descriptor, "rb", autoclose: true)
        begin
          return :malformed unless journal.stat.file?
          return :malformed unless private_entry_owned_by_process?(journal.stat, journal_parent)

          record = drvfs_copy_journal_record(journal.read)
          if record[:state] == :malformed
            status = :malformed
          elsif !record[:state].in?(DRVFS_COPY_TERMINAL_STATES)
            status = record[:destination] == journal_destination ? :interrupted_destination : :interrupted_other
          elsif record[:state] == :conflict && record[:destination] == journal_destination
            status = :conflict_destination
          end
        ensure
          journal.close unless journal.closed?
        end
      end
      status
    end

    # A publication proof is taken from the private descriptor before its name
    # is published, so a journal that outlives a crash can still tell this
    # import's inode from whatever occupies the pathname afterwards. An inode
    # number can be reused once the private file is gone. Size, mtime, and
    # content keep such a reuse from passing as the published file.
    def publication_identity_matches?(proof, stat)
      return false unless stat.file?
      return false unless proof["exclusive_inode"] == true && stat.nlink == 1
      return false unless file_identity(stat) == [ proof["device"], proof["inode"] ]
      return false unless stat.size == proof["size"]

      proof["mtime_ns"].nil? || publication_mtime(stat) == proof["mtime_ns"]
    end

    def publication_content_matches?(proof, io, deadline: nil)
      stat = io.stat
      return false unless publication_identity_matches?(proof, stat)
      return true if proof["digest"].nil?

      snapshot = file_manifest_entry(stat)
      catch(:publication_verification_expired) do
        check_budget = lambda do
          throw :publication_verification_expired, false if deadline && publication_verification_time >= deadline
        end
        check_budget.call
        pinned_content_matches?(io, proof["digest"], stat.size, heartbeat: check_budget) && file_manifest_entry(io.stat) == snapshot
      end
    end

    def publication_verification_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def publication_parent_matches?(proof, parent_stat)
      file_identity(parent_stat) == [ proof["parent_device"], proof["parent_inode"] ]
    end

    # Create a no-replace library entry that is a symlink to a verified regular
    # source, resolving one immediate source symlink for debrid/rclone staging.
    # Publication uses symlinkat against a pinned destination parent so an
    # ancestor rename cannot redirect the library entry outside the root.
    def reference_noreplace(
      src,
      dest,
      root:,
      source_root:,
      source_snapshot: nil,
      authorized_roots: nil,
      authorized_root_snapshot: nil,
      before_publish: nil
    )
      source_path = Pathname(src).expand_path
      destination_path = Pathname(dest).expand_path
      validate_reference_root_snapshot!(authorized_root_snapshot) if authorized_root_snapshot

      with_pinned_reference_source(
        source_path,
        source_root: source_root,
        source_snapshot: source_snapshot,
        authorized_roots: authorized_roots
      ) do |source, target|
        raise Errno::EINVAL, "source is not a regular file" unless source.stat.file?

        with_pinned_destination_parent(destination_path, root: root) do |parent, basename, parent_path|
          begin
            existing = native_openat(
              parent.fileno,
              basename,
              File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
              0
            )
            IO.for_fd(existing).close
            raise Errno::EEXIST, destination_path.to_s
          rescue Errno::ENOENT => error
            RemoteResult::Failed.new(error)
            # Destination name is free.
          rescue Errno::ELOOP
            raise Errno::EEXIST, destination_path.to_s
          end

          # The target records intent, not ownership: another writer can
          # create an identical link after this attempt fails. Cancellation
          # retains these entries because there is no private inode proof.
          before_publish&.call(publication_symlink_proof(target, parent))
          begin
            native_symlinkat(target, parent.fileno, basename)
          rescue Errno::EEXIST
            raise
          end

          begin
            link_target = native_readlinkat(parent.fileno, basename)
            unless link_target == target
              # The name may have been replaced after symlinkat. Retain it;
              # there is no descriptor-based unlink primitive for symlinks.
              raise UnsafePathError, "reference publication did not produce the expected symlink"
            end
          rescue Errno::ENOENT
            raise UnsafePathError, "reference publication did not produce the expected symlink"
          rescue Errno::EINVAL, SystemCallError
            # Basename is no longer a symlink (replacement). Leave it alone.
            raise UnsafePathError, "reference publication did not produce the expected symlink"
          end
          validate_current_directory_identity!(parent_path, parent)
        end
      end
      validate_reference_root_snapshot!(authorized_root_snapshot) if authorized_root_snapshot

      dest.to_s
    end

    def reference_target_matches?(
      source,
      destination,
      root:,
      source_root: nil,
      source_snapshot: nil,
      authorized_root_snapshot: nil
    )
      if source_root.nil? == source_snapshot.nil?
        raise ArgumentError, "reference source requires exactly one authorization snapshot"
      end

      source_path = Pathname(source).expand_path
      if source_snapshot && source_path != source_snapshot.path
        raise UnsafePathError, "reference source does not match its authorization snapshot"
      end
      validate_reference_root_snapshot!(authorized_root_snapshot) if authorized_root_snapshot
      result = nil
      with_pinned_reference_source(
        source_path,
        source_root: source_root,
        source_snapshot: source_snapshot
      ) do |pinned_source, target|
        raise Errno::EINVAL, "source is not a regular file" unless pinned_source.stat.file?

        with_pinned_destination_parent(destination, root: root) do |parent, basename, parent_path|
          matches = begin
            native_readlinkat(parent.fileno, basename) == target
          rescue Errno::EINVAL => error
            RemoteResult::Failed.new(error)
          end
          validate_current_directory_identity!(parent_path, parent)
          result = matches
        end
      end
      validate_reference_root_snapshot!(authorized_root_snapshot) if authorized_root_snapshot
      result
    end

    # Resolve only an immediate source symlink. Both the staging parent and the
    # final regular-file parent are pinned and revalidated; the final leaf is
    # always opened with O_NOFOLLOW.
    def snapshot_reference_source(path, authorized_roots:)
      expanded = Pathname(path).expand_path
      roots = canonical_reference_roots(authorized_roots)
      raise UnsafePathError, "reference source has no authorized target root" if roots.empty?

      canonical_parent = expanded.parent.realpath
      with_pinned_absolute_directory(canonical_parent) do |parent|
        validate_current_directory_identity!(expanded.parent, parent)
        link_target = native_readlinkat(parent.fileno, expanded.basename.to_s)
        return snapshot_reference_source_at(
          expanded,
          parent,
          canonical_parent,
          link_target,
          roots
        )
      end
    rescue Errno::ELOOP, Errno::ENOTDIR => error
      raise UnsafePathError, "reference target contains a symbolic link or non-directory: #{error.message}"
    end

    def snapshot_reference_root(path)
      canonical_reference_roots([ path ]).first ||
        raise(UnsafePathError, "reference target root is not safely accessible")
    end

    def validate_reference_root_snapshot!(snapshot)
      unless snapshot.is_a?(ReferenceRootSnapshot)
        raise UnsafePathError, "reference target root snapshot is invalid"
      end

      validate_reference_root_identity!(
        snapshot.path,
        device: snapshot.device,
        inode: snapshot.inode
      )
    end

    # Publish from a source descriptor already pinned by the caller (for
    # example, a verified HTTP Tempfile) without resolving its pathname again.
    def cp_io_noreplace(source, dest, root: nil, heartbeat: nil, before_publish: nil)
      raise Errno::EINVAL, "source is not a regular file" unless source.stat.file?

      publish_source_io_noreplace(
        source,
        dest,
        root: root,
        heartbeat: heartbeat,
        before_publish: before_publish
      )
      dest
    end

    # Move with the same crash-safe publication as cp_noreplace. The source is
    # removed through its pinned parent descriptor only after its pathname,
    # descriptor identity, and parent identity have all been revalidated.
    def mv_noreplace(
      src,
      dest,
      root: nil,
      source_root: nil,
      heartbeat: nil
    )
      source_snapshot = snapshot_source_file(src, source_root: source_root, heartbeat: heartbeat)
      cp_noreplace(
        src,
        dest,
        root: root,
        source_root: source_root,
        source_snapshot: source_snapshot,
        heartbeat: heartbeat,
        require_durable: true
      )
      destination_snapshot = verified_library_file_snapshot(
        src,
        dest,
        root: root,
        source_snapshot: source_snapshot,
        require_durable: true
      )
      raise Errno::ESTALE, "destination changed after no-clobber move" unless RemoteResult.succeeded?(destination_snapshot)
      unless RemoteResult.succeeded?(remove_source_file(source_snapshot, destination_snapshot: destination_snapshot))
        raise Errno::ESTALE, "source changed after no-clobber move"
      end

      dest
    end

    # Publish a complete, regular-only directory tree. The default path is an
    # atomic no-replace rename: the tree becomes visible at one instant and no
    # pre-existing destination can be replaced. Some NFS servers reject
    # RENAME_NOREPLACE. Operators may explicitly allow the weaker, non-atomic
    # check-then-rename compatibility path when the export has a single writer.
    def mv_directory_noreplace(
      source,
      destination,
      root:,
      source_root: nil,
      heartbeat: nil,
      allow_nonatomic: false,
      before_publish: nil
    )
      source_root ||= snapshot_source_root(source, heartbeat: heartbeat)
      source_path = Pathname(source).expand_path
      destination_path = Pathname(destination).expand_path
      if destination_path == source_path || destination_path.to_s.start_with?("#{source_path}#{File::SEPARATOR}")
        raise Errno::EINVAL, "destination directory is inside the source tree"
      end

      with_pinned_absolute_directory(source_root.canonical_parent_path) do |source_parent|
        unless file_identity(source_parent.stat) == [ source_root.parent_device, source_root.parent_inode ]
          raise Errno::ESTALE, "source parent identity changed during publication"
        end
        validate_current_directory_identity!(source_root.parent_path, source_parent)

        source_directory = open_pinned_directory_child(source_parent, source_path.basename.to_s)
        begin
          unless file_identity(source_directory.stat) == [ source_root.device, source_root.inode ] &&
              snapshot_pinned_regular_tree(source_directory, heartbeat: heartbeat) == source_root.entries
            raise Errno::ESTALE, "source directory changed before publication"
          end
          secure_pinned_library_tree!(source_directory, heartbeat: heartbeat)

          with_pinned_destination_parent(destination_path, root: root) do |destination_parent, basename, parent_path|
            if before_publish && !hardlink_identity_unreliable?(destination_parent)
              before_publish.call(directory_publication_proofs(source_root, source_directory, destination_parent))
            end

            published = begin
              native_rename_noreplace(
                source_parent.fileno,
                source_path.basename.to_s,
                destination_parent.fileno,
                basename
              )
            rescue Errno::EINVAL => error
              RemoteResult::Failed.new(error)
            end

            unless published == true
              unless allow_nonatomic
                raise AtomicPublicationUnsupportedError,
                  "The destination filesystem cannot atomically publish library directories. " \
                    "Enable non-atomic NFS directory publication only for a single-writer export."
              end

              Rails.logger.warn(
                "[FileCopyService] Using operator-authorized non-atomic directory publication for #{destination_path}"
              )
              begin
                if pinned_child_identity(destination_parent, basename, directory: true)
                  raise Errno::EEXIST, "destination directory already exists"
                end
              rescue SystemCallError => error
                raise unless error.is_a?(Errno::ENOENT)
              end

              validate_current_directory_identity!(parent_path, destination_parent)
              native_renameat(
                source_parent.fileno,
                source_path.basename.to_s,
                destination_parent.fileno,
                basename
              )
            end

            expected_identity = [ source_root.device, source_root.inode ]
            unless pinned_child_identity(destination_parent, basename, directory: true) == expected_identity
              raise Errno::ESTALE, "published directory identity changed"
            end
            validate_current_directory_identity!(parent_path, destination_parent)
            sync_io(source_parent)
            sync_io(destination_parent)
          end
        ensure
          source_directory.close unless source_directory.closed?
        end
      end
      destination
    end

    # Content-only manifest used to reconcile a complete directory after a
    # worker exits between filesystem publication and database completion.
    def directory_content_manifest(path, root:, heartbeat: nil)
      manifest = {}
      with_pinned_directory(path, root: root, create: false, mode: DIRECTORY_MODE) do |directory|
        digest_pinned_regular_tree(directory, manifest: manifest, heartbeat: heartbeat)
      end
      manifest
    rescue Errno::ELOOP, Errno::ENOTDIR => error
      raise UnsafePathError, "directory contains a symbolic link or non-regular path: #{error.message}"
    end

    def file_content_manifest(path, root:, heartbeat: nil)
      with_pinned_destination_parent(path, root: root) do |parent, basename, parent_path|
        with_pinned_regular_child(parent, basename) do |file|
          stat = file.stat
          digest = OpenSSL::Digest::SHA256.new
          buffer = +""
          while file.read(BUFFER_SIZE, buffer)
            digest << buffer
            heartbeat&.call
          end
          validate_current_directory_identity!(parent_path, parent)
          return [ "file", stat.size, digest.hexdigest ]
        end
      end
    rescue Errno::ELOOP, Errno::ENOTDIR => error
      raise UnsafePathError, "file path contains a symbolic link or non-directory: #{error.message}"
    end

    # Create a destination directory relative to a trusted output root while
    # rejecting symlinks and non-directories in every path component. Pre-existing
    # library directories are never chmodded: shared NFS/CIFS libraries may be
    # libraries may be writable through group permissions or ACLs without being
    # owned by this process. Newly created components still recover the requested
    # access bits from a restrictive umask while retaining inherited special bits.
    # Validate the effective ACL-backed write/traverse access afterward. Explicit
    # private modes retain the strict chmod behavior expected by their callers.
    def ensure_directory(path, root:, mode: DIRECTORY_MODE)
      preserve_shared_permissions = mode == DIRECTORY_MODE
      with_pinned_directory(
        path,
        root: root,
        create: true,
        mode: mode,
        chmod_existing: !preserve_shared_permissions,
        chmod_created: true,
        preserve_created_special_bits: preserve_shared_permissions
      ) do |directory|
        if preserve_shared_permissions
          verify_directory_writable!(directory, path: path, root: root)
        end
        sync_io(directory)
      end
      path
    end

    # chmod one library entry through a no-follow descriptor so a symlink cannot
    # redirect the mode change onto another inode. A regular file with more
    # than one link is skipped: fchmod would change every name for that inode,
    # including a retained download. The link count is read from the same
    # descriptor that would be chmodded. Callers decide whether a failure is fatal.
    def chmod_nofollow(path, mode, root:, directory:)
      with_pinned_destination_parent(path, root: root) do |parent, basename, parent_path|
        if directory
          child = open_pinned_directory_child(parent, basename)
          begin
            native_fchmod(child.fileno, mode)
          ensure
            child.close unless child.closed?
          end
        else
          with_pinned_regular_child(parent, basename) do |file|
            next if file.stat.nlink > 1

            native_fchmod(file.fileno, mode)
          end
        end
        validate_current_directory_identity!(parent_path, parent)
      end
      path
    end

    # Stat a library file through a no-follow descriptor. Move cleanup compares
    # this manifest, so a later mode change has to be recorded or the download
    # is kept as if the library file had been replaced.
    def library_file_manifest(path, root:)
      manifest = nil
      with_pinned_destination_parent(path, root: root) do |parent, basename, parent_path|
        with_pinned_regular_child(parent, basename) do |file|
          manifest = file_manifest_entry(file.stat).freeze
        end
        validate_current_directory_identity!(parent_path, parent)
      end
      manifest || RemoteResult::Failed.new(Errno::ENOENT.new("library file is absent"))
    rescue SystemCallError, UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    def secure_private_directory!(path, root:, create: true)
      with_pinned_directory(
        path,
        root: root,
        create: create,
        mode: 0o700,
        chmod_existing: true
      ) do |directory|
        unless private_entry_owned_by_process?(directory.stat, directory)
          raise UnsafePathError, "private staging directory is owned by another user"
        end
        apply_directory_mode!(directory, 0o700)
        sync_io(directory)
      end
      path
    end

    def private_directory_modes_exact?(path, root:, mode: 0o700)
      path = Pathname(path).expand_path
      expanded_root, canonical_root, relative = destination_root_and_relative(path, root)
      with_pinned_absolute_directory(canonical_root) do |root_directory|
        validate_current_directory_identity!(expanded_root, root_directory)
        current = root_directory
        handles = []
        begin
          relative.each_filename do |part|
            next if part == "."
            raise UnsafePathError, "parent traversal is not allowed" if part == ".."

            child = open_pinned_directory_child(current, part)
            handles << child
            current = child
            return false unless (child.stat.mode & 0o7777) == mode
          end
          return false unless (current.stat.mode & 0o7777) == mode

          validate_current_directory_identity!(path, current)
          true
        ensure
          handles.reverse_each { |handle| handle.close unless handle.closed? }
        end
      end
    end

    def create_private_directory(parent_path, root:, prefix:)
      unless prefix.match?(/\A[a-zA-Z0-9_-]+\z/)
        raise UnsafePathError, "private directory prefix is unsafe"
      end

      with_pinned_directory(parent_path, root: root, create: true, mode: 0o700) do |parent|
        unless private_entry_owned_by_process?(parent.stat, parent)
          raise UnsafePathError, "private staging parent is owned by another user"
        end
        apply_directory_mode!(parent, 0o700)

        loop do
          basename = "#{prefix}#{SecureRandom.hex(16)}"
          begin
            native_mkdirat(parent.fileno, basename, 0o700)
          rescue Errno::EEXIST
            next
          end
          child = open_pinned_directory_child(parent, basename)
          begin
            apply_directory_mode!(child, 0o700)
            sync_io(child)
            sync_io(parent)
            stat = child.stat
            parent_stat = parent.stat
            validate_current_directory_identity!(parent_path, parent)
            validate_current_directory_identity!(File.join(parent_path, basename), child)
            return DirectoryChild.new(
              name: File.join(parent_path, basename),
              device: stat.dev,
              inode: stat.ino,
              type: :directory,
              mtime: stat.mtime,
              parent_device: parent_stat.dev,
              parent_inode: parent_stat.ino
            )
          ensure
            child.close unless child.closed?
          end
        end
      end
    end

    # Create and return an already-open private regular file beneath a pinned
    # directory. Callers perform all I/O through the returned descriptor, so a
    # later ancestor rename or symlink swap cannot redirect staged bytes.
    def create_private_file(parent_path, root:, prefix:, suffix: "")
      unless prefix.match?(/\A\.?[a-zA-Z0-9_-]+\z/) && suffix.match?(/\A(?:\.[a-zA-Z0-9_-]+)?\z/)
        raise UnsafePathError, "private file name is unsafe"
      end

      with_pinned_directory(parent_path, root: root, create: false, mode: 0o700) do |parent|
        unless private_entry_owned_by_process?(parent.stat, parent)
          raise UnsafePathError, "private staging directory is owned by another user"
        end

        loop do
          basename = "#{prefix}#{SecureRandom.hex(16)}#{suffix}"
          descriptor = begin
            native_openat(
              parent.fileno,
              basename,
              File::RDWR | File::CREAT | File::EXCL | File::NOFOLLOW,
              0o600
            )
          rescue Errno::EEXIST
            next
          end
          file = File.for_fd(descriptor, "r+b", autoclose: true)
          identity = file_identity(file.stat)
          begin
            raise UnsafePathError, "created staging path is not a regular file" unless file.stat.file?

            native_fchmod(file.fileno, 0o600)
            flush_and_sync(file)
            validate_current_directory_identity!(parent_path, parent)
            with_pinned_regular_child(parent, basename) do |current|
              unless file_identity(current.stat) == identity
                raise Errno::ESTALE, "private staging file changed during creation"
              end
            end
            sync_io(parent)
            return PrivateFile.new(
              io: file,
              name: File.join(parent_path, basename),
              device: identity.first,
              inode: identity.last
            )
          rescue
            file.close unless file.closed?
            remove_pinned_child_if_identity(parent, basename, identity)
            sync_io(parent)
            raise
          end
        end
      end
    end

    # Coordinate work on a stable private pathname through a no-follow file
    # beneath a pinned directory. Lock files persist so separate processes can
    # never flock different inodes for the same logical lock.
    def with_private_lock(path, root:, nonblock: false)
      raise ArgumentError, "a lock block is required" unless block_given?

      with_pinned_destination_parent(path, root: root) do |parent, basename, parent_path|
        attempts = 0
        descriptor = begin
          attempts += 1
          native_openat(
            parent.fileno,
            basename,
            File::RDWR | File::CREAT | File::NOFOLLOW,
            0o600
          )
        rescue Errno::ENOENT
          retry if attempts < 3

          raise
        end
        lock = File.for_fd(descriptor, "r+b", autoclose: true)
        begin
          stat = lock.stat
          unless stat.file? && private_entry_owned_by_process?(stat, parent)
            raise UnsafePathError, "private lock is not an application-owned regular file"
          end

          native_fchmod(lock.fileno, 0o600)
          lock_flags = File::LOCK_EX
          lock_flags |= File::LOCK_NB if nonblock
          acquired = begin
            lock.flock(lock_flags)
          rescue Errno::EWOULDBLOCK => error
            raise unless nonblock

            RemoteResult::Failed.new(error)
          end
          return false if nonblock && !acquired
          raise UnsafePathError, "private lock could not be acquired" unless acquired

          identity = file_identity(lock.stat)
          with_pinned_regular_child(parent, basename) do |current|
            raise Errno::ESTALE, "private lock changed before use" unless file_identity(current.stat) == identity
          end
          validate_current_directory_identity!(parent_path, parent)

          result = yield

          with_pinned_regular_child(parent, basename) do |current|
            raise Errno::ESTALE, "private lock changed during use" unless file_identity(current.stat) == identity
          end
          validate_current_directory_identity!(parent_path, parent)
          result
        ensure
          lock.close unless lock.closed?
        end
      end
    end

    # Like with_private_lock, but the caller keeps the descriptor. Closing it
    # releases the lock. A shared holder can outlive the call that acquired it.
    def open_held_private_lock(path, root:, shared: false, nonblock: false)
      with_pinned_destination_parent(path, root: root) do |parent, basename, parent_path|
        attempts = 0
        descriptor = begin
          attempts += 1
          native_openat(
            parent.fileno,
            basename,
            File::RDWR | File::CREAT | File::NOFOLLOW,
            0o600
          )
        rescue Errno::ENOENT
          retry if attempts < 3

          raise
        end
        lock = File.for_fd(descriptor, "r+b", autoclose: true)
        acquired = nil
        begin
          stat = lock.stat
          unless stat.file? && private_entry_owned_by_process?(stat, parent)
            raise UnsafePathError, "private lock is not an application-owned regular file"
          end

          native_fchmod(lock.fileno, 0o600)
          lock_flags = shared ? File::LOCK_SH : File::LOCK_EX
          lock_flags |= File::LOCK_NB if nonblock
          acquired = begin
            lock.flock(lock_flags)
          rescue Errno::EWOULDBLOCK => error
            raise unless nonblock

            RemoteResult::Failed.new(error)
          end
          if acquired && !RemoteResult.failed?(acquired)
            identity = file_identity(lock.stat)
            with_pinned_regular_child(parent, basename) do |current|
              raise Errno::ESTALE, "private lock changed before use" unless file_identity(current.stat) == identity
            end
            validate_current_directory_identity!(parent_path, parent)
          end
        rescue
          lock.close unless lock.closed?
          raise
        end
        if acquired && !RemoteResult.failed?(acquired)
          lock
        else
          lock.close unless lock.closed?
          false
        end
      end
    end

    # Open a regular file beneath a trusted root through no-follow parent
    # descriptors and transfer ownership of that exact descriptor to the
    # caller. The pathname may subsequently be replaced without changing the
    # bytes read from the returned descriptor.
    def open_pinned_regular_file(path, root:, expected_device:, expected_inode:)
      opened = nil
      with_pinned_destination_parent(path, root: root) do |parent, basename, parent_path|
        descriptor = native_openat(
          parent.fileno,
          basename,
          File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
          0
        )
        candidate = File.for_fd(descriptor, "rb", autoclose: true)
        begin
          stat = candidate.stat
          unless stat.file? && [ stat.dev, stat.ino ] == [ expected_device, expected_inode ]
            raise Errno::ESTALE, "regular file changed after download authorization"
          end

          validate_current_directory_identity!(parent_path, parent)
          opened = candidate
          candidate = nil
        ensure
          candidate&.close unless candidate&.closed?
        end
      end
      opened
    rescue Errno::ELOOP, Errno::ENOTDIR => error
      raise UnsafePathError, "download path contains a symbolic link or non-directory: #{error.message}"
    end

    # Yield a regular file through a pinned parent and reject any identity/stat change across the read.
    def with_regular_file(path, root:, authorized_root_snapshot: nil)
      raise ArgumentError, "a file block is required" unless block_given?

      result = with_pinned_destination_parent(
        path,
        root: root,
        root_snapshot: authorized_root_snapshot
      ) do |parent, basename, parent_path|
        with_pinned_regular_child(parent, basename) do |file|
          expected = file_manifest_entry(file.stat)
          result = yield file
          raise Errno::ESTALE, "regular file changed during validation" unless file_manifest_entry(file.stat) == expected

          with_pinned_regular_child(parent, basename) do |current|
            raise Errno::ESTALE, "regular file changed after validation" unless file_manifest_entry(current.stat) == expected
          end
          validate_current_directory_identity!(parent_path, parent)
          result
        end
      end
      validate_reference_root_snapshot!(authorized_root_snapshot) if authorized_root_snapshot
      result
    end

    # Refresh a regular file's cleanup lease through its pinned descriptor.
    # Identity is checked before and after futimes so a pathname replacement is
    # never refreshed on behalf of the validated file.
    def refresh_regular_file_times(path, root:)
      with_pinned_destination_parent(path, root: root) do |parent, basename, parent_path|
        with_pinned_regular_child(parent, basename) do |file|
          identity = file_identity(file.stat)
          native_futimes_now(file.fileno)
          sync_io(file)
          with_pinned_regular_child(parent, basename) do |current|
            raise Errno::ESTALE, "regular file changed while its lease was refreshed" unless file_identity(current.stat) == identity
          end
          validate_current_directory_identity!(parent_path, parent)
        end
      end
      true
    end

    # Atomically publish a complete PrivateFile into the same pinned directory.
    # Publication is no-replace and uses the existing platform fallback.
    def publish_private_file_noreplace(private_file, destination, root:, mode: 0o600)
      source = Pathname(private_file.name).expand_path
      destination = Pathname(destination).expand_path
      unless source.parent == destination.parent && source.basename != destination.basename
        raise UnsafePathError, "private publication paths do not share a safe parent"
      end
      unless private_file.io.stat.file? && file_identity(private_file.io.stat) == [ private_file.device, private_file.inode ]
        raise Errno::ESTALE, "private publication descriptor changed"
      end

      native_fchmod(private_file.io.fileno, mode)
      flush_and_sync(private_file.io)
      with_pinned_destination_parent(destination, root: root) do |parent, basename, parent_path|
        with_pinned_regular_child(parent, source.basename.to_s) do |current|
          unless file_identity(current.stat) == [ private_file.device, private_file.inode ]
            raise Errno::ESTALE, "private publication source changed"
          end

          publication_method = if hardlink_identity_unreliable?(parent)
            publish_private_child_atomically_noreplace!(
              parent,
              source.basename.to_s,
              basename,
              allow_link_fallback: false
            )
          else
            publish_private_child_atomically_noreplace!(
              parent,
              source.basename.to_s,
              basename
            )
          end
        end
        begin
          validate_published_child!(
            parent,
            basename,
            [ private_file.device, private_file.inode ],
            expected_mode: mode
          )
        rescue Errno::EINVAL => error
          raise unless publication_method == :link

          raise AmbiguousPublicationError,
            "The linked destination could not be verified after publication: #{error.message}"
        end
        validate_current_directory_identity!(parent_path, parent)
        sync_io(parent)
      end
      destination.to_s
    end

    def remove_private_file(private_file, root:)
      source = Pathname(private_file.name).expand_path
      removed = false
      with_pinned_destination_parent(source, root: root) do |parent, basename, parent_path|
        return false if hardlink_identity_unreliable?(parent)

        with_pinned_regular_child(parent, basename) do |current|
          next unless file_identity(current.stat) == [ private_file.device, private_file.inode ]

          native_unlinkat(parent.fileno, basename)
          removed = true
        end
        validate_current_directory_identity!(parent_path, parent)
        sync_io(parent)
      end
      removed
    rescue Errno::ENOENT => error
      RemoteResult::Failed.new(error)
    end

    # Remove a regular file only after atomically moving it to a unique name
    # inside the same pinned private directory and verifying that the moved
    # entry is the inode inspected by this process.
    def remove_regular_file_safely(
      path,
      root:,
      expected_identity: nil,
      expected_parent_identity: nil,
      maximum_mtime: nil
    )
      path = Pathname(path).expand_path
      with_pinned_destination_parent(path, root: root) do |parent, basename, parent_path|
        if hardlink_identity_unreliable?(parent)
          raise UnsafePathError, "cleanup requires stable filesystem identities"
        end
        if expected_parent_identity && file_identity(parent.stat) != expected_parent_identity
          raise Errno::ESTALE, "cleanup directory changed before file removal"
        end

        inspected_identity = nil
        with_pinned_regular_child(parent, basename) do |current|
          stat = current.stat
          inspected_identity = file_identity(stat)
          if expected_identity && inspected_identity != expected_identity
            raise Errno::ESTALE, "cleanup file changed before removal"
          end
          return false if maximum_mtime && stat.mtime > maximum_mtime
        end

        quarantine = ".shelfarr-discard-#{inspected_identity.first.to_s(16)}-" \
          "#{inspected_identity.last.to_s(16)}-#{SecureRandom.hex(16)}.tmp"
        renamed = native_rename_noreplace_compatibility(
          parent.fileno,
          basename,
          parent.fileno,
          quarantine
        )
        unless renamed == true
          raise AtomicPublicationUnsupportedError,
            "The cache filesystem cannot atomically quarantine invalid files"
        end

        actual_identity = nil
        with_pinned_regular_child(parent, quarantine) do |current|
          actual_identity = file_identity(current.stat)
        end
        unless actual_identity == inspected_identity
          restored = native_rename_noreplace_compatibility(
            parent.fileno,
            quarantine,
            parent.fileno,
            basename
          )
          unless restored == true
            raise UnsafePathError, "a changed cache file was retained for manual review"
          end

          raise Errno::ESTALE, "cache file changed while it was quarantined"
        end

        native_unlinkat(parent.fileno, quarantine)
        validate_current_directory_identity!(parent_path, parent)
        sync_io(parent)
        true
      end
    rescue Errno::ENOENT => error
      RemoteResult::Failed.new(error)
    end

    # Safely materialize a regular staging file at a caller-validated relative
    # path. Every ancestor and the output itself stay pinned by descriptors for
    # the duration of the write. The incomplete file is unlinked on failure.
    def with_private_file_noreplace(staging_path, relative_path, root:)
      staging_path = Pathname(staging_path).expand_path
      relative = safe_relative_path(relative_path)
      raise UnsafePathError, "private file path must name a file" if relative.to_s == "."

      result = nil
      with_pinned_directory(staging_path, root: root, create: false, mode: 0o700) do |staging|
        with_pinned_relative_directory(staging, relative.dirname, create: true, mode: 0o700) do |parent|
          basename = relative.basename.to_s
          identity = nil
          begin
            with_created_regular_child(parent, basename, 0o600) do |output|
              identity = file_identity(output.stat)
              result = yield output
              native_fchmod(output.fileno, 0o600)
              flush_and_sync(output)
            end
            validate_current_directory_identity!(staging_path, staging)
            validate_current_directory_identity!(staging_path.join(relative.dirname), parent)
            with_pinned_regular_child(parent, basename) do |current|
              unless file_identity(current.stat) == identity
                raise Errno::ESTALE, "private staging file changed while it was written"
              end
            end
            sync_io(parent)
            sync_io(staging)
          rescue
            remove_pinned_child_if_identity(parent, basename, identity)
            sync_io(parent)
            raise
          end
        end
      end
      result
    end

    def ensure_private_relative_directory(staging_path, relative_path, root:)
      staging_path = Pathname(staging_path).expand_path
      relative = safe_relative_path(relative_path)

      with_pinned_directory(staging_path, root: root, create: false, mode: 0o700) do |staging|
        with_pinned_relative_directory(staging, relative, create: true, mode: 0o700) do |directory|
          apply_directory_mode!(directory, 0o700)
          sync_io(directory)
          validate_current_directory_identity!(staging_path, staging)
          validate_current_directory_identity!(staging_path.join(relative), directory)
        end
        sync_io(staging)
      end
      staging_path.join(relative).to_s
    end

    def directory_children(path, root:)
      children = []
      with_pinned_directory(path, root: root, create: false, mode: DIRECTORY_MODE) do |directory|
        pinned_directory_children(directory).each do |entry|
          descriptor = native_openat(
            directory.fileno,
            entry,
            File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
            0
          )
          child = IO.new(descriptor, "rb", autoclose: true)
          begin
            stat = child.stat
            type = if stat.directory?
              :directory
            elsif stat.file?
              :file
            else
              :special
            end
            children << DirectoryChild.new(
              name: entry,
              device: stat.dev,
              inode: stat.ino,
              type: type,
              mtime: stat.mtime
            )
          ensure
            child.close unless child.closed?
          end
        rescue Errno::ENOENT, Errno::ELOOP
          next
        end
      end
      children
    end

    def directory_identity(path, root:)
      with_pinned_directory(path, root: root, create: false, mode: DIRECTORY_MODE) do |directory|
        stat = directory.stat
        return [ stat.dev, stat.ino ]
      end
    end

    def remove_directory_child_if_identity(
      parent_path,
      child_name,
      root:,
      device:,
      inode:,
      allow_nonatomic: SettingsService.get(:allow_nonatomic_nfs_directory_publication)
    )
      if child_name.include?(File::SEPARATOR) || child_name.in?([ ".", ".." ])
        raise UnsafePathError, "directory child name is unsafe"
      end

      parent_path = Pathname(parent_path).expand_path
      snapshot = nil
      with_pinned_directory(parent_path, root: root, create: false, mode: 0o700) do |parent|
        return false if hardlink_identity_unreliable?(parent)

        child = open_pinned_directory_child(parent, child_name)
        begin
          stat = child.stat
          return false unless [ stat.dev, stat.ino ] == [ device, inode ]

          canonical_parent = parent_path.realpath
          parent_stat = parent.stat
          snapshot = SourceRoot.new(
            path: parent_path.join(child_name),
            canonical_path: canonical_parent.join(child_name),
            device: stat.dev,
            inode: stat.ino,
            size: stat.size,
            mtime: stat.mtime.to_r,
            ctime: stat.ctime.to_r,
            parent_path: parent_path,
            canonical_parent_path: canonical_parent,
            parent_device: parent_stat.dev,
            parent_inode: parent_stat.ino,
            entries: snapshot_pinned_regular_tree(child).freeze
          ).freeze
          validate_current_directory_identity!(parent_path, parent)
          validate_current_directory_identity!(snapshot.path, child)
        ensure
          child.close unless child.closed?
        end
      end

      remove_source_tree(snapshot, allow_nonatomic: allow_nonatomic)
    rescue Errno::ENOENT, Errno::ESTALE, UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    # DrvFS can change inode identities during rename, so the generic
    # quarantine-based remover must continue to reject it. Direct-download v2
    # staging is an application-authenticated private namespace and can be
    # removed without RENAME_NOREPLACE. Callers must validate that parent_path
    # and child_name name that exact namespace. Pass require_drvfs: false only
    # for that namespace; other filesystems can reject the rename flag too.
    def remove_owned_private_tree_on_drvfs(
      parent_path,
      child_name,
      root:,
      expected_identity:,
      expected_parent_identity:,
      require_drvfs: true
    )
      if child_name.include?(File::SEPARATOR) || child_name.in?([ ".", ".." ])
        return :retained
      end

      on_drvfs = false
      # :fallback lets the caller quarantine-delete. DrvFS must not take that path.
      refusal = lambda { on_drvfs ? :retained : :fallback }

      begin
        with_pinned_directory(parent_path, root: root, create: false, mode: 0o700) do |parent|
          mount = drvfs_mount?(parent)
          return :retained if RemoteResult.failed?(mount)

          on_drvfs = mount == true
          if require_drvfs
            return :not_drvfs unless on_drvfs
          end

          parent_stat = parent.stat
          if expected_parent_identity && file_identity(parent_stat) != expected_parent_identity
            return refusal.call
          end
          unless drvfs_private_staging_directory?(parent_stat, parent, root: true)
            return refusal.call
          end

          child = begin
            open_pinned_directory_child(parent, child_name)
          rescue Errno::ENOENT
            return :missing
          end
          begin
            child_stat = child.stat
            child_identity = file_identity(child_stat)
            return refusal.call if expected_identity && child_identity != expected_identity
            return refusal.call unless drvfs_private_staging_directory?(child_stat, parent, root: true)

            root_manifest = drvfs_private_staging_manifest(child_stat, parent)
            current_root = lambda do
              validate_current_directory_identity!(Pathname(parent_path).expand_path, parent)
              drvfs_private_staging_child_manifest(parent, child_name) == root_manifest
            rescue SystemCallError, IOError, UnsafePathError => error
              RemoteResult::Failed.new(error)
            end

            return refusal.call unless current_root.call

            manifest = snapshot_pinned_drvfs_private_tree(child)
            return refusal.call unless current_root.call

            remove_pinned_drvfs_private_tree_contents!(
              child,
              manifest,
              before_remove: current_root
            )
            return refusal.call unless current_root.call

            native_unlinkat(parent.fileno, child_name, AT_REMOVEDIR)
            sync_io(parent)
            validate_current_directory_identity!(Pathname(parent_path).expand_path, parent)
            :removed
          ensure
            child.close unless child.closed?
          end
        end
      rescue SystemCallError, IOError, UnsafePathError
        refusal.call
      end
    end

    # Compare regular files through pinned descriptors. This is used by retry
    # reconciliation so a path swap cannot trick an import into reusing an
    # unrelated library file.
    def same_file_content?(
      source_path,
      destination_path,
      root: nil,
      source_root: nil,
      source_snapshot: nil,
      hardlink_mode: false
    )
      result = nil
      source_operation = if hardlink_mode
        ->(&operation) { with_pinned_hardlink_source(source_path, source_root: source_root, &operation) }
      elsif source_snapshot
        ->(&operation) { with_pinned_source_snapshot(source_snapshot, &operation) }
      else
        ->(&operation) { with_pinned_source(source_path, source_root: source_root, &operation) }
      end
      source_operation.call do |source, *_source_path|
        result = same_io_content?(source, destination_path, root: root)
      end
      result
    rescue Errno::ENOENT, Errno::ELOOP, Errno::ENOTDIR, UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    # Compare regular-file identities through pinned source and destination
    # descriptors. This distinguishes a reused hardlink from an independent
    # file with identical content without trusting either pathname alone.
    def same_file_identity?(source_path, destination_path, root:, source_root:, hardlink_mode: false)
      source_opener = hardlink_mode ? :with_pinned_hardlink_source : :with_pinned_source
      result = nil
      send(source_opener, source_path, source_root: source_root) do |source, *_source_path|
        source_identity = file_identity(source.stat)
        with_pinned_destination_parent(destination_path, root: root) do |parent, basename, parent_path|
          destination_identity = nil
          with_pinned_regular_child(parent, basename) do |destination|
            destination_identity = file_identity(destination.stat)
          end
          with_pinned_regular_child(parent, basename) do |current|
            unless file_identity(current.stat) == destination_identity
              raise Errno::ESTALE, "destination changed during identity validation"
            end
          end
          validate_current_directory_identity!(parent_path, parent)
          result = source_identity == destination_identity
        end
      end
      result
    rescue Errno::ENOENT, Errno::ELOOP, Errno::ENOTDIR, UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    # Check retry eligibility without chmodding a path that may be a hardlink
    # to retained download data. The pathname is reopened before returning so
    # a replacement cannot inherit the first descriptor's result.
    def secure_library_file_mode?(path, root:)
      result = false
      with_pinned_destination_parent(path, root: root) do |parent, basename, parent_path|
        expected_identity = nil
        expected_mode = nil
        expected_links = nil
        with_pinned_regular_child(parent, basename) do |file|
          stat = file.stat
          expected_identity = file_identity(stat)
          expected_mode = stat.mode & 0o7777
          expected_links = stat.nlink
          result = hardlink_fallback_file_reusable?(expected_mode, parent, stat)
        end
        with_pinned_regular_child(parent, basename) do |current|
          stat = current.stat
          unless file_identity(stat) == expected_identity &&
              (stat.mode & 0o7777) == expected_mode &&
              stat.nlink == expected_links
            raise Errno::ESTALE, "library file changed during mode validation"
          end
        end
        validate_current_directory_identity!(parent_path, parent)
      end
      result
    rescue Errno::ENOENT, Errno::ELOOP, Errno::ENOTDIR, UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    # 0600 and 0640 are the modes a fallback copy is published with. A
    # configured import mode is also evidence of that copy, but only while the
    # inode has one link. A second link may still be retained download data,
    # and this check must not chmod the candidate to find out.
    def hardlink_fallback_file_reusable?(mode, parent, stat)
      return true if mode.in?(HARDLINK_FALLBACK_FILE_MODES)

      configured = configured_library_import_file_mode
      if configured && mode == configured
        return stat.nlink == 1
      end

      mode.in?(LIBRARY_FILE_MODES) && synthetic_library_file_mode?(parent, mode)
    end

    def configured_library_import_file_mode
      text = SettingsService.get(:library_import_file_mode).to_s
      return if text.empty?

      Integer(text, 8, exception: false)
    end

    def same_io_content?(source, destination_path, root: nil)
      original_position = source.pos
      with_pinned_destination_parent(destination_path, root: root) do |parent, basename, parent_path|
        with_pinned_regular_child(parent, basename) do |destination|
          return false unless source.stat.file? && source.stat.size == destination.stat.size

          source.rewind
          destination.rewind
          result = compare_io(source, destination)
          validate_current_directory_identity!(parent_path, parent)
          return result
        end
      end
    rescue Errno::ENOENT, Errno::ELOOP, Errno::ENOTDIR, UnsafePathError => error
      RemoteResult::Failed.new(error)
    ensure
      source.seek(original_position) if original_position
    end

    # Yield a regular source file through the immutable directory snapshot that
    # authorized it. The descriptor remains pinned for the whole read and the
    # source identity/stat manifest is revalidated before and after the block.
    def with_source_file(path, source_root:)
      raise ArgumentError, "a source block is required" unless block_given?

      with_pinned_source(path, source_root: source_root) do |source, _parent, _basename, _parent_path|
        yield source
      end
    end

    def snapshot_source_file(path, source_root: nil, heartbeat: nil)
      if source_root
        snapshot = nil
        with_pinned_source(path, source_root: source_root, heartbeat: heartbeat) do |source, parent, _basename, parent_path, _validator, digest|
          parent_stat = parent.stat
          snapshot = SourceFileSnapshot.new(
            path: Pathname(path).expand_path,
            parent_path: parent_path,
            canonical_parent_path: parent_path.realpath,
            parent_device: parent_stat.dev,
            parent_inode: parent_stat.ino,
            manifest: file_manifest_entry(source.stat).freeze,
            content_digest: digest
          ).freeze
        end
        return snapshot
      end

      expanded = Pathname(path).expand_path
      parent_path = expanded.parent
      canonical_parent = parent_path.realpath
      with_pinned_absolute_directory(canonical_parent) do |parent|
        validate_current_directory_identity!(parent_path, parent)
        with_pinned_regular_child(parent, expanded.basename.to_s) do |source|
          parent_stat = parent.stat
          manifest, digest = capture_pinned_file_content(source, heartbeat: heartbeat)
          return SourceFileSnapshot.new(
            path: expanded,
            parent_path: parent_path,
            canonical_parent_path: canonical_parent,
            parent_device: parent_stat.dev,
            parent_inode: parent_stat.ino,
            manifest: manifest,
            content_digest: digest
          ).freeze
        end
      end
    rescue Errno::ELOOP, Errno::ENOTDIR => error
      raise UnsafePathError, "source path contains a symbolic link or non-directory: #{error.message}"
    end

    # Snapshot and validate a directory tree through no-follow descriptors.
    # Later source opens can use the returned token to reject root replacement
    # and symlink swaps in every relative component.
    def snapshot_source_root(path, heartbeat: nil, max_entries: nil, max_depth: nil)
      expanded = Pathname(path).expand_path
      canonical = expanded.realpath
      parent_path = expanded.parent
      canonical_parent = parent_path.realpath
      parent_stat = File.lstat(canonical_parent)
      with_pinned_absolute_directory(canonical) do |directory|
        validate_current_directory_identity!(expanded, directory)
        raise UnsafePathError, "source root is not a directory" unless directory.stat.directory?

        entries = snapshot_pinned_regular_tree(
          directory,
          heartbeat: heartbeat,
          max_entries: max_entries,
          max_depth: max_depth
        )
        stat = directory.stat
        return SourceRoot.new(
          path: expanded,
          canonical_path: canonical,
          device: stat.dev,
          inode: stat.ino,
          size: stat.size,
          mtime: stat.mtime.to_r,
          ctime: stat.ctime.to_r,
          parent_path: parent_path,
          canonical_parent_path: canonical_parent,
          parent_device: parent_stat.dev,
          parent_inode: parent_stat.ino,
          entries: entries.freeze
        ).freeze
      end
    rescue Errno::ELOOP, Errno::ENOTDIR => error
      raise UnsafePathError,
        "source tree contains a symbolic link or non-regular path: #{error.message}"
    rescue Errno::ENOENT, Errno::EACCES => error
      raise UnsafePathError, "source tree is not safely accessible: #{error.message}"
    end

    # Snapshot a regular directory tree while accepting symlink leaves only for
    # reference imports. Every link and final target receives its own pinned
    # authorization snapshot; directory links and chained links remain invalid.
    def snapshot_reference_source_root(
      path,
      authorized_roots:,
      heartbeat: nil,
      max_entries: nil,
      max_depth: nil
    )
      expanded = Pathname(path).expand_path
      canonical = expanded.realpath
      parent_path = expanded.parent
      canonical_parent = parent_path.realpath
      parent_stat = File.lstat(canonical_parent)
      roots = canonical_reference_roots(authorized_roots)
      raise UnsafePathError, "reference source has no authorized target root" if roots.empty?

      with_pinned_absolute_directory(canonical) do |directory|
        validate_current_directory_identity!(expanded, directory)
        raise UnsafePathError, "source root is not a directory" unless directory.stat.directory?

        reference_snapshots = {}
        entries = snapshot_pinned_reference_tree(
          directory,
          expanded,
          roots,
          reference_snapshots: reference_snapshots,
          heartbeat: heartbeat,
          max_entries: max_entries,
          max_depth: max_depth
        )
        validate_current_directory_identity!(expanded, directory)
        stat = directory.stat
        return SourceRoot.new(
          path: expanded,
          canonical_path: canonical,
          device: stat.dev,
          inode: stat.ino,
          size: stat.size,
          mtime: stat.mtime.to_r,
          ctime: stat.ctime.to_r,
          parent_path: parent_path,
          canonical_parent_path: canonical_parent,
          parent_device: parent_stat.dev,
          parent_inode: parent_stat.ino,
          entries: entries.freeze,
          reference_snapshots: reference_snapshots.freeze
        ).freeze
      end
    rescue Errno::ELOOP, Errno::ENOTDIR => error
      raise UnsafePathError,
        "source tree contains a chained symbolic link or non-regular path: #{error.message}"
    rescue Errno::ENOENT, Errno::EACCES => error
      raise UnsafePathError, "source tree is not safely accessible: #{error.message}"
    end

    # Atomically quarantine a source file, verify the exact snapshotted entry,
    # and only then remove it. A raced replacement is restored or retained.
    def remove_source_file(source_snapshot, destination_snapshot: nil, destination_snapshots: nil)
      expanded = source_snapshot.path
      snapshots = Array(destination_snapshots)
      snapshots = [ destination_snapshot, *snapshots ] if destination_snapshot
      destination_validator = if snapshots.any?
        lambda do
          snapshots.all? do |snapshot|
            file_snapshot_current?(snapshot, require_durable: true) == true
          end
        end
      end

      with_pinned_absolute_directory(source_snapshot.canonical_parent_path) do |parent|
        return false if hardlink_identity_unreliable?(parent)

        unless file_identity(parent.stat) == [ source_snapshot.parent_device, source_snapshot.parent_inode ]
          raise Errno::ESTALE, "source parent identity changed during cleanup"
        end
        validate_current_directory_identity!(source_snapshot.parent_path, parent)
        result = remove_pinned_child_if_identity(
          parent,
          expanded.basename.to_s,
          source_snapshot.manifest.first(2),
          expected_manifest: source_snapshot.manifest,
          expected_digest: source_snapshot.content_digest,
          before_remove: destination_validator,
          quarantine_kind: :source
        )
        if result.in?([ :missing, :mismatch, :retained ])
          quarantined_result = remove_quarantined_source_snapshot(
            parent,
            expanded.basename.to_s,
            source_snapshot,
            before_remove: destination_validator
          )
          result = quarantined_result unless quarantined_result == :missing
        end
        if result == :missing && destination_validator && !RemoteResult.succeeded?(destination_validator.call)
          result = :mismatch
        end
        sync_io(parent)
        result.in?([ :removed, :missing ])
      end
    rescue Errno::ENOENT, Errno::ESTALE => error
      RemoteResult::Failed.new(error)
    end

    def source_file_quarantined?(source_snapshot)
      with_pinned_absolute_directory(source_snapshot.canonical_parent_path) do |parent|
        return false unless file_identity(parent.stat) == [ source_snapshot.parent_device, source_snapshot.parent_inode ]

        quarantined_source_snapshot_present?(parent, source_snapshot)
      end
    rescue Errno::ENOENT, Errno::EACCES, Errno::ELOOP, Errno::ENOTDIR, Errno::ESTALE, UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    # Atomically quarantine the current directory entry, verify that it is the
    # exact tree snapshotted before import, and only then remove it. If another
    # directory won the pathname race, restore or retain that replacement; it
    # is never recursively deleted. Some NFS servers reject RENAME_NOREPLACE
    # with EINVAL; operators may explicitly allow the weaker check-then-rename
    # compatibility path used by directory publication.
    #
    # The quarantine basename is derived from the snapshotted device and inode,
    # so a killed worker can find it without a second database write. Partial
    # progress inside that directory is resumed. A missing source with no
    # owned quarantine left is already removed. A symlink or other
    # non-directory at the original path is a replacement and is not followed.
    # A directory that only reused the inode is left untouched.
    def remove_source_tree(
      source_root,
      allow_nonatomic: SettingsService.get(:allow_nonatomic_nfs_directory_publication)
    )
      expanded = source_root.path
      parent_path = source_root.parent_path
      canonical_parent = source_root.canonical_parent_path

      with_pinned_absolute_directory(canonical_parent) do |parent|
        return false if hardlink_identity_unreliable?(parent)

        unless file_identity(parent.stat) == [ source_root.parent_device, source_root.parent_inode ]
          raise Errno::ESTALE, "source parent identity changed during cleanup"
        end
        validate_current_directory_identity!(parent_path, parent)

        source_basename = expanded.basename.to_s
        expected_identity = [ source_root.device, source_root.inode ]
        source_identity = source_tree_directory_identity(parent, source_basename)
        source_absent_or_replaced = source_identity == :missing || source_identity == :replaced
        if source_identity == expected_identity
          quarantine_and_remove_source_tree!(
            parent,
            source_basename,
            source_root,
            allow_nonatomic: allow_nonatomic
          )
        else
          quarantine_basename = owned_source_tree_quarantine(parent, expected_identity)
          if quarantine_basename
            removed = delete_quarantined_source_tree!(
              parent,
              quarantine_basename,
              source_basename,
              source_root,
              allow_nonatomic: allow_nonatomic,
              resume: true
            )
            if removed == :not_owned
              source_absent_or_replaced
            else
              removed
            end
          elsif source_absent_or_replaced
            true
          else
            quarantine_and_remove_source_tree!(
              parent,
              source_basename,
              source_root,
              allow_nonatomic: allow_nonatomic
            )
          end
        end
      end
    rescue Errno::ENOENT => error
      RemoteResult::Failed.new(error)
    end

    # Put an owned quarantine back when deletion is no longer allowed.
    # Inode-matched child quarantine names are restored before the root is
    # published. An entry already at the original path is left in place.
    def restore_owned_source_tree(source_root, allow_nonatomic:)
      with_pinned_absolute_directory(source_root.canonical_parent_path) do |parent|
        unless file_identity(parent.stat) == [ source_root.parent_device, source_root.parent_inode ]
          raise Errno::ESTALE, "source parent identity changed during cleanup"
        end
        validate_current_directory_identity!(source_root.parent_path, parent)

        expected_identity = [ source_root.device, source_root.inode ]
        quarantine_basename = owned_source_tree_quarantine(parent, expected_identity)
        return :absent unless quarantine_basename

        source_basename = source_root.path.basename.to_s
        unless source_tree_directory_identity(parent, source_basename) == :missing
          return RemoteResult::Failed.new(Errno::EEXIST.new("source path is occupied"))
        end

        restored_children = restore_quarantined_child_names!(
          parent,
          quarantine_basename,
          source_root.entries,
          allow_nonatomic: allow_nonatomic
        )
        return restored_children unless restored_children == true

        restored = rename_entry_noreplace(
          parent,
          quarantine_basename,
          source_basename,
          allow_nonatomic: allow_nonatomic,
          directory: true
        )
        unless restored && source_tree_directory_identity(parent, source_basename) == expected_identity
          return RemoteResult::Failed.new(Errno::EEXIST.new("owned source quarantine could not be restored"))
        end

        sync_io(parent)
        :restored
      end
    rescue Errno::ENOENT
      :absent
    rescue Errno::EEXIST => error
      RemoteResult::Failed.new(error)
    end

    def owned_source_tree_quarantined?(source_root)
      with_pinned_absolute_directory(source_root.canonical_parent_path) do |parent|
        return false unless file_identity(parent.stat) == [ source_root.parent_device, source_root.parent_inode ]

        validate_current_directory_identity!(source_root.parent_path, parent)
        !owned_source_tree_quarantine(parent, [ source_root.device, source_root.inode ]).nil?
      end
    rescue Errno::ENOENT, Errno::EACCES, Errno::ELOOP, Errno::ENOTDIR, Errno::ESTALE, UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    # ENOENT is a deleted parent only when the snapshotted filesystem is mounted.
    # A restart can leave the mountpoint behind on a different device.
    def source_parent_missing?(source_root)
      path = source_root.canonical_parent_path
      visible_device = deepest_existing_directory_device(path)
      return false unless visible_device == source_root.parent_device

      with_pinned_absolute_directory(path) { false }
    rescue Errno::ENOENT
      true # rubocop:disable Shelfarr/RescueToEmpty -- ENOENT is a missing parent; callers compare with == true
    end

    def deepest_existing_directory_device(path)
      path = Pathname(path).expand_path
      device = nil
      with_pinned_absolute_directory(File::SEPARATOR) do |root|
        device = root.stat.dev
        current = root
        opened = []
        begin
          path.each_filename do |part|
            next if part == File::SEPARATOR || part == "."
            raise UnsafePathError, "parent traversal is not allowed" if part == ".."

            child = begin
              open_pinned_directory_child(current, part)
            rescue Errno::ENOENT
              break
            end
            opened << child
            current = child
            device = child.stat.dev
          end
        ensure
          opened.reverse_each { |handle| handle.close unless handle.closed? }
        end
      end
      device
    end

    def secure_library_file!(path, root: nil, require_durable: false)
      with_pinned_destination_parent(path, root: root) do |parent, basename, parent_path|
        expected_identity = nil
        expected_mode = nil
        file_durable = false
        with_pinned_regular_child(parent, basename) do |file|
          expected_mode = apply_file_mode!(
            file,
            LIBRARY_FILE_MODE,
            accepted_modes: LIBRARY_FILE_MODES,
            path: path,
            root: root
          )
          file_durable = sync_io(file)
          expected_identity = file_identity(file.stat)
        end
        with_pinned_regular_child(parent, basename) do |current|
          stat = current.stat
          unless file_identity(stat) == expected_identity && (stat.mode & 0o7777) == expected_mode
            raise Errno::ESTALE, "library file changed during permission validation"
          end
        end
        validate_current_directory_identity!(parent_path, parent)
        parent_durable = sync_io(parent)
        if require_durable && !(file_durable == true && parent_durable == true)
          raise DurabilityUnsupportedError, "destination filesystem fsync is unsupported"
        end
      end
      path
    end

    # Compare source and destination through pinned descriptors, enforce the
    # destination mode where appropriate, and return the exact library entry
    # that was verified. Destructive callers carry this snapshot into cleanup.
    def verified_library_file_snapshot(
      source_path,
      destination_path,
      root:,
      source_root: nil,
      source_snapshot: nil,
      hardlink_mode: false,
      require_durable: false
    )
      result = nil
      source_operation = if hardlink_mode
        lambda do |&operation|
          with_pinned_hardlink_source(source_path, source_root: source_root, validate_content: false) do |source, parent, basename, parent_path, manifest|
            verified = operation.call(source, file_manifest_digest(manifest))
            validate_hardlink_source!(source, parent, basename, parent_path, manifest, validate_content: false)
            verified
          end
        end
      elsif source_snapshot
        lambda do |&operation|
          with_pinned_source_snapshot(source_snapshot, validate_content: false) do |source, _parent, _basename, _parent_path, _validator, digest|
            operation.call(source, digest)
          end
        end
      else
        lambda do |&operation|
          with_pinned_source(source_path, source_root: source_root, validate_content: false) do |source, _parent, _basename, _parent_path, _validator, digest|
            operation.call(source, digest)
          end
        end
      end

      source_operation.call do |source, expected_digest|
        with_pinned_destination_parent(destination_path, root: root) do |parent, basename, parent_path|
          file_durable = false
          manifest = nil
          content_digest = nil
          unstable_timestamps = unstable_file_timestamps?(parent)
          with_pinned_regular_child(parent, basename) do |destination|
            source_stat = source.stat
            destination_stat = destination.stat
            next unless source_stat.size == destination_stat.size
            if hardlink_mode && file_identity(source_stat) != file_identity(destination_stat)
              destination_mode = destination_stat.mode & 0o7777
              retry_safe_mode = hardlink_fallback_file_reusable?(
                destination_mode,
                parent,
                destination_stat
              )
              next unless retry_safe_mode == true
            end

            source.rewind
            destination.rewind
            # Reuse the byte comparison as the content proof instead of
            # separately hashing the source before and after this read.
            digest = OpenSSL::Digest::SHA256.new
            next unless compare_io(source, destination, digest: digest)
            content_digest = digest.hexdigest.freeze
            if expected_digest && content_digest != expected_digest
              raise Errno::ESTALE, "source file changed after it was snapshotted"
            end

            unless hardlink_mode
              apply_file_mode!(
                destination,
                LIBRARY_FILE_MODE,
                accepted_modes: LIBRARY_FILE_MODES,
                path: destination_path,
                root: root
              )
            end
            file_durable = sync_io(destination)
            manifest = file_manifest_entry(destination.stat).freeze
          end
          next unless manifest

          with_pinned_regular_child(parent, basename) do |current|
            manifest = settled_file_manifest(current, manifest, unstable_timestamps == true ? content_digest : nil)
            raise Errno::ESTALE, "library file changed after content validation" unless manifest
          end
          validate_current_directory_identity!(parent_path, parent)
          parent_durable = sync_io(parent)
          if require_durable && !(file_durable == true && parent_durable == true)
            raise DurabilityUnsupportedError, "destination filesystem fsync is unsupported"
          end

          parent_stat = parent.stat
          result = SourceFileSnapshot.new(
            path: Pathname(destination_path).expand_path,
            parent_path: Pathname(parent_path).expand_path,
            canonical_parent_path: Pathname(parent_path).realpath,
            parent_device: parent_stat.dev,
            parent_inode: parent_stat.ino,
            manifest: manifest,
            content_digest: content_digest
          ).freeze
        end
      end
      result
    rescue Errno::ENOENT, Errno::ELOOP, Errno::ENOTDIR => error
      RemoteResult::Failed.new(error)
    rescue UnsafePathError => error
      raise if error.is_a?(UnsafeFilePermissionsError)

      RemoteResult::Failed.new(error)
    end

    def file_snapshot_current?(snapshot, require_durable: false)
      with_pinned_absolute_directory(snapshot.canonical_parent_path) do |parent|
        return false unless file_identity(parent.stat) == [ snapshot.parent_device, snapshot.parent_inode ]

        validate_current_directory_identity!(snapshot.parent_path, parent)
        durable = false
        manifest = snapshot.manifest
        with_pinned_regular_child(parent, snapshot.path.basename.to_s) do |file|
          manifest = settled_file_manifest(file, manifest, snapshot.content_digest)
          return false unless manifest
          # An unchanged stat tuple is not proof that the verified bytes are
          # still present. Timestamp-settle verification already hashes them.
          if manifest == snapshot.manifest && snapshot.content_digest
            return false unless pinned_content_matches?(file, snapshot.content_digest, manifest.fetch(3))
            return false unless file_manifest_entry(file.stat) == manifest
          end

          durable = sync_io(file)
        end
        with_pinned_regular_child(parent, snapshot.path.basename.to_s) do |current|
          return false unless settled_file_manifest(current, manifest, snapshot.content_digest)
        end
        parent_durable = sync_io(parent)
        return false if require_durable && !(durable == true && parent_durable == true)

        true
      end
    rescue Errno::ENOENT, Errno::EACCES, Errno::ELOOP, Errno::ENOTDIR, Errno::ESTALE, UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    def serialize_file_snapshot(snapshot)
      manifest = snapshot.manifest
      {
        "path" => snapshot.path.to_s,
        "parent_path" => snapshot.parent_path.to_s,
        "canonical_parent_path" => snapshot.canonical_parent_path.to_s,
        "parent_device" => snapshot.parent_device,
        "parent_inode" => snapshot.parent_inode,
        "manifest" => {
          "device" => manifest.fetch(0),
          "inode" => manifest.fetch(1),
          "size" => manifest.fetch(3),
          "mtime_numerator" => manifest.fetch(4).numerator,
          "mtime_denominator" => manifest.fetch(4).denominator,
          "ctime_numerator" => manifest.fetch(5).numerator,
          "ctime_denominator" => manifest.fetch(5).denominator,
          "mode" => manifest.fetch(6)
        }
      }.tap do |attributes|
        attributes["content_digest"] = snapshot.content_digest if snapshot.content_digest
      end
    end

    def deserialize_file_snapshot(attributes)
      manifest = attributes.fetch("manifest")
      SourceFileSnapshot.new(
        path: Pathname(attributes.fetch("path")).expand_path,
        parent_path: Pathname(attributes.fetch("parent_path")).expand_path,
        canonical_parent_path: Pathname(attributes.fetch("canonical_parent_path")).expand_path,
        parent_device: Integer(attributes.fetch("parent_device")),
        parent_inode: Integer(attributes.fetch("parent_inode")),
        manifest: [
          Integer(manifest.fetch("device")),
          Integer(manifest.fetch("inode")),
          :file,
          Integer(manifest.fetch("size")),
          Rational(
            Integer(manifest.fetch("mtime_numerator")),
            Integer(manifest.fetch("mtime_denominator"))
          ),
          Rational(
            Integer(manifest.fetch("ctime_numerator")),
            Integer(manifest.fetch("ctime_denominator"))
          ),
          Integer(manifest.fetch("mode"))
        ].freeze,
        content_digest: content_digest_attribute(attributes["content_digest"])
      ).freeze
    end

    # Directory cleanup has to round-trip the whole tree. Recovery compares
    # this token to a fresh snapshot before it deletes anything.
    def serialize_source_root(source_root)
      {
        "path" => source_root.path.to_s,
        "parent_path" => source_root.parent_path.to_s,
        "canonical_parent_path" => source_root.canonical_parent_path.to_s,
        "device" => source_root.device,
        "inode" => source_root.inode,
        "parent_device" => source_root.parent_device,
        "parent_inode" => source_root.parent_inode,
        "entries" => source_root.entries.map { |relative, manifest|
          serialize_source_tree_entry(relative, manifest)
        }
      }
    end

    def deserialize_source_root(attributes)
      entries = {}
      Array(attributes.fetch("entries")).each do |entry|
        entries[entry.fetch("relative")] = deserialize_source_tree_entry(entry)
      end
      SourceRoot.new(
        path: Pathname(attributes.fetch("path")).expand_path,
        parent_path: Pathname(attributes.fetch("parent_path")).expand_path,
        canonical_parent_path: Pathname(attributes.fetch("canonical_parent_path")).expand_path,
        device: Integer(attributes.fetch("device")),
        inode: Integer(attributes.fetch("inode")),
        parent_device: Integer(attributes.fetch("parent_device")),
        parent_inode: Integer(attributes.fetch("parent_inode")),
        entries: entries.freeze
      ).freeze
    end

    def serialize_source_tree_entry(relative, manifest)
      type = manifest.fetch(2)
      unless type == :file || type == :directory
        raise ArgumentError, "unsupported source tree entry"
      end

      entry = {
        "relative" => relative.to_s,
        "device" => manifest.fetch(0),
        "inode" => manifest.fetch(1),
        "type" => type.to_s,
        "size" => manifest.fetch(3),
        "mtime_numerator" => manifest.fetch(4).numerator,
        "mtime_denominator" => manifest.fetch(4).denominator,
        "ctime_numerator" => manifest.fetch(5).numerator,
        "ctime_denominator" => manifest.fetch(5).denominator
      }
      if type == :file
        entry["mode"] = manifest.fetch(6)
        entry["content_digest"] = manifest.fetch(7)
      end
      entry
    end

    def deserialize_source_tree_entry(entry)
      type = case entry.fetch("type")
      when "file"
        :file
      when "directory"
        :directory
      else
        raise ArgumentError, "unsupported source tree entry"
      end
      manifest = [
        Integer(entry.fetch("device")),
        Integer(entry.fetch("inode")),
        type,
        Integer(entry.fetch("size")),
        Rational(
          Integer(entry.fetch("mtime_numerator")),
          Integer(entry.fetch("mtime_denominator"))
        ),
        Rational(
          Integer(entry.fetch("ctime_numerator")),
          Integer(entry.fetch("ctime_denominator"))
        )
      ]
      if type == :file
        digest = entry.fetch("content_digest")
        unless digest.is_a?(String) && digest.match?(/\A[0-9a-f]{64}\z/)
          raise ArgumentError, "invalid source tree content digest"
        end

        manifest << Integer(entry.fetch("mode"))
        manifest << digest.dup.freeze
      end
      manifest.freeze
    end

    def content_digest_attribute(value)
      return nil if value.nil?
      raise ArgumentError, "invalid file snapshot content digest" unless value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)

      value.dup.freeze
    end

    # Reclaim private copy files left by a hard process exit. A unique lock
    # token is never reused, so unlinking a verified stale lock cannot weaken a
    # future publication's mutual exclusion.
    def cleanup_interrupted_copies(directory, root: nil)
      destination = File.join(directory, ".shelfarr-cleanup-probe")
      with_pinned_destination_parent(destination, root: root) do |parent, _basename, parent_path|
        validate_current_directory_identity!(parent_path, parent)
        identity_reliable = !hardlink_identity_unreliable?(parent)
        entries = Dir.children(parent_path)
        unless identity_reliable
          retained = entries.any? do |entry|
            next true if COPY_LOCK_PATTERN.match?(entry) ||
              DISCARD_PATTERN.match?(entry) || OWNER_PROBE_PATTERN.match?(entry)
            next false unless COPY_QUARANTINE_PATTERN.match?(entry)

            !RemoteResult.succeeded?(empty_copy_quarantine?(parent, entry))
          end
          if retained
            Rails.logger.warn(
              "[FileCopyService] Interrupted publication artifacts require manual cleanup because " \
                "the filesystem does not expose stable identities"
            )
            raise AtomicPublicationUnsupportedError,
              "Interrupted publication artifacts require manual cleanup before another import"
          end
        end
        entries.each do |entry|
          if (match = COPY_LOCK_PATTERN.match(entry))
            cleanup_interrupted_copy(parent, match[1]) if identity_reliable
          elsif identity_reliable && (match = COPY_QUARANTINE_PATTERN.match(entry))
            cleanup_interrupted_quarantine(
              parent,
              entry,
              [ match[1].to_i(16), match[2].to_i(16) ]
            )
          elsif identity_reliable && (match = DISCARD_PATTERN.match(entry))
            remove_pinned_child_if_identity(
              parent,
              entry,
              [ match[1].to_i(16), match[2].to_i(16) ]
            )
          elsif identity_reliable && OWNER_PROBE_PATTERN.match?(entry)
            cleanup_interrupted_owner_probe(parent, entry)
          end
        end
        validate_current_directory_identity!(parent_path, parent)
      end
      true
    rescue Errno::ENOENT
      true # rubocop:disable Shelfarr/RescueToEmpty -- a missing directory has no interrupted copies left
    end

    # Legacy staging-only copy from an already-open source descriptor. This
    # writes directly to +dest+ and is not an atomic library publication API;
    # library callers must use cp_io_noreplace instead.
    def cp_io(source, dest)
      source.rewind
      File.open(dest, File::WRONLY | File::CREAT | File::TRUNC | File::NOFOLLOW, 0o600) do |target|
        # Staging files are private application state. Never propagate
        # executable, set-id, or world-accessible bits from the companion.
        target.chmod(0o600)
        begin
          IO.copy_stream(source, target)
        rescue Errno::EACCES => e
          raise unless copy_file_range_error?(e)

          Rails.logger.info "[FileCopyService] copy_file_range failed on NFS, falling back to buffered descriptor copy"
          source.rewind
          target.rewind
          target.truncate(0)
          buffered_copy_io(source, target)
        end
        flush_and_sync(target)
      end
    end

    def cp_r(src, dest)
      FileUtils.cp_r(src, dest)
    rescue Errno::EACCES => e
      raise unless copy_file_range_error?(e)

      Rails.logger.info "[FileCopyService] copy_file_range failed on NFS, falling back to buffered recursive copy"
      recursive_buffered_copy(src, dest)
    end

    def mv(src, dest)
      FileUtils.mv(src, dest)
    rescue Errno::EACCES => e
      raise unless copy_file_range_error?(e)

      Rails.logger.info "[FileCopyService] copy_file_range failed on NFS, falling back to buffered move for #{File.basename(src)}"
      move_via_copy(src, dest)
    end

    private

    # root_squash remaps only root-owned entries to a fixed anonymous uid, so
    # a matching probe still narrows the writer down to "some root process on
    # some client" -- an already-accepted risk for the root-only case this
    # historically supported. all_squash remaps *every* client's uid to that
    # same anonymous identity, so a matching probe no longer says anything
    # about who wrote the entry: any other client mounting the export, at any
    # privilege level, produces an identical result. Trusting that match
    # would silently defeat the 0600/0700 isolation these private staging
    # dirs, locks, and quarantines rely on. We only take the shortcut path
    # for real root, or when the operator has explicitly told us the export
    # is single-tenant via TRUST_NFS_UID_SQUASH -- never implicitly.
    def private_entry_owned_by_process?(stat, parent)
      effective_uid = Process.euid
      return true if stat.uid == effective_uid
      return false unless effective_uid.zero? || trust_nfs_uid_squash?

      probe_basename = ".shelfarr-owner-probe-#{SecureRandom.hex(16)}.tmp"
      probe_identity = nil
      probe_uid = nil
      trusted = false
      begin
        with_created_regular_child(parent, probe_basename, 0o600) do |probe|
          probe_stat = probe.stat
          probe_identity = file_identity(probe_stat)
          probe_uid = probe_stat.uid
          trusted = probe_stat.dev == stat.dev && probe_uid == stat.uid
        end
      ensure
        if probe_identity
          cleanup = remove_pinned_child_if_identity(
            parent,
            probe_basename,
            probe_identity,
            expected_owner_uid: probe_uid
          )
          trusted = false unless cleanup.in?([ :removed, :missing ])
          cleanup_interrupted_owner_probes(parent, probe_uid)
        end
      end
      trusted
    end

    # Opt-in only: an operator asserting this env var means they accept that
    # an NFS export using all_squash (remaps every uid to one identity)
    # cannot distinguish this process's writes from any other client's. This
    # does not identify the creating process -- it trusts the export is
    # effectively single-tenant.
    def trust_nfs_uid_squash?
      ENV["TRUST_NFS_UID_SQUASH"]&.downcase == "true"
    end

    # Probe a newly created sibling rather than chmodding retained download
    # data. A broad fallback mode is retry-safe only when this filesystem
    # demonstrably ignores the requested library mode.
    def synthetic_library_file_mode?(parent, expected_mode)
      probe_basename = ".shelfarr-owner-probe-#{SecureRandom.hex(16)}.tmp"
      probe_identity = nil
      probe_uid = nil
      synthetic = false
      begin
        with_created_regular_child(parent, probe_basename, 0o600) do |probe|
          probe_stat = probe.stat
          probe_identity = file_identity(probe_stat)
          probe_uid = probe_stat.uid
          effective_mode = apply_file_mode!(
            probe,
            LIBRARY_FILE_MODE,
            accepted_modes: LIBRARY_FILE_MODES
          )
          synthetic = effective_mode == expected_mode && effective_mode != LIBRARY_FILE_MODE
        end
      ensure
        if probe_identity
          cleanup = remove_pinned_child_if_identity(
            parent,
            probe_basename,
            probe_identity,
            expected_owner_uid: probe_uid
          )
          synthetic = false unless cleanup.in?([ :removed, :missing ])
          cleanup_interrupted_owner_probes(parent, probe_uid)
        end
      end
      synthetic
    rescue UnsafePathError, SystemCallError => error
      RemoteResult::Failed.new(error)
    end

    def verify_directory_writable!(directory, path:, root:)
      accessible = File.writable?(path) && File.executable?(path)
      validate_current_directory_identity!(Pathname(path).expand_path, directory)
      return true if accessible

      raise DirectoryNotWritableError.new(
        "library directory is not writable",
        path: path,
        root: root
      )
    rescue Errno::EACCES, Errno::EPERM, Errno::EROFS => error
      raise DirectoryNotWritableError.new(
        "library directory is not writable",
        path: path,
        root: root
      ), cause: error
    end

    def safe_relative_path(path)
      relative = Pathname(path.to_s)
      if relative.absolute? || relative.each_filename.any? { |part| part.in?([ ".", ".." ]) }
        raise UnsafePathError, "private staging path is unsafe"
      end
      relative
    end

    def snapshot_pinned_drvfs_private_tree(directory, prefix = nil, manifest = {})
      entries = pinned_directory_children(directory)
      entries.each do |entry|
        descriptor = native_openat(
          directory.fileno,
          entry,
          File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
          0
        )
        child = IO.new(descriptor, "rb", autoclose: true)
        begin
          relative = prefix ? prefix.join(entry) : Pathname(entry)
          stat = child.stat
          manifest[relative.to_s] = drvfs_private_staging_manifest(stat, directory)
          if stat.directory?
            snapshot_pinned_drvfs_private_tree(child, relative, manifest)
          elsif !stat.file?
            raise UnsafePathError, "private staging tree contains a special entry"
          end
        ensure
          child.close unless child.closed?
        end
      end
      unless pinned_directory_children(directory) == entries
        raise Errno::ESTALE, "private staging tree changed during validation"
      end

      manifest
    end

    def remove_pinned_drvfs_private_tree_contents!(directory, expected_entries, prefix = nil, before_remove:)
      children = pinned_directory_children(directory)
      expected_children = expected_entries.keys.filter_map do |relative|
        path = Pathname(relative)
        next unless path.dirname == (prefix || Pathname("."))

        path.basename.to_s
      end.sort
      unless children == expected_children
        raise Errno::ESTALE, "private staging tree changed before cleanup"
      end

      children.each do |entry|
        raise Errno::ESTALE, "private staging root changed during cleanup" unless before_remove.call

        relative = prefix ? prefix.join(entry) : Pathname(entry)
        expected = expected_entries.fetch(relative.to_s)
        descriptor = native_openat(
          directory.fileno,
          entry,
          File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
          0
        )
        child = IO.new(descriptor, "rb", autoclose: true)
        begin
          stat = child.stat
          current = drvfs_private_staging_manifest(stat, directory)
          unless current == expected
            raise Errno::ESTALE, "private staging entry changed before cleanup"
          end

          if stat.directory?
            remove_pinned_drvfs_private_tree_contents!(
              child,
              expected_entries,
              relative,
              before_remove: before_remove
            )
          elsif !stat.file?
            raise UnsafePathError, "private staging tree contains a special entry"
          end

          raise Errno::ESTALE, "private staging root changed during cleanup" unless before_remove.call
          unless drvfs_private_staging_child_manifest(directory, entry) == expected
            raise Errno::ESTALE, "private staging entry was replaced during cleanup"
          end

          native_unlinkat(directory.fileno, entry, stat.directory? ? AT_REMOVEDIR : 0)
          sync_io(directory)
        ensure
          child.close unless child.closed?
        end
      end
    end

    def drvfs_private_staging_child_manifest(parent, basename)
      descriptor = native_openat(
        parent.fileno,
        basename,
        File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
        0
      )
      child = IO.new(descriptor, "rb", autoclose: true)
      drvfs_private_staging_manifest(child.stat, parent)
    ensure
      child&.close unless child&.closed?
    end

    def drvfs_private_staging_manifest(stat, parent)
      unless private_entry_owned_by_process?(stat, parent)
        raise UnsafePathError, "private staging entry is owned by another user"
      end

      mode = stat.mode & 0o7777
      if stat.directory?
        unless mode.in?(DRVFS_PRIVATE_STAGING_DIRECTORY_MODES)
          raise UnsafePathError, "private staging directory permissions changed"
        end
        [ stat.dev, stat.ino, :directory, mode, stat.uid ]
      elsif stat.file?
        unless mode.in?(DRVFS_PRIVATE_STAGING_FILE_MODES)
          raise UnsafePathError, "private staging file permissions changed"
        end
        [ stat.dev, stat.ino, :file, stat.size, stat.mtime.to_r, stat.ctime.to_r, mode, stat.uid ]
      else
        raise UnsafePathError, "private staging tree contains a special entry"
      end
    end

    def drvfs_private_staging_directory?(stat, parent, root: false)
      return false unless stat.directory?
      return false unless private_entry_owned_by_process?(stat, parent)

      mode = stat.mode & 0o7777
      root ? mode == 0o700 : mode.in?(DRVFS_PRIVATE_STAGING_DIRECTORY_MODES)
    end

    def apply_file_mode!(file, requested_mode, accepted_modes:, path: nil, root: nil)
      mode_error = nil
      begin
        native_fchmod(file.fileno, requested_mode)
      rescue Errno::EACCES, Errno::EPERM, Errno::EOPNOTSUPP, Errno::ENOTSUP, Errno::ENOSYS => error
        mode_error = error
      end

      effective_mode = file.stat.mode & 0o7777
      unless effective_mode.in?(accepted_modes)
        error = UnsafeFilePermissionsError.new(
          "library filesystem did not preserve safe file permissions",
          path: path,
          root: root
        )
        raise error, cause: mode_error
      end
      if mode_error || effective_mode != requested_mode
        Rails.logger.warn(
          "[FileCopyService] Library filesystem retained safe effective permissions instead of the requested mode"
        )
      end
      effective_mode
    end

    def apply_directory_mode!(
      directory,
      requested_mode,
      accepted_modes: nil,
      path: nil,
      root: nil
    )
      accepted_modes ||= requested_mode == DIRECTORY_MODE ? LIBRARY_DIRECTORY_MODES : [ requested_mode ]
      current_mode = directory.stat.mode & 0o7777
      return current_mode if current_mode == requested_mode && current_mode.in?(accepted_modes)
      mode_error = nil
      begin
        native_fchmod(directory.fileno, requested_mode)
      rescue Errno::EACCES, Errno::EPERM, Errno::EOPNOTSUPP, Errno::ENOTSUP, Errno::ENOSYS => error
        mode_error = error
      end

      effective_mode = directory.stat.mode & 0o7777
      unless effective_mode.in?(accepted_modes)
        error = UnsafeFilePermissionsError.new(
          "filesystem did not preserve safe directory permissions",
          path: path,
          root: root
        )
        raise error, cause: mode_error
      end
      if mode_error || effective_mode != requested_mode
        Rails.logger.warn(
          "[FileCopyService] Filesystem retained safe effective directory permissions instead of the requested mode"
        )
      end
      effective_mode
    end

    def apply_created_shared_directory_mode!(directory, requested_mode, path:, root:)
      special_bits = directory.stat.mode & 0o7000
      requested_access = requested_mode & 0o777
      accepted_modes = LIBRARY_DIRECTORY_MODES.filter_map do |effective_access|
        next unless (effective_access & requested_access) == requested_access

        special_bits | effective_access
      end

      apply_directory_mode!(
        directory,
        special_bits | requested_access,
        accepted_modes: accepted_modes,
        path: path,
        root: root
      )
    end

    def publish_source_io_noreplace(
      source,
      destination,
      root:,
      heartbeat: nil,
      source_validator: nil,
      accepted_modes: LIBRARY_FILE_MODES,
      require_durable: false,
      source_digest: nil,
      before_publish: nil
    )
      raise Errno::EINVAL, "source is not a regular file" unless source.stat.file?
      source_size = source.stat.size

      cleanup_interrupted_copies(File.dirname(destination), root: root)
      with_pinned_destination_parent(destination, root: root) do |parent, basename, parent_path|
        if drvfs_mount?(parent) == true
          journal_root = Pathname(root.presence || parent_path).expand_path
          with_pinned_directory(
            journal_root,
            root: journal_root,
            create: false,
            mode: DIRECTORY_MODE
          ) do |journal_parent|
            publish_pinned_io_on_drvfs!(
              source,
              destination_parent: parent,
              destination_basename: basename,
              destination_path: destination,
              root: root,
              journal_root: journal_root,
              journal_parent: journal_parent,
              destination_parent_validator: -> { validate_current_directory_identity!(parent_path, parent) },
              heartbeat: heartbeat,
              source_validator: source_validator,
              accepted_modes: accepted_modes,
              require_durable: require_durable,
              expected_source_digest: source_digest
            )
          end
          return
        end

        token = SecureRandom.hex(16)
        temporary_basename = ".shelfarr-copy-#{token}.tmp"
        lock_basename = ".shelfarr-copy-#{token}.lock"
        temporary_identity = nil
        lock_identity = nil
        published_identity = nil
        published_mode = LIBRARY_FILE_MODE
        published_file_durable = false

        begin
          with_created_regular_child(parent, lock_basename, 0o600) do |lock|
            lock_identity = file_identity(lock.stat)
            raise UnsafePathError, "copy lock could not be acquired" unless lock.flock(File::LOCK_EX)

            apply_file_mode!(
              lock,
              0o600,
              accepted_modes: LIBRARY_FILE_MODES,
              path: destination,
              root: root
            )
            sync_io(parent)
            persist_copy_lock_pending!(lock, token)

            with_created_regular_child(parent, temporary_basename, 0o600) do |temporary|
              temporary_identity = file_identity(temporary.stat)
              persist_copy_lock_identity!(lock, token, temporary_identity)
              sync_io(parent)
              apply_file_mode!(
                temporary,
                0o600,
                accepted_modes: accepted_modes,
                path: destination,
                root: root
              )
              if heartbeat
                copy_source_io(source, temporary, heartbeat: heartbeat)
              else
                copy_source_io(source, temporary)
              end
              published_mode = apply_file_mode!(
                temporary,
                LIBRARY_FILE_MODE,
                accepted_modes: accepted_modes,
                path: destination,
                root: root
              )
              published_file_durable = flush_and_sync(temporary)
              if require_durable && published_file_durable != true
                raise DurabilityUnsupportedError, "destination file fsync is unsupported"
              end
              if source_digest
                verify_private_copy_content!(source, temporary, source_size, source_digest, heartbeat: heartbeat)
                source_validator&.call(validate_content: false)
              else
                source_validator&.call
              end
              identity_reliable = !hardlink_identity_unreliable?(parent)
              if before_publish && identity_reliable
                digest = source_digest || io_content_identity(temporary, heartbeat: heartbeat).last
                before_publish.call(publication_file_proof(temporary.stat, parent, digest: digest))
              end

              publication_method = if identity_reliable
                publish_private_child_atomically_noreplace!(
                  parent,
                  temporary_basename,
                  basename
                )
              else
                publish_private_child_atomically_noreplace!(
                  parent,
                  temporary_basename,
                  basename,
                  allow_link_fallback: false
                )
              end
              published_identity = temporary_identity
              begin
                validate_published_child!(
                  parent,
                  basename,
                  published_identity,
                  expected_mode: published_mode
                )
              rescue Errno::EINVAL => error
                raise unless publication_method == :link

                raise AmbiguousPublicationError,
                  "The linked destination could not be verified after publication: #{error.message}"
              end
              validate_current_directory_identity!(parent_path, parent)
              parent_durable = sync_io(parent)
              if require_durable && !(published_file_durable == true && parent_durable == true)
                raise DurabilityUnsupportedError, "destination filesystem fsync is unsupported"
              end
            end
          end
        rescue
          # Once an atomic publication succeeds, retain the complete file on
          # any later validation/sync error. Check-then-unlink cleanup could
          # otherwise delete a replacement installed by another worker.
          raise
        ensure
          in_flight_error = $!
          begin
            temporary_cleanup = remove_pinned_child_if_identity(
              parent,
              temporary_basename,
              temporary_identity
            )
            if temporary_cleanup.in?([ :removed, :missing ])
              remove_pinned_child_if_identity(parent, lock_basename, lock_identity)
            end
            sync_io(parent)
          rescue => cleanup_error
            raise unless in_flight_error

            Rails.logger.warn(
              "[FileCopyService] Publication teardown was deferred after " \
                "#{in_flight_error.class}: #{cleanup_error.class}"
            )
          end
        end
      end
    end

    def publish_hardlink_noreplace(
      source,
      source_parent,
      source_basename,
      source_parent_path,
      source_manifest,
      destination,
      root:,
      require_durable: false,
      before_publish: nil
    )
      source_identity = source_manifest.first(2)
      expected_stable_manifest = stable_hardlink_snapshot_entry(source_manifest)
      source_mode = expected_stable_manifest.last

      cleanup_interrupted_copies(File.dirname(destination), root: root)
      with_pinned_destination_parent(destination, root: root) do |parent, basename, parent_path|
        if hardlink_identity_unreliable?(source_parent, parent, reject_cifs: true)
          raise HardlinkUnsupportedError,
            "The source or destination filesystem cannot safely verify hardlink identities"
        end

        token = SecureRandom.hex(16)
        temporary_basename = ".shelfarr-copy-#{token}.tmp"
        lock_basename = ".shelfarr-copy-#{token}.lock"
        temporary_identity = nil

        begin
          with_created_regular_child(parent, lock_basename, 0o600) do |lock|
            raise UnsafePathError, "copy lock could not be acquired" unless lock.flock(File::LOCK_EX)

            apply_file_mode!(
              lock,
              0o600,
              accepted_modes: LIBRARY_FILE_MODES,
              path: destination,
              root: root
            )
            sync_io(parent)

            validate_hardlink_source!(
              source,
              source_parent,
              source_basename,
              source_parent_path,
              source_manifest,
              validate_content: false
            )
            persist_copy_lock_identity!(lock, token, source_identity)
            verify_hardlink_identity_support!(
              parent,
              lock,
              lock_basename,
              ".shelfarr-hardlink-probe-#{token}.tmp"
            )
            begin
              native_linkat(
                source_parent.fileno,
                source_basename,
                parent.fileno,
                temporary_basename
              )
              temporary_identity = source_identity
            # Include EINVAL: some network filesystems (notably CIFS) report
            # "hardlink unsupported" that way instead of EXDEV/EOPNOTSUPP.
            rescue SystemCallError, Fiddle::DLError, NotImplementedError => error
              decision = error.is_a?(SystemCallError) ? PublicationDecision.call(error) : :hardlink_unsupported
              raise unless decision == :hardlink_unsupported

              raise HardlinkUnsupportedError,
                "The source and destination filesystems cannot create the requested hardlink",
                cause: error
            end

            file_durable = false
            private_link_stat = nil
            with_pinned_regular_child(parent, temporary_basename) do |temporary|
              private_link_stat = temporary.stat
              unless file_identity(private_link_stat) == temporary_identity &&
                  stable_hardlink_manifest_entry(private_link_stat) == expected_stable_manifest
                raise Errno::ESTALE, "private hardlink does not match the pinned source"
              end
              file_durable = sync_io(temporary)
            end
            private_parent_durable = sync_io(parent)
            if require_durable && !(file_durable == true && private_parent_durable == true)
              raise DurabilityUnsupportedError, "destination filesystem fsync is unsupported"
            end

            validate_hardlink_source!(
              source,
              source_parent,
              source_basename,
              source_parent_path,
              source_manifest
            )
            validate_current_directory_identity!(parent_path, parent)
            before_publish&.call(
              publication_file_proof(private_link_stat, parent, digest: file_manifest_digest(source_manifest))
            )

            begin
              publication_method = publish_private_child_atomically_noreplace!(
                parent,
                temporary_basename,
                basename
              )
            rescue AtomicPublicationUnsupportedError => error
              raise HardlinkUnsupportedError,
                "The destination filesystem cannot safely publish the requested hardlink",
                cause: error
            end
            begin
              validate_published_child!(
                parent,
                basename,
                source_identity,
                expected_mode: source_mode,
                expected_manifest: source_manifest
              )
            rescue Errno::EINVAL => error
              raise unless publication_method == :link

              raise AmbiguousPublicationError,
                "The linked destination could not be verified after publication: #{error.message}"
            end
            validate_hardlink_source!(
              source,
              source_parent,
              source_basename,
              source_parent_path,
              source_manifest
            )
            validate_current_directory_identity!(parent_path, parent)
            parent_durable = sync_io(parent)
            if require_durable && !(file_durable == true && parent_durable == true)
              raise DurabilityUnsupportedError, "destination filesystem fsync is unsupported"
            end
          end
        ensure
          # The lock descriptor can retain a provisional CIFS inode after the
          # hardlink probe gives the path its server identity. Once its flock
          # is released, reopen the journal and clean probe, temp, then lock
          # using their current pinned path identities.
          in_flight_error = $!
          begin
            cleanup_interrupted_copy(parent, token)
            sync_io(parent)
          rescue => cleanup_error
            raise unless in_flight_error

            Rails.logger.warn(
              "[FileCopyService] Hardlink teardown was deferred after capability failure: " \
                "#{cleanup_error.class}"
            )
          end
        end
      end
    end

    def validate_hardlink_source!(
      source,
      parent,
      basename,
      parent_path,
      expected_manifest,
      validate_content: true,
      heartbeat: nil
    )
      expected = stable_hardlink_snapshot_entry(expected_manifest)
      unless stable_hardlink_manifest_entry(source.stat) == expected
        raise Errno::ESTALE, "source file changed during hardlink publication"
      end
      if validate_content
        verify_pinned_content_digest!(
          source,
          expected_manifest,
          nil,
          "source file changed during hardlink publication",
          heartbeat: heartbeat
        )
        unless stable_hardlink_manifest_entry(source.stat) == expected
          raise Errno::ESTALE, "source file changed during hardlink publication"
        end
      end

      validate_current_directory_identity!(parent_path, parent)
      with_pinned_regular_child(parent, basename) do |current|
        unless stable_hardlink_manifest_entry(current.stat) == expected
          raise Errno::ESTALE, "source path changed during hardlink publication"
        end
      end
    end

    def verify_hardlink_identity_support!(parent, lock, lock_basename, probe_basename)
      lock_path_identity = nil
      probe_identity = nil
      native_hardlink_probe(
        parent.fileno,
        lock_basename,
        parent.fileno,
        probe_basename
      )
      with_pinned_regular_child(parent, lock_basename) do |reopened_lock|
        lock_path_identity = file_identity(reopened_lock.stat)
        unless file_identity(lock.stat) == lock_path_identity
          raise HardlinkUnsupportedError,
            "The destination filesystem does not expose stable hardlink identities"
        end
        with_pinned_regular_child(parent, probe_basename) do |probe|
          probe_identity = file_identity(probe.stat)
          unless probe_identity == lock_path_identity
            raise HardlinkUnsupportedError,
              "The destination filesystem does not expose stable hardlink identities"
          end
        end
      end
      lock_path_identity
    rescue SystemCallError, Fiddle::DLError, NotImplementedError => error
      decision = error.is_a?(SystemCallError) ? PublicationDecision.call(error) : :hardlink_unsupported
      raise unless decision == :hardlink_unsupported

      raise HardlinkUnsupportedError,
        "The destination filesystem cannot verify hardlink identity",
        cause: error
    ensure
      if probe_identity && probe_identity == lock_path_identity
        in_flight_error = $!
        cleanup_error = nil
        begin
          cleanup = remove_pinned_child_if_identity(parent, probe_basename, probe_identity)
        rescue => error
          cleanup_error = error
          cleanup = :retained
        end
        unless cleanup.in?([ :removed, :missing ])
          if in_flight_error
            Rails.logger.warn(
              "[FileCopyService] Retained a hardlink identity probe after capability failure: " \
                "#{hardlink_probe_removal_failure(cleanup, cleanup_error)}"
            )
          else
            raise_unremoved_hardlink_probe!(cleanup, cleanup_error)
          end
        end
      end
    end

    def raise_unremoved_hardlink_probe!(cleanup, cleanup_error)
      message = "hardlink identity probe could not be removed safely: " \
        "#{hardlink_probe_removal_failure(cleanup, cleanup_error)}"
      unless cleanup_error
        raise UnsafePathError, message
      end

      failure = cleanup_error.exception(message)
      failure = cleanup_error.class.new(message) if failure.equal?(cleanup_error)
      raise failure, cause: cleanup_error
    end

    def hardlink_probe_removal_failure(cleanup, error)
      return cleanup.to_s unless error

      case error
      when UnsafeFilePermissionsError
        "mode"
      when Errno::ELOOP, Errno::ENOTDIR
        "symlink/non-directory"
      when SystemCallError
        error.class.name
      when UnsafePathError
        hardlink_probe_path_failure(error.message.to_s)
      else
        error.class.name
      end
    end

    def hardlink_probe_path_failure(message)
      if message.include?("owned by another user")
        "ownership"
      elsif message.match?(/symbolic link|non-directory|non-regular|not a regular file/)
        "symlink/non-directory"
      elsif message.include?("mismatched cleanup entry was retained")
        "retained cleanup entry"
      else
        "unsafe path"
      end
    end

    # Copy between pinned descriptors so the filesystem can accelerate it.
    # The publication boundary verifies the actual private destination bytes.
    def copy_source_io(source, target, heartbeat: nil)
      source.rewind
      begin
        return IO.copy_stream(source, target) unless heartbeat

        copied = 0
        loop do
          heartbeat.call
          bytes = IO.copy_stream(source, target, BUFFER_SIZE)
          break if bytes.zero?

          copied += bytes
        end
        copied
      rescue Errno::EACCES => error
        raise unless copy_file_range_error?(error)

        Rails.logger.info "[FileCopyService] copy_file_range failed on NFS, falling back to buffered descriptor copy"
        source.rewind
        target.rewind
        target.truncate(0)
        buffered_copy_io(source, target, heartbeat: heartbeat)
      end
    end

    # One comparison proves both that the source still matches authorization
    # and that the private destination contains those bytes, including a
    # transient rewrite that was copied and then restored in the source.
    def verify_private_copy_content!(source, target, expected_size, expected_digest, heartbeat: nil)
      source.rewind
      target.rewind
      digest = OpenSSL::Digest::SHA256.new
      unless target.stat.size == expected_size &&
          compare_io(source, target, digest: digest, heartbeat: heartbeat) &&
          digest.hexdigest == expected_digest
        raise Errno::ESTALE, "private copy does not match the source snapshot"
      end
    end

    def publish_private_child_atomically_noreplace!(
      parent,
      temporary_basename,
      destination_basename,
      allow_link_fallback: true
    )
      published = begin
        native_rename_noreplace(
          parent.fileno,
          temporary_basename,
          parent.fileno,
          destination_basename
        )
      rescue Errno::EINVAL => error
        RemoteResult::Failed.new(error)
      end
      return :rename if published == true
      unless allow_link_fallback
        raise AtomicPublicationUnsupportedError,
          "The destination filesystem cannot atomically publish library files"
      end

      native_linkat(
        parent.fileno,
        temporary_basename,
        parent.fileno,
        destination_basename
      )
      :link
    rescue Errno::EXDEV, Errno::EPERM, Errno::EOPNOTSUPP, Errno::ENOTSUP, Errno::ENOSYS, Errno::EMLINK,
        Errno::EINVAL, Fiddle::DLError, NotImplementedError => error
      raise AtomicPublicationUnsupportedError,
        "The destination filesystem cannot atomically publish library files",
        cause: error
    end

    def publish_source_io_by_drvfs_exclusive_copy!(
      source,
      parent,
      destination_basename,
      journal:,
      journal_destination:,
      destination_parent_validator:,
      heartbeat:,
      source_validator:,
      accepted_modes:,
      require_durable:,
      path:,
      root:,
      expected_source_digest: nil
    )
      source_size, source_digest = io_content_identity(source, heartbeat: heartbeat)
      if expected_source_digest && source_digest != expected_source_digest
        raise Errno::ESTALE, "source file changed while it was being copied"
      end
      source_validator&.call
      token = SecureRandom.hex(16)
      destination_created = false
      published_mode = nil

      reset_drvfs_copy_journal!(
        journal,
        token,
        :prepared,
        source_size,
        source_digest,
        journal_destination
      )

      begin
        with_created_regular_child(
          parent,
          destination_basename,
          0o600,
          created: -> { destination_created = true }
        ) do |destination|
          persist_drvfs_copy_lock!(
            journal,
            token,
            :copying,
            source_size,
            source_digest,
            journal_destination
          )
          sync_io(parent)
          apply_file_mode!(
            destination,
            0o600,
            accepted_modes: accepted_modes,
            path: path,
            root: root
          )
          copy_source_io(source, destination, heartbeat: heartbeat)
          published_mode = apply_file_mode!(
            destination,
            LIBRARY_FILE_MODE,
            accepted_modes: accepted_modes,
            path: path,
            root: root
          )
          file_durable = flush_and_sync(destination)
          if require_durable && file_durable != true
            raise DurabilityUnsupportedError, "destination file fsync is unsupported"
          end
          unless io_matches_identity?(destination, source_size, source_digest, heartbeat: heartbeat)
            raise Errno::ESTALE, "direct-copy destination changed while it was written"
          end
        end

        source_validator&.call
        2.times do
          unless drvfs_destination_matches_source?(
            source,
            parent,
            destination_basename,
            source_size,
            source_digest,
            published_mode
          ) == true
            raise Errno::ESTALE, "direct-copy destination could not be verified"
          end
        end
        source_validator&.call
        destination_parent_validator.call
        parent_durable = sync_io(parent)
        if require_durable && parent_durable != true
          raise DurabilityUnsupportedError, "destination filesystem fsync is unsupported"
        end
        persist_drvfs_copy_lock!(
          journal,
          token,
          :complete,
          source_size,
          source_digest,
          journal_destination
        )
      rescue Errno::EEXIST
        persist_drvfs_copy_lock!(
          journal,
          token,
          :conflict,
          source_size,
          source_digest,
          journal_destination
        )
        raise
      rescue StandardError => error
        unless destination_created
          persist_drvfs_copy_lock!(
            journal,
            token,
            :aborted,
            source_size,
            source_digest,
            journal_destination
          )
          raise
        end

        raise AmbiguousPublicationError.new(
          "An incomplete DrvFS direct-copy publication was retained for manual review"
        ), cause: error
      end

      Rails.logger.warn(
        "[FileCopyService] DrvFS lacks atomic no-clobber publication; " \
          "used verified O_EXCL direct-copy compatibility mode"
      )
    end

    def io_content_identity(io, heartbeat: nil)
      original_position = io.pos
      io.rewind
      size = 0
      digest = OpenSSL::Digest::SHA256.new
      buffer = +""
      while io.read(BUFFER_SIZE, buffer)
        size += buffer.bytesize
        digest << buffer
        heartbeat&.call
      end
      [ size, digest.hexdigest ]
    ensure
      io.seek(original_position) if original_position
    end

    def io_matches_identity?(io, expected_size, expected_digest, heartbeat: nil)
      size, digest = io_content_identity(io, heartbeat: heartbeat)
      size == expected_size && digest == expected_digest
    end

    def drvfs_destination_matches_source?(
      source,
      parent,
      basename,
      expected_size,
      expected_digest,
      expected_mode
    )
      matches = false
      source_position = nil
      with_pinned_regular_child(parent, basename) do |destination|
        stat = destination.stat
        next unless stat.size == expected_size && (stat.mode & 0o7777) == expected_mode
        next unless io_matches_identity?(destination, expected_size, expected_digest)

        source_position = source.pos
        source.rewind
        destination.rewind
        matches = compare_io(source, destination)
      end
      matches
    rescue Errno::ENOENT, Errno::ELOOP, Errno::ENOTDIR, UnsafePathError => error
      RemoteResult::Failed.new(error)
    ensure
      source.seek(source_position) if source_position
    end

    def publication_file_proof(stat, parent, digest:)
      parent_stat = parent.stat
      proof = {
        "kind" => "file",
        "device" => stat.dev,
        "inode" => stat.ino,
        "size" => stat.size,
        "exclusive_inode" => stat.nlink == 1,
        "parent_device" => parent_stat.dev,
        "parent_inode" => parent_stat.ino
      }
      proof["digest"] = digest if digest
      proof["mtime_ns"] = publication_mtime(stat) unless digest && unstable_file_timestamps?(parent) == true
      proof
    end

    def publication_symlink_proof(target, parent)
      parent_stat = parent.stat
      {
        "kind" => "symlink",
        "target" => target.to_s,
        "parent_device" => parent_stat.dev,
        "parent_inode" => parent_stat.ino
      }
    end

    # Every regular file keeps its inode when the staged tree is renamed, so
    # each one is proven individually. A file added to the tree after
    # publication has no proof and survives cancellation.
    def directory_publication_proofs(source_root, source_directory, destination_parent)
      entries = source_root.entries
      unstable = unstable_file_timestamps?(destination_parent) == true
      entries.each_with_object({}) do |(relative, manifest), proofs|
        next unless manifest[2] == :file

        parent = File.dirname(relative)
        parent_identity = parent == "." ? [ source_root.device, source_root.inode ] : entries.fetch(parent).first(2)
        proof = {
          "kind" => "file",
          "device" => manifest.fetch(0),
          "inode" => manifest.fetch(1),
          "size" => manifest.fetch(3),
          "parent_device" => parent_identity.first,
          "parent_inode" => parent_identity.last,
          "digest" => file_manifest_digest(manifest)
        }.compact
        with_pinned_relative_directory(source_directory, Pathname(parent), create: false) do |directory|
          file = File.for_fd(
            native_openat(directory.fileno, File.basename(relative), File::RDONLY | File::NOFOLLOW | File::NONBLOCK, 0),
            "rb", autoclose: true
          )
          begin
            stat = file.stat
            raise Errno::ESTALE, "publication file identity changed" unless file_identity(stat) == manifest.first(2)

            proof["exclusive_inode"] = stat.nlink == 1
          ensure
            file.close
          end
        end
        proof["mtime_ns"] = publication_time(manifest.fetch(4)) unless proof["digest"] && unstable
        proofs[relative] = proof
      end
    end

    def publication_mtime(stat)
      publication_time(stat.mtime.to_r)
    end

    def publication_time(time)
      (time * 1_000_000_000).to_i
    end

    def validate_published_child!(
      parent,
      basename,
      expected_identity,
      expected_mode: LIBRARY_FILE_MODE,
      expected_manifest: nil
    )
      with_pinned_regular_child(parent, basename) do |published|
        stat = published.stat
        unless file_identity(stat) == expected_identity
          raise Errno::ESTALE, "destination changed during no-clobber publication"
        end
        unless (stat.mode & 0o7777) == expected_mode
          raise UnsafePathError, "published library file permissions changed"
        end
        if expected_manifest &&
            stable_hardlink_manifest_entry(stat) != stable_hardlink_snapshot_entry(expected_manifest)
          raise Errno::ESTALE, "published hardlink changed during no-clobber publication"
        end
      end
    end

    def cleanup_interrupted_copy(parent, token)
      lock_basename = ".shelfarr-copy-#{token}.lock"
      temporary_basename = ".shelfarr-copy-#{token}.tmp"

      with_pinned_regular_child(parent, lock_basename, writable: true) do |lock|
        return unless lock.flock(File::LOCK_EX | File::LOCK_NB)
        return unless secure_copy_lock?(lock, parent)

        lock_identity = file_identity(lock.stat)
        lock.rewind
        state, expected_temporary_identity, destination_basename,
          expected_destination_identity = copy_lock_cleanup_state(lock.read, token)
        probe_basename = ".shelfarr-hardlink-probe-#{token}.tmp"
        probe_cleanup = if state == :full
          begin
            remove_pinned_child_if_identity(parent, probe_basename, lock_identity)
          rescue Errno::EINVAL
            :retained
          end
        elsif pinned_child_missing?(parent, probe_basename) == true
          :missing
        else
          :retained
        end
        return unless probe_cleanup.in?([ :removed, :missing ])

        cleanup_result = case state
        when :full
          remove_pinned_child_if_identity(
            parent,
            temporary_basename,
            expected_temporary_identity
          )
        when :compatibility_copying
          destination_cleanup = remove_pinned_child_if_identity(
            parent,
            destination_basename,
            expected_destination_identity
          )
          if destination_cleanup.in?([ :removed, :missing ])
            remove_pinned_child_if_identity(
              parent,
              temporary_basename,
              expected_temporary_identity
            )
          else
            destination_cleanup
          end
        when :compatibility_prepared
          # The process exited before recording the final inode. Never remove
          # an occupied path that cannot be proven to belong to this attempt.
          if pinned_child_missing?(parent, destination_basename) == true
            remove_pinned_child_if_identity(
              parent,
              temporary_basename,
              expected_temporary_identity
            )
          else
            :retained
          end
        when :compatibility_complete
          destination_status = begin
            pinned_child_identity(parent, destination_basename) == expected_destination_identity ?
              :complete : :retained
          rescue Errno::ENOENT
            :missing
          rescue Errno::ELOOP, Errno::ENOTDIR, UnsafePathError
            :retained
          end
          if destination_status.in?([ :complete, :missing ])
            remove_pinned_child_if_identity(
              parent,
              temporary_basename,
              expected_temporary_identity
            )
          else
            destination_status
          end
        when :pending, :legacy
          pinned_child_missing?(parent, temporary_basename) == true ? :missing : :retained
        else
          pinned_child_missing?(parent, temporary_basename) == true ? :missing : :retained
        end
        return unless cleanup_result.in?([ :removed, :missing ])

        remove_pinned_child_if_identity(parent, lock_basename, lock_identity)
        sync_io(parent)
      end
    rescue Errno::ENOENT, Errno::EACCES, Errno::EWOULDBLOCK, IOError => error
      RemoteResult::Failed.new(error)
    end

    def cleanup_interrupted_owner_probes(parent, expected_owner_uid)
      pinned_directory_children(parent).each do |entry|
        next unless OWNER_PROBE_PATTERN.match?(entry)

        cleanup_interrupted_owner_probe(parent, entry, expected_owner_uid: expected_owner_uid)
      end
    rescue Errno::ENOENT, Errno::EACCES, IOError => error
      RemoteResult::Failed.new(error)
    end

    def cleanup_interrupted_owner_probe(parent, basename, expected_owner_uid: nil)
      identity = nil
      with_pinned_regular_child(parent, basename) do |probe|
        stat = probe.stat
        owner_trusted = if expected_owner_uid
          stat.uid == expected_owner_uid
        else
          private_entry_owned_by_process?(stat, parent)
        end
        return unless owner_trusted

        identity = file_identity(stat)
      end
      remove_pinned_child_if_identity(
        parent,
        basename,
        identity,
        expected_owner_uid: expected_owner_uid
      )
    rescue Errno::ENOENT, Errno::EACCES, Errno::ELOOP, IOError, UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    def cleanup_interrupted_quarantine(parent, basename, expected_identity)
      quarantine = open_pinned_directory_child(parent, basename)
      begin
        stat = quarantine.stat
        return unless secure_cleanup_quarantine?(quarantine, parent)

        quarantine_identity = file_identity(stat)
        children = pinned_directory_children(quarantine)
        if children.empty?
          return if stat.mtime > Time.now - COPY_QUARANTINE_STALE_AGE

          remove_empty_cleanup_quarantine!(
            parent,
            basename,
            quarantine,
            quarantine_identity
          )
          return
        end
        return unless children == [ COPY_QUARANTINE_ENTRY ]

        with_pinned_regular_child(quarantine, COPY_QUARANTINE_ENTRY) do |entry|
          return unless file_identity(entry.stat) == expected_identity

          native_unlinkat(quarantine.fileno, COPY_QUARANTINE_ENTRY)
        end
        sync_io(quarantine)

        remove_empty_cleanup_quarantine!(
          parent,
          basename,
          quarantine,
          quarantine_identity
        )
      ensure
        quarantine.close unless quarantine.closed?
      end
    rescue Errno::ENOENT, Errno::ELOOP, UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    def secure_copy_lock?(lock, parent)
      stat = lock.stat
      return false unless private_entry_owned_by_process?(stat, parent)
      return false unless (stat.mode & 0o7777).in?(LIBRARY_FILE_MODES)

      apply_file_mode!(lock, 0o600, accepted_modes: LIBRARY_FILE_MODES)
      true
    end

    def secure_cleanup_quarantine?(quarantine, parent)
      stat = quarantine.stat
      return false unless private_entry_owned_by_process?(stat, parent)
      return false unless (stat.mode & 0o7777).in?(LIBRARY_DIRECTORY_MODES)

      apply_directory_mode!(quarantine, 0o700, accepted_modes: LIBRARY_DIRECTORY_MODES)
      true
    end

    def persist_copy_lock_pending!(lock, token)
      persist_copy_lock_record!(lock, "#{COPY_LOCK_MAGIC}:#{token}:pending")
    end

    def persist_copy_lock_identity!(lock, token, identity)
      persist_copy_lock_record!(
        lock,
        "#{COPY_LOCK_MAGIC}:#{token}:full:#{identity.first}:#{identity.last}"
      )
    end

    def reset_drvfs_copy_journal!(lock, token, state, source_size, source_digest, destination)
      lock.rewind
      lock.truncate(0)
      persist_drvfs_copy_lock!(lock, token, state, source_size, source_digest, destination)
    end

    def persist_drvfs_copy_lock!(lock, token, state, source_size, source_digest, destination)
      encoded_destination = destination.b.unpack1("H*")
      record = "#{COPY_LOCK_MAGIC}:#{token}:drvfs:#{state}:#{source_size}:" \
        "#{source_digest}:#{encoded_destination}"
      checksum = Digest::SHA256.hexdigest(record)
      lock.seek(0, IO::SEEK_END)
      lock.write("#{record}:#{checksum}\n")
      flush_and_sync(lock)
    end

    def with_drvfs_copy_journal(parent, heartbeat:, path:, root:)
      descriptor = native_openat(
        parent.fileno,
        DRVFS_COPY_JOURNAL_BASENAME,
        File::RDWR | File::CREAT | File::NOFOLLOW | File::NONBLOCK,
        0o600
      )
      journal = File.for_fd(descriptor, "r+b", autoclose: true)
      begin
        raise UnsafePathError, "DrvFS copy journal is not a regular file" unless journal.stat.file?

        acquired = begin
          journal.flock(File::LOCK_EX | File::LOCK_NB)
        rescue Errno::EWOULDBLOCK => error
          RemoteResult::Failed.new(error)
        end
        # Direct-download publications provide a heartbeat that both renews
        # their durable lease and aborts when ownership is lost. Keep those
        # cancellable waiters serialized even when another legitimate copy is
        # long-running. Callers without a heartbeat (notably completed-download
        # post-processing) must yield their worker after a bounded wait.
        lock_deadline = monotonic_time + drvfs_copy_lock_timeout unless heartbeat
        until acquired
          heartbeat&.call
          if lock_deadline && monotonic_time >= lock_deadline
            raise PublicationBusyError,
              "another DrvFS publication is still active; retry this import later"
          end

          sleep(DRVFS_COPY_LOCK_RETRY_INTERVAL)
          acquired = begin
            journal.flock(File::LOCK_EX | File::LOCK_NB)
          rescue Errno::EWOULDBLOCK => error
            RemoteResult::Failed.new(error)
          end
        end
        unless private_entry_owned_by_process?(journal.stat, parent)
          raise UnsafePathError, "DrvFS copy journal is not safely owned"
        end
        apply_file_mode!(
          journal,
          0o600,
          accepted_modes: LIBRARY_FILE_MODES,
          path: path,
          root: root
        )

        journal.rewind
        record = drvfs_copy_journal_record(journal.read)
        unless record[:state].in?(DRVFS_COPY_TERMINAL_STATES)
          raise AtomicPublicationUnsupportedError,
            "Interrupted DrvFS publication evidence requires manual cleanup before another import"
        end
        sync_io(parent)
        yield journal, record
      ensure
        journal.close unless journal.closed?
      end
    end

    def drvfs_copy_journal_record(contents)
      return { state: :empty, destination: nil } if contents.empty?

      contents.lines(chomp: true).reverse_each do |line|
        record, separator, checksum = line.rpartition(":")
        next if separator.empty? || checksum.length != 64
        next unless Digest::SHA256.hexdigest(record) == checksum

        match = COPY_LOCK_DRVFS_PATTERN.match(record)
        next unless match

        return { state: match[2].to_sym, destination: [ match[5] ].pack("H*") }
      end
      { state: :malformed, destination: nil }
    end

    def drvfs_copy_journal_state(contents)
      drvfs_copy_journal_record(contents).fetch(:state)
    end

    def drvfs_copy_lock_timeout
      DRVFS_COPY_LOCK_TIMEOUT
    end

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def persist_copy_lock_record!(lock, record)
      lock.rewind
      lock.truncate(0)
      lock.write(record)
      flush_and_sync(lock)
    end

    def copy_lock_cleanup_state(contents, token)
      contents.lines(chomp: true).reverse_each do |record|
        if record.start_with?("#{COPY_LOCK_MAGIC}:#{token}:compatibility:")
          journal_record, separator, checksum = record.rpartition(":")
          next if separator.empty? || checksum.length != 64 ||
            Digest::SHA256.hexdigest(journal_record) != checksum

          record = journal_record
        end

        state = copy_lock_record_cleanup_state(record, token)
        return state unless state.first == :malformed
      end
      [ :malformed, nil ]
    end

    def copy_lock_record_cleanup_state(contents, token)
      if (record = COPY_LOCK_COMPATIBILITY_PATTERN.match(contents)) && record[1] == token
        encoded_basename = record[7]
        return [ :malformed, nil, nil, nil ] unless encoded_basename.length.even? &&
          encoded_basename.length <= 510

        destination_basename = [ encoded_basename ].pack("H*")
        return [ :malformed, nil, nil, nil ] if destination_basename.empty? ||
          destination_basename.include?(File::SEPARATOR) ||
          destination_basename.include?("\0") ||
          destination_basename.in?([ ".", ".." ])

        [
          record[2] == "complete" ? :compatibility_complete : :compatibility_copying,
          [ record[3].to_i, record[4].to_i ],
          destination_basename,
          [ record[5].to_i, record[6].to_i ]
        ]
      elsif (record = COPY_LOCK_COMPATIBILITY_PREPARED_PATTERN.match(contents)) && record[1] == token
        encoded_basename = record[4]
        return [ :malformed, nil, nil, nil ] unless encoded_basename.length.even? &&
          encoded_basename.length <= 510

        destination_basename = [ encoded_basename ].pack("H*")
        return [ :malformed, nil, nil, nil ] if destination_basename.empty? ||
          destination_basename.include?(File::SEPARATOR) ||
          destination_basename.include?("\0") ||
          destination_basename.in?([ ".", ".." ])

        [
          :compatibility_prepared,
          [ record[2].to_i, record[3].to_i ],
          destination_basename,
          nil
        ]
      elsif (record = COPY_LOCK_RECORD_PATTERN.match(contents)) && record[1] == token
        [ :full, [ record[2].to_i, record[3].to_i ] ]
      elsif (record = COPY_LOCK_PENDING_PATTERN.match(contents)) && record[1] == token
        [ :pending, nil ]
      elsif (record = COPY_LOCK_LEGACY_PATTERN.match(contents)) && record[1] == token
        [ :legacy, nil ]
      else
        [ :malformed, nil ]
      end
    end

    def pinned_child_missing?(parent, basename)
      descriptor = native_openat(
        parent.fileno,
        basename,
        File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
        0
      )
      child = IO.new(descriptor, "rb", autoclose: true)
      child.close
      false
    rescue Errno::ENOENT
      true # rubocop:disable Shelfarr/RescueToEmpty -- ENOENT is a missing child; callers compare with == true
    rescue Errno::EACCES, Errno::ELOOP, Errno::ENOTDIR => error
      RemoteResult::Failed.new(error)
    end

    def compare_io(left, right, digest: nil, heartbeat: nil)
      left_buffer = +""
      right_buffer = +""
      loop do
        heartbeat&.call
        left_bytes = left.read(BUFFER_SIZE, left_buffer)
        right_bytes = right.read(BUFFER_SIZE, right_buffer)
        return true unless left_bytes || right_bytes
        return false unless left_bytes == right_bytes

        digest&.update(right_bytes)
      end
    end

    def with_pinned_reference_source(
      path,
      source_root:,
      source_snapshot: nil,
      authorized_roots: nil
    )
      expanded = Pathname(path).expand_path
      if source_snapshot.is_a?(ReferenceSourceSnapshot)
        return with_pinned_reference_source_snapshot(expanded, source_snapshot) do |source|
          yield source, source_snapshot.canonical_target_path.to_s
        end
      end
      if source_snapshot
        unless expanded == source_snapshot.path
          raise UnsafePathError, "reference source does not match its authorization snapshot"
        end

        return with_pinned_source_snapshot(source_snapshot) do |source, *|
          yield source, expanded.to_s
        end
      end
      if source_root
        return with_pinned_source(expanded, source_root: source_root) do |source, *|
          yield source, expanded.to_s
        end
      end
      if File.lstat(expanded).symlink?
        snapshot = snapshot_reference_source(expanded, authorized_roots: authorized_roots)
        return with_pinned_reference_source_snapshot(expanded, snapshot) do |source|
          yield source, snapshot.canonical_target_path.to_s
        end
      end

      with_pinned_source(expanded) { |source, *| yield source, expanded.to_s }
    end

    def with_pinned_reference_source_snapshot(expanded, snapshot)
      unless expanded == snapshot.path
        raise UnsafePathError, "reference source does not match its authorization snapshot"
      end

      validate_reference_authorized_root!(snapshot)
      with_pinned_absolute_directory(snapshot.canonical_parent_path) do |parent|
        unless file_identity(parent.stat) == [ snapshot.parent_device, snapshot.parent_inode ]
          raise Errno::ESTALE, "reference source parent changed after it was snapshotted"
        end
        validate_reference_source_link!(parent, snapshot)
        result = with_pinned_source_snapshot(snapshot.target_snapshot) do |source, *|
          validate_reference_authorized_root!(snapshot)
          published = yield source
          validate_reference_authorized_root!(snapshot)
          published
        end
        validate_reference_source_link!(parent, snapshot)
        validate_reference_authorized_root!(snapshot)
        result
      end
    rescue Errno::EINVAL, Errno::ENOENT, Errno::ELOOP, Errno::ENOTDIR
      raise Errno::ESTALE, "reference source changed after it was snapshotted"
    end

    def validate_reference_source_link!(parent, snapshot)
      validate_current_directory_identity!(snapshot.parent_path, parent)
      unless native_readlinkat(parent.fileno, snapshot.path.basename.to_s) == snapshot.link_target
        raise Errno::ESTALE, "reference source changed after it was snapshotted"
      end
      true
    end

    def canonical_reference_roots(paths)
      Array(paths).filter_map do |path|
        next if RemoteResult.failed?(path)

        expanded = Pathname(path).expand_path
        canonical = expanded.realpath
        next if canonical.root? || !canonical.lstat.directory?

        with_pinned_absolute_directory(canonical) do |root|
          validate_current_directory_identity!(expanded, root)
          stat = root.stat
          ReferenceRootSnapshot.new(
            path: canonical,
            device: stat.dev,
            inode: stat.ino
          ).freeze
        end
      rescue ArgumentError, SystemCallError => error
        RemoteResult::Failed.new(error)
      end.reject { |root| RemoteResult.failed?(root) }.uniq(&:path)
    end

    def path_beneath_root?(path, root)
      path.to_s.start_with?("#{root.to_s.delete_suffix(File::SEPARATOR)}#{File::SEPARATOR}")
    end

    # Copy/publication callers validate content inside the private-file
    # boundary. Their opener still checks source/path metadata on both sides
    # of the operation, without repeating the same whole-file content read.
    def with_pinned_source(path, source_root: nil, validate_content: true, heartbeat: nil)
      expanded = Pathname(path).expand_path
      if source_root
        return with_pinned_source_root(expanded, source_root, validate_content: validate_content, heartbeat: heartbeat) { |*values| yield(*values) }
      end

      canonical_parent = expanded.parent.realpath
      with_pinned_absolute_directory(canonical_parent) do |parent|
        validate_current_directory_identity!(expanded.parent, parent)
        with_pinned_regular_child(parent, expanded.basename.to_s) do |source|
          manifest, digest = capture_pinned_file_content(source, heartbeat: heartbeat)
          validator = lambda do |validate_content: true|
            validate_pinned_source_manifest!(
              source,
              parent,
              expanded.basename.to_s,
              expanded.parent,
              manifest,
              expected_digest: digest,
              validate_content: validate_content,
              heartbeat: heartbeat
            )
          end
          result = yield source, parent, expanded.basename.to_s, expanded.parent, validator, digest
          validator.call(validate_content: validate_content)
          result
        end
      end
    rescue Errno::ELOOP, Errno::ENOTDIR => error
      raise UnsafePathError, "source path contains a symbolic link or non-directory: #{error.message}"
    end

    def with_pinned_source_snapshot(source_snapshot, validate_content: true, heartbeat: nil)
      expanded = source_snapshot.path
      with_pinned_absolute_directory(source_snapshot.canonical_parent_path) do |parent|
        unless file_identity(parent.stat) == [ source_snapshot.parent_device, source_snapshot.parent_inode ]
          raise Errno::ESTALE, "source parent identity changed after it was snapshotted"
        end
        validate_current_directory_identity!(source_snapshot.parent_path, parent)
        with_pinned_regular_child(parent, expanded.basename.to_s) do |source|
          validator = lambda do |validate_content: true|
            validate_pinned_source_manifest!(
              source,
              parent,
              expanded.basename.to_s,
              source_snapshot.parent_path,
              source_snapshot.manifest,
              expected_digest: source_snapshot.content_digest,
              validate_content: validate_content,
              heartbeat: heartbeat
            )
          end
          validator.call(validate_content: validate_content)
          result = yield(
            source,
            parent,
            expanded.basename.to_s,
            source_snapshot.parent_path,
            validator,
            source_snapshot.content_digest
          )
          validator.call(validate_content: validate_content)
          result
        end
      end
    rescue Errno::ELOOP, Errno::ENOTDIR => error
      raise UnsafePathError, "source path contains a symbolic link or non-directory: #{error.message}"
    end

    def validate_pinned_source_manifest!(
      source, parent, basename, parent_path, expected_manifest,
      expected_digest: nil, validate_content: true, heartbeat: nil
    )
      expected_stat = expected_manifest.first(7)
      unless file_manifest_entry(source.stat) == expected_stat
        raise Errno::ESTALE, "source file changed while it was being imported"
      end
      if validate_content
        verify_pinned_content_digest!(
          source,
          expected_manifest,
          expected_digest,
          "source file changed while it was being imported",
          heartbeat: heartbeat
        )
        unless file_manifest_entry(source.stat) == expected_stat
          raise Errno::ESTALE, "source file changed while it was being imported"
        end
      end
      validate_current_directory_identity!(parent_path, parent)
      with_pinned_regular_child(parent, basename) do |current|
        unless file_manifest_entry(current.stat) == expected_stat
          raise Errno::ESTALE, "source path changed while it was being imported"
        end
      end
      true
    end

    def with_pinned_hardlink_source(path, source_root:, validate_content: true, heartbeat: nil)
      expanded = Pathname(path).expand_path
      if source_root
        return with_pinned_hardlink_source_root(expanded, source_root, validate_content: validate_content, heartbeat: heartbeat) { |*values| yield(*values) }
      end

      canonical_parent = expanded.parent.realpath
      with_pinned_absolute_directory(canonical_parent) do |parent|
        validate_current_directory_identity!(expanded.parent, parent)
        with_pinned_regular_child(parent, expanded.basename.to_s) do |source|
          stat_entry, digest = capture_pinned_file_content(source, heartbeat: heartbeat)
          manifest = (stat_entry + [ digest ]).freeze
          result = yield source, parent, expanded.basename.to_s, expanded.parent, manifest
          unless stable_hardlink_manifest_entry(source.stat) == stable_hardlink_snapshot_entry(manifest)
            raise Errno::ESTALE, "source file changed while it was being hardlinked"
          end
          if validate_content
            verify_pinned_content_digest!(
              source,
              manifest,
              digest,
              "source file changed while it was being hardlinked",
              heartbeat: heartbeat
            )
          end
          result
        end
      end
    rescue Errno::ELOOP, Errno::ENOTDIR => error
      raise UnsafePathError, "source path contains a symbolic link or non-directory: #{error.message}"
    end

    def with_pinned_hardlink_source_root(expanded, source_root, validate_content: true, heartbeat: nil)
      relative = expanded.relative_path_from(source_root.path)
      if relative.to_s == ".." || relative.to_s.start_with?("..#{File::SEPARATOR}") || relative.to_s == "."
        raise UnsafePathError, "source file is outside the snapshotted download tree"
      end

      with_pinned_absolute_directory(source_root.canonical_path) do |root|
        unless file_identity(root.stat) == [ source_root.device, source_root.inode ]
          raise Errno::ESTALE, "source root identity changed during import"
        end
        validate_current_directory_identity!(source_root.path, root)

        with_pinned_relative_directory(root, relative.dirname, create: false) do |parent|
          parent_path = source_root.path.join(relative.dirname)
          validate_current_directory_identity!(parent_path, parent)
          expected_parent = if relative.dirname.to_s == "."
            [ source_root.device, source_root.inode, :directory ]
          else
            source_root.entries[relative.dirname.to_s]
          end
          unless expected_parent && expected_parent.first(2) == file_identity(parent.stat) &&
              expected_parent[2] == :directory
            raise Errno::ESTALE, "source directory changed after it was snapshotted"
          end

          with_pinned_regular_child(parent, relative.basename.to_s) do |source|
            expected_source = source_root.entries[relative.to_s]
            unless expected_source &&
                stable_hardlink_snapshot_entry(expected_source) == stable_hardlink_manifest_entry(source.stat)
              raise Errno::ESTALE, "source file changed after it was snapshotted"
            end
            if validate_content
              verify_pinned_content_digest!(
                source,
                expected_source,
                nil,
                "source file changed after it was snapshotted",
                heartbeat: heartbeat
              )
            end
            result = yield source, parent, relative.basename.to_s, parent_path, expected_source
            unless stable_hardlink_manifest_entry(source.stat) == stable_hardlink_snapshot_entry(expected_source)
              raise Errno::ESTALE, "source file changed while it was being hardlinked"
            end
            if validate_content
              verify_pinned_content_digest!(
                source,
                expected_source,
                nil,
                "source file changed while it was being hardlinked",
                heartbeat: heartbeat
              )
            end
            result
          end
        end
      end
    rescue ArgumentError, Errno::ELOOP, Errno::ENOTDIR => error
      raise UnsafePathError, "source path contains a symbolic link or non-directory: #{error.message}"
    end

    def with_pinned_source_root(expanded, source_root, validate_content: true, heartbeat: nil)
      relative = expanded.relative_path_from(source_root.path)
      if relative.to_s == ".." || relative.to_s.start_with?("..#{File::SEPARATOR}") || relative.to_s == "."
        raise UnsafePathError, "source file is outside the snapshotted download tree"
      end

      with_pinned_absolute_directory(source_root.canonical_path) do |root|
        unless file_identity(root.stat) == [ source_root.device, source_root.inode ]
          raise Errno::ESTALE, "source root identity changed during import"
        end
        validate_current_directory_identity!(source_root.path, root)

        with_pinned_relative_directory(root, relative.dirname, create: false) do |parent|
          parent_path = source_root.path.join(relative.dirname)
          validate_current_directory_identity!(parent_path, parent)
          expected_parent = if relative.dirname.to_s == "."
            [ source_root.device, source_root.inode, :directory ]
          else
            source_root.entries[relative.dirname.to_s]
          end
          unless expected_parent && expected_parent.first(2) == file_identity(parent.stat) &&
              expected_parent[2] == :directory
            raise Errno::ESTALE, "source directory changed after it was snapshotted"
          end
          with_pinned_regular_child(parent, relative.basename.to_s) do |source|
            expected_source = source_root.entries[relative.to_s]
            unless expected_source && file_manifest_entry(source.stat) == expected_source.first(7)
              raise Errno::ESTALE, "source file changed after it was snapshotted"
            end
            validator = lambda do |validate_content: true|
              validate_pinned_source_manifest!(
                source,
                parent,
                relative.basename.to_s,
                parent_path,
                expected_source,
                validate_content: validate_content,
                heartbeat: heartbeat
              )
            end
            result = yield(
              source,
              parent,
              relative.basename.to_s,
              parent_path,
              validator,
              file_manifest_digest(expected_source)
            )
            validator.call(validate_content: validate_content)
            result
          end
        end
      end
    rescue ArgumentError, Errno::ELOOP, Errno::ENOTDIR => error
      raise UnsafePathError, "source path contains a symbolic link or non-directory: #{error.message}"
    end

    def snapshot_pinned_regular_tree(
      directory,
      prefix = nil,
      manifest = {},
      heartbeat: nil,
      max_entries: nil,
      max_depth: nil,
      depth: 0
    )
      remaining = max_entries && max_entries - manifest.size
      pinned_directory_children(directory, max_entries: remaining).each do |entry|
        heartbeat&.call
        descriptor = native_openat(
          directory.fileno,
          entry,
          File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
          0
        )
        child = IO.new(descriptor, "rb", autoclose: true)
        begin
          stat = child.stat
          relative = prefix ? prefix.join(entry) : Pathname(entry)
          if stat.directory?
            if max_depth && depth + 1 > max_depth
              raise UnsafePathError, "source tree nesting is too deep"
            end

            manifest[relative.to_s] = directory_manifest_entry(stat)
            snapshot_pinned_regular_tree(
              child,
              relative,
              manifest,
              heartbeat: heartbeat,
              max_entries: max_entries,
              max_depth: max_depth,
              depth: depth + 1
            )
          elsif stat.file?
            manifest[relative.to_s] = pinned_regular_file_manifest(child, heartbeat: heartbeat)
          else
            raise UnsafePathError, "source tree contains a symbolic link or non-regular path"
          end
        ensure
          child.close unless child.closed?
        end
      end
      manifest
    end

    def snapshot_pinned_reference_tree(
      directory,
      source_root_path,
      authorized_roots,
      prefix = nil,
      manifest = {},
      reference_snapshots:,
      heartbeat: nil,
      max_entries: nil,
      max_depth: nil,
      depth: 0
    )
      remaining = max_entries && max_entries - manifest.size
      pinned_directory_children(directory, max_entries: remaining).each do |entry|
        heartbeat&.call
        relative = prefix ? prefix.join(entry) : Pathname(entry)
        descriptor = begin
          native_openat(
            directory.fileno,
            entry,
            File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
            0
          )
        rescue Errno::ELOOP
          parent_path = source_root_path.join(relative.dirname)
          canonical_parent = parent_path.realpath
          validate_current_directory_identity!(parent_path, directory)
          link_target = native_readlinkat(directory.fileno, entry)
          snapshot = snapshot_reference_source_at(
            source_root_path.join(relative),
            directory,
            canonical_parent,
            link_target,
            authorized_roots
          )
          manifest[relative.to_s] = reference_manifest_entry(snapshot)
          reference_snapshots[relative.to_s] = snapshot
          next
        end

        child = IO.new(descriptor, "rb", autoclose: true)
        begin
          stat = child.stat
          if stat.directory?
            if max_depth && depth + 1 > max_depth
              raise UnsafePathError, "source tree nesting is too deep"
            end

            manifest[relative.to_s] = directory_manifest_entry(stat)
            snapshot_pinned_reference_tree(
              child,
              source_root_path,
              authorized_roots,
              relative,
              manifest,
              reference_snapshots: reference_snapshots,
              heartbeat: heartbeat,
              max_entries: max_entries,
              max_depth: max_depth,
              depth: depth + 1
            )
          elsif stat.file?
            manifest[relative.to_s] = pinned_regular_file_manifest(child, heartbeat: heartbeat)
          else
            raise UnsafePathError, "source tree contains a symbolic link or non-regular path"
          end
        ensure
          child.close unless child.closed?
        end
      end
      manifest
    end

    def snapshot_reference_source_at(expanded, parent, canonical_parent, link_target, authorized_roots)
      target = Pathname(link_target)
      target = canonical_parent.join(target) unless target.absolute?
      target_snapshot = snapshot_reference_target(target)
      canonical_target = target_snapshot.canonical_parent_path.join(target_snapshot.path.basename)
      authorized_root = authorized_roots.select do |root|
        path_beneath_root?(canonical_target, root.path)
      end.max_by { |root| root.path.to_s.length }
      unless authorized_root
        raise UnsafePathError, "reference target is outside authorized source roots"
      end
      validate_reference_root_identity!(
        authorized_root.path,
        device: authorized_root.device,
        inode: authorized_root.inode
      )

      validate_current_directory_identity!(expanded.parent, parent)
      unless native_readlinkat(parent.fileno, expanded.basename.to_s) == link_target
        raise Errno::ESTALE, "reference source changed while it was being resolved"
      end
      parent_stat = parent.stat
      ReferenceSourceSnapshot.new(
        path: expanded,
        parent_path: expanded.parent,
        canonical_parent_path: canonical_parent,
        parent_device: parent_stat.dev,
        parent_inode: parent_stat.ino,
        link_target: link_target,
        target_snapshot: target_snapshot,
        canonical_target_path: canonical_target,
        authorized_root: authorized_root.path,
        authorized_root_device: authorized_root.device,
        authorized_root_inode: authorized_root.inode
      ).freeze
    end

    def validate_reference_authorized_root!(snapshot)
      validate_reference_root_identity!(
        snapshot.authorized_root,
        device: snapshot.authorized_root_device,
        inode: snapshot.authorized_root_inode
      )
    end

    def validate_reference_root_identity!(path, device:, inode:)
      with_pinned_absolute_directory(path) do |root|
        unless file_identity(root.stat) == [ device, inode ]
          raise Errno::ESTALE, "reference target root changed after it was authorized"
        end
        validate_current_directory_identity!(path, root)
      end
      true
    rescue Errno::ENOENT, Errno::EACCES, Errno::ELOOP, Errno::ENOTDIR
      raise Errno::ESTALE, "reference target root changed after it was authorized"
    end

    def snapshot_reference_target(target)
      snapshot_source_file(target)
    rescue Errno::ENOENT => error
      raise ReferenceTargetUnavailableError,
        "reference target is not visible yet: #{error.message}"
    end

    def reference_manifest_entry(snapshot)
      [
        snapshot.parent_device,
        snapshot.parent_inode,
        :reference,
        snapshot.link_target,
        snapshot.target_snapshot.manifest
      ].freeze
    end

    def secure_pinned_library_tree!(directory, heartbeat: nil)
      pinned_directory_children(directory).each do |entry|
        heartbeat&.call
        descriptor = native_openat(
          directory.fileno,
          entry,
          File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
          0
        )
        child = IO.new(descriptor, "rb", autoclose: true)
        begin
          stat = child.stat
          if stat.directory?
            secure_pinned_library_tree!(child, heartbeat: heartbeat)
            apply_directory_mode!(child, DIRECTORY_MODE)
          elsif stat.file?
            apply_file_mode!(child, LIBRARY_FILE_MODE, accepted_modes: LIBRARY_FILE_MODES)
          else
            raise UnsafePathError, "source tree contains a symbolic link or non-regular path"
          end
          sync_io(child)
        ensure
          child.close unless child.closed?
        end
      end
      apply_directory_mode!(directory, DIRECTORY_MODE)
      sync_io(directory)
    end

    def digest_pinned_regular_tree(directory, prefix = nil, manifest:, heartbeat: nil)
      pinned_directory_children(directory).each do |entry|
        heartbeat&.call
        descriptor = native_openat(
          directory.fileno,
          entry,
          File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
          0
        )
        child = IO.new(descriptor, "rb", autoclose: true)
        begin
          relative = prefix ? prefix.join(entry) : Pathname(entry)
          stat = child.stat
          if stat.directory?
            manifest[relative.to_s] = [ "directory" ]
            digest_pinned_regular_tree(child, relative, manifest: manifest, heartbeat: heartbeat)
          elsif stat.file?
            digest = OpenSSL::Digest::SHA256.new
            buffer = +""
            while child.read(BUFFER_SIZE, buffer)
              digest << buffer
              heartbeat&.call
            end
            manifest[relative.to_s] = [ "file", stat.size, digest.hexdigest ]
          else
            raise UnsafePathError, "source tree contains a symbolic link or non-regular path"
          end
        ensure
          child.close unless child.closed?
        end
      end
      manifest
    end

    def remove_pinned_tree_contents!(directory, expected_entries, prefix = nil, allow_nonatomic: false, resume: false)
      steps = if resume
        # Missing names and child-quarantine renames are leftover progress from
        # a killed cleanup. Any other entry is a different tree.
        classified = classify_source_tree_resume(directory, expected_entries, prefix)
        unless classified
          raise Errno::ESTALE, "quarantined source tree changed during cleanup"
        end

        classified
      else
        children = pinned_directory_children(directory)
        expected_children = source_tree_child_names(expected_entries, prefix)
        unless children == expected_children
          raise Errno::ESTALE, "quarantined source tree changed during cleanup"
        end

        children.map { |entry| [ entry, nil ] }
      end

      steps.each do |entry, existing_quarantine|
        relative = prefix ? prefix.join(entry) : Pathname(entry)
        expected = expected_entries.fetch(relative.to_s)
        quarantine = existing_quarantine || ".shelfarr-remove-child-#{SecureRandom.hex(16)}"
        unless existing_quarantine
          renamed = rename_entry_noreplace(
            directory,
            entry,
            quarantine,
            allow_nonatomic: allow_nonatomic,
            directory: expected[2] == :directory
          )
          raise Errno::ESTALE, "source child changed during cleanup" unless renamed
        end

        descriptor = native_openat(
          directory.fileno,
          quarantine,
          File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
          0
        )
        child = IO.new(descriptor, "rb", autoclose: true)
        begin
          stat = child.stat
          if expected[2] == :directory
            unless stat.directory? && file_identity(stat) == expected.first(2)
              restore_quarantined_replacement(
                directory,
                quarantine,
                entry,
                allow_nonatomic: allow_nonatomic
              )
              raise Errno::ESTALE, "source directory changed during cleanup"
            end
            remove_pinned_tree_contents!(
              child,
              expected_entries,
              relative,
              allow_nonatomic: allow_nonatomic,
              resume: resume
            )
            unless pinned_child_identity(directory, quarantine, directory: true) == expected.first(2)
              restore_quarantined_replacement(
                directory,
                quarantine,
                entry,
                allow_nonatomic: allow_nonatomic
              )
              raise Errno::ESTALE, "source directory changed during cleanup"
            end
            native_unlinkat(directory.fileno, quarantine, AT_REMOVEDIR)
          else
            current = file_manifest_entry(stat)
            digest = file_manifest_digest(expected)
            unless stat.file? && current.first(5) == expected.first(5)
              restore_quarantined_replacement(
                directory,
                quarantine,
                entry,
                allow_nonatomic: allow_nonatomic
              )
              raise Errno::ESTALE, "source file changed during cleanup"
            end
            if digest && !pinned_content_matches?(child, digest, expected.fetch(3))
              restore_quarantined_replacement(
                directory,
                quarantine,
                entry,
                allow_nonatomic: allow_nonatomic
              )
              raise Errno::ESTALE, "source file changed during cleanup"
            end
            unless pinned_child_identity(directory, quarantine) == expected.first(2)
              restore_quarantined_replacement(
                directory,
                quarantine,
                entry,
                allow_nonatomic: allow_nonatomic
              )
              raise Errno::ESTALE, "source file changed during cleanup"
            end
            native_unlinkat(directory.fileno, quarantine)
          end
          sync_io(directory)
        ensure
          child.close unless child.closed?
        end
      end
    end

    def quarantine_and_remove_source_tree!(parent, source_basename, source_root, allow_nonatomic:)
      quarantine_basename = source_tree_quarantine_basename(source_root.device, source_root.inode)
      renamed = rename_entry_noreplace(
        parent,
        source_basename,
        quarantine_basename,
        allow_nonatomic: allow_nonatomic,
        directory: true,
        log_fallback: true
      )
      unless renamed
        unless allow_nonatomic
          Rails.logger.warn(
            "[FileCopyService] Atomic source quarantine is unsupported; the source was retained"
          )
        end
        return false
      end

      delete_quarantined_source_tree!(
        parent,
        quarantine_basename,
        source_basename,
        source_root,
        allow_nonatomic: allow_nonatomic,
        resume: false
      )
    end

    def delete_quarantined_source_tree!(
      parent,
      quarantine_basename,
      source_basename,
      source_root,
      allow_nonatomic:,
      resume:
    )
      expected_identity = [ source_root.device, source_root.inode ]
      quarantined_identity = pinned_child_identity(parent, quarantine_basename, directory: true)
      unless quarantined_identity == expected_identity
        if resume
          raise Errno::ESTALE, "quarantined source tree changed during cleanup"
        end

        restore_quarantined_replacement(
          parent,
          quarantine_basename,
          source_basename,
          allow_nonatomic: allow_nonatomic
        )
        return false
      end

      with_pinned_relative_directory(
        parent,
        Pathname(quarantine_basename),
        create: false
      ) do |quarantine|
        snapshot_matches = snapshot_pinned_regular_tree(quarantine) == source_root.entries
        unless snapshot_matches || (resume && quarantined_tree_resume_safe?(quarantine, source_root.entries))
          if resume && !source_tree_shares_snapshot_identity?(quarantine, source_root.entries)
            return :not_owned
          end

          # The inode still proves this tree is ours. Publish child names
          # before the root, or a content mismatch leaves them hidden.
          restored_children = restore_quarantined_child_names!(
            parent,
            quarantine_basename,
            source_root.entries,
            allow_nonatomic: allow_nonatomic
          )
          # Leave the root quarantined when a child name cannot be put back.
          # A truthy failure would look like a completed delete to other callers.
          return false unless restored_children == true

          restore_quarantined_replacement(
            parent,
            quarantine_basename,
            source_basename,
            allow_nonatomic: allow_nonatomic
          )
          return false
        end

        remove_pinned_tree_contents!(
          quarantine,
          source_root.entries,
          allow_nonatomic: allow_nonatomic,
          resume: resume && !snapshot_matches
        )
      end

      validate_current_directory_identity!(source_root.parent_path, parent)
      unless pinned_child_identity(parent, quarantine_basename, directory: true) == expected_identity
        restore_quarantined_replacement(
          parent,
          quarantine_basename,
          source_basename,
          allow_nonatomic: allow_nonatomic
        )
        return false
      end
      native_unlinkat(parent.fileno, quarantine_basename, AT_REMOVEDIR)
      sync_io(parent)
      true
    end

    def restore_quarantined_child_names!(parent, quarantine_basename, expected_entries, allow_nonatomic:)
      with_pinned_relative_directory(parent, Pathname(quarantine_basename), create: false) do |quarantine, _created|
        restore_inode_matched_children!(
          quarantine,
          expected_entries,
          allow_nonatomic: allow_nonatomic
        )
      end
    rescue Errno::ENOENT, Errno::EEXIST => error
      RemoteResult::Failed.new(error)
    end

    def restore_inode_matched_children!(directory, expected_entries, allow_nonatomic:, prefix: nil)
      children = pinned_directory_children(directory)
      expected_children = source_tree_child_names(expected_entries, prefix)
      quarantined_names, plain_names = children.partition do |name|
        SOURCE_TREE_CHILD_QUARANTINE_PATTERN.match?(name)
      end
      matches = match_child_quarantine_names(
        directory,
        quarantined_names,
        expected_children,
        expected_entries,
        prefix,
        plain_names
      )
      return child_restore_conflict unless matches

      plain_names.each do |name|
        result = restore_present_child_directory!(
          directory,
          name,
          expected_children,
          expected_entries,
          prefix,
          allow_nonatomic: allow_nonatomic
        )
        return result unless result == true
      end

      matches.each do |quarantine_name, original_name|
        result = restore_matched_child_quarantine!(
          directory,
          quarantine_name,
          original_name,
          expected_entries,
          prefix,
          allow_nonatomic: allow_nonatomic
        )
        return result unless result == true
      end

      if pinned_directory_children(directory).any? { |name| SOURCE_TREE_CHILD_QUARANTINE_PATTERN.match?(name) }
        return child_restore_conflict
      end

      sync_io(directory)
      true
    end

    def restore_present_child_directory!(
      directory,
      name,
      expected_children,
      expected_entries,
      prefix,
      allow_nonatomic:
    )
      return true unless expected_children.include?(name)

      relative = source_tree_relative(prefix, name)
      expected = expected_entries.fetch(relative.to_s)
      return true unless expected[2] == :directory && child_matches_snapshot?(directory, name, expected)

      with_pinned_relative_directory(directory, Pathname(name), create: false) do |child, _created|
        restore_inode_matched_children!(
          child,
          expected_entries,
          allow_nonatomic: allow_nonatomic,
          prefix: relative
        )
      end
    end

    def restore_matched_child_quarantine!(
      directory,
      quarantine_name,
      original_name,
      expected_entries,
      prefix,
      allow_nonatomic:
    )
      relative = source_tree_relative(prefix, original_name)
      expected = expected_entries.fetch(relative.to_s)
      if expected[2] == :directory
        restored = with_pinned_relative_directory(directory, Pathname(quarantine_name), create: false) do |child, _created|
          restore_inode_matched_children!(
            child,
            expected_entries,
            allow_nonatomic: allow_nonatomic,
            prefix: relative
          )
        end
        return restored unless restored == true
      end

      renamed = rename_entry_noreplace(
        directory,
        quarantine_name,
        original_name,
        allow_nonatomic: allow_nonatomic,
        directory: expected[2] == :directory
      )
      return child_restore_conflict unless renamed && child_matches_snapshot?(directory, original_name, expected)

      true
    end

    def match_child_quarantine_names(
      directory,
      quarantined_names,
      expected_children,
      expected_entries,
      prefix,
      plain_names
    )
      used = {}
      quarantined_names.map do |quarantine_name|
        identity, type = pinned_child_type_and_identity(directory, quarantine_name)
        match = expected_children.find do |name|
          next if used[name] || plain_names.include?(name)

          expected = expected_entries.fetch(source_tree_relative(prefix, name).to_s)
          type && identity == expected.first(2) && type == expected[2]
        end
        return nil unless match

        used[match] = true
        [ quarantine_name, match ]
      end
    end

    def child_matches_snapshot?(parent, basename, expected)
      identity, type = pinned_child_type_and_identity(parent, basename)
      type == expected[2] && identity == expected.first(2)
    end

    def child_restore_conflict
      RemoteResult::Failed.new(Errno::EEXIST.new("source child quarantine could not be restored"))
    end

    def source_tree_quarantine_basename(device, inode)
      ".shelfarr-remove-#{device.to_s(16)}-#{inode.to_s(16)}"
    end

    def owned_source_tree_quarantine(parent, expected_identity)
      basename = source_tree_quarantine_basename(expected_identity[0], expected_identity[1])
      identity = begin
        pinned_child_identity(parent, basename, directory: true)
      rescue Errno::ENOENT, Errno::ELOOP, UnsafePathError
        :missing
      end
      return basename if identity == expected_identity

      nil
    end

    # Inodes can be reused after a directory is fully removed. A quarantine is
    # still ours only when a remaining entry has both its snapshotted name (or
    # an in-progress child quarantine) and that entry's inode.
    def source_tree_shares_snapshot_identity?(directory, expected_entries, prefix = nil)
      expected_children = source_tree_child_names(expected_entries, prefix)
      pinned_directory_children(directory).any? do |name|
        snapshot_entry_still_present?(directory, name, expected_children, expected_entries, prefix)
      end
    end

    def snapshot_entry_still_present?(directory, name, expected_children, expected_entries, prefix)
      quarantine_name = SOURCE_TREE_CHILD_QUARANTINE_PATTERN.match?(name)
      return false unless expected_children.include?(name) || quarantine_name

      descriptor = native_openat(
        directory.fileno,
        name,
        File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
        0
      )
      child = IO.new(descriptor, "rb", autoclose: true)
      begin
        identity = file_identity(child.stat)
        candidates = if quarantine_name
          expected_children
        else
          [ name ]
        end
        candidates.any? do |child_name|
          expected = expected_entries.fetch(source_tree_relative(prefix, child_name).to_s)
          expected.first(2) == identity
        end
      ensure
        child.close unless child.closed?
      end
    end

    def quarantined_tree_resume_safe?(directory, expected_entries, prefix = nil)
      steps = classify_source_tree_resume(directory, expected_entries, prefix)
      return false unless steps

      steps.all? do |expected_name, current_name|
        source_tree_resume_entry_matches?(
          directory,
          current_name || expected_name,
          expected_entries,
          prefix,
          expected_name
        )
      end
    end

    def classify_source_tree_resume(directory, expected_entries, prefix = nil)
      children = pinned_directory_children(directory)
      expected_children = source_tree_child_names(expected_entries, prefix)
      quarantined_names, plain_names = children.partition do |name|
        SOURCE_TREE_CHILD_QUARANTINE_PATTERN.match?(name)
      end
      return nil if (plain_names - expected_children).any?

      used = {}
      claimed = []
      quarantined_names.each do |quarantine_name|
        identity, type = pinned_child_type_and_identity(directory, quarantine_name)
        match = expected_children.find do |name|
          next if plain_names.include?(name) || used[name]

          expected = expected_entries.fetch(source_tree_relative(prefix, name).to_s)
          type && expected.first(2) == identity && expected[2] == type
        end
        return nil unless match

        used[match] = true
        claimed << [ match, quarantine_name ]
      end

      present = expected_children.filter_map do |name|
        [ name, nil ] if plain_names.include?(name)
      end
      present + claimed
    end

    def source_tree_resume_entry_matches?(directory, current_name, expected_entries, prefix, expected_name)
      relative = source_tree_relative(prefix, expected_name)
      expected = expected_entries.fetch(relative.to_s)
      descriptor = native_openat(
        directory.fileno,
        current_name,
        File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
        0
      )
      child = IO.new(descriptor, "rb", autoclose: true)
      begin
        stat = child.stat
        if expected[2] == :directory
          return false unless stat.directory? && file_identity(stat) == expected.first(2)

          quarantined_tree_resume_safe?(child, expected_entries, relative)
        else
          current = file_manifest_entry(stat)
          return false unless stat.file? && current.first(5) == expected.first(5)

          digest = file_manifest_digest(expected)
          digest.nil? || pinned_content_matches?(child, digest, expected.fetch(3))
        end
      ensure
        child.close unless child.closed?
      end
    end

    def pinned_child_type_and_identity(parent, basename)
      descriptor = native_openat(
        parent.fileno,
        basename,
        File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
        0
      )
      child = IO.new(descriptor, "rb", autoclose: true)
      begin
        stat = child.stat
        type = if stat.directory?
          :directory
        elsif stat.file?
          :file
        end
        [ file_identity(stat), type ]
      ensure
        child.close unless child.closed?
      end
    end

    def source_tree_child_names(expected_entries, prefix)
      base = prefix || Pathname(".")
      expected_entries.keys.filter_map do |relative|
        path = Pathname(relative)
        next unless path.dirname == base

        path.basename.to_s
      end.sort
    end

    def source_tree_relative(prefix, name)
      prefix ? prefix.join(name) : Pathname(name)
    end

    def pinned_directory_children(directory, max_entries: nil)
      FilesystemSyscalls.with_directory_listing(directory) do |listing|
        children = []
        listing.each_child do |entry|
          if max_entries && children.length >= max_entries
            raise UnsafePathError, "source tree contains too many entries"
          end

          children << utf8_directory_entry(entry)
        end
        children.sort
      end
    end

    def utf8_directory_entry(entry)
      # Dir.for_fd has no path or encoding argument, so Ruby returns raw
      # filename bytes as ASCII-8BIT.
      FilenameBytes.utf8(entry)
    rescue EncodingError
      raise UnsafePathError, "source tree contains a filename that is not valid UTF-8"
    end

    def directory_manifest_entry(stat)
      [ stat.dev, stat.ino, :directory, stat.size, stat.mtime.to_r, stat.ctime.to_r ]
    end

    def file_manifest_entry(stat)
      [ stat.dev, stat.ino, :file, stat.size, stat.mtime.to_r, stat.ctime.to_r, stat.mode & 0o7777 ]
    end

    # Stat fields are only a fast filter. ext4, NFS, and SMB stamp mtime/ctime
    # from a coarse clock, so a same-size rewrite in that tick needs a digest.
    def capture_pinned_file_content(io, heartbeat: nil)
      TIMESTAMP_SETTLE_ATTEMPTS.times do
        manifest = file_manifest_entry(io.stat)
        size, digest = io_content_identity(io, heartbeat: heartbeat)
        next unless size == manifest.fetch(3)
        next unless file_manifest_entry(io.stat) == manifest

        return [ manifest.freeze, digest.freeze ]
      end
      raise Errno::ESTALE, "source file changed while it was being snapshotted"
    end

    def pinned_regular_file_manifest(io, heartbeat: nil)
      stat_entry, digest = capture_pinned_file_content(io, heartbeat: heartbeat)
      (stat_entry + [ digest ]).freeze
    end

    def file_manifest_digest(manifest)
      return nil unless manifest.is_a?(Array) && manifest[2] == :file

      digest = manifest[7]
      digest if digest.is_a?(String)
    end

    def pinned_content_matches?(io, expected_digest, expected_size, heartbeat: nil)
      size, digest = io_content_identity(io, heartbeat: heartbeat)
      size == expected_size && digest == expected_digest
    end

    def verify_pinned_content_digest!(io, expected_manifest, expected_digest, message, heartbeat: nil)
      digest = expected_digest || file_manifest_digest(expected_manifest)
      return true unless digest
      return true if pinned_content_matches?(io, digest, expected_manifest.fetch(3), heartbeat: heartbeat)

      raise Errno::ESTALE, message
    end

    # CIFS/SMB can keep the inode and size of a freshly written file while the
    # server commits mtime/ctime about a second later. A timestamp-only change
    # is accepted only when the snapshot carries a digest of the validated
    # bytes and a re-read of the pinned descriptor, bracketed by identical
    # stats, still produces it. Same-size in-place writes are still rejected.
    def settled_file_manifest(file, expected_manifest, content_digest)
      current = file_manifest_entry(file.stat)
      return expected_manifest if current == expected_manifest
      return nil unless content_digest

      TIMESTAMP_SETTLE_ATTEMPTS.times do
        return nil unless timestamp_only_manifest_change?(current, expected_manifest)
        return nil unless io_content_identity(file) == [ expected_manifest.fetch(3), content_digest ]

        settled = file_manifest_entry(file.stat)
        return settled.freeze if settled == current

        current = settled
      end
      nil
    end

    def timestamp_only_manifest_change?(current, expected)
      current.values_at(0, 1, 2, 3, 6) == expected.values_at(0, 1, 2, 3, 6)
    end

    def stable_hardlink_manifest_entry(stat)
      [ stat.dev, stat.ino, :file, stat.size, stat.mtime.to_r, stat.mode & 0o7777 ]
    end

    def stable_hardlink_snapshot_entry(manifest)
      [ *manifest.first(5), manifest.fetch(6) ]
    end

    # CIFS/SMB (even with serverino) and DrvFS can keep inode and size stable
    # while mtime/ctime still settle after a write. Unknown or unreadable
    # mounts keep the strict timestamp check so local filesystems are not
    # weakened when mount metadata is missing.
    def unstable_file_timestamps?(*filesystem_entries)
      return false unless RUBY_PLATFORM.include?("linux")

      mounts, mount_parents = filesystem_mounts
      filesystem_entries.any? do |entry|
        mount = filesystem_mount_for(entry, mounts, mount_parents)
        next false unless mount
        next true if drvfs_mount_record?(mount)

        mount.fetch(4).in?([ "cifs", "smb3" ])
      end
    rescue ArgumentError, Encoding::CompatibilityError, IOError, SystemCallError => error
      RemoteResult::Failed.new(error)
    end

    def empty_copy_quarantine?(parent, entry)
      quarantine = open_pinned_directory_child(parent, entry)
      pinned_directory_children(quarantine).empty?
    rescue Errno::ENOENT, Errno::EACCES, Errno::ENOTDIR, Errno::ELOOP, UnsafePathError => error
      RemoteResult::Failed.new(error)
    ensure
      quarantine&.close unless quarantine&.closed?
    end

    def hardlink_identity_unreliable?(*filesystem_entries, reject_cifs: false)
      return false unless RUBY_PLATFORM.include?("linux")

      mounts, mount_parents = filesystem_mounts

      filesystem_entries.any? do |entry|
        mount = filesystem_mount_for(entry, mounts, mount_parents)
        next true unless mount
        next true if drvfs_mount_record?(mount)
        next false unless mount.fetch(4).in?([ "cifs", "smb3" ])
        next true if reject_cifs

        options = "#{mount.fetch(5)},#{mount.fetch(6)}".split(",")
        !options.include?("serverino")
      end
    rescue ArgumentError, Encoding::CompatibilityError, IOError, SystemCallError => error
      RemoteResult::Failed.new(error)
    end

    def filesystem_mounts
      mounts = File.binread("/proc/self/mountinfo").lines(chomp: true).filter_map do |line|
        mount_fields, separator, filesystem_fields = line.partition(" - ")
        next if separator.empty?

        fields = mount_fields.split
        filesystem = filesystem_fields.split
        next if fields.size < 6 || filesystem.size < 3

        mount_id = Integer(fields.fetch(0), exception: false)
        parent_id = Integer(fields.fetch(1), exception: false)
        next unless mount_id && parent_id

        mountpoint = fields.fetch(4).gsub(/\\([0-7]{3})/) do
          [ Regexp.last_match(1).to_i(8) ].pack("C")
        end
        [ mount_id, parent_id, fields.fetch(2), mountpoint, filesystem.fetch(0), fields.fetch(5), filesystem.fetch(2) ]
      end
      mount_parents = mounts.to_h { |mount_id, parent_id, *| [ mount_id, parent_id ] }
      [ mounts, mount_parents ]
    end

    def filesystem_mount_for(entry, mounts, mount_parents)
      expanded, stat, descriptor_mount_id = if entry.respond_to?(:fileno) && entry.respond_to?(:stat)
        descriptor_path = File.readlink("/proc/self/fd/#{entry.fileno}").delete_suffix(" (deleted)")
        fdinfo_mount_id = begin
          fdinfo_content = File.binread("/proc/self/fdinfo/#{entry.fileno}")
          fdinfo_content[/^mnt_id:\s*(\d+)$/, 1]&.then { |id| Integer(id, exception: false) }
        rescue IOError, SystemCallError => error
          RemoteResult::Failed.new(error)
        end
        [ Pathname(descriptor_path).expand_path.to_s.b, entry.stat, fdinfo_mount_id ]
      else
        path = Pathname(entry).expand_path.realpath
        [ path.to_s.b, File.stat(path), nil ]
      end

      candidates = if descriptor_mount_id
        mounts.select do |mount_id, _parent_id, _mount_device, mountpoint, *|
          mount_id == descriptor_mount_id &&
            (expanded == mountpoint || expanded.start_with?("#{mountpoint.delete_suffix("/")}/"))
        end
      else
        device = "#{stat.dev_major}:#{stat.dev_minor}"
        mounts.select do |_mount_id, _parent_id, mount_device, mountpoint, *|
          mount_device == device &&
            (expanded == mountpoint || expanded.start_with?("#{mountpoint.delete_suffix("/")}/"))
        end
      end

      candidates.max_by do |mount_id, _parent_id, _mount_device, mountpoint, *|
        depth = 0
        seen = Set.new
        current = mount_id
        while (parent = mount_parents[current]) && seen.add?(current)
          depth += 1
          current = parent
        end
        [ mountpoint.bytesize, depth ]
      end
    end

    def drvfs_mount_record?(mount)
      return false unless mount.fetch(4) == "9p"

      "#{mount.fetch(5)},#{mount.fetch(6)}".split(",").any? do |option|
        option.match?(/\Aaname=drvfs(?:;|\z)/)
      end
    end

    # O_NOFOLLOW reports a symlink as ELOOP. That entry replaced the source
    # directory; do not open its target.
    def source_tree_directory_identity(parent, basename)
      pinned_child_identity(parent, basename, directory: true)
    rescue Errno::ENOENT
      :missing
    rescue Errno::ELOOP, Errno::ENOTDIR, UnsafePathError
      :replaced
    end

    def pinned_child_identity(parent, basename, directory: false)
      descriptor = native_openat(
        parent.fileno,
        basename,
        File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
        0
      )
      child = IO.new(descriptor, "rb", autoclose: true)
      begin
        stat = child.stat
        expected_type = directory ? stat.directory? : stat.file?
        raise UnsafePathError, "quarantined source changed type" unless expected_type

        file_identity(stat)
      ensure
        child.close unless child.closed?
      end
    end

    def restore_quarantined_replacement(
      parent,
      quarantine_basename,
      original_basename,
      allow_nonatomic: false
    )
      restored = rename_entry_noreplace(
        parent,
        quarantine_basename,
        original_basename,
        allow_nonatomic: allow_nonatomic,
        directory: true
      )
      return if restored

      raise UnsafePathError,
        "a replacement download directory was retained in quarantine for manual review"
    rescue Errno::EEXIST
      raise UnsafePathError,
        "a replacement download directory was retained in quarantine for manual review"
    end

    def with_pinned_destination_parent(destination, root:, root_snapshot: nil)
      destination = Pathname(destination).expand_path
      expanded_root, canonical_root, relative = destination_root_and_relative(destination, root)
      parent_relative = relative.dirname

      with_pinned_absolute_directory(canonical_root) do |root_directory|
        if root_snapshot
          expected_root = Pathname(root_snapshot.path).expand_path
          unless expected_root == expanded_root &&
              file_identity(root_directory.stat) == [ root_snapshot.device, root_snapshot.inode ]
            raise Errno::ESTALE, "reference target root changed before file access"
          end
        end
        validate_current_directory_identity!(expanded_root, root_directory)
        with_pinned_relative_directory(root_directory, parent_relative, create: false) do |parent|
          yield parent, destination.basename.to_s, destination.parent
        end
      end
    end

    def with_pinned_directory(
      path,
      root:,
      create:,
      mode:,
      chmod_existing: create,
      chmod_created: true,
      preserve_created_special_bits: false
    )
      path = Pathname(path).expand_path
      expanded_root, canonical_root, relative = destination_root_and_relative(path, root)

      with_pinned_absolute_directory(canonical_root) do |root_directory|
        validate_current_directory_identity!(expanded_root, root_directory)
        with_pinned_relative_directory(
          root_directory,
          relative,
          create: create,
          mode: mode,
          chmod_existing: chmod_existing,
          chmod_created: chmod_created,
          preserve_created_special_bits: preserve_created_special_bits,
          root_path: expanded_root
        ) do |directory, created|
          validate_current_directory_identity!(path, directory)
          yield directory, created
        end
      end
    end

    def destination_root_and_relative(destination, root)
      expanded_root = Pathname(root.presence || destination.parent).expand_path
      canonical_root = expanded_root.realpath
      relative = destination.relative_path_from(expanded_root)
      if relative.to_s == ".." || relative.to_s.start_with?("..#{File::SEPARATOR}")
        raise UnsafePathError, "destination is outside the configured library root"
      end

      [ expanded_root, canonical_root, relative ]
    rescue ArgumentError, Errno::ENOENT, Errno::EACCES, Errno::ELOOP => error
      raise UnsafePathError, "destination root is not safely accessible: #{error.message}"
    end

    def with_pinned_absolute_directory(path)
      path = Pathname(path).expand_path
      handles = []
      root = File.open(File::SEPARATOR, File::RDONLY | File::NOFOLLOW | File::NONBLOCK)
      handles << root
      current = root
      path.each_filename do |part|
        next if part == File::SEPARATOR || part == "."
        raise UnsafePathError, "parent traversal is not allowed" if part == ".."

        current = open_pinned_directory_child(current, part)
        handles << current
      end
      yield current
    ensure
      handles&.reverse_each { |handle| handle.close unless handle.closed? }
    end

    def with_pinned_relative_directory(
      root,
      relative,
      create:,
      mode: DIRECTORY_MODE,
      chmod_existing: create,
      chmod_created: true,
      preserve_created_special_bits: false,
      root_path: nil
    )
      handles = []
      current = root
      current_path = Pathname(root_path) if root_path
      last_created = false
      relative.each_filename do |part|
        next if part == "."
        raise UnsafePathError, "parent traversal is not allowed" if part == ".."

        current_path = current_path.join(part) if current_path
        created = false
        begin
          begin
            child = open_pinned_directory_child(current, part)
          rescue Errno::ENOENT
            raise unless create

            begin
              native_mkdirat(current.fileno, part, mode)
              created = true
            rescue Errno::EEXIST => error
              RemoteResult::Failed.new(error)
            end
            child = open_pinned_directory_child(current, part)
            sync_io(current)
          end
          handles << child
          current = child
          if (created && chmod_created) || (!created && chmod_existing)
            if created && preserve_created_special_bits
              apply_created_shared_directory_mode!(
                child,
                mode,
                path: current_path,
                root: root_path
              )
            else
              apply_directory_mode!(
                child,
                mode,
                path: current_path,
                root: root_path
              )
            end
          end
        rescue Errno::EACCES, Errno::EPERM, Errno::EROFS => error
          raise unless current_path && root_path

          raise DirectoryNotWritableError.new(
            "library directory is not writable",
            path: current_path,
            root: root_path
          ), cause: error
        end
        last_created = created
      end
      yield current, last_created
    ensure
      handles&.reverse_each { |handle| handle.close unless handle.closed? }
    end

    def open_pinned_directory_child(parent, basename)
      descriptor = native_openat(
        parent.fileno,
        basename,
        File::RDONLY | File::NOFOLLOW | File::NONBLOCK,
        0
      )
      directory = IO.new(descriptor, "rb", autoclose: true)
      unless directory.stat.directory?
        directory.close
        raise UnsafePathError, "destination contains a symbolic link or non-directory component"
      end
      directory
    end

    def with_pinned_regular_child(parent, basename, writable: false)
      access_mode = writable ? File::RDWR : File::RDONLY
      descriptor = native_openat(
        parent.fileno,
        basename,
        access_mode | File::NOFOLLOW | File::NONBLOCK,
        0
      )
      file = File.for_fd(descriptor, writable ? "r+b" : "rb", autoclose: true)
      begin
        raise UnsafePathError, "path is not a regular file" unless file.stat.file?

        yield file
      ensure
        file.close unless file.closed?
      end
    end

    def with_created_regular_child(parent, basename, mode, created: nil)
      descriptor = native_openat(
        parent.fileno,
        basename,
        File::RDWR | File::CREAT | File::EXCL | File::NOFOLLOW,
        mode
      )
      created&.call
      file = File.for_fd(descriptor, "r+b", autoclose: true)
      begin
        raise UnsafePathError, "created path is not a regular file" unless file.stat.file?

        yield file
      ensure
        file.close unless file.closed?
      end
    end

    def validate_current_directory_identity!(path, pinned_directory)
      current = File.lstat(Pathname(path).realpath)
      unless current.directory? && same_stat_identity?(current, pinned_directory.stat)
        raise Errno::ESTALE, "destination directory changed during publication"
      end
      true
    rescue Errno::ENOENT, Errno::EACCES, Errno::ELOOP
      raise Errno::ESTALE, "destination directory changed during publication"
    end

    def removal_precondition_met?(before_remove)
      before_remove.nil? || RemoteResult.succeeded?(before_remove.call)
    end

    def remove_pinned_child_if_identity(
      parent,
      basename,
      expected_identity,
      expected_manifest: nil,
      expected_digest: nil,
      before_remove: nil,
      quarantine_kind: :copy,
      expected_owner_uid: nil
    )
      mount = drvfs_mount?(parent)
      return :retained if RemoteResult.failed?(mount) || mount
      return :mismatch unless expected_identity

      begin
        with_pinned_regular_child(parent, basename) do |child|
          return :mismatch unless file_identity(child.stat) == expected_identity
          return :mismatch if expected_manifest && file_manifest_entry(child.stat) != expected_manifest.first(7)
        end
      rescue Errno::ENOENT
        return :missing
      rescue Errno::ELOOP, Errno::ENOTDIR, UnsafePathError
        return :retained
      end

      quarantine, quarantine_basename, quarantine_identity = create_cleanup_quarantine(
        parent,
        expected_identity,
        kind: quarantine_kind,
        expected_owner_uid: expected_owner_uid
      )
      moved = false
      begin
        native_renameat(
          parent.fileno,
          basename,
          quarantine.fileno,
          COPY_QUARANTINE_ENTRY
        )
        moved = true
        sync_io(quarantine)
        sync_io(parent)

        quarantined_identity = nil
        result = begin
          removal_result = with_pinned_regular_child(quarantine, COPY_QUARANTINE_ENTRY) do |child|
            stat = child.stat
            quarantined_identity = file_identity(stat)
            manifest_matches = !expected_manifest ||
              stable_hardlink_manifest_entry(stat) == stable_hardlink_snapshot_entry(expected_manifest)
            if quarantined_identity == expected_identity && manifest_matches
              digest = expected_digest || file_manifest_digest(expected_manifest)
              expected_size = expected_manifest ? expected_manifest.fetch(3) : stat.size
              if digest && !pinned_content_matches?(child, digest, expected_size)
                restore_quarantined_child!(quarantine, parent, basename)
                :mismatch
              elsif !removal_precondition_met?(before_remove)
                restore_quarantined_child!(quarantine, parent, basename)
                :mismatch
              else
                native_unlinkat(quarantine.fileno, COPY_QUARANTINE_ENTRY)
                :removed
              end
            end
          end
          removal_result || :retained
        rescue Errno::ELOOP, Errno::ENOTDIR, UnsafePathError
          :retained
        end
        if quarantined_identity && result == :retained
          restore_quarantined_child!(quarantine, parent, basename)
          result = :mismatch
        end
        sync_io(quarantine)
        remove_empty_cleanup_quarantine!(
          parent,
          quarantine_basename,
          quarantine,
          quarantine_identity
        )
        result
      rescue Errno::ENOENT
        moved ? :retained : :missing
      rescue
        restore_cleanup_entry_after_error!(quarantine, parent, basename, expected_identity) if moved
        remove_empty_cleanup_quarantine!(
          parent,
          quarantine_basename,
          quarantine,
          quarantine_identity
        ) if moved
        raise
      ensure
        unless moved
          remove_empty_cleanup_quarantine!(
            parent,
            quarantine_basename,
            quarantine,
            quarantine_identity
          )
        end
        quarantine.close unless quarantine.closed?
      end
    rescue Errno::ENOENT
      :missing
    end

    def remove_pinned_regular_child(parent, basename)
      identity = nil
      with_pinned_regular_child(parent, basename) do |child|
        identity = file_identity(child.stat)
      end
      remove_pinned_child_if_identity(parent, basename, identity)
    rescue Errno::ENOENT
      :missing
    rescue Errno::ELOOP, Errno::ENOTDIR, UnsafePathError
      :retained
    end

    def create_cleanup_quarantine(parent, expected_identity, kind: :copy, expected_owner_uid: nil)
      prefix = kind == :source ? ".shelfarr-source-quarantine" : ".shelfarr-copy-quarantine"
      loop do
        basename = "#{prefix}-#{expected_identity.first.to_s(16)}-" \
          "#{expected_identity.last.to_s(16)}-#{SecureRandom.hex(16)}"
        begin
          native_mkdirat(parent.fileno, basename, 0o700)
        rescue Errno::EEXIST
          next
        end

        quarantine = open_pinned_directory_child(parent, basename)
        begin
          stat = quarantine.stat
          unless cleanup_quarantine_owned_by_creator?(
            quarantine,
            parent,
            expected_owner_uid: expected_owner_uid,
            require_empty: expected_owner_uid.nil?
          )
            raise UnsafePathError, "cleanup quarantine is owned by another user"
          end

          apply_directory_mode!(
            quarantine,
            0o700,
            accepted_modes: LIBRARY_DIRECTORY_MODES
          )
          sync_io(quarantine)
          sync_io(parent)
          return [ quarantine, basename, file_identity(stat) ]
        rescue
          remove_empty_cleanup_quarantine!(
            parent,
            basename,
            quarantine,
            file_identity(quarantine.stat)
          ) rescue RemoteResult::Failed.new($!)
          quarantine.close unless quarantine.closed?
          raise
        end
      end
    end

    # mkdirat does not return a file descriptor, so a writer who can replace
    # the new name can hand us their directory before we open it. Process.euid
    # catches that when the filesystem records the creator. Share folders and
    # download-client trees often record the parent owner (or one mapped uid)
    # on every new directory instead. A second directory created the same way
    # has that same uid; a directory with any other uid is still foreign.
    # Symlinks and non-directories are rejected before this check.
    def cleanup_quarantine_owned_by_creator?(quarantine, parent, expected_owner_uid: nil, require_empty: false)
      stat = quarantine.stat
      return stat.uid == expected_owner_uid if expected_owner_uid
      return true if private_entry_owned_by_process?(stat, parent)
      return false if stat.uid == Process.euid || Process.euid.zero? || trust_nfs_uid_squash?
      return false if require_empty && pinned_directory_children(quarantine).any?

      created_directory_owner_uid(parent, stat.dev) == stat.uid
    end

    def created_directory_owner_uid(parent, device)
      basename = ".shelfarr-owner-probe-#{SecureRandom.hex(16)}.tmp"
      created = false
      probe = nil
      native_mkdirat(parent.fileno, basename, 0o700)
      created = true
      probe = open_pinned_directory_child(parent, basename)
      stat = probe.stat
      uid = stat.uid if stat.dev == device && pinned_directory_children(probe).empty?
      removed = remove_empty_cleanup_quarantine!(parent, basename, probe, file_identity(stat))
      removed == true ? uid : nil
    rescue SystemCallError, UnsafePathError => error
      if created
        native_unlinkat(parent.fileno, basename, AT_REMOVEDIR) rescue RemoteResult::Failed.new($!)
        native_unlinkat(parent.fileno, basename) rescue RemoteResult::Failed.new($!)
      end
      RemoteResult::Failed.new(error)
    ensure
      probe&.close unless probe&.closed?
    end

    def restore_quarantined_child!(quarantine, parent, basename)
      restored = native_rename_noreplace_compatibility(
        quarantine.fileno,
        COPY_QUARANTINE_ENTRY,
        parent.fileno,
        basename
      )
      return if restored == true

      raise UnsafePathError, "mismatched cleanup entry was retained in quarantine"
    rescue Errno::EEXIST
      raise UnsafePathError, "mismatched cleanup entry was retained because its original path is occupied"
    end

    def restore_cleanup_entry_after_error!(quarantine, parent, basename, expected_identity)
      with_pinned_regular_child(quarantine, COPY_QUARANTINE_ENTRY) do |entry|
        return unless file_identity(entry.stat) == expected_identity

        restore_quarantined_child!(quarantine, parent, basename)
        sync_io(parent)
      end
    rescue Errno::ENOENT => error
      RemoteResult::Failed.new(error)
    end

    def remove_quarantined_source_snapshot(parent, original_basename, snapshot, before_remove: nil)
      expected_identity = snapshot.manifest.first(2)
      prefix = ".shelfarr-source-quarantine-#{expected_identity.first.to_s(16)}-" \
        "#{expected_identity.last.to_s(16)}-"
      candidates = pinned_directory_children(parent).select { |entry| entry.start_with?(prefix) }

      candidates.each do |basename|
        next unless SOURCE_QUARANTINE_PATTERN.match?(basename)

        quarantine = open_pinned_directory_child(parent, basename)
        begin
          next unless secure_cleanup_quarantine?(quarantine, parent)
          next unless pinned_directory_children(quarantine) == [ COPY_QUARANTINE_ENTRY ]

          matches = false
          digest_mismatch = false
          with_pinned_regular_child(quarantine, COPY_QUARANTINE_ENTRY) do |entry|
            matches = file_identity(entry.stat) == expected_identity &&
              stable_hardlink_manifest_entry(entry.stat) == stable_hardlink_snapshot_entry(snapshot.manifest)
            if matches && snapshot.content_digest &&
                !pinned_content_matches?(entry, snapshot.content_digest, snapshot.manifest.fetch(3))
              matches = false
              digest_mismatch = true
            end
          end
          if digest_mismatch
            restore_quarantined_child!(quarantine, parent, original_basename)
            remove_empty_cleanup_quarantine!(
              parent,
              basename,
              quarantine,
              file_identity(quarantine.stat)
            )
            return :mismatch
          end
          next unless matches

          unless removal_precondition_met?(before_remove)
            restore_quarantined_child!(quarantine, parent, original_basename)
            remove_empty_cleanup_quarantine!(
              parent,
              basename,
              quarantine,
              file_identity(quarantine.stat)
            )
            return :mismatch
          end

          native_unlinkat(quarantine.fileno, COPY_QUARANTINE_ENTRY)
          sync_io(quarantine)
          remove_empty_cleanup_quarantine!(
            parent,
            basename,
            quarantine,
            file_identity(quarantine.stat)
          )
          return :removed
        ensure
          quarantine.close unless quarantine.closed?
        end
      rescue Errno::ENOENT, Errno::ELOOP, UnsafePathError
        next
      end

      :missing
    end

    def quarantined_source_snapshot_present?(parent, snapshot)
      expected_identity = snapshot.manifest.first(2)
      prefix = ".shelfarr-source-quarantine-#{expected_identity.first.to_s(16)}-" \
        "#{expected_identity.last.to_s(16)}-"
      pinned_directory_children(parent).any? do |basename|
        next false unless basename.start_with?(prefix) && SOURCE_QUARANTINE_PATTERN.match?(basename)

        quarantine = open_pinned_directory_child(parent, basename)
        begin
          next false unless private_entry_owned_by_process?(quarantine.stat, parent)
          next false unless pinned_directory_children(quarantine) == [ COPY_QUARANTINE_ENTRY ]

          matches = false
          with_pinned_regular_child(quarantine, COPY_QUARANTINE_ENTRY) do |entry|
            matches = file_identity(entry.stat) == expected_identity &&
              stable_hardlink_manifest_entry(entry.stat) == stable_hardlink_snapshot_entry(snapshot.manifest)
          end
          matches
        ensure
          quarantine.close unless quarantine.closed?
        end
      rescue Errno::ENOENT, Errno::ELOOP, UnsafePathError => error
        RemoteResult::Failed.new(error)
      end
    end

    def remove_empty_cleanup_quarantine!(parent, basename, quarantine, expected_identity)
      return false unless pinned_directory_children(quarantine).empty?
      return false unless pinned_child_identity(parent, basename, directory: true) == expected_identity

      native_unlinkat(parent.fileno, basename, AT_REMOVEDIR)
      sync_io(parent)
      true
    rescue Errno::ENOENT, UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    def native_openat(directory_fd, basename, flags, mode)
      FilesystemSyscalls.openat(directory_fd, basename, flags: flags, mode: mode)
    end

    def native_mkdirat(directory_fd, basename, mode)
      FilesystemSyscalls.mkdirat(directory_fd, basename, mode)
    end

    def native_linkat(source_fd, source_basename, destination_fd, destination_basename)
      FilesystemSyscalls.linkat(source_fd, source_basename, destination_fd, destination_basename)
    end

    def native_hardlink_probe(source_fd, source_basename, destination_fd, destination_basename)
      FilesystemSyscalls.linkat(source_fd, source_basename, destination_fd, destination_basename)
    end

    def native_symlinkat(target, directory_fd, basename)
      FilesystemSyscalls.symlinkat(target, directory_fd, basename)
    end

    def native_readlinkat(directory_fd, basename)
      FilesystemSyscalls.readlinkat(directory_fd, basename)
    end

    def native_unlinkat(directory_fd, basename, flags = 0)
      FilesystemSyscalls.unlinkat(directory_fd, basename, flags)
    end

    def native_fchmod(descriptor, mode)
      FilesystemSyscalls.fchmod(descriptor, mode)
    end

    def native_futimes_now(descriptor)
      FilesystemSyscalls.futimes_now(descriptor)
    end

    def native_renameat(source_fd, source_basename, destination_fd, destination_basename)
      FilesystemSyscalls.renameat(source_fd, source_basename, destination_fd, destination_basename)
    end

    def native_rename_noreplace(source_fd, source_basename, destination_fd, destination_basename)
      FilesystemSyscalls.rename_noreplace(source_fd, source_basename, destination_fd, destination_basename)
    end

    def native_rename_noreplace_compatibility(
      source_fd,
      source_basename,
      destination_fd,
      destination_basename
    )
      native_rename_noreplace(source_fd, source_basename, destination_fd, destination_basename)
    rescue Errno::EINVAL => error
      RemoteResult::Failed.new(error)
    end

    # Atomic no-replace rename with the same operator-authorized NFS fallback
    # used by directory publication. The destination name is checked before a
    # plain renameat so an existing entry is never replaced.
    def rename_entry_noreplace(
      parent,
      source_basename,
      destination_basename,
      allow_nonatomic:,
      directory:,
      log_fallback: false
    )
      renamed = begin
        native_rename_noreplace(
          parent.fileno,
          source_basename,
          parent.fileno,
          destination_basename
        )
      rescue Errno::EINVAL => error
        RemoteResult::Failed.new(error)
      end
      return true if renamed == true
      return false unless allow_nonatomic

      if log_fallback
        Rails.logger.warn(
          "[FileCopyService] Using operator-authorized non-atomic source quarantine for #{destination_basename}"
        )
      end
      begin
        if pinned_child_identity(parent, destination_basename, directory: directory)
          return false
        end
      rescue SystemCallError => error
        raise unless error.is_a?(Errno::ENOENT)
      end

      native_renameat(
        parent.fileno,
        source_basename,
        parent.fileno,
        destination_basename
      )
      true
    end

    def file_identity(stat)
      [ stat.dev, stat.ino ]
    end

    def flush_and_sync(io)
      io.flush
      io.fsync
      true
    rescue Errno::EINVAL, Errno::EOPNOTSUPP => error
      RemoteResult::Failed.new(error)
    end

    def sync_io(io)
      io.fsync
      true
    rescue Errno::EINVAL, Errno::EOPNOTSUPP => error
      RemoteResult::Failed.new(error)
    end

    def same_stat_identity?(left, right)
      left.dev == right.dev && left.ino == right.ino
    end

    def copy_file_range_error?(error)
      error.message.include?("copy_file_range")
    end

    def move_via_copy(src, dest)
      cp(src, dest)
      remove_source_safely(src, dest)
    end

    def remove_source_safely(src, dest)
      if File.directory?(src)
        FileUtils.rm_rf(src)
      else
        FileUtils.rm_f(src)
      end
    rescue => e
      if source_move_verified?(src, dest) == true
        Rails.logger.warn "[FileCopyService] Source removal failed after successful copy (non-fatal): #{e.message}"
      else
        raise
      end
    end

    def source_move_verified?(src, dest)
      dest_path = resolved_destination_path(src, dest)
      return false unless dest_path && File.exist?(dest_path)

      if File.directory?(src)
        File.directory?(dest_path)
      else
        File.file?(dest_path) && File.size(dest_path) == File.size(src)
      end
    rescue Errno::ENOENT, Errno::EACCES => error
      RemoteResult::Failed.new(error)
    end

    def resolved_destination_path(src, dest)
      File.directory?(dest) ? File.join(dest, File.basename(src)) : dest
    end

    def buffered_copy(src, dest)
      dest = File.join(dest, File.basename(src)) if File.directory?(dest)

      File.open(src, "rb") do |source|
        File.open(dest, "wb") do |target|
          buf = +""
          target.write(buf) while source.read(BUFFER_SIZE, buf)
        end
      end

      stat = File.stat(src)
      FileUtils.chmod(stat.mode, dest)
      File.utime(stat.atime, stat.mtime, dest)
    end

    def buffered_copy_io(source, target, heartbeat: nil)
      buffer = +""
      while source.read(BUFFER_SIZE, buffer)
        target.write(buffer)
        heartbeat&.call
      end
    end

    def recursive_buffered_copy(src, dest)
      if File.directory?(src)
        dest_dir = File.directory?(dest) ? File.join(dest, File.basename(src)) : dest
        FileUtils.mkdir_p(dest_dir)
        FileUtils.chmod(File.stat(src).mode, dest_dir)

        (Dir.entries(src) - %w[. ..]).each do |entry|
          recursive_buffered_copy(File.join(src, entry), dest_dir)
        end
      else
        buffered_copy(src, dest)
      end
    end
  end
end
