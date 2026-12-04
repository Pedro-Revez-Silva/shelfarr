# frozen_string_literal: true

require "set"
require "logger"

# Imports completed downloads to the library folder and triggers library scan.
# Files are copied by default to preserve seeding for torrent downloads.
# Usenet downloads are removed from the client after successful import.
class PostProcessingJob < ApplicationJob
  EBOOK_FILE_EXTENSIONS = %w[epub pdf mobi azw azw3 cbz cbr djvu fb2].freeze
  EBOOK_COVER_EXTENSIONS = %w[jpg jpeg png webp].freeze
  AUDIOBOOK_COVER_EXTENSIONS = %w[bmp gif jpeg jpg png webp].freeze
  # Recognized only so an archive-only torrent can fail closed. Nothing here
  # is opened or extracted; torrent payloads are untrusted.
  ARCHIVE_FILE_EXTENSIONS = %w[zip rar 7z tar gz tgz].freeze
  # Scene metadata that rides with an archive and is not the book.
  ARCHIVE_SIDECAR_EXTENSIONS = %w[diz md5 nfo par2 srr sfv txt url].freeze
  ARCHIVE_ONLY_RELEASE_DETAIL =
    "This release only contains archives, which Shelfarr does not extract. " \
    "Unpack it by hand and press Retry."
  # SABnzbd (and some torrent clients) report a completed file path instead of
  # the job folder. Remap through the parent while preserving the reported file.
  COMPLETED_DOWNLOAD_FILE_EXTENSIONS = (
    EBOOK_FILE_EXTENSIONS + AudiobookBundleImportPlanner::KNOWN_AUDIO_EXTENSIONS + ARCHIVE_FILE_EXTENSIONS
  ).freeze
  ERROR_DETAIL_CHARACTER_LIMIT = 500
  ERROR_DETAIL_INPUT_BYTE_LIMIT = ERROR_DETAIL_CHARACTER_LIMIT * 4
  MAX_FILENAME_BYTES = 255
  POST_PROCESSING_LOCK_SLOTS = 256
  class BookAcquisitionConflictError < StandardError; end
  class DestructiveImportOverlapError < StandardError; end
  class ArchiveOnlyReleaseError < StandardError
    def initialize
      super(ARCHIVE_ONLY_RELEASE_DETAIL)
    end
  end

  queue_as :default

  def perform(download_id, source_path_retry_count = 0, expected_owner_job_id = nil)
    if Rails.logger.respond_to?(:silence)
      # Active Record DEBUG binds can contain Book titles and library paths.
      # Keep those below INFO; explicit error diagnostics are scrubbed and
      # bounded before they reach the logger.
      Rails.logger.silence(Logger::INFO) do
        perform_privately(download_id, source_path_retry_count, expected_owner_job_id)
      end
    else
      perform_privately(download_id, source_path_retry_count, expected_owner_job_id)
    end
  end

  private

  def perform_privately(download_id, source_path_retry_count, expected_owner_job_id)
    @hardlinked_file_count = 0
    @hardlink_fallback_copied_count = 0
    @referenced_file_count = 0
    @reused_file_count = 0
    @completed_reference_target_roots = []
    @imported_library_entry = false
    download = Download.find_by(id: download_id)
    return unless download&.completed?

    with_post_processing_lock(download.id) do
      perform_locked(download, source_path_retry_count, expected_owner_job_id)
    end
  end

  def perform_locked(download, source_path_retry_count, expected_owner_job_id)
    download.reload
    return unless download.completed?

    request = download.request
    claimed = claim_request_for_post_processing(download, request, expected_owner_job_id)
    return if RemoteResult.failed?(claimed) || !claimed

    book = request.book
    acquisition_finalized = false
    @replacement_plan = nil
    @replacement_file_path = nil
    @replacement_file_override_used = false
    @publication_download = download
    @reused_destination_locks = []

    Rails.logger.info "[PostProcessingJob] Starting download ##{download.id}, book ##{book.id}"

    begin
      book.reload
      if book.acquisition_reserved?
        raise BookAcquisitionConflictError,
          "This title already has an acquisition in progress; its recovery reservation was preserved"
      end

      # A verifiable library path means a prior (or legacy) acquisition already
      # published the file. Finish only the database transition and retain the
      # download source for manual cleanup.
      #
      # An unverifiable path is stale: re-import from the completed download
      # instead of leaving Retry stuck in Attention Required. A later
      # finalize_acquisition! replaces that path only after import succeeds,
      # and still preserves a different verifiable library file.
      if book.acquired? && !download.replace_library_file? &&
          RemoteResult.succeeded?(verifiable_library_entry?(book.file_path))
        acquisition_finalized = RemoteResult.succeeded?(
          finalize_acquisition!(
            download,
            request,
            book,
            book.file_path
          )
        )
        return unless acquisition_finalized

        run_completion_side_effects(request, download, book, book.file_path)
        return
      end

      base_path = get_base_path(book)
      import_language = PathTemplateService.language_code_for(
        book,
        request: request
      )
      destination = build_destination_path(
        book,
        base_path: base_path,
        language: import_language
      )
      source_resolution = remap_download_path(download.download_path, download)
      source_path = source_resolution[:path]
      if source_path_unavailable?(source_path)
        return retry_source_path_later(download, request, source_path, source_path_retry_count)
      end
      source_authorization = begin
        validate_download_specific_source_path!(
          source_path,
          source_resolution[:authorized_roots],
          download
        )
      rescue FileCopyService::ReferenceTargetUnavailableError
        return retry_source_path_later(download, request, source_path, source_path_retry_count)
      end
      if download.replace_library_file? && book.file_path.present?
        # The isolated destination is stored before any bytes are published and
        # reused if this import is retried. Layout comes from the incoming
        # files, which are known only after the source path is resolved.
        replacement_plan = prepare_library_replacement!(
          download,
          book,
          destination,
          source_path,
          language: import_language
        )
        if RemoteResult.failed?(replacement_plan)
          raise LibraryReplacement::UnreadablePlanError, "stored replacement plan could not be read"
        end

        destination = import_directory_for_replacement(destination, replacement_plan)
      end

      # Reference mode keeps download bytes as the only content; never delete
      # usenet/client sources after a symlink-only import.
      remove_usenet_download = usenet_cleanup_requested?(download) && !reference_completed_downloads?
      source_cleanup = begin
        imported = import_files(
          source_path,
          destination,
          book: book,
          base_path: base_path,
          language: import_language,
          require_durable: move_completed_downloads? || remove_usenet_download,
          source_authorization: source_authorization
        )
        validate_completed_reference_target_roots! if reference_completed_downloads?
        imported
      rescue FileCopyService::ReferenceTargetUnavailableError
        return retry_source_path_later(download, request, source_path, source_path_retry_count)
      rescue FileCopyService::PublicationBusyError
        return retry_busy_publication_later(download, request, source_path_retry_count)
      end

      book_path = imported_book_path(book, destination)
      @imported_library_entry = true
      cleanup_state = source_cleanup&.fetch(:state)
      if remove_usenet_download && cleanup_state
        cleanup_state = with_pending_client_cleanup(
          cleanup_state,
          source_path,
          source_authorization.fetch(:directory)
        )
        source_cleanup[:state] = cleanup_state
      end
      acquisition_finalized = RemoteResult.succeeded?(
        finalize_acquisition!(download, request, book, book_path, cleanup_state)
      )
      return unless acquisition_finalized

      LibraryReplacement.finish_cleanup!(download) if @replacement_plan
      LibraryReplacement.release_publication!(download)

      # Destructive source/client cleanup happens only after Book, Request, and
      # Download ownership commit together. A hard kill before that commit can
      # therefore retry the idempotent import without losing its source.
      cleanup_outcome = remove_import_source(source_cleanup)
      if remove_usenet_download && cleanup_outcome == :complete
        client_cleanup_outcome = cleanup_usenet_download(
          download,
          source_path,
          source_directory: source_authorization.fetch(:directory)
        )
        # The partial-move journal is the only record that this client removal
        # still has to happen. An unconfirmed response must not drop it.
        if client_cleanup_pending?(cleanup_state) && !self.class.usenet_cleanup_confirmed?(client_cleanup_outcome)
          cleanup_outcome = :retry
        end
      end
      if cleanup_state && cleanup_outcome != :retry
        clear_source_cleanup_state(download, cleanup_state)
      end

      run_completion_side_effects(request, download, book, book_path)
    rescue => e
      error_detail = "#{e.class}: #{bounded_exception_message(e)}"
      diagnostic_path = bounded_error_path(e)
      diagnostic_path = nil if RemoteResult.failed?(diagnostic_path)
      error_detail << " at #{diagnostic_path.inspect}" if diagnostic_path
      cause = e.cause
      if cause && !cause.equal?(e)
        error_detail << " (caused by #{cause.class}: #{bounded_exception_message(cause)})"
      end
      Rails.logger.error "[PostProcessingJob] Download ##{download.id} failed: #{error_detail}"
      mark_post_processing_failure!(download, request, e) unless acquisition_finalized
    ensure
      release_reused_destination_locks!
    end
  end

  def self.with_post_processing_lock(download_id, &operation)
    tmp_root = Rails.root.join("tmp")
    lock_root = tmp_root.join("post-processing-locks")
    FileCopyService.ensure_directory(lock_root.to_s, root: tmp_root.to_s, mode: 0o700)
    FileCopyService.secure_private_directory!(lock_root.to_s, root: tmp_root.to_s)
    lock_slot = download_id % POST_PROCESSING_LOCK_SLOTS
    lock_path = lock_root.join("#{lock_slot}.lock")
    FileCopyService.with_private_lock(lock_path.to_s, root: lock_root.to_s, &operation)
  end

  def with_post_processing_lock(download_id, &operation)
    self.class.with_post_processing_lock(download_id, &operation)
  end

  def claim_request_for_post_processing(download, request, expected_owner_job_id)
    request.with_acquisition_transition_lock do
      download.reload
      return false unless download.completed?
      return false if request.completed?
      return false unless request.downloading? || request.processing?
      return false if request.upload_cancellation_blocked?
      return false if request.direct_acquisition_recovery_pending?

      selected_result_id = request.search_results.selected.pick(:id)
      return false if download.search_result_id.present? && download.search_result_id != selected_result_id
      return false if request.downloads.active.where.not(id: download.id).exists?
      return false unless download.claim_post_processing!(job_id, expected_owner_job_id: expected_owner_job_id)

      request.update!(status: :processing) unless request.processing?
    end

    true
  rescue ActiveRecord::RecordNotFound => error
    RemoteResult::Failed.new(error)
  end

  def finalize_acquisition!(download, request, book, imported_path, cleanup_state = nil)
    finalized = request.with_acquisition_transition_lock do
      download.reload
      book.reload

      next false unless download.completed?
      next false unless download.post_processing_job_id == job_id
      next false unless request.processing?

      if book.acquisition_reserved?
        raise BookAcquisitionConflictError,
          "Another acquisition owns this title's recovery reservation"
      end

      if book.file_path.blank?
        claim_imported_path!(book, imported_path) do
          Book.where(id: book.id)
            .where("file_path IS NULL OR TRIM(file_path) = ''")
            .where(acquisition_reservation_token: nil)
        end
      elsif book.file_path != imported_path || @imported_library_entry
        if book.file_path != imported_path &&
            RemoteResult.succeeded?(verifiable_library_entry?(book.file_path)) &&
            !replacing_verified_library_file?(download, book, imported_path)
          raise BookAcquisitionConflictError,
            "Another acquisition already attached a different library file to this title"
        end

        stale_path = book.file_path
        claim_imported_path!(book, imported_path) do
          Book.where(id: book.id, file_path: stale_path)
            .where(acquisition_reservation_token: nil)
        end
      end

      # Clearing the owner and completing the Request in one transaction closes
      # both crash windows: recovery never sees a completed Request with an
      # outstanding owner, nor a processing Request whose Book path was already
      # committed by this job.
      download.update!(
        post_processing_job_id: nil,
        post_processing_cleanup_state: cleanup_state
      )
      request.complete!
      true
    end

    finalized == true
  rescue ActiveRecord::RecordNotFound => error
    RemoteResult::Failed.new(error)
  end

  def claim_imported_path!(book, imported_path)
    reference_target_roots = Book.dump_reference_target_roots(
      @completed_reference_target_roots
    )
    claimed = yield.update_all(
      file_path: imported_path,
      reference_target_roots: reference_target_roots,
      updated_at: Time.current
    )
    unless claimed == 1
      raise BookAcquisitionConflictError,
        "Another acquisition claimed this title while post-processing was finalizing"
    end

    book.file_path = imported_path
    book[:reference_target_roots] = reference_target_roots
  end

  def mark_post_processing_failure!(download, request, error)
    marked = request.with_acquisition_transition_lock do
      download.reload
      next false unless request.processing?
      next false unless download.completed?
      next false unless download.post_processing_job_id == job_id

      if error.is_a?(ArchiveOnlyReleaseError) && SettingsService.get(:auto_select_enabled, default: false)
        # A live import owner blocks the shared bad-release fallback.
        download.update!(status: :failed, post_processing_job_id: nil)
        request.handle_download_failure!(download, reason: ARCHIVE_ONLY_RELEASE_DETAIL)
      else
        # Keep the owner on an archive-only row so Retry can import the folder
        # after the user unpacks it.
        download.update!(status: :failed) if error.is_a?(ArchiveOnlyReleaseError)
        request.mark_for_attention!(safe_attention_message(error))
      end
      true
    end
    marked == true
  rescue ActiveRecord::RecordNotFound => error
    RemoteResult::Failed.new(error)
  end

  def run_completion_side_effects(request, download, book, book_path)
    # Library scan and completion notifications must run before optional
    # archive pre-creation. A full ZIP into tmp/downloads can OOM-kill the
    # worker (SIGKILL) when tmp is tmpfs; that cannot be rescued and must
    # not skip these post-commit conveniences after a successful import.
    trigger_library_scan(book) if LibraryPlatformClient.configured?
    NotificationService.request_completed(request)

    # Pre-create is opt-in. Flat imports share the output root, which must
    # never be zipped whole. RequestsController builds the archive lazily
    # on first download when this setting is off.
    if SettingsService.get(:precreate_download_archives) &&
        File.directory?(book_path) &&
        (!PathTemplateService.flat_output?(book) || @imported_book_path_override.present?)
      begin
        LibraryDownloadArchiveService.call(
          book: book,
          source_path: book_path,
          output_root: get_base_path(book)
        )
      rescue LibraryDownloadArchiveService::Error, SystemCallError => error
        Rails.logger.warn(
          "[PostProcessingJob] Download archive pre-creation failed for book ##{book.id}: #{error.class}"
        )
      end
    end

    Rails.logger.info "[PostProcessingJob] Completed processing for download #{download.id}"
  rescue => error
    # These are post-commit conveniences. Their failure must never reopen or overwrite the completed acquisition state.
    Rails.logger.warn(
      "[PostProcessingJob] Completion side effect failed for download #{download.id}: #{error.class}"
    )
  end

  def safe_attention_message(error)
    detail = case error
    when BookAcquisitionConflictError
      bounded_exception_message(error)
    when FileCopyService::DirectoryNotWritableError
      location = attention_library_location(error)
      "Shelfarr cannot write to #{location || "the configured library directory"}"
    when FileCopyService::UnsafeFilePermissionsError
      location = attention_library_location(error)
      message = "The library filesystem reported unsupported file or directory permissions"
      location ? "#{message} at #{location}" : message
    when FileCopyService::DurabilityUnsupportedError
      "The library filesystem cannot safely complete destructive imports because fsync is unsupported; use another filesystem or retain the download source"
    when FileCopyService::AmbiguousPublicationError
      "An incomplete library publication was retained for manual review; preserve the destination and adjacent Shelfarr filesystem artifacts before retrying"
    when FileCopyService::AtomicPublicationUnsupportedError
      if bounded_exception_message(error).match?(/manual (?:cleanup|review)/i)
        "Interrupted library publication artifacts were retained for manual review before retrying"
      else
        safe_attention_detail(error)
      end
    when FileCopyService::UnsafePathError
      "The download contains a symbolic link or non-regular path, or changed during its safety checks"
    when AudiobookBundleImportPlanner::UnsafeDestinationError
      "The configured audiobook bundle destination overlaps the download source"
    when DestructiveImportOverlapError
      "The configured library destination overlaps the download source"
    when Errno::ENOSPC
      "The library filesystem ran out of space"
    when Errno::EACCES, Errno::EPERM
      "Shelfarr does not have permission to read the download or write the library"
    when ArchiveOnlyReleaseError
      ARCHIVE_ONLY_RELEASE_DETAIL
    else
      safe_attention_detail(error)
    end

    "Post-processing failed: #{detail.to_s.first(500)}"
  end

  def bounded_exception_message(error)
    bounded_diagnostic_text(error.message)
  rescue StandardError
    "[unavailable error detail]"
  end

  def tagged_diagnostic_text(raw)
    return raw unless raw.encoding == Encoding::BINARY

    FilenameBytes.utf8(raw)
  rescue EncodingError
    raw.encode(Encoding::UTF_8, Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "\uFFFD")
  end

  def bounded_diagnostic_text(value)
    raw = value.to_s.dup
    raw = raw.byteslice(0, ERROR_DETAIL_INPUT_BYTE_LIMIT).to_s
    raw = tagged_diagnostic_text(raw)
    raw.encode(
      Encoding::UTF_8,
      invalid: :replace,
      undef: :replace,
      replace: "\uFFFD"
    ).squish.first(ERROR_DETAIL_CHARACTER_LIMIT)
  end

  def attention_library_location(error)
    location = safe_attention_library_path(error)
    return if RemoteResult.failed?(location)

    location
  end

  def bounded_error_path(error)
    return unless error.respond_to?(:path) && error.path.present?

    bounded_diagnostic_text(error.path)
  rescue StandardError => failure
    RemoteResult::Failed.new(failure)
  end

  def safe_attention_library_path(error)
    return unless error.respond_to?(:path) && error.path.present?
    return unless error.respond_to?(:root) && error.root.present?

    path = Pathname(error.path).expand_path
    root = Pathname(error.root).expand_path
    relative = path.relative_path_from(root)
    return if relative.each_filename.any? { |part| part == ".." }
    return "the configured library root" if relative.to_s == "."

    "library path #{bounded_diagnostic_text(relative.to_s).inspect}"
  rescue StandardError => failure
    RemoteResult::Failed.new(failure)
  end

  def safe_attention_detail(error)
    case bounded_exception_message(error)
    when /source path is blank/i
      "Source path is blank because the download client did not report one"
    when /source path not found/i
      "Source path not found at Shelfarr's configured download mount"
    when /shared download root/i
      "Refusing to import shared download root; a download-specific path is required"
    when /outside (?:a )?configured download root/i
      "Refusing to import source outside configured download roots"
    when /no supported ebook files/i
      "No supported ebook files found in the completed download"
    when /no supported audiobook files/i
      "No supported audiobook files found in the completed download"
    when /unsupported ebook import file type/i
      "Unsupported ebook import file type or invalid ebook content"
    when /failed to enqueue post-processing retry/i
      "Shelfarr could not enqueue the next source-path check"
    else
      "A safe filesystem operation failed (#{error.class})"
    end
  end

  def verifiable_library_entry?(path)
    stat = File.lstat(path)
    # Reference import mode publishes leaf symlinks under the library root.
    stat.file? || stat.directory? || stat.symlink?
  rescue Errno::ENOENT, Errno::ENOTDIR => error
    RemoteResult::Failed.new(error)
  end

  def source_path_unavailable?(source_path)
    source_path.present? && !File.exist?(source_path) &&
      !(reference_completed_downloads? && File.symlink?(source_path))
  end

  def validate_download_specific_source_path!(source_path, authorized_roots, download)
    return unless source_path.present?

    roots = canonical_download_roots(authorized_roots)
    shared_roots = canonical_download_roots(shared_download_roots(download))
    source_stat = File.lstat(source_path)
    reference_link = source_stat.symlink? && reference_completed_downloads?
    source = if reference_link
      File.join(canonical_path(File.dirname(source_path)), File.basename(source_path))
    else
      canonical_path(source_path)
    end

    if shared_roots.include?(source)
      raise "Refusing to import shared download root. " \
        "The download client must report a download-specific file or directory."
    end

    unless roots.any? { |root| path_inside_root?(source, root) }
      raise "Refusing to import source outside a configured download root."
    end

    snapshot = if source_stat.directory?
      if reference_completed_downloads?
        FileCopyService.snapshot_reference_source_root(
          source_path,
          authorized_roots: shared_roots
        )
      else
        FileCopyService.snapshot_source_root(source_path)
      end
    elsif source_stat.file?
      FileCopyService.snapshot_source_file(source_path)
    elsif reference_link
      FileCopyService.snapshot_reference_source(source_path, authorized_roots: shared_roots)
    else
      raise "Refusing to import non-regular path"
    end
    snapshotted_path = if source_stat.directory?
      snapshot.canonical_path.to_s
    elsif reference_link
      snapshot.canonical_target_path.to_s
    else
      snapshot.canonical_parent_path.join(snapshot.path.basename).to_s
    end
    if shared_roots.include?(snapshotted_path)
      raise "Refusing to import shared download root. " \
        "The download client must report a download-specific file or directory."
    end
    final_roots = reference_link ? shared_roots : roots
    unless final_roots.any? { |root| path_inside_root?(snapshotted_path, root) }
      raise "Refusing to import source outside a configured download root."
    end

    {
      directory: source_stat.directory?,
      snapshot: snapshot,
      reference_regular_source_root: reference_completed_downloads? ?
        reference_regular_source_root_for(snapshot, snapshotted_path, roots) : nil
    }
  end

  def reference_regular_source_root_for(snapshot, source_path, source_roots)
    return if snapshot.is_a?(FileCopyService::ReferenceSourceSnapshot)
    if snapshot.is_a?(FileCopyService::SourceRoot) &&
        snapshot.entries.values.none? { |manifest| manifest[2] == :file }
      return
    end

    root = source_roots.select do |root|
      path_inside_root?(source_path, root)
    end.max_by(&:length)
    FileCopyService.snapshot_reference_root(root) if root
  end

  def shared_download_roots(download)
    roots = [
      SettingsService.get(:download_local_path, default: "/downloads"),
      SettingsService.get(:download_remote_path),
      download.download_client&.download_path
    ].compact_blank

    categories = category_path_variants(download.download_client&.category)
    return roots if categories.empty?

    roots + roots.flat_map { |root| categories.map { |category| File.join(root, category) } }
  end

  # Deluge normalizes labels to lowercase while other clients preserve the
  # configured category casing. Include both forms so path checks match disk.
  def category_path_variants(category)
    return [] if category.blank?

    value = category.to_s
    [ value, value.downcase, value.strip, value.strip.downcase ].map(&:presence).compact.uniq
  end

  def canonical_path(path)
    expanded = File.expand_path(normalize_path_separators(path))
    File.realpath(expanded)
  end

  def canonical_download_roots(paths)
    Array(paths).filter_map { |path|
      root = canonical_download_root(path)
      root if RemoteResult.succeeded?(root)
    }.uniq
  end

  def canonical_download_root(path)
    expanded = File.expand_path(normalize_path_separators(path))
    return unless File.directory?(expanded)

    canonical = File.realpath(expanded)
    return if Pathname(canonical).root?

    canonical
  rescue ArgumentError, SystemCallError => error
    RemoteResult::Failed.new(error)
  end

  def path_inside_root?(path, root)
    path.start_with?("#{root}#{File::SEPARATOR}")
  end

  def retry_source_path_later(download, request, source_path, retry_count)
    retry_limit = SettingsService.get(:post_processing_source_path_retries).to_i
    if retry_count < retry_limit
      next_retry_count = retry_count + 1
      wait_interval = SettingsService.get(:download_check_interval).to_i.clamp(1, 86_400).seconds

      Rails.logger.warn(
        "[PostProcessingJob] Source path is not visible for download ##{download.id}. " \
          "Retrying post-processing source check #{next_retry_count}/#{retry_limit} in #{wait_interval.to_i}s."
      )

      track_request_event(
        request,
        "post_processing_waiting",
        download: download,
        message: "Source path not visible yet; retrying post-processing",
        level: :warn,
        details: { retry_count: next_retry_count, retry_limit: retry_limit }
      )

      retry_job = self.class.new(download.id, next_retry_count, job_id)
      raise "Failed to enqueue post-processing retry" unless retry_job.enqueue(wait: wait_interval)
      return
    end

    raise source_path_not_found_message(source_path)
  end

  def retry_busy_publication_later(download, request, retry_count)
    retry_limit = SettingsService.get(:post_processing_source_path_retries).to_i
    if retry_count < retry_limit
      next_retry_count = retry_count + 1
      wait_interval = SettingsService.get(:download_check_interval).to_i.clamp(1, 86_400).seconds

      Rails.logger.warn(
        "[PostProcessingJob] Library publication is busy for download ##{download.id}. " \
          "Retrying #{next_retry_count}/#{retry_limit} in #{wait_interval.to_i}s."
      )

      track_request_event(
        request,
        "post_processing_waiting",
        download: download,
        message: "Library publication is busy; retrying post-processing",
        level: :warn,
        details: { retry_count: next_retry_count, retry_limit: retry_limit }
      )

      retry_job = self.class.new(download.id, next_retry_count, job_id)
      raise "Failed to enqueue post-processing retry" unless retry_job.enqueue(wait: wait_interval)
      return
    end

    raise "Library publication remained busy after #{retry_limit} retries"
  end

  def cleanup_usenet_download(download, source_path = nil, source_directory: true)
    Rails.logger.info "[PostProcessingJob] Removing usenet download ##{download.id}"
    removed = download.download_client.adapter.remove_torrent(download.external_id, delete_files: true)
    # A false body or a connection error is not proof the history item is gone.
    # SABnzbd reports success for an id that is already archived.
    unless removed == true
      Rails.logger.warn "[PostProcessingJob] Usenet cleanup was not confirmed for download ##{download.id}"
      return :retry
    end

    Rails.logger.info "[PostProcessingJob] Usenet download removed successfully"

    # SABnzbd history delete with del_files doesn't remove completed storage directories.
    # Remove the empty job directory if it exists under an authorized download root.
    if source_path.present?
      remove_empty_download_job_directory(download, source_path, source_directory: source_directory)
    end
    true
  rescue => e
    Rails.logger.warn "[PostProcessingJob] Usenet cleanup failed for download ##{download.id}: #{e.class}"
    :retry
  end

  def remove_empty_download_job_directory(download, source_path, source_directory: true)
    cleanup_path = source_directory ? source_path : File.dirname(source_path)
    snapshot = FileCopyService.snapshot_source_root(cleanup_path, max_entries: 0)

    authorized_roots = [
      SettingsService.get(:download_local_path, default: "/downloads"),
      SettingsService.get(:download_remote_path),
      download.download_client&.download_path
    ].compact_blank.then { |paths| canonical_download_roots(paths) }
    shared_roots = canonical_download_roots(shared_download_roots(download))
    canonical_source = snapshot.canonical_path.to_s

    return if shared_roots.include?(canonical_source)
    return unless authorized_roots.any? { |root| path_inside_root?(canonical_source, root) }

    if RemoteResult.succeeded?(FileCopyService.remove_source_tree(
      snapshot,
      allow_nonatomic: SettingsService.get(:allow_nonatomic_nfs_directory_publication)
    ))
      Rails.logger.info "[PostProcessingJob] Removed empty download job directory"
    end
  rescue FileCopyService::UnsafePathError, SystemCallError => e
    Rails.logger.debug "[PostProcessingJob] Could not remove download job directory: #{e.class}"
  rescue => e
    Rails.logger.warn "[PostProcessingJob] Unexpected error removing download job directory: #{e.class}"
  end

  def usenet_cleanup_requested?(download)
    SettingsService.get(:remove_completed_usenet_downloads, default: true) &&
      download.download_client&.usenet_client? &&
      download.external_id.present?
  end

  def build_destination_path(book, base_path: nil, language: nil, request: nil, search_result: nil)
    base_path ||= get_base_path(book)
    PathTemplateService.build_destination(
      book,
      base_path: base_path,
      language: language,
      request: request,
      search_result: search_result
    )
  end

  # Flat imports write into the shared output root, so the root must not be
  # recorded as the book's own path when the import produced a single file.
  # Pointing file_path at that file keeps downloads and deletions per-book.
  # A directory replacement owns the folder, including every format inside it.
  def imported_book_path(book, destination)
    return @imported_book_path_override if @imported_book_path_override.present?
    if @replacement_plan&.file?
      return @imported_renamed_files.first if @imported_renamed_files&.one?

      return @replacement_plan.book_path
    end
    return @replacement_plan.book_path if @replacement_plan
    return destination unless PathTemplateService.flat_output?(book)
    return destination unless @imported_renamed_files&.one?

    @imported_renamed_files.first
  end

  def get_base_path(book)
    # Always use Shelfarr's configured output paths.
    # External library paths are from that service's container perspective,
    # not ours, so they cannot drive file operations.
    if book.comicbook?
      SettingsService.get(:comicbook_output_path, default: "/comics")
    elsif book.ebook?
      SettingsService.get(:ebook_output_path, default: "/ebooks")
    else
      SettingsService.get(:audiobook_output_path, default: "/audiobooks")
    end
  end

  def library_id_for(book)
    SettingsService.library_id_for_book(book)
  end

  def import_files(
    source,
    destination,
    book: nil,
    base_path: nil,
    language: nil,
    require_durable: false,
    source_authorization: nil
  )
    unless source.present?
      Rails.logger.error "[PostProcessingJob] Source path is blank - download client may not have reported the path"
      raise "Source path is blank. Check download client configuration and ensure the download completed successfully."
    end

    unless File.exist?(source)
      Rails.logger.error "[PostProcessingJob] Completed download source is not visible"
      if reference_completed_downloads? && File.symlink?(source)
        raise FileCopyService::ReferenceTargetUnavailableError,
          "reference target is not visible yet"
      end

      raise source_path_not_found_message(source)
    end

    source_authorization ||= authorize_import_source(source)
    directory_source = source_authorization.fetch(:directory)
    source_snapshot = source_authorization.fetch(:snapshot)
    @completed_reference_target_roots = []
    @reference_regular_source_root = source_authorization[:reference_regular_source_root]
    @import_source_root = source_snapshot if directory_source
    @import_source_file_snapshot = source_snapshot unless directory_source
    @imported_renamed_files = []
    @imported_source_files = Set.new
    @verified_library_snapshots = Hash.new { |snapshots, path| snapshots[path] = [] }
    @configured_library_directories = []
    @imported_book_path_override = nil
    @replacement_file_override_used = false
    @import_base_path = Pathname(base_path || get_base_path(book)).expand_path
    @defer_source_removal = move_completed_downloads?
    # Reference mode only publishes symlinks; fsync durability of library
    # bytes does not apply and move/usenet cleanup must not require snapshots.
    @require_durable_import = require_durable && !reference_completed_downloads?
    validate_destructive_import_paths!(source_snapshot, destination) if @require_durable_import
    action = {
      "copy" => "Copying",
      "move" => "Moving",
      "hardlink" => "Hardlinking",
      "reference" => "Referencing"
    }.fetch(completed_download_import_mode, "Copying")
    Rails.logger.info "[PostProcessingJob] #{action} library content"
    # Torrent clients leave scene archives packed. Do not open them.
    raise ArchiveOnlyReleaseError if archive_only_torrent_payload?(source)
    validate_ebook_source!(source) if readable_file_import?(book)
    validate_audiobook_source!(source) if book&.audiobook?
    source_cleanup = nil

    if directory_source
      import_directory(source, destination, book: book, base_path: base_path, language: language)
      source_root = @import_source_root
      imported_source_files = @imported_source_files.dup.freeze
      destination_snapshots = @verified_library_snapshots.values.flatten.freeze
      destination_snapshots_by_source = @verified_library_snapshots.each_with_object({}) do |(path, snapshots), indexed|
        indexed[path] = snapshots.dup.freeze
      end.freeze
      if move_completed_downloads?
        imported_file_snapshots = imported_file_cleanup_snapshots(
          source_root,
          imported_source_files,
          destination_snapshots_by_source
        )
        source_cleanup = {
          operation: lambda do
            remove_import_source_tree(
              source_root,
              imported_source_files,
              destination_snapshots,
              imported_file_snapshots: imported_file_snapshots
            )
          end,
          state: directory_move_cleanup_state(
            source_root,
            imported_source_files,
            destination_snapshots,
            imported_file_snapshots
          ),
          source_snapshot: nil
        }
      elsif require_durable
        source_cleanup = {
          operation: -> { destination_snapshots_current?(destination_snapshots) },
          state: nil,
          source_snapshot: nil
        }
      end
    else
      ensure_real_import_directory!(destination)
      import_renamed_file(source, destination, book, language: language)
      source_snapshot = @import_source_file_snapshot
      if source_snapshot && move_completed_downloads?
        destination_snapshot = @verified_library_snapshots.fetch(Pathname(source).expand_path.to_s).sole
        cleanup_state = JSON.generate(
          "source" => FileCopyService.serialize_file_snapshot(source_snapshot),
          "destination" => FileCopyService.serialize_file_snapshot(destination_snapshot)
        )
        source_cleanup = {
          operation: -> { remove_import_source_file(source_snapshot, destination_snapshot) },
          state: cleanup_state,
          source_snapshot: source_snapshot
        }
      elsif require_durable
        destination_snapshot = @verified_library_snapshots.fetch(Pathname(source).expand_path.to_s).sole
        source_cleanup = {
          operation: -> { destination_snapshots_current?([ destination_snapshot ]) },
          state: nil,
          source_snapshot: nil
        }
      end
    end

    apply_configured_library_directory_modes!

    if hardlink_completed_downloads?
      Rails.logger.info(
        "[PostProcessingJob] Hardlink import completed successfully: " \
          "#{@hardlinked_file_count} hardlinked, " \
          "#{@hardlink_fallback_copied_count} copied after unsupported fallback, " \
          "#{@reused_file_count} reused"
      )
    elsif reference_completed_downloads?
      Rails.logger.info(
        "[PostProcessingJob] Reference import completed successfully: " \
          "#{@referenced_file_count} referenced, #{@reused_file_count} reused"
      )
    else
      Rails.logger.info "[PostProcessingJob] #{action} completed successfully"
    end
    source_cleanup
  ensure
    remove_instance_variable(:@defer_source_removal) if instance_variable_defined?(:@defer_source_removal)
    remove_instance_variable(:@import_base_path) if instance_variable_defined?(:@import_base_path)
    remove_instance_variable(:@import_source_root) if instance_variable_defined?(:@import_source_root)
    remove_instance_variable(:@import_source_file_snapshot) if instance_variable_defined?(:@import_source_file_snapshot)
    remove_instance_variable(:@reference_regular_source_root) if instance_variable_defined?(:@reference_regular_source_root)
    remove_instance_variable(:@verified_library_snapshots) if instance_variable_defined?(:@verified_library_snapshots)
    remove_instance_variable(:@configured_library_directories) if instance_variable_defined?(:@configured_library_directories)
    remove_instance_variable(:@require_durable_import) if instance_variable_defined?(:@require_durable_import)
  end

  def authorize_import_source(source)
    stat = File.lstat(source)
    if stat.directory?
      { directory: true, snapshot: FileCopyService.snapshot_source_root(source) }
    elsif stat.file?
      { directory: false, snapshot: FileCopyService.snapshot_source_file(source) }
    else
      raise "Refusing to import non-regular path: #{source}"
    end
  end

  def validate_destructive_import_paths!(source_snapshot, destination)
    source_path = if source_snapshot.is_a?(FileCopyService::SourceRoot)
      source_snapshot.canonical_path
    else
      source_snapshot.canonical_parent_path.join(source_snapshot.path.basename)
    end
    expanded_destination = Pathname(destination).expand_path
    relative_destination = expanded_destination.relative_path_from(@import_base_path)
    canonical_destination = @import_base_path.realpath.join(relative_destination)

    if paths_overlap?(source_path, canonical_destination)
      raise DestructiveImportOverlapError,
        "destructive import destination overlaps the download source"
    end
  rescue ArgumentError
    raise FileCopyService::UnsafePathError,
      "destructive import destination is outside the configured library root"
  end

  def paths_overlap?(left, right)
    left = Pathname(left).expand_path.to_s
    right = Pathname(right).expand_path.to_s
    left == right || left.start_with?("#{right}#{File::SEPARATOR}") ||
      right.start_with?("#{left}#{File::SEPARATOR}")
  end

  def import_directory(source, destination, book:, base_path:, language: nil)
    bundle_plan = audiobook_bundle_import_plan(source, book, base_path: base_path, language: language)
    if bundle_plan
      import_split_audiobook_bundle(bundle_plan)
      return
    end

    ensure_real_import_directory!(destination)

    # Ebook and comic imports ignore hidden names. Audiobook imports keep hidden
    # audio and recognized covers, and leave other dotfiles in the download.
    files = source_manifest_children(source)
    files.reject! { |file| file.start_with?(".") } if readable_file_import?(book)
    Rails.logger.info "[PostProcessingJob] Found #{files.size} files/folders to import"
    files.each do |file|
      source_file = File.join(source, file)

      if readable_file_import?(book)
        import_ebook_directory_entry(source_file, destination, book, language: language)
      else
        import_directory_entry(source_file, destination)
      end
    end
  end

  def audiobook_bundle_import_plan(source, book, base_path:, language: nil)
    return unless book&.audiobook?
    return unless SettingsService.get(:split_audiobook_bundle_imports, default: false)

    AudiobookBundleImportPlanner.call(
      source: source,
      book: book,
      base_path: base_path || get_base_path(book),
      language: language,
      tracked_destination: replacement_tracked_destination
    )
  end

  def replacement_tracked_destination
    return if @replacement_plan.nil? || @replacement_plan.file?

    @replacement_plan.destination
  end

  def import_split_audiobook_bundle(plan)
    Rails.logger.info "[PostProcessingJob] Splitting audiobook bundle into #{plan.entries.size} per-book folders"

    plan.entries.each do |entry|
      ensure_real_import_directory!(entry.destination)
      import_audiobook_bundle_file(entry.source_path, entry.destination)
      import_audiobook_bundle_covers(entry)
    end

    @imported_book_path_override = plan.tracked_entry.destination
  end

  def import_audiobook_bundle_file(source_file, destination)
    destination_file = File.join(destination, File.basename(source_file))
    import_file_without_duplicate_content(source_file, destination_file)
  end

  def import_audiobook_bundle_covers(entry)
    audio_stem = AudiobookBundleImportPlanner.stem_for(entry.source_path)
    entry.sidecar_paths.each do |sidecar|
      next unless AudiobookBundleImportPlanner.cover_file?(
        sidecar,
        audio_stems: [ audio_stem ],
        extensions: AUDIOBOOK_COVER_EXTENSIONS
      )

      import_sidecar_file(sidecar, entry.destination, retry_safe: true)
    end
  end

  def import_ebook_directory_entry(source_file, destination, book, language: nil)
    if File.directory?(source_file) && !File.symlink?(source_file)
      source_manifest_children(source_file).reject { |file| file.start_with?(".") }.each do |file|
        import_ebook_directory_entry(File.join(source_file, file), destination, book, language: language)
      end
    elsif allowed_ebook_import_file?(source_file) && ebook_file?(source_file)
      import_renamed_file(source_file, destination, book, language: language)
    elsif allowed_ebook_import_file?(source_file) && ebook_cover_file?(source_file)
      import_sidecar_file(source_file, destination)
    else
      Rails.logger.info "[PostProcessingJob] Skipping one unsupported ebook import file"
    end
  end

  def readable_file_import?(book)
    book&.ebook? || book&.comicbook?
  end

  def validate_ebook_source!(source)
    unless File.directory?(source)
      if @import_source_file_snapshot.is_a?(FileCopyService::ReferenceSourceSnapshot)
        extension = File.extname(source).delete_prefix(".").downcase
        target = @import_source_file_snapshot.target_snapshot.path.to_s
        return if EBOOK_FILE_EXTENSIONS.include?(extension) &&
          allowed_ebook_import_file?(target, extension: extension)
      end
      return if ebook_file?(source) && allowed_ebook_import_file?(source)

      raise "Unsupported ebook import file type: #{File.basename(source)}"
    end

    supported_ebook_found = false
    unrecognized_fb2 = nil
    ebook_directory_files(source).each do |path|
      extension = path_extension(path)
      next unless ebook_import_candidate?(path, extension)

      if File.symlink?(path) && !reference_source_snapshot(path)
        raise "Unsupported ebook import file type: #{File.basename(path)}"
      end

      if allowed_ebook_import_file?(path, extension: extension)
        supported_ebook_found ||= EBOOK_FILE_EXTENSIONS.include?(extension)
      elsif extension == "fb2"
        unrecognized_fb2 ||= path
      else
        raise "Unsupported ebook import file type: #{File.basename(path)}"
      end
    end

    if unrecognized_fb2 && !supported_ebook_found
      raise "Unsupported ebook import file type: #{File.basename(unrecognized_fb2)}"
    end

    raise "No supported ebook files found in download" unless supported_ebook_found
  end

  def ebook_directory_files(source)
    source_manifest_children(source).reject { |file| file.start_with?(".") }.flat_map do |file|
      path = File.join(source, file)
      File.directory?(path) && !File.symlink?(path) ? ebook_directory_files(path) : path
    end
  end

  def allowed_ebook_import_file?(path, extension: nil)
    extension ||= path_extension(path)
    return false unless ebook_import_candidate?(path, extension)

    if (snapshot = reference_source_snapshot(path)).is_a?(FileCopyService::ReferenceSourceSnapshot)
      target = snapshot.target_snapshot.path.to_s
      return false unless File.file?(target) && !File.symlink?(target)

      return RemoteResult.succeeded?(valid_ebook_import_content?(target, extension))
    end
    return false if File.symlink?(path)
    return false unless File.file?(path)

    RemoteResult.succeeded?(valid_ebook_import_content?(path, extension))
  end

  def valid_ebook_import_content?(path, extension)
    head = nil
    File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
      stat = file.stat
      return false unless stat.file? && stat.size.positive?

      signature_size = extension == "fb2" ? FictionBookSignature::MAX_BYTES : 512
      head = file.read([ signature_size, stat.size ].min)
    end
    return false if executable_file_signature?(head)

    case extension
    when "epub", "cbz"
      head.start_with?("PK\x03\x04")
    when "pdf"
      head.start_with?("%PDF")
    when "mobi", "azw", "azw3"
      head.byteslice(60, 8) == "BOOKMOBI" || head.include?("BOOKMOBI")
    when "cbr"
      head.start_with?("Rar!\x1A\x07\x00") || head.start_with?("Rar!\x1A\x07\x01\x00")
    when "djvu"
      head.start_with?("AT&TFORM") && %w[DJVU DJVM].include?(head.byteslice(12, 4))
    when "fb2"
      FictionBookSignature.matches?(head)
    when "jpg", "jpeg"
      head.start_with?("\xFF\xD8\xFF".b)
    when "png"
      head.start_with?("\x89PNG\r\n\x1A\n".b)
    when "webp"
      head.start_with?("RIFF") && head.byteslice(8, 4) == "WEBP"
    else
      false
    end
  rescue Errno::ENOENT, Errno::EACCES, Errno::ELOOP, Errno::ENXIO, Errno::ENODEV, Errno::ENOTDIR => error
    RemoteResult::Failed.new(error)
  end

  def executable_file_signature?(head)
    head.start_with?("MZ") ||
      head.start_with?("\x7FELF".b) ||
      head.start_with?("\xFE\xED\xFA\xCE".b) ||
      head.start_with?("\xFE\xED\xFA\xCF".b) ||
      head.start_with?("\xCE\xFA\xED\xFE".b) ||
      head.start_with?("\xCF\xFA\xED\xFE".b)
  end

  def import_sidecar_file(source_file, destination, retry_safe: false)
    # All sidecars now use retry-safe reconciliation; retain the keyword for
    # compatibility with bundle planner call sites.
    destination_file = File.join(destination, File.basename(source_file))
    import_file_without_duplicate_content(source_file, destination_file)
  end

  def import_renamed_file(source, destination, book, language: nil)
    override = replacement_file_destination(destination)
    if RemoteResult.failed?(override)
      raise LibraryReplacement::UnreadablePlanError, "replacement file is outside the import directory"
    end

    destination_file = override.presence || renamed_destination_file(source, destination, book, language: language)
    Rails.logger.info "[PostProcessingJob] Applying the configured library filename template"
    destination_file = import_file_without_duplicate_content(source, destination_file)
    @imported_renamed_files << destination_file
    destination_file
  end

  def import_file(source, destination, before_publish: nil)
    if reference_completed_downloads?
      source_snapshot = reference_source_snapshot(source)
      regular_root_snapshot = @reference_regular_source_root unless
        source_snapshot.is_a?(FileCopyService::ReferenceSourceSnapshot)
      FileCopyService.reference_noreplace(
        source,
        destination,
        root: @import_base_path,
        source_root: source_snapshot ? nil : @import_source_root,
        source_snapshot: source_snapshot,
        authorized_root_snapshot: regular_root_snapshot,
        before_publish: before_publish
      )
      @referenced_file_count += 1
    elsif hardlink_completed_downloads?
      begin
        FileCopyService.hardlink_noreplace(
          source,
          destination,
          root: @import_base_path,
          source_root: @import_source_root,
          require_durable: @require_durable_import,
          before_publish: before_publish
        )
        @hardlinked_file_count += 1
      rescue FileCopyService::HardlinkUnsupportedError
        Rails.logger.warn(
          "[PostProcessingJob] Hardlink unavailable for one file; falling back to a retained-source copy"
        )
        FileCopyService.cp_noreplace(
          source,
          destination,
          root: @import_base_path,
          source_root: @import_source_root,
          hardlink_mode: true,
          require_durable: @require_durable_import,
          before_publish: before_publish
        )
        @hardlink_fallback_copied_count += 1
      end
    else
      FileCopyService.cp_noreplace(
        source,
        destination,
        root: @import_base_path,
        source_root: @import_source_root,
        source_snapshot: @import_source_file_snapshot,
        require_durable: @require_durable_import,
        before_publish: before_publish
      )
    end
    destination
  end

  def import_file_without_duplicate_content(source, destination)
    original_destination = destination
    FileCopyService.cleanup_interrupted_copies(
      File.dirname(original_destination),
      root: @import_base_path
    )

    loop do
      destination, already_imported = retry_safe_destination(source, original_destination)
      if already_imported
        # Cancellation of the import that first journaled this path must not
        # delete it while this job is still going to attach it.
        held = LibraryReplacement.share_reused_destination!(destination)
        unless held.is_a?(File)
          raise LibraryReplacement::UnreadablePlanError, "reused library file could not be protected"
        end
        (@reused_destination_locks ||= []) << held

        if hardlink_completed_downloads?
          @reused_file_count += 1
        end
        verify_imported_destination!(
          source,
          destination,
          require_durable: @require_durable_import
        )
        record_imported_source!(source)
        Rails.logger.info "[PostProcessingJob] Reusing one identical previously imported file"
        apply_configured_library_file_mode!(source, destination)
        return destination
      end

      record_published_library_file!(destination)
      proof = nil
      begin
        imported = import_file(
          source,
          destination,
          before_publish: lambda { |publication_proof|
            proof = publication_proof
            record_publication_proof!(destination, publication_proof)
          }
        )
      rescue Errno::EEXIST
        # Another importer won this candidate after retry_safe_destination.
        # Drop this attempt's record of it, then re-run content reconciliation
        # before choosing a suffix.
        forgotten = LibraryReplacement.forget_published_path!(@publication_download, destination, proof: proof)
        unless forgotten == true
          raise LibraryReplacement::UnreadablePlanError, "published library file could not be recorded"
        end

        next
      end
      record_published_library_file!(imported) unless imported == destination
      verify_imported_destination!(source, imported, require_durable: true) if @require_durable_import
      record_imported_source!(source)
      apply_configured_library_file_mode!(source, imported)
      return imported
    end
  end

  def retry_safe_destination(source, destination)
    candidate = destination
    counter = 1

    loop do
      break unless path_occupied?(candidate)

      if reference_completed_downloads?
        if RemoteResult.succeeded?(reference_target_matches?(source, candidate))
          return [ candidate, true ]
        end
      elsif !File.symlink?(candidate) && RemoteResult.succeeded?(same_file_content?(source, candidate))
        unless hardlink_completed_downloads?
          return [ candidate, true ]
        end

        same_source_inode = FileCopyService.same_file_identity?(
          source,
          candidate,
          root: @import_base_path,
          source_root: @import_source_root,
          hardlink_mode: true
        )
        prior_fallback_copy = FileCopyService.secure_library_file_mode?(
          candidate,
          root: @import_base_path
        )
        if RemoteResult.succeeded?(same_source_inode) || RemoteResult.succeeded?(prior_fallback_copy)
          return [ candidate, true ]
        end
      end

      counter += 1
      candidate = duplicate_filename_candidate(destination, counter)
    end

    [ candidate, false ]
  end

  def same_file_content?(source, destination)
    FileCopyService.same_file_content?(
      source,
      destination,
      root: @import_base_path,
      source_root: @import_source_root,
      source_snapshot: @import_source_file_snapshot,
      hardlink_mode: hardlink_completed_downloads?
    )
  end

  def reference_target_matches?(source, destination)
    source_snapshot = reference_source_snapshot(source)
    regular_root_snapshot = @reference_regular_source_root unless
      source_snapshot.is_a?(FileCopyService::ReferenceSourceSnapshot)
    FileCopyService.reference_target_matches?(
      source,
      destination,
      root: @import_base_path,
      source_root: source_snapshot ? nil : @import_source_root,
      source_snapshot: source_snapshot,
      authorized_root_snapshot: regular_root_snapshot
    )
  end

  def verify_imported_destination!(source, destination, require_durable:)
    if reference_completed_downloads?
      unless RemoteResult.succeeded?(reference_target_matches?(source, destination))
        raise Errno::ESTALE, "library reference changed after import"
      end
      return
    end

    snapshot = FileCopyService.verified_library_file_snapshot(
      source,
      destination,
      root: @import_base_path,
      source_root: @import_source_root,
      source_snapshot: @import_source_file_snapshot,
      hardlink_mode: hardlink_completed_downloads?,
      require_durable: require_durable
    )
    raise Errno::ESTALE, "library file changed after import" unless snapshot

    @verified_library_snapshots[Pathname(source).expand_path.to_s] << snapshot
  end

  def import_directory_entry(source, destination)
    stat = File.lstat(source)
    if stat.directory? && !stat.symlink?
      import_audiobook_subdirectory(source, destination)
    elsif audiobook_library_file?(source)
      import_audiobook_leaf(source, destination, stat)
    else
      Rails.logger.info "[PostProcessingJob] Skipping one non-audiobook release file"
    end
  end

  def import_audiobook_subdirectory(source, destination)
    children = source_manifest_children(source)
    return if children.none? { |entry| audiobook_tree_has_library_file?(File.join(source, entry)) }

    nested_destination = File.join(destination, File.basename(source))
    ensure_real_import_directory!(nested_destination)
    children.each do |entry|
      import_directory_entry(File.join(source, entry), nested_destination)
    end
  end

  def import_audiobook_leaf(source, destination, stat)
    if stat.symlink?
      unless reference_completed_downloads? && reference_source_snapshot(source)
        raise "Refusing to import symbolic link: #{source}"
      end
    elsif !stat.file?
      raise "Refusing to import non-regular path: #{source}"
    end

    import_file_without_duplicate_content(source, File.join(destination, File.basename(source)))
  end

  # Keep the creation mode until the import finishes. A folder mode applied
  # while ancestors are still being created can drop the owner's search bit
  # and make the library unreachable before any file is published.
  def ensure_real_import_directory!(path)
    FileCopyService.ensure_directory(path, root: @import_base_path, mode: 0o750)
    @configured_library_directories << path
  end

  def apply_configured_library_directory_modes!
    @configured_library_directories.uniq.each do |path|
      LibraryImportPermissions.apply_directory!(path, root: @import_base_path)
    end
  end

  # Shared inodes are left unchanged by the chmod itself. When a mode was
  # requested, refresh the verified snapshot so move cleanup sees the
  # post-chmod ctime.
  def apply_configured_library_file_mode!(source, destination)
    return if reference_completed_downloads?

    result = LibraryImportPermissions.apply_file!(destination, root: @import_base_path)
    return if RemoteResult.failed?(result)
    return if SettingsService.get(:library_import_file_mode).blank?

    record_post_chmod_library_snapshot!(source, destination)
  end

  def record_post_chmod_library_snapshot!(source, destination)
    return unless defined?(@verified_library_snapshots) && @verified_library_snapshots

    key = Pathname(source).expand_path.to_s
    return unless @verified_library_snapshots.key?(key)

    previous = @verified_library_snapshots[key].last
    return unless previous

    manifest = FileCopyService.library_file_manifest(destination, root: @import_base_path)
    return if RemoteResult.failed?(manifest)
    return unless manifest.is_a?(Array)
    return unless manifest.values_at(0, 1, 2, 3) == previous.manifest.values_at(0, 1, 2, 3)

    @verified_library_snapshots[key][-1] = FileCopyService::SourceFileSnapshot.new(
      path: previous.path,
      parent_path: previous.parent_path,
      canonical_parent_path: previous.canonical_parent_path,
      parent_device: previous.parent_device,
      parent_inode: previous.parent_inode,
      manifest: manifest,
      content_digest: previous.content_digest
    ).freeze
  end

  def move_completed_downloads?
    completed_download_import_mode == "move"
  end

  def hardlink_completed_downloads?
    completed_download_import_mode == "hardlink"
  end

  def reference_completed_downloads?
    completed_download_import_mode == "reference"
  end

  def completed_download_import_mode
    return @completed_download_import_mode if defined?(@completed_download_import_mode)

    @completed_download_import_mode = SettingsService.get(
      :completed_download_import_mode,
      default: "copy"
    ).to_s
  end

  def remove_import_source(source_cleanup)
    return :complete unless source_cleanup

    removed = source_cleanup.fetch(:operation).call
    return :complete if removed == true
    return :retry if removed == :retry
    # A failed directory delete is still in progress. Clearing the claim would
    # abandon a quarantine another worker may be deleting.
    return :retry if source_cleanup.fetch(:source_snapshot).nil? && RemoteResult.failed?(removed)

    source_snapshot = source_cleanup.fetch(:source_snapshot)
    if source_snapshot && RemoteResult.succeeded?(FileCopyService.source_file_quarantined?(source_snapshot))
      :retry
    else
      :retained
    end
  rescue => e
    Rails.logger.warn "[PostProcessingJob] Import-source cleanup failed: #{e.class}"
    :retry
  end

  def remove_import_source_file(source_snapshot, destination_snapshot)
    removed = FileCopyService.remove_source_file(
      source_snapshot,
      destination_snapshot: destination_snapshot
    )
    Rails.logger.warn "[PostProcessingJob] Source file changed; it was retained" unless removed == true
    removed
  end

  def self.remove_persisted_directory_source(payload)
    source_root = FileCopyService.deserialize_source_root(payload.fetch("source_root"))
    destination_snapshots = payload.fetch("destinations").map { |snapshot|
      FileCopyService.deserialize_file_snapshot(snapshot)
    }
    imported_file_snapshots = payload["imported_file_snapshots"]&.map { |pair|
      serialized_destinations = pair["destinations"] || [ pair.fetch("destination") ]
      {
        relative: pair.fetch("relative"),
        source: FileCopyService.deserialize_file_snapshot(pair.fetch("source")),
        destinations: serialized_destinations.map { |snapshot|
          FileCopyService.deserialize_file_snapshot(snapshot)
        }
      }
    }
    new(0).send(
      :remove_import_source_tree,
      source_root,
      payload.fetch("imported_source_files"),
      destination_snapshots,
      imported_file_snapshots: imported_file_snapshots
    )
  end

  def self.resume_persisted_client_cleanup(download, client_cleanup)
    new(download.id).send(
      :cleanup_usenet_download,
      download,
      client_cleanup.fetch("source_path"),
      source_directory: client_cleanup.fetch("source_directory")
    )
  end

  def self.directory_source_quarantine_pending?(payload)
    source_root = FileCopyService.deserialize_source_root(payload.fetch("source_root"))
    FileCopyService.owned_source_tree_quarantined?(source_root)
  end

  def self.usenet_cleanup_confirmed?(outcome)
    outcome == true
  end

  def self.source_quarantine_unresolved?(snapshots)
    Array(snapshots).any? do |snapshot|
      quarantined = FileCopyService.source_file_quarantined?(snapshot)
      return true if RemoteResult.failed?(quarantined)

      quarantined == true
    end
  end

  def self.saved_cleanup_source_snapshots(payload)
    Array(payload["imported_file_snapshots"]).map do |pair|
      FileCopyService.deserialize_file_snapshot(pair.fetch("source"))
    end
  end

  def remove_import_source_tree(
    source_root,
    imported_source_files,
    destination_snapshots,
    imported_file_snapshots: nil
  )
    expected_files = source_root.entries.filter_map do |relative, manifest|
      relative if manifest[2] == :file
    end.sort
    imported_files = imported_source_files.to_a.sort
    unless (imported_files - expected_files).empty?
      Rails.logger.warn(
        "[PostProcessingJob] Imported files are absent from the source snapshot; the source directory was retained"
      )
      return false
    end

    unimported_files = expected_files - imported_files
    destination_current = destination_snapshots_current?(destination_snapshots)
    # A library mount that cannot be opened is not a changed import.
    if RemoteResult.failed?(destination_current)
      Rails.logger.warn(
        "[PostProcessingJob] Imported library files could not be verified; source cleanup will be retried"
      )
      return :retry
    end
    unless destination_current
      return retain_changed_import_source(imported_file_snapshots) if imported_file_snapshots

      return retain_directory_source(
        source_root,
        "An imported library file changed; the source directory was retained"
      )
    end

    if unimported_files.empty?
      removed = FileCopyService.remove_source_tree(
        source_root,
        allow_nonatomic: SettingsService.get(:allow_nonatomic_nfs_directory_publication)
      )
      return retain_directory_source(source_root, "Source directory was retained") if removed == false

      Rails.logger.warn "[PostProcessingJob] Source directory was retained" unless removed == true
      return removed
    end

    # Ebook and comic imports skip files they will not publish. Move still has
    # to drop the bytes that were published; the skipped files stay here.
    return false if imported_files.empty?
    return false if imported_file_snapshots.blank?

    saved_files = imported_file_snapshots.map { |pair| pair.fetch(:relative) }.sort
    unless saved_files == imported_files
      Rails.logger.warn(
        "[PostProcessingJob] Imported source snapshots do not match the download; the source directory was retained"
      )
      return false
    end

    Rails.logger.warn(
      "[PostProcessingJob] Source directory contains files that were not imported; removing only the imported files"
    )
    remove_saved_imported_files(imported_file_snapshots)
  end

  def retain_changed_import_source(imported_file_snapshots)
    if imported_file_snapshots.blank?
      Rails.logger.warn(
        "[PostProcessingJob] An imported library file changed; the source directory was retained"
      )
      return false
    end

    outcome = remove_saved_imported_files(imported_file_snapshots)
    return outcome if outcome == :retry || outcome == true || RemoteResult.failed?(outcome)
    return :retry if self.class.source_quarantine_unresolved?(
      imported_file_snapshots.map { |pair| pair.fetch(:source) }
    )

    Rails.logger.warn(
      "[PostProcessingJob] An imported library file changed; the source directory was retained"
    )
    false
  end

  def remove_saved_imported_files(imported_file_snapshots)
    retry_later = false
    retained = false

    # An earlier retain must not skip a later file still sitting in quarantine.
    imported_file_snapshots.each do |pair|
      removed = remove_verified_source_file(pair.fetch(:source), pair.fetch(:destinations))
      next if removed == true
      if RemoteResult.failed?(removed) && removed.error.is_a?(Errno::ENOENT) &&
          FileCopyService.source_parent_missing?(pair.fetch(:source)) == true
        next
      end

      quarantined = FileCopyService.source_file_quarantined?(pair.fetch(:source))
      if RemoteResult.succeeded?(quarantined) || RemoteResult.failed?(removed) || RemoteResult.failed?(quarantined)
        retry_later = true
        next
      end

      retained = true
    end

    Rails.logger.warn "[PostProcessingJob] Imported source file changed; it was retained" if retained
    return :retry if retry_later

    retained ? false : true
  end

  # A shared cover is copied into each split book folder. Every copy has to
  # still match before that one source file is removed.
  def remove_verified_source_file(source_snapshot, destinations)
    return false if destinations.empty?

    FileCopyService.remove_source_file(source_snapshot, destination_snapshots: destinations)
  end

  def client_cleanup_pending?(cleanup_state)
    return false if cleanup_state.blank?

    payload = JSON.parse(cleanup_state)
    payload.is_a?(Hash) && payload.key?("client_cleanup")
  end

  def imported_file_cleanup_snapshots(source_root, imported_source_files, destination_snapshots_by_source)
    expected_files = source_root.entries.filter_map do |relative, manifest|
      relative if manifest[2] == :file
    end
    return nil if (expected_files - imported_source_files.to_a).empty?
    return nil if imported_source_files.empty?

    imported_source_files.to_a.sort.map do |relative|
      source_path = source_root.path.join(relative).expand_path
      snapshots = destination_snapshots_by_source[source_path.to_s]
      return nil unless snapshots&.any?

      {
        relative: relative,
        source: FileCopyService.snapshot_source_file(source_path.to_s, source_root: source_root),
        destinations: snapshots
      }
    end
  end

  def directory_move_cleanup_state(source_root, imported_source_files, destination_snapshots, imported_file_snapshots)
    JSON.generate(
      "source_root" => FileCopyService.serialize_source_root(source_root),
      "imported_source_files" => imported_source_files.to_a,
      "destinations" => destination_snapshots.map { |snapshot|
        FileCopyService.serialize_file_snapshot(snapshot)
      },
      "imported_file_snapshots" => imported_file_snapshots&.map { |pair|
        {
          "relative" => pair.fetch(:relative),
          "source" => FileCopyService.serialize_file_snapshot(pair.fetch(:source)),
          "destinations" => pair.fetch(:destinations).map { |snapshot|
            FileCopyService.serialize_file_snapshot(snapshot)
          }
        }
      }
    )
  end

  def with_pending_client_cleanup(cleanup_state, source_path, source_directory)
    payload = JSON.parse(cleanup_state)
    return cleanup_state unless payload["imported_file_snapshots"]

    payload["client_cleanup"] = {
      "source_path" => source_path,
      "source_directory" => source_directory
    }
    JSON.generate(payload)
  end

  def retain_directory_source(source_root, message)
    restored = FileCopyService.restore_owned_source_tree(
      source_root,
      allow_nonatomic: SettingsService.get(:allow_nonatomic_nfs_directory_publication)
    )
    case restored
    when :absent, :restored
      Rails.logger.warn "[PostProcessingJob] #{message}"
      false
    else
      Rails.logger.warn "[PostProcessingJob] Owned source quarantine remains; source cleanup will retry"
      :retry
    end
  end

  def destination_snapshots_current?(snapshots)
    snapshots.each do |snapshot|
      current = FileCopyService.file_snapshot_current?(snapshot, require_durable: true)
      return current if RemoteResult.failed?(current)
      return false unless current
    end
    true
  end

  def clear_source_cleanup_state(download, cleanup_state)
    Download.clear_post_processing_cleanup!(download.id, cleanup_state)
  end

  def source_manifest_children(directory)
    return Dir.children(directory).sort unless @import_source_root

    relative_directory = Pathname(directory).expand_path.relative_path_from(@import_source_root.path)
    if relative_directory.to_s != "."
      manifest = @import_source_root.entries[relative_directory.to_s]
      unless manifest && manifest[2] == :directory
        raise FileCopyService::UnsafePathError, "source directory is absent from the immutable manifest"
      end
    end

    @import_source_root.entries.keys.filter_map do |relative|
      path = Pathname(relative)
      path.basename.to_s if path.dirname == relative_directory
    end.uniq.sort
  rescue ArgumentError
    raise FileCopyService::UnsafePathError, "source directory escaped the immutable manifest"
  end

  def record_imported_source!(source)
    record_reference_target_root!(source) if reference_completed_downloads?
    return unless @import_source_root

    relative = Pathname(source).expand_path.relative_path_from(@import_source_root.path)
    manifest = @import_source_root.entries[relative.to_s]
    unless manifest && manifest[2].in?([ :file, :reference ])
      raise FileCopyService::UnsafePathError, "imported source is absent from the immutable manifest"
    end

    @imported_source_files << relative.to_s
  rescue ArgumentError
    raise FileCopyService::UnsafePathError, "imported source escaped the immutable manifest"
  end

  def record_reference_target_root!(source)
    snapshot = reference_source_snapshot(source)
    root = if snapshot.is_a?(FileCopyService::ReferenceSourceSnapshot)
      FileCopyService::ReferenceRootSnapshot.new(
        path: snapshot.authorized_root,
        device: snapshot.authorized_root_device,
        inode: snapshot.authorized_root_inode
      ).freeze
    else
      @reference_regular_source_root
    end
    @completed_reference_target_roots << root if root.present?
    @completed_reference_target_roots.uniq!
  end

  def validate_completed_reference_target_roots!
    @completed_reference_target_roots.each do |root|
      FileCopyService.validate_reference_root_snapshot!(root)
    end
  end

  def reference_source_snapshot(source)
    expanded = Pathname(source).expand_path
    if @import_source_file_snapshot && expanded == @import_source_file_snapshot.path
      return @import_source_file_snapshot
    end
    return unless @import_source_root&.reference_snapshots

    relative = expanded.relative_path_from(@import_source_root.path).to_s
    @import_source_root.reference_snapshots[relative]
  rescue ArgumentError => error
    RemoteResult::Failed.new(error)
  end

  def renamed_destination_file(source, destination, book, language: nil)
    extension = File.extname(source)
    new_filename = if book
      PathTemplateService.build_filename(book, extension, language: language)
    else
      File.basename(source)
    end
    destination_file = File.join(destination, new_filename)

    destination_file
  end

  def ebook_file?(path)
    EBOOK_FILE_EXTENSIONS.include?(path_extension(path))
  end

  def archive_only_torrent_payload?(source)
    return false unless @publication_download&.download_type == "torrent"

    files = regular_payload_files(source)
    return false if files.empty?
    return false unless files.any? { |path| archive_file_extension?(path) }

    files.all? { |path| archive_file_extension?(path) || archive_sidecar_extension?(path) }
  end

  def regular_payload_files(source)
    stat = File.lstat(source)
    return [] unless stat.directory? || stat.file?

    paths = stat.directory? ? ebook_directory_files(source) : [ source ]
    paths.select { |path| File.lstat(path).file? }
  end

  def archive_file_extension?(path)
    ARCHIVE_FILE_EXTENSIONS.include?(path_extension(path))
  end

  def archive_sidecar_extension?(path)
    ARCHIVE_SIDECAR_EXTENSIONS.include?(path_extension(path))
  end

  def validate_audiobook_source!(source)
    return unless File.directory?(source) && !File.symlink?(source)
    return if audiobook_audio_descendant?(source)

    raise "No supported audiobook files found in download"
  end

  def audiobook_audio_descendant?(source)
    stat = File.lstat(source)
    if stat.directory? && !stat.symlink?
      source_manifest_children(source).any? { |entry| audiobook_audio_descendant?(File.join(source, entry)) }
    else
      audiobook_audio_file?(source)
    end
  end

  def audiobook_tree_has_library_file?(source)
    stat = File.lstat(source)
    if stat.directory? && !stat.symlink?
      source_manifest_children(source).any? { |entry| audiobook_tree_has_library_file?(File.join(source, entry)) }
    else
      audiobook_library_file?(source)
    end
  end

  def audiobook_library_file?(path)
    audiobook_audio_file?(path) || audiobook_cover_file?(path) || aaxc_voucher_file?(path)
  end

  # Audible cannot decrypt an AAXC file without the same-stem voucher.
  def aaxc_voucher_file?(path)
    return false unless path_extension(path) == "voucher"

    stem = AudiobookBundleImportPlanner.stem_for(path)
    directory = File.dirname(path.to_s)
    source_manifest_children(directory).any? do |entry|
      candidate = File.join(directory, entry)
      next if File.directory?(candidate)

      AudiobookBundleImportPlanner.extension_for(candidate) == "aaxc" &&
        AudiobookBundleImportPlanner.stem_for(candidate) == stem
    end
  end

  def audiobook_audio_file?(path)
    AudiobookBundleImportPlanner.audio_file?(path)
  end

  def audiobook_cover_file?(path)
    return false unless AUDIOBOOK_COVER_EXTENSIONS.include?(path_extension(path))

    AudiobookBundleImportPlanner.cover_file?(
      path,
      audio_stems: sibling_audio_stems(path),
      extensions: AUDIOBOOK_COVER_EXTENSIONS
    )
  end

  def sibling_audio_stems(path)
    directory = File.dirname(path.to_s)
    source_manifest_children(directory).filter_map do |entry|
      candidate = File.join(directory, entry)
      next if File.directory?(candidate)
      next unless audiobook_audio_file?(candidate)

      AudiobookBundleImportPlanner.stem_for(candidate)
    end
  end

  def ebook_cover_file?(path)
    AudiobookBundleImportPlanner.cover_file?(
      path,
      audio_stems: [],
      extensions: EBOOK_COVER_EXTENSIONS
    )
  end

  def ebook_import_candidate?(path, extension = nil)
    extension ||= path_extension(path)
    EBOOK_FILE_EXTENSIONS.include?(extension) || ebook_cover_file?(path)
  end

  def path_extension(path)
    File.extname(path.to_s).delete_prefix(".").downcase
  end

  def handle_duplicate_filename(path)
    counter = 1
    new_path = path
    while path_occupied?(new_path)
      counter += 1
      new_path = duplicate_filename_candidate(path, counter)
    end
    new_path
  end

  def replacing_verified_library_file?(download, book, imported_path)
    return false unless download.replace_library_file?
    return false if imported_path.blank? || book.file_path.blank?
    return false if SafeLibraryDeletionService.overlapping_library_paths?(imported_path, book.file_path)

    true
  end

  def prepare_library_replacement!(download, book, canonical_destination, source_path, language:)
    # The lock covers retirement and the new plan together. It is not held
    # across the file copy that follows this method.
    LibraryReplacement.with_book_lock(book) do
      existing = LibraryReplacement.load(download)
      return existing if RemoteResult.failed?(existing) || existing.is_a?(LibraryReplacement::Plan)

      previous_path = book.file_path.to_s
      return if previous_path.blank?

      released = LibraryReplacement.release_conflicting_plans!(
        book,
        artifact_id: download.search_result_id,
        except_download_id: download.id
      )
      return released if RemoteResult.failed?(released)
      unless released == true
        raise LibraryReplacement::UnreadablePlanError, "an earlier replacement could not be removed"
      end

      layout, extension = incoming_replacement_layout(
        book,
        canonical_destination,
        previous_path,
        source_path
      )
      return layout if RemoteResult.failed?(layout)

      adopted = LibraryReplacement.adopt!(download, book, layout: layout)
      return adopted if RemoteResult.failed?(adopted) || adopted.is_a?(LibraryReplacement::Plan)

      destination, book_path = choose_post_processing_replacement(
        book,
        canonical_destination,
        previous_path,
        layout,
        extension,
        language
      )
      return destination if RemoteResult.failed?(destination)

      LibraryReplacement.persist!(
        download,
        previous_path: previous_path,
        destination: destination,
        book_path: book_path,
        layout: layout
      )
    end
  end

  def import_directory_for_replacement(canonical_destination, plan)
    return canonical_destination unless plan.is_a?(LibraryReplacement::Plan)

    @replacement_plan = plan
    @replacement_file_override_used = false
    if plan.file?
      @replacement_file_path = plan.destination
      File.dirname(plan.destination)
    else
      @replacement_file_path = nil
      plan.destination
    end
  end

  # A flat library can hold one renamed file or an isolated folder. Several
  # media files in one release share that folder so every format stays owned.
  # The previous copy's extension describes that copy, not the incoming bytes.
  def incoming_replacement_layout(book, canonical_destination, previous_path, source_path)
    flat_file = flat_single_file_target?(book, canonical_destination, previous_path)
    return flat_file if RemoteResult.failed?(flat_file)
    return [ "directory", nil ] unless flat_file

    directory = directory_source?(source_path)
    return directory if RemoteResult.failed?(directory)
    return [ "directory", nil ] if directory && !readable_file_import?(book)
    if directory
      multiple = multiple_incoming_media_files?(source_path)
      return multiple if RemoteResult.failed?(multiple)
      return [ "directory", nil ] if multiple
    end

    extension = incoming_media_extension(book, source_path)
    return extension if RemoteResult.failed?(extension)
    extension = File.extname(previous_path) if extension.blank?
    [ "file", extension ]
  end

  def flat_single_file_target?(book, canonical_destination, previous_path)
    return false unless PathTemplateService.flat_output?(book)

    root = Pathname(get_base_path(book)).expand_path
    return false unless Pathname(canonical_destination).expand_path == root

    file = Pathname(previous_path).expand_path
    return false unless file.parent == root
    return false if File.directory?(previous_path) && !File.symlink?(previous_path)

    true
  rescue ArgumentError, SystemCallError => error
    RemoteResult::Failed.new(error)
  end

  def multiple_incoming_media_files?(source_path)
    count = 0
    ebook_directory_files(source_path).each do |path|
      next unless replacement_ebook_file?(path)

      count += 1
      return true if count > 1
    end
    false
  rescue SystemCallError => error
    RemoteResult::Failed.new(error)
  end

  def replacement_ebook_file?(path)
    return false if File.symlink?(path) || !ebook_file?(path)

    path_extension(path) != "fb2" || allowed_ebook_import_file?(path, extension: "fb2")
  end

  def directory_source?(path)
    File.directory?(path) && !File.symlink?(path)
  rescue SystemCallError => error
    RemoteResult::Failed.new(error)
  end

  def incoming_media_extension(book, source_path)
    directory = directory_source?(source_path)
    return directory if RemoteResult.failed?(directory)
    return File.extname(source_path).presence unless directory

    ebook_directory_files(source_path).each do |path|
      return File.extname(path) if replacement_ebook_file?(path)
    end
    nil
  rescue SystemCallError => error
    RemoteResult::Failed.new(error)
  end

  def choose_post_processing_replacement(book, canonical_destination, previous_path, layout, extension, language)
    if layout == "file"
      filename = PathTemplateService.build_filename(
        book,
        extension.presence || File.extname(previous_path),
        language: language
      )
      candidate = File.join(canonical_destination, filename)
      isolated = unused_replacement_destination(candidate, previous_path)
      return [ isolated, isolated ]
    end

    flat_root = flat_output_root?(book, canonical_destination)
    return flat_root if RemoteResult.failed?(flat_root)

    destination = flat_root ? flat_replacement_folder(book, canonical_destination, language) : canonical_destination
    isolated = unused_replacement_destination(destination, previous_path)
    [ isolated, isolated ]
  end

  def flat_output_root?(book, canonical_destination)
    return false unless PathTemplateService.flat_output?(book)

    Pathname(canonical_destination).expand_path == Pathname(get_base_path(book)).expand_path
  rescue ArgumentError, SystemCallError => error
    RemoteResult::Failed.new(error)
  end

  def flat_replacement_folder(book, root, language)
    named = PathTemplateService.build_filename(book, ".m4b", language: language)
    stem = File.basename(named, ".m4b")
    stem = "Unknown" if stem.blank?
    File.join(root, stem)
  end

  def release_reused_destination_locks!
    Array(@reused_destination_locks).each do |lock|
      LibraryReplacement.release_destination_lock(lock)
    end
  ensure
    @reused_destination_locks = nil
  end

  def record_published_library_file!(path)
    recorded = LibraryReplacement.record_published_path!(@publication_download, path)
    return if recorded == true

    raise LibraryReplacement::UnreadablePlanError, "published library file could not be recorded"
  end

  def record_publication_proof!(path, proof)
    recorded = LibraryReplacement.record_publication_proofs!(@publication_download, path => proof)
    return if recorded == true

    raise LibraryReplacement::UnreadablePlanError, "published library file could not be recorded"
  end

  def replacement_file_destination(directory)
    return if @replacement_file_override_used || @replacement_file_path.blank?

    file = Pathname(@replacement_file_path).expand_path
    return unless file.parent == Pathname(directory).expand_path

    @replacement_file_override_used = true
    file.to_s
  rescue ArgumentError => error
    RemoteResult::Failed.new(error)
  end

  def unused_replacement_destination(destination, existing_path)
    candidate = destination
    counter = 1
    while replacement_destination_conflicts?(candidate, existing_path)
      counter += 1
      raise Errno::ENAMETOOLONG, destination if counter > 100

      candidate = duplicate_filename_candidate(destination, counter)
    end
    candidate
  end

  def replacement_destination_conflicts?(candidate, existing_path)
    path_occupied?(candidate) ||
      SafeLibraryDeletionService.overlapping_library_paths?(candidate, existing_path)
  end

  def duplicate_filename_candidate(path, counter)
    dir = File.dirname(path)
    ext = File.extname(path)
    base = File.basename(path, ext)
    suffix = " (#{counter})"
    available_base_bytes = MAX_FILENAME_BYTES - suffix.bytesize - ext.bytesize
    raise Errno::ENAMETOOLONG, path if available_base_bytes.negative?

    base = truncate_to_bytes(base, available_base_bytes)
    File.join(dir, "#{base}#{suffix}#{ext}")
  end

  def truncate_to_bytes(value, maximum_bytes)
    return value if value.bytesize <= maximum_bytes

    truncated = value.byteslice(0, maximum_bytes).to_s
    truncated.valid_encoding? ? truncated : truncated.scrub("")
  end

  def path_occupied?(path)
    File.exist?(path) || File.symlink?(path)
  end

  # Remap paths from download client (host) to container paths.
  # Builds a list of candidate paths and returns the first one that exists on disk.
  # This handles different client configurations (with/without category, with/without
  # per-client download_path) without requiring a single "correct" configuration.
  def remap_download_path(path, download)
    if path.blank?
      refreshed = refresh_download_path_from_client(download)
      path = refreshed.to_s if refreshed.is_a?(String)
    end

    if path.blank?
      Rails.logger.warn "[PostProcessingJob] Download path is blank - download client didn't report a path"
      return { path: path, authorized_roots: [] }
    end

    Rails.logger.info "[PostProcessingJob] Resolving the download client path"

    candidates = build_path_candidates(path, download)
    parent_path = parent_directory_for_file_source(path, download)
    if parent_path.present?
      filename = File.basename(normalize_path_separators(path))
      candidates.concat(build_path_candidates(parent_path, download).map do |candidate|
        candidate.merge(path: File.join(candidate[:path], filename))
      end)
    end
    candidates = deduplicate_path_candidates(candidates)

    candidates.each do |candidate|
      next if candidate[:path].blank?

      if File.exist?(candidate[:path])
        Rails.logger.info "[PostProcessingJob] Path resolved via #{candidate[:strategy]}"
        return candidate
      end
    end

    Rails.logger.warn(
      "[PostProcessingJob] No remapped path exists on disk; tried #{candidates.size} strategies"
    )

    best_guess = candidates.find { |c| c[:path].present? }
    best_guess || { path: path, authorized_roots: [] }
  end

  def refresh_download_path_from_client(download)
    return if download.external_id.blank?

    client = download.download_client
    return unless client&.enabled?

    info = client.adapter.torrent_info(download.external_id)
    return unless info&.completed?

    path = info&.download_path.to_s
    return if path.blank?

    download.update!(download_path: path)
    path
  rescue DownloadClients::Base::Error => e
    Rails.logger.warn(
      "[PostProcessingJob] Could not refresh blank download path from client for download ##{download.id}: #{e.class}"
    )
    RemoteResult::Failed.new(e)
  end

  def build_path_candidates(path, download)
    candidates = []
    normalized_path = normalize_path_separators(path)
    remote_path = normalize_path_separators(SettingsService.get(:download_remote_path))
    local_path = normalize_path_separators(SettingsService.get(:download_local_path, default: "/downloads"))
    categories = category_path_variants(download.download_client&.category)
    client_download_path = normalize_path_separators(download.download_client&.download_path)
    basename = File.basename(normalized_path)
    original_path_roots = [ local_path, remote_path, client_download_path ].compact_blank

    # 1. Global remote_path → local_path prefix replacement
    if remote_path.present? && path_prefix_match?(normalized_path, remote_path)
      candidates << {
        strategy: "global_prefix_remap",
        path: replace_path_prefix(normalized_path, remote_path, local_path),
        authorized_roots: [ local_path ]
      }
    end

    # 1b. Per-client download_path → local_path prefix replacement.
    # Users often store the torrent client's host path on the client record and
    # leave download_remote_path blank. Treat that value as a remap prefix so
    # nested completed downloads stay visible on the container mount.
    if client_download_path.present? &&
        local_path.present? &&
        remote_path.blank? &&
        !path_prefix_match?(client_download_path, local_path) &&
        !Dir.exist?(client_download_path) &&
        !File.exist?(normalized_path) &&
        path_prefix_match?(normalized_path, client_download_path)
      candidates << {
        strategy: "client_prefix_remap",
        path: replace_path_prefix(normalized_path, client_download_path, local_path),
        authorized_roots: [ local_path ]
      }
    end

    # 2. local_path/category/basename — most common torrent client layout
    categories.each do |category|
      candidates << {
        strategy: "local_path_with_category",
        path: File.join(local_path, category, basename),
        authorized_roots: [ local_path ]
      }
    end

    # 3. Category-aware sibling remap — when remote_path points to a sibling folder
    #    e.g., remote=/mnt/Torrents/Completed, path=/mnt/Torrents/shelfarr/File
    if remote_path.present?
      categories.each do |category|
        marker = "/#{category}/"
        next unless normalized_path.include?(marker)

        category_idx = normalized_path.index(marker)
        remote_base = normalized_path[0...category_idx]
        relative_after_base = normalized_path[(category_idx)..]

        if remote_base == File.dirname(remote_path)
          candidates << {
            strategy: "category_sibling_remap",
            path: File.join(File.dirname(local_path), relative_after_base),
            authorized_roots: [ File.dirname(local_path) ]
          }
        end
      end
    end

    if client_download_path.present?
      candidates << {
        strategy: "client_download_path",
        path: File.join(client_download_path, basename),
        authorized_roots: [ client_download_path ]
      }
    end

    # 5. local_path/basename (no category)
    candidates << {
      strategy: "local_path_basename",
      path: File.join(local_path, basename),
      authorized_roots: [ local_path ]
    }

    # 6. Original path as-is (works when download client runs in the same filesystem)
    candidates << {
      strategy: "original_path",
      path: path,
      authorized_roots: original_path_roots
    }

    candidates
  end

  def normalize_path_separators(path)
    path.to_s.tr("\\", "/") if path.present?
  end

  # Clients such as SABnzbd report a single-file release as the file itself.
  # Remap through the parent job folder so category/basename strategies still
  # find the reported file. Skip parents that are shared download roots
  # (category or configured mount) so we never import an entire queue folder.
  def parent_directory_for_file_source(path, download)
    normalized_path = normalize_path_separators(path)
    return unless completed_download_file_leaf?(File.basename(normalized_path))

    parent = File.dirname(normalized_path)
    return if generic_path_leaf?(parent)

    parent_name = File.basename(parent)
    return if generic_path_leaf?(parent_name)
    return if shared_download_leaf?(parent_name, download)

    parent
  end

  def completed_download_file_leaf?(name)
    extension = File.extname(name.to_s).delete_prefix(".").downcase
    COMPLETED_DOWNLOAD_FILE_EXTENSIONS.include?(extension)
  end

  def generic_path_leaf?(value)
    value.blank? || value == "." || value == "/" || value == File::SEPARATOR
  end

  def shared_download_leaf?(name, download)
    category_path_variants(download.download_client&.category).any? { |category| category.casecmp?(name) } ||
      shared_download_roots(download).any? do |root|
        File.basename(normalize_path_separators(root)).casecmp?(name)
      end
  end

  def path_prefix_match?(path, prefix)
    return false unless path.start_with?(prefix)

    path.length == prefix.length || prefix.end_with?("/") || path[prefix.length] == "/"
  end

  def replace_path_prefix(path, remote_path, local_path)
    suffix = path.delete_prefix(remote_path).sub(%r{\A/+}, "")
    suffix.present? ? File.join(local_path, suffix) : local_path
  end

  def deduplicate_path_candidates(candidates)
    seen = {}

    candidates.select do |candidate|
      path = candidate[:path]
      next true if path.blank?
      next false if seen.key?(path)

      seen[path] = true
      true
    end
  end

  def source_path_not_found_message(source)
    "Source path not found. Verify path remapping settings " \
      "(download_remote_path/download_local_path) match your container mount points."
  end

  def track_request_event(request, event_type, download: nil, message: nil, level: :info, details: {})
    RequestEvent.record!(
      request: request,
      download: download,
      event_type: event_type,
      source: self.class.name,
      message: message,
      level: level,
      details: details
    )
  end

  def sanitize_filename(name)
    name
      .gsub(/[<>:"\/\\|?*]/, "")
      .gsub(/[\x00-\x1f]/, "")
      .strip
      .gsub(/\s+/, " ")
      .truncate(100, omission: "")
  end

  def trigger_library_scan(book)
    lib_id = library_id_for(book)
    return unless lib_id.present?

    LibraryPlatformClient.scan_library(lib_id)
    AudiobookshelfLibrarySyncJob.schedule_post_scan_refresh!
    Rails.logger.info "[PostProcessingJob] Triggered library scan for book ##{book.id}"
  rescue LibraryPlatformClient::Error => e
    Rails.logger.warn "[PostProcessingJob] Library scan failed for book ##{book.id}: #{e.class}"
    # Non-fatal - the library platform will pick up files on next auto-scan.
  end
end
