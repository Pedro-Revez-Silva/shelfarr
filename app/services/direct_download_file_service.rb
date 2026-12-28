# frozen_string_literal: true

require "digest"
require "json"
require "pathname"

# Crash-safe filesystem and Book ownership state for direct acquisitions.
# Network I/O and filesystem publication happen outside database transactions;
# a short, durable Book reservation prevents every acquisition pipeline from
# claiming the same title while publication is in progress.
class DirectDownloadFileService
  LEGACY_STAGING_DIRECTORY = ".shelfarr-staging"
  STAGING_DIRECTORY = ".shelfarr-staging-v2"
  DIRECT_DOWNLOADS_DIRECTORY = "direct-downloads"
  STAGING_BASENAME_PATTERN = /\Adownload-([1-9]\d*)-[0-9a-f]{32}\z/
  ORPHAN_MAX_AGE = 24.hours
  ACTIVE_TIMEOUT = 30.minutes
  HEARTBEAT_INTERVAL = 10.seconds
  MANIFEST_MAX_BYTES = 10.megabytes
  RECOVERY_PUBLICATION_ATTRIBUTES = %w[
    direct_staging_path
    direct_staging_device
    direct_staging_inode
    direct_staging_parent_device
    direct_staging_parent_inode
    direct_destination_path
    direct_book_path
    direct_output_root
    direct_output_root_device
    direct_output_root_inode
    direct_publication_kind
    direct_content_manifest
  ].freeze

  class Error < StandardError; end
  class ConflictError < Error; end

  attr_reader :download, :book, :output_root, :destination_path, :book_path, :kind, :staging_path

  class << self
    def database_fingerprint
      Digest::SHA256.hexdigest(
        ActiveRecord::Base.connection_db_config.database.to_s
      ).first(12)
    end

    def staging_parent(root:)
      secure_staging_parent(root: root, create: true)
    end

    def reconcile!(download)
      download.reload
      return cleanup_completed_state!(download) if completed_publication?(download)

      if publication_complete?(download) == true && reservation_owned?(download)
        service = service_for(download)
        service.send(:apply_configured_import_permissions!)
        service.send(:finalize_database!, allow_failed: true)
        return cleanup_completed_state!(download.reload)
      end

      if detached_failed_reservation?(download) && reservation_owned?(download)
        release_reservation!(download)
        return false
      end

      # A monitor can mark an apparently stalled worker failed while that
      # worker is paused in the kernel or on slow storage. The status change
      # itself renews this lease, so recovery must not remove its staging tree
      # or reservation until a full timeout has elapsed. A complete atomic
      # publication is still safe to finalize above during the grace period.
      return false if recovery_lease_fresh?(download)
      return false unless valid_output_root_identity?(download) == true

      cleanup_staging_and_state!(download, release_reservation: true)
      false
    rescue ActiveRecord::RecordNotFound => error
      RemoteResult::Failed.new(error)
    end

    def reconcile_reservation!(book)
      book.reload
      return false if book.acquired? || !book.acquisition_reserved?
      return false unless book.acquisition_reservation_owner_type == "Download"

      owner = Download.find_by(id: book.acquisition_reservation_owner_id)
      return clear_orphaned_reservation!(book) unless owner
      return false unless owner.failed? && owner.download_type == "direct"

      reconcile!(owner)
      !book.reload.acquisition_reserved?
    rescue ActiveRecord::RecordNotFound => error
      RemoteResult::Failed.new(error)
    end

    def reconcile_orphaned_reservations!
      cleared = 0
      Book.acquisition_reserved
        .where(acquisition_reservation_owner_type: "Download")
        .find_each do |book|
          next if Download.where(id: book.acquisition_reservation_owner_id).exists?

          cleared += 1 if clear_orphaned_reservation!(book)
        end
      cleared
    end

    def cleanup_orphans!(root:, max_age: ORPHAN_MAX_AGE.ago)
      return 0 unless orphan_cleanup_action(root: root, max_age: max_age).in?([ :cleanup, :repair ])

      parent = secure_staging_parent(root: root, create: false)
      parent_identity = FileCopyService.directory_identity(parent.to_s, root: root)
      referenced = Download.where.not(direct_staging_path: nil).pluck(:direct_staging_path).to_set
      removed = 0

      FileCopyService.directory_children(parent.to_s, root: root).each do |child|
        next unless v2_staging_basename?(child.name)
        next unless child.type == :directory && child.mtime <= max_age

        path = parent.join(child.name)
        next if referenced.include?(path.to_s)

        cleanup = remove_v2_staging_child(
          parent,
          child.name,
          root: root,
          expected_identity: [ child.device, child.inode ],
          expected_parent_identity: parent_identity
        )
        if cleanup == :not_drvfs
          cleanup = FileCopyService.remove_directory_child_if_identity(
            parent.to_s,
            child.name,
            root: root,
            device: child.device,
            inode: child.inode
          ) ? :removed : :retained
        end
        removed += 1 if cleanup == :removed
      rescue Errno::ENOENT, Errno::EACCES, FileCopyService::UnsafePathError
        next
      end
      removed
    rescue Error, Errno::ENOENT
      0
    end

    def legacy_staging_diagnostic(root:)
      root = Pathname(root).expand_path
      legacy = root.join(LEGACY_STAGING_DIRECTORY)
      stat = File.lstat(legacy)
      mode = stat.mode & 0o7777
      if stat.directory?
        children = Dir.children(legacy)
        return if children.empty? && mode == 0o700

        # OwnedMediaImportFileService still uses .shelfarr-staging with uploads/
        # and locks/ subdirectories. Network mounts (CIFS/SMB) may force a
        # non-0700 directory mode, so recognize that live layout before treating
        # the mode itself as leftover direct-download staging.
        if children.any?
          owned_media_structure = children.all? do |name|
            name.in?([ "uploads", "locks" ]) && File.lstat(legacy.join(name)).directory?
          end
          return if owned_media_structure
        end

        if mode == 0o700
          return "legacy direct-download staging contains retained entries; new downloads use " \
            "#{STAGING_DIRECTORY}, and the legacy entry requires manual review"
        end
      end

      type = stat.directory? ? "directory" : "non-directory entry"
      "legacy direct-download staging is a retained #{type} with mode #{format('%04o', mode)}; " \
        "new downloads use #{STAGING_DIRECTORY}, and the legacy entry requires manual review"
    rescue Errno::ENOENT => error
      RemoteResult::Failed.new(error)
    rescue SystemCallError
      "legacy direct-download staging could not be safely inspected; new downloads use " \
        "#{STAGING_DIRECTORY}, and the legacy entry requires manual review"
    end

    def output_roots
      configured = [
        SettingsService.get(:ebook_output_path, default: "/ebooks"),
        SettingsService.get(:audiobook_output_path, default: "/audiobooks")
      ].compact_blank
      persisted = Download.where.not(direct_output_root: nil).distinct.pluck(:direct_output_root)
      (configured + persisted).map { |root| Pathname(root).expand_path.to_s }.uniq
    end

    def live_recovery_lease?(download)
      recovery_lease_fresh?(download)
    end

    # Finalizes a completed publication, otherwise removes staging that still
    # belongs to this download. Returns false when those bytes cannot be
    # removed without guessing, so the caller keeps the recovery row.
    def release_stopped_acquisition!(download)
      download.reload
      if publication_complete?(download) == true && reservation_owned?(download)
        service_for(download).send(:finalize_database!, allow_failed: true)
        download.reload
      end

      cleanup_staging_and_state!(download, release_reservation: true)
    rescue StandardError => error
      Rails.logger.warn(
        "[DirectDownloadFileService] Could not release direct download ##{download.id}: #{error.class}"
      )
      RemoteResult::Failed.new(error)
    end

    private

    def staging_parent_path(root:)
      Pathname(root).expand_path.join(
        STAGING_DIRECTORY,
        DIRECT_DOWNLOADS_DIRECTORY,
        database_fingerprint
      )
    end

    def secure_staging_parent(root:, create:)
      root = Pathname(root).expand_path
      directory = staging_parent_path(root: root)
      FileCopyService.secure_private_directory!(directory.to_s, root: root.to_s, create: create)
      directory
    rescue SystemCallError, FileCopyService::UnsafePathError => error
      raise Error, "Direct-download staging is not safely accessible: #{error.message}"
    end

    def orphan_cleanup_action(root:, max_age:)
      parent = staging_parent_path(root: root)
      return :repair unless FileCopyService.private_directory_modes_exact?(parent.to_s, root: root)

      candidates = FileCopyService.directory_children(parent.to_s, root: root).select do |child|
        v2_staging_basename?(child.name) && child.type == :directory && child.mtime <= max_age
      end
      return :idle if candidates.empty?

      referenced = Download.where.not(direct_staging_path: nil).pluck(:direct_staging_path).to_set
      candidates.any? { |child| !referenced.include?(parent.join(child.name).to_s) } ? :cleanup : :idle
    rescue Errno::EACCES, FileCopyService::DirectoryNotWritableError
      :repair
    rescue SystemCallError, FileCopyService::UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    def v2_staging_basename?(basename, download_id: nil)
      match = STAGING_BASENAME_PATTERN.match(basename.to_s)
      match && (!download_id || match[1].to_i == download_id.to_i)
    end

    def remove_v2_staging_child(
      parent,
      child_name,
      root:,
      expected_identity:,
      expected_parent_identity:,
      download_id: nil,
      require_drvfs: true
    )
      expected_parent = staging_parent_path(root: root)
      return :retained unless Pathname(parent).expand_path == expected_parent
      return :retained unless v2_staging_basename?(child_name, download_id: download_id)
      return :retained unless expected_identity&.all?(&:present?)
      return :retained unless expected_parent_identity&.all?(&:present?)

      FileCopyService.remove_owned_private_tree_on_drvfs(
        expected_parent.to_s,
        child_name,
        root: Pathname(root).expand_path.to_s,
        expected_identity: expected_identity,
        expected_parent_identity: expected_parent_identity,
        require_drvfs: require_drvfs
      )
    end

    def service_for(download)
      new(
        download: download,
        book: download.request.book,
        output_root: download.direct_output_root,
        destination_path: download.direct_destination_path,
        book_path: download.direct_book_path,
        kind: download.direct_publication_kind
      )
    end

    def recovery_lease_fresh?(download)
      download.download_type == "direct" && download.direct_staging_path.present? &&
        download.updated_at > ACTIVE_TIMEOUT.ago
    end

    def detached_failed_reservation?(download)
      download.failed? && download.download_type == "direct" &&
        download.attributes.values_at(*RECOVERY_PUBLICATION_ATTRIBUTES).all?(&:blank?)
    end

    def reservation_owned?(download)
      token = download.direct_reservation_token
      return false if token.blank?

      Book.where(
        id: download.request.book_id,
        acquisition_reservation_token: token,
        acquisition_reservation_owner_type: "Download",
        acquisition_reservation_owner_id: download.id
      ).exists?
    end

    def completed_publication?(download)
      download.completed? && download.direct_book_path.present? &&
        download.request.book.file_path == download.direct_book_path
    end

    def publication_complete?(download)
      return false if download.direct_content_manifest.blank?
      return false if download.direct_destination_path.blank? || download.direct_output_root.blank?
      return false unless valid_output_root_identity?(download) == true

      expected = JSON.parse(download.direct_content_manifest)
      actual = if download.direct_publication_kind == "directory"
        FileCopyService.directory_content_manifest(
          download.direct_destination_path,
          root: download.direct_output_root
        )
      else
        FileCopyService.file_content_manifest(
          download.direct_destination_path,
          root: download.direct_output_root
        )
      end
      actual == expected
    rescue JSON::ParserError, SystemCallError, FileCopyService::UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    def release_reservation!(download)
      token = download.direct_reservation_token
      return if token.blank?

      Book.where(
        id: download.request.book_id,
        acquisition_reservation_token: token,
        acquisition_reservation_owner_type: "Download",
        acquisition_reservation_owner_id: download.id
      ).update_all(
        acquisition_reservation_token: nil,
        acquisition_reservation_owner_type: nil,
        acquisition_reservation_owner_id: nil,
        updated_at: Time.current
      )
      Download.where(id: download.id, direct_reservation_token: token).update_all(
        direct_reservation_token: nil,
        updated_at: Time.current
      )
    end

    def clear_orphaned_reservation!(book)
      token = book.acquisition_reservation_token
      owner_id = book.acquisition_reservation_owner_id
      return false if token.blank? || owner_id.blank? || book.acquired?

      Book.where(
        id: book.id,
        acquisition_reservation_token: token,
        acquisition_reservation_owner_type: "Download",
        acquisition_reservation_owner_id: owner_id
      ).where("file_path IS NULL OR TRIM(file_path) = ''").update_all(
        acquisition_reservation_token: nil,
        acquisition_reservation_owner_type: nil,
        acquisition_reservation_owner_id: nil,
        updated_at: Time.current
      ) == 1
    end

    def cleanup_completed_state!(download)
      cleanup_staging_and_state!(download)
      true
    end

    def cleanup_staging_and_state!(download, release_reservation: false)
      return false unless remove_staging!(download) == true

      release_reservation!(download) if release_reservation
      Download.where(id: download.id).update_all(recovery_state_attributes)
      true
    end

    def remove_staging!(download)
      path = download.direct_staging_path
      return true if path.blank?
      return false if download.direct_output_root.blank?
      return false unless valid_output_root_identity?(download) == true

      if legacy_staging_path?(download)
        Rails.logger.warn(
          "[DirectDownloadFileService] Retained legacy staging for download ##{download.id}; " \
            "its recovery state remains attached for manual review"
        )
        return false
      end

      parent = staging_parent(root: download.direct_output_root)
      expanded = Pathname(path).expand_path
      return false unless expanded.parent == parent

      expected_identity = [ download.direct_staging_device, download.direct_staging_inode ]
      expected_parent_identity = [
        download.direct_staging_parent_device,
        download.direct_staging_parent_inode
      ]
      cleanup = remove_v2_staging_child(
        parent,
        expanded.basename.to_s,
        root: download.direct_output_root,
        expected_identity: expected_identity,
        expected_parent_identity: expected_parent_identity,
        download_id: download.id,
        require_drvfs: false
      )
      return true if cleanup.in?([ :removed, :missing ])
      return false if cleanup == :retained

      File.lstat(path)

      snapshot = FileCopyService.snapshot_source_root(expanded)
      return false unless [ snapshot.device, snapshot.inode ] == expected_identity

      FileCopyService.remove_source_tree(
        snapshot,
        allow_nonatomic: SettingsService.get(:allow_nonatomic_nfs_directory_publication)
      )
    rescue Errno::ENOENT
      valid_output_root_identity?(download) == true && valid_staging_parent_identity?(download) == true
    rescue Error, SystemCallError, FileCopyService::UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    def legacy_staging_path?(download)
      root = Pathname(download.direct_output_root).expand_path
      path = Pathname(download.direct_staging_path).expand_path
      relative = path.relative_path_from(root)
      parts = relative.each_filename.to_a
      parts.length == 4 &&
        parts[0] == LEGACY_STAGING_DIRECTORY &&
        parts[1] == DIRECT_DOWNLOADS_DIRECTORY &&
        parts[2].match?(/\A[0-9a-f]{12}\z/) &&
        parts[3].match?(/\Adownload-#{download.id}-[0-9a-f]{32}\z/)
    rescue ArgumentError => error
      RemoteResult::Failed.new(error)
    end

    def valid_output_root_identity?(download)
      return false if download.direct_output_root_device.blank? || download.direct_output_root_inode.blank?

      stat = File.lstat(Pathname(download.direct_output_root).realpath)
      [ stat.dev, stat.ino ] == [ download.direct_output_root_device, download.direct_output_root_inode ]
    rescue SystemCallError => error
      RemoteResult::Failed.new(error)
    end

    def valid_staging_parent_identity?(download)
      return false if download.direct_staging_path.blank?
      if download.direct_staging_parent_device.blank? || download.direct_staging_parent_inode.blank?
        return false
      end

      parent = Pathname(download.direct_staging_path).expand_path.parent
      FileCopyService.directory_identity(parent.to_s, root: download.direct_output_root) ==
        [ download.direct_staging_parent_device, download.direct_staging_parent_inode ]
    rescue SystemCallError, FileCopyService::UnsafePathError => error
      RemoteResult::Failed.new(error)
    end

    def recovery_state_attributes
      {
        direct_reservation_token: nil,
        direct_staging_path: nil,
        direct_staging_device: nil,
        direct_staging_inode: nil,
        direct_staging_parent_device: nil,
        direct_staging_parent_inode: nil,
        direct_destination_path: nil,
        direct_book_path: nil,
        direct_output_root: nil,
        direct_output_root_device: nil,
        direct_output_root_inode: nil,
        direct_publication_kind: nil,
        direct_content_manifest: nil,
        updated_at: Time.current
      }
    end
  end

  def initialize(download:, book:, output_root:, destination_path:, book_path:, kind:)
    @download = download
    @book = book
    @output_root = Pathname(output_root).expand_path.to_s
    @destination_path = Pathname(destination_path).expand_path.to_s
    @book_path = Pathname(book_path).expand_path.to_s
    @kind = kind.to_s
    raise Error, "Unsupported direct publication kind" unless @kind.in?(%w[file directory])

    validate_destination_paths!
  end

  def create_staging!
    parent = self.class.staging_parent(root: output_root)
    output_root_stat = File.lstat(Pathname(output_root).realpath)
    @output_root_device = output_root_stat.dev
    @output_root_inode = output_root_stat.ino
    created = FileCopyService.create_private_directory(
      parent.to_s,
      root: output_root,
      prefix: "download-#{download.id}-"
    )
    @staging_path = created.name
    @staging_device = created.device
    @staging_inode = created.inode
    @staging_parent_device = created.parent_device
    @staging_parent_inode = created.parent_inode

    persisted = Download.where(
      id: download.id,
      status: Download.statuses[:downloading],
      download_type: "direct"
    ).update_all(
      direct_staging_path: @staging_path,
      direct_staging_device: created.device,
      direct_staging_inode: created.inode,
      direct_staging_parent_device: created.parent_device,
      direct_staging_parent_inode: created.parent_inode,
      direct_destination_path: destination_path,
      direct_book_path: book_path,
      direct_output_root: output_root,
      direct_output_root_device: output_root_stat.dev,
      direct_output_root_inode: output_root_stat.ino,
      direct_publication_kind: kind,
      direct_content_manifest: nil,
      updated_at: Time.current
    )
    raise Error, "Direct download is no longer active" unless persisted == 1

    download.reload
    @staging_path
  rescue
    cleanup_unpersisted_staging!
    raise
  end

  def publish_file_and_finalize!(source)
    publish_acquired_replacement! do
      expected = digest_io(source)
      persist_manifest!(expected)
      reserve_book!
      ensure_output_root_identity!
      ensure_destination_parent!
      ensure_output_root_identity!
      @publication_started = true
      begin
        FileCopyService.cp_io_noreplace(
          source,
          destination_path,
          root: output_root,
          heartbeat: method(:refresh_heartbeat!),
          **publication_recorder { |proof| { destination_path => proof } }
        )
      rescue Errno::EEXIST
        unless FileCopyService.file_content_manifest(
          destination_path,
          root: output_root,
          heartbeat: method(:refresh_heartbeat!)
        ) == expected
          raise ConflictError, "A different library file already exists; it was preserved"
        end
      end
      apply_configured_import_permissions!
      ensure_publication_verified!
      finalize_database!
    end
  end

  def publish_directory_and_finalize!(source_directory)
    publish_acquired_replacement! do
      expected = FileCopyService.directory_content_manifest(
        source_directory,
        root: staging_path,
        heartbeat: method(:refresh_heartbeat!)
      )
      persist_manifest!(expected)
      reserve_book!
      ensure_output_root_identity!
      ensure_destination_parent!
      source_snapshot = FileCopyService.snapshot_source_root(
        source_directory,
        heartbeat: method(:refresh_heartbeat!)
      )
      ensure_output_root_identity!
      @publication_started = true
      begin
        FileCopyService.mv_directory_noreplace(
          source_directory,
          destination_path,
          root: output_root,
          source_root: source_snapshot,
          heartbeat: method(:refresh_heartbeat!),
          allow_nonatomic: SettingsService.get(:allow_nonatomic_nfs_directory_publication),
          **publication_recorder do |proofs|
            proofs.transform_keys { |relative| File.join(destination_path, relative) }
          end
        )
      rescue Errno::EEXIST
        unless FileCopyService.directory_content_manifest(
          destination_path,
          root: output_root,
          heartbeat: method(:refresh_heartbeat!)
        ) == expected
          raise ConflictError, "A different audiobook directory already exists; it was preserved"
        end
      end
      apply_configured_import_permissions!
      ensure_publication_verified!
      finalize_database!
    end
  end

  def cleanup_after_run!
    download.reload
    return false if download.direct_reservation_token.present? && !download.completed?

    self.class.send(:cleanup_staging_and_state!, download)
  end

  private

  def validate_destination_paths!
    root = Pathname(output_root)
    [ destination_path, book_path ].each do |raw_path|
      relative = Pathname(raw_path).relative_path_from(root)
      if relative.to_s == ".." || relative.to_s.start_with?("..#{File::SEPARATOR}")
        raise Error, "Direct-download destination is outside the configured library root"
      end
      if LibraryPathSafety.internal_relative_path?(relative)
        raise Error, "Direct-download destination uses a Shelfarr internal staging directory"
      end
    rescue ArgumentError
      raise Error, "Direct-download destination is outside the configured library root"
    end
  end

  def persist_manifest!(manifest)
    payload = JSON.generate(manifest)
    if payload.bytesize > MANIFEST_MAX_BYTES
      raise Error, "Direct-download publication manifest is too large"
    end

    updated = Download.where(
      id: download.id,
      status: Download.statuses[:downloading],
      download_type: "direct",
      direct_staging_path: staging_path
    ).update_all(direct_content_manifest: payload, updated_at: Time.current)
    raise Error, "Direct download is no longer active" unless updated == 1

    download.reload
  end

  def reserve_book!
    return reserve_existing_library_file! if @replacing_library_path.present?

    token = SecureRandom.hex(32)
    ActiveRecord::Base.transaction do
      current_download = Download.lock.find(download.id)
      unless current_download.downloading? && current_download.download_type == "direct" &&
          current_download.direct_staging_path == staging_path
        raise Error, "Direct download is no longer active"
      end

      claimed = Book.where(id: book.id)
        .where("file_path IS NULL OR TRIM(file_path) = ''")
        .where(acquisition_reservation_token: nil)
        .update_all(
          acquisition_reservation_token: token,
          acquisition_reservation_owner_type: "Download",
          acquisition_reservation_owner_id: download.id,
          updated_at: Time.current
        )
      raise ConflictError, "Another acquisition already claimed this title" unless claimed == 1

      current_download.update!(direct_reservation_token: token)
    end
    download.reload
    token
  end

  def reserve_existing_library_file!
    token = SecureRandom.hex(32)
    ActiveRecord::Base.transaction do
      current_download = Download.lock.find(download.id)
      unless current_download.downloading? && current_download.download_type == "direct" &&
          current_download.direct_staging_path == staging_path
        raise Error, "Direct download is no longer active"
      end

      current_book = Book.lock.find(book.id)
      if current_book.file_path == @replacing_library_path &&
          current_book.acquisition_reservation_token.present? &&
          current_book.acquisition_reservation_owner_type == "Download" &&
          current_book.acquisition_reservation_owner_id == current_download.id &&
          current_download.direct_reservation_token == current_book.acquisition_reservation_token
        token = current_book.acquisition_reservation_token
        next
      end

      claimed = Book.where(id: book.id, file_path: @replacing_library_path)
        .where(acquisition_reservation_token: nil)
        .update_all(
          acquisition_reservation_token: token,
          acquisition_reservation_owner_type: "Download",
          acquisition_reservation_owner_id: download.id,
          updated_at: Time.current
        )
      raise ConflictError, "The existing library file changed before it could be replaced" unless claimed == 1

      current_download.update!(direct_reservation_token: token)
    end
    download.reload
    token
  end

  # Retargets a confirmed replacement so the new bytes are not written into
  # the library directory that will be removed after the database swap.
  # The chosen destination is stored before publication and reused on retry.
  def publish_acquired_replacement!
    plan = ensure_replacement_plan!
    @replacement_plan_active = plan.present?
    yield
    LibraryReplacement.finish_cleanup!(download) if plan
    true
  rescue => error
    if plan
      if recover_failed_replacement!(error) == true
        LibraryReplacement.finish_cleanup!(download)
        return true # rubocop:disable Shelfarr/RescueToEmpty -- proven replacement recovery is success
      end

      raise
    end
    return true if recover_after_publication_error!(error) == true # rubocop:disable Shelfarr/RescueToEmpty -- proven publication recovery is success

    raise
  end

  # A replacement can be cancelled after this attempt stops, so its files need
  # a proof before their names appear. Other direct publications are retained
  # on failure and have nothing to prove.
  def publication_recorder(&proofs_by_path)
    return {} unless @replacement_plan_active

    {
      before_publish: lambda { |published|
        recorded = LibraryReplacement.record_publication_proofs!(download, proofs_by_path.call(published))
        unless recorded == true
          raise LibraryReplacement::UnreadablePlanError, "published library file could not be recorded"
        end
      }
    }
  end

  def ensure_replacement_plan!
    return unless download.replace_library_file?

    # Retirement and the stored plan commit before publish_acquired_replacement!
    # yields the file copy, so this lock is not held while bytes are written.
    LibraryReplacement.with_book_lock(book) do
      existing = LibraryReplacement.load(download)
      if RemoteResult.failed?(existing)
        raise LibraryReplacement::UnreadablePlanError, "stored replacement plan could not be read"
      end

      current = book.reload.file_path.to_s.presence
      if existing.nil? && current
        released = LibraryReplacement.release_conflicting_plans!(
          book,
          artifact_id: download.search_result_id,
          except_download_id: download.id
        )
        if RemoteResult.failed?(released)
          raise LibraryReplacement::UnreadablePlanError, "stored replacement plan could not be read"
        end
        unless released == true
          raise LibraryReplacement::UnreadablePlanError, "an earlier replacement could not be removed"
        end

        existing = LibraryReplacement.adopt!(download, book, layout: direct_plan_layout)
        if RemoteResult.failed?(existing)
          raise LibraryReplacement::UnreadablePlanError, "stored replacement plan could not be read"
        end
      end

      if existing.nil? && current
        @replacing_library_path = current
        chosen_destination, chosen_book = select_replacement_paths(current)
        existing = LibraryReplacement.persist!(
          download,
          previous_path: current,
          destination: chosen_destination,
          book_path: chosen_book,
          layout: direct_plan_layout
        )
        if RemoteResult.failed?(existing)
          raise LibraryReplacement::UnreadablePlanError, "stored replacement plan could not be read"
        end
      end
      return unless existing.is_a?(LibraryReplacement::Plan)

      matched = LibraryReplacement.matches_book?(existing, book)
      raise LibraryReplacement::UnreadablePlanError, "stored replacement plan could not be read" if RemoteResult.failed?(matched)
      raise ConflictError, "The existing library file changed before it could be replaced" unless matched

      apply_direct_plan!(existing)
      @replacing_library_path = existing.previous_path
      existing
    end
  end

  def direct_plan_layout
    destination_path == book_path && kind == "file" ? "file" : "directory"
  end

  def select_replacement_paths(existing)
    candidate_book = book_path
    candidate_destination = destination_path
    counter = 1
    while replacement_path_conflicts?(candidate_destination, candidate_book, existing)
      counter += 1
      raise Error, "Could not find a free library path for the replacement" if counter > 100

      candidate_book = suffixed_library_path(book_path, counter)
      candidate_destination = relocated_destination(destination_path, book_path, candidate_book)
    end
    [ candidate_destination, candidate_book ]
  end

  def apply_direct_plan!(plan)
    @destination_path = Pathname(plan.destination).expand_path.to_s
    @book_path = Pathname(plan.book_path).expand_path.to_s
    updated = Download.where(
      id: download.id,
      status: Download.statuses[:downloading],
      download_type: "direct"
    ).update_all(
      direct_destination_path: @destination_path,
      direct_book_path: @book_path,
      updated_at: Time.current
    )
    raise Error, "Direct download is no longer active" unless updated == 1

    download.reload
    validate_destination_paths!
  end

  def replacement_path_conflicts?(destination, library_path, existing)
    [ destination, library_path ].any? do |path|
      SafeLibraryDeletionService.overlapping_library_paths?(path, existing) ||
        File.exist?(path) || File.symlink?(path)
    end
  end

  def suffixed_library_path(path, counter)
    directory = File.dirname(path)
    extension = File.extname(path)
    base = File.basename(path, extension)
    File.join(directory, "#{base} (#{counter})#{extension}")
  end

  def relocated_destination(destination, old_library_path, new_library_path)
    destination_path = Pathname(destination).expand_path
    old_path = Pathname(old_library_path).expand_path
    return new_library_path if destination_path == old_path

    Pathname(new_library_path).join(destination_path.relative_path_from(old_path)).to_s
  end

  def recover_failed_replacement!(error)
    download.reload
    if self.class.send(:publication_complete?, download) == true &&
        self.class.send(:reservation_owned?, download)
      finalize_database!(allow_failed: true)
      return true
    end

    # An unverified root may no longer be the one this attempt published into.
    # Keep the reservation, staging, and destination for recovery to judge.
    return false unless self.class.send(:valid_output_root_identity?, download) == true

    self.class.send(:release_reservation!, download)
    remove_unpublished_replacement! unless error.is_a?(ConflictError)
    false
  rescue StandardError => cleanup_error
    Rails.logger.warn(
      "[DirectDownloadFileService] Replacement cleanup failed for download ##{download.id}: #{cleanup_error.class}"
    )
    RemoteResult::Failed.new(cleanup_error)
  end

  def remove_unpublished_replacement!
    removed = LibraryReplacement.remove_failed_publications!(download)
    return if removed == true

    Rails.logger.warn(
      "[DirectDownloadFileService] Unpublished replacement was kept for download ##{download.id}"
    )
  end

  def finalize_database!(allow_failed: false)
    ensure_publication_verified!
    ActiveRecord::Base.transaction do
      current_download = Download.lock.find(download.id)
      current_book = Book.lock.find(book.id)
      current_request = current_download.request.lock!
      token = current_download.direct_reservation_token

      if current_download.completed? && current_book.file_path == book_path
        return true
      end
      valid_status = current_download.downloading? || (allow_failed && current_download.failed?)
      unless valid_status && current_download.download_type == "direct" && token.present?
        raise Error, "Direct download no longer owns its completion"
      end
      unless current_book.acquisition_reservation_token == token &&
          current_book.acquisition_reservation_owner_type == "Download" &&
          current_book.acquisition_reservation_owner_id == current_download.id
        raise ConflictError, "Another acquisition owns this title"
      end
      unless self.class.send(:valid_output_root_identity?, current_download) == true
        raise Error, "Direct-download output root changed before database completion"
      end

      current_book.update!(
        file_path: book_path,
        reference_target_roots: nil,
        acquisition_reservation_token: nil,
        acquisition_reservation_owner_type: nil,
        acquisition_reservation_owner_id: nil
      )
      current_download.update!(status: :completed, download_path: destination_path)
      current_request.complete!
      unless self.class.send(:valid_output_root_identity?, current_download) == true
        raise Error, "Direct-download output root changed during database completion"
      end
    end
    download.reload
    true
  end

  def recover_after_publication_error!(error)
    download.reload
    if self.class.send(:publication_complete?, download) == true &&
        self.class.send(:reservation_owned?, download)
      return finalize_database!(allow_failed: true)
    end

    return false unless self.class.send(:valid_output_root_identity?, download) == true
    return false if @publication_started && !error.is_a?(ConflictError)

    self.class.send(:release_reservation!, download)
    download.reload
    false
  rescue ActiveRecord::RecordNotFound => error
    RemoteResult::Failed.new(error)
  end

  def apply_configured_import_permissions!
    if kind.to_s == "directory"
      LibraryImportPermissions.apply_tree!(destination_path, root: output_root)
    else
      LibraryImportPermissions.apply_file!(destination_path, root: output_root)
      LibraryImportPermissions.apply_directory!(File.dirname(destination_path), root: output_root)
    end
  end

  def ensure_destination_parent!
    FileCopyService.ensure_directory(
      File.dirname(destination_path),
      root: output_root
    )
  end

  def ensure_output_root_identity!
    download.reload
    return true if self.class.send(:valid_output_root_identity?, download) == true

    raise Error, "Direct-download output root changed during publication"
  end

  def ensure_publication_verified!
    download.reload
    return true if self.class.send(:publication_complete?, download) == true

    raise Error, "Direct-download publication could not be verified"
  end

  def digest_io(source)
    position = source.pos
    source.rewind
    digest = Digest::SHA256.new
    buffer = +""
    while source.read(FileCopyService::BUFFER_SIZE, buffer)
      digest << buffer
      refresh_heartbeat!
    end
    [ "file", source.stat.size, digest.hexdigest ]
  ensure
    source.seek(position) if position
  end

  def refresh_heartbeat!
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    return if @last_heartbeat_at && now - @last_heartbeat_at < HEARTBEAT_INTERVAL.to_f

    updated = Download.where(
      id: download.id,
      status: Download.statuses[:downloading],
      download_type: "direct",
      direct_staging_path: staging_path
    ).update_all(updated_at: Time.current)
    raise Error, "Direct download is no longer active" unless updated == 1

    @last_heartbeat_at = now
  end

  def cleanup_unpersisted_staging!
    return if @staging_path.blank? || @staging_device.blank? || @staging_inode.blank?

    root_stat = File.lstat(Pathname(output_root).realpath)
    return unless [ root_stat.dev, root_stat.ino ] == [ @output_root_device, @output_root_inode ]

    parent = self.class.staging_parent(root: output_root)
    expanded = Pathname(@staging_path).expand_path
    return unless expanded.parent == parent

    cleanup = self.class.send(
      :remove_v2_staging_child,
      parent,
      expanded.basename.to_s,
      root: output_root,
      expected_identity: [ @staging_device, @staging_inode ],
      expected_parent_identity: [ @staging_parent_device, @staging_parent_inode ],
      download_id: download.id
    )
    return if cleanup.in?([ :removed, :missing, :retained ])

    FileCopyService.remove_directory_child_if_identity(
      parent.to_s,
      expanded.basename.to_s,
      root: output_root,
      device: @staging_device,
      inode: @staging_inode
    )
  rescue Error, SystemCallError, FileCopyService::UnsafePathError => error
    RemoteResult::Failed.new(error)
  end
end
