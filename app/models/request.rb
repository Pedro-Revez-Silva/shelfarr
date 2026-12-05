require "digest"
require "uri"

class Request < ApplicationRecord
  class CancellationBlockedError < StandardError; end
  class SearchRefreshBlockedError < StandardError; end

  UPLOAD_FULFILLABLE_STATUSES = %w[
    pending
    searching
    awaiting_purchase
    not_found
    downloading
  ].freeze

  DIRECT_RECOVERY_COLUMNS = %w[
    direct_reservation_token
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

  CREATED_VIA_VALUES = %w[web api telegram hardcover].freeze
  REQUEST_SCOPE_VALUES = %w[single collection].freeze
  MANUAL_MAGNET_GUID_PREFIX = "manual-magnet"
  MANUAL_NZB_GUID_PREFIX = "manual-nzb"
  LIBRARY_FILE_REPLACEMENT_PROMPT = "Replace the existing library file? The current file stays until the new download imports successfully. A failed download leaves it unchanged."

  belongs_to :book
  belongs_to :user
  has_many :request_events, dependent: :destroy
  has_many :downloads, dependent: :destroy
  has_many :search_results, dependent: :destroy
  has_many :store_offers, dependent: :destroy
  has_many :uploads, dependent: :destroy

  before_destroy :prevent_destroy_during_active_acquisition, prepend: true

  SHOW_PAGE_BROADCAST_ATTRIBUTES = %w[
    attention_needed
    completed_at
    issue_description
    next_retry_at
    retry_count
    status
  ].freeze

  enum :status, {
    pending: 0,
    searching: 1,
    not_found: 2,
    downloading: 3,
    processing: 4,
    completed: 5,
    failed: 6,
    awaiting_purchase: 7
  }

  before_validation :set_default_language, on: :create
  before_save :clear_search_claim_when_not_searching
  after_update_commit :broadcast_show_refresh_later_if_needed

  validates :status, presence: true
  validates :created_via, presence: true, inclusion: { in: CREATED_VIA_VALUES }
  validates :request_scope, presence: true, inclusion: { in: REQUEST_SCOPE_VALUES }

  ACTIVE_STATUSES = %w[pending searching downloading processing].freeze
  OPEN_STATUSES = [ *ACTIVE_STATUSES, "awaiting_purchase" ].freeze
  SEARCH_REFRESHABLE_STATUSES = %w[
    pending
    searching
    awaiting_purchase
    not_found
    failed
  ].freeze
  SEARCH_REFRESH_BLOCKING_DOWNLOAD_STATUSES = %w[queued downloading paused].freeze

  scope :active, -> { where(status: ACTIVE_STATUSES) }
  scope :open, -> { where(status: OPEN_STATUSES) }
  scope :needs_attention, -> { where(attention_needed: true) }
  scope :retry_due, -> { not_found.where("next_retry_at <= ?", Time.current) }
  scope :for_user, ->(user) { where(user: user) }
  scope :processable, -> { pending.order(created_at: :asc) }
  scope :with_issues, -> { where(attention_needed: true).or(where(status: :failed)) }

  def active?
    status.in?(ACTIVE_STATUSES)
  end

  def open?
    status.in?(OPEN_STATUSES)
  end

  def mark_for_attention!(description, **attributes)
    self.class.transaction do
      update!(attributes.merge(attention_needed: true, issue_description: description))
      track_diagnostic("attention_flagged", message: description, level: :warn)
    end
    NotificationService.request_attention(self)
  end

  def mark_for_attention_after_idle_failure!(description)
    mark_for_attention!(description, **attention_status_after_idle_failure)
  end

  def clear_attention!
    update!(attention_needed: false, issue_description: nil)
  end

  def complete!
    update!(
      status: :completed,
      completed_at: Time.current,
      attention_needed: false,
      issue_description: nil
    )
    # A finished import no longer needs the client id, including a leftover
    # post-processing owner from older successful jobs. Cleanup and direct
    # recovery still hold it until they finish.
    release_completed_external_ids!(release_import_owner: true)
    ActivityTracker.track("request.completed", trackable: self, user: user)
  end

  def schedule_retry!
    max_retries = SettingsService.get(:max_retries)

    with_lock do
      if retry_count >= max_retries
        mark_for_attention!(
          "Maximum retry attempts (#{max_retries}) exceeded. Manual intervention required.",
          status: :not_found,
          retry_count: retry_count + 1
        )
        return false
      end

      base_delay_hours = SettingsService.get(:retry_base_delay_hours)
      max_delay_days = SettingsService.get(:retry_max_delay_days)
      max_delay_hours = max_delay_days * 24

      # Exponential backoff: base * 2^retry_count, capped at max
      delay_hours = [ base_delay_hours * (2 ** retry_count), max_delay_hours ].min

      increment!(:retry_count)
      update!(
        status: :not_found,
        next_retry_at: Time.current + delay_hours.hours
      )
    end
    true
  end

  def requeue!
    with_search_transition_lock do
      queue_fresh_search_under_lock!(next_retry_at: nil)
    end
  end

  # Discard provider-owned search data and invalidate every in-flight search
  # before a replacement job is enqueued. Manual results remain available.
  def refresh_search!
    with_acquisition_transition_lock do
      unless search_refresh_allowed?
        raise SearchRefreshBlockedError, search_refresh_blocked_message
      end

      queue_fresh_search_under_lock!
      search_results
        .where.not(source: SearchResult::MANUAL_SOURCES)
        .where.not(status: :selected)
        .destroy_all
      store_offers.destroy_all
    end
  end

  # A worker can be killed after atomically claiming a pending request but
  # before publishing results. Completed searches clear search_claimed_at even
  # when their user-facing status remains searching for manual review. Recheck
  # that explicit lease while holding the same generation transition lock used
  # by SearchJob completion, then invalidate the killed worker before making
  # the request eligible for replacement.
  def recover_stale_search!(stale_before:)
    with_search_transition_lock do
      next false unless searching? && search_claimed_at.present? && search_claimed_at <= stale_before

      queue_fresh_search_under_lock!
      true
    end
  end

  # Failure blocklists the chosen result. The confirmation remains on that
  # failed download for the search Retry starts afterward.
  def library_replacement_consent?
    latest = downloads.order(created_at: :desc, id: :desc).first
    return false unless latest&.failed?

    latest.replace_library_file?
  end

  # Retry now - reset for immediate processing.
  # If a selected release already failed, keep it blocklisted and try the next
  # eligible candidate before falling back to a fresh search. A configuration
  # failure is retried on that same release instead.
  def retry_now!(&admission)
    if post_processing_recovery_pending?
      return retry_post_processing_now!(&admission)
    end

    selected_result = search_results.selected.first
    failed_download = failed_selected_download(selected_result)

    if selected_result && failed_download
      if admission
        return with_acquisition_transition_lock do
          admission.call(self)
          :not_pending
        end
      end

      # The confirmation to replace an acquired file belongs to this attempt.
      # Retrying it, including a fallback result, has to keep that choice.
      replacing = failed_download.replace_library_file?
      if failed_download.configuration_failure?
        select_result!(selected_result, replace_library_file: replacing)
        return
      end

      reason = "Failed download (manual retry)"
      blocklist_result!(selected_result, reason: reason, download: failed_download)

      if auto_select_enabled? && attempt_next_candidate!(failure_reason: reason, mark_exhausted: false, replace_library_file: replacing) == :selected_next
        return
      end
    end

    with_search_transition_lock do
      admission&.call(self)
      # A retry starts a fresh provider search. Do not keep showing purchase
      # options quoted by the previous search while that retry is queued.
      queue_fresh_search_under_lock!(
        next_retry_at: nil,
        attention_needed: false,
        issue_description: nil
      )
      store_offers.delete_all
    end
  end

  # A handled post-processing failure must retry the durable import owner, not
  # start a fresh provider search while published partial files remain. The
  # owner transfer commits before enqueue, so the recurring recovery watchdog
  # repairs an enqueue crash without allowing the previous job to finalize.
  def retry_post_processing_now!
    retry_job = nil
    outcome = with_acquisition_transition_lock do
      next :not_pending unless post_processing_recovery_pending?
      next :active unless attention_needed?

      yield self if block_given?

      download = next_import_recovery
      next :not_pending unless download

      expected_owner = download.post_processing_job_id
      retry_job = PostProcessingJob.new(download.id, 0, expected_owner)
      # An archive-only torrent is stored as failed. The importer still
      # accepts only a completed row, so Retry restores that first.
      claimed = Download.where(
        id: download.id,
        status: [ Download.statuses[:completed], Download.statuses[:failed] ],
        post_processing_job_id: expected_owner
      ).update_all(
        status: Download.statuses[:completed],
        post_processing_job_id: retry_job.job_id,
        updated_at: Time.current
      )
      next :superseded unless claimed == 1

      # Clear the handled-failure marker in the same durable transition as the
      # new owner. If enqueue is interrupted, the recurring watchdog now sees
      # an active recovery claim and repairs it. If the replacement worker
      # subsequently fails, its owner-checked failure transition restores the
      # attention state without being overwritten by this caller.
      update!(
        status: :processing,
        attention_needed: false,
        issue_description: nil,
        completed_at: nil
      )
      :claimed
    end
    return outcome unless outcome == :claimed

    retry_job.enqueue ? :post_processing_queued : :post_processing_recovery_pending
  end

  def blocked_torrent_info_hashes
    (
      search_results.blocklisted.filter_map(&:torrent_info_hash) +
        downloads.where.not(blocklisted_info_hash: [ nil, "" ]).pluck(:blocklisted_info_hash)
    ).uniq
  end

  def blocked_release_guids
    downloads.where.not(blocklisted_release_guid: [ nil, "" ]).distinct.pluck(:blocklisted_release_guid)
  end

  def handle_download_failure!(download, reason:)
    download.update!(status: :failed) unless download.failed?

    blocklisted = blocklist_result!(download.search_result, reason: reason, download: download)
    return manual_review_after_release_failure!(reason, blocklisted:) unless auto_select_enabled?

    attempt_next_candidate!(failure_reason: reason, replace_library_file: download.replace_library_file?)
  end

  def blocklist_and_select_next!(reason:, search_result: nil)
    target = search_result || search_results.selected.first
    return :no_selected_result unless target

    blocklisted = false
    ActiveRecord::Base.transaction do
      downloads.where(status: [ :queued, :downloading, :paused ]).find_each do |download|
        cancel_download(download)
      end

      blocklisted = blocklist_result!(target, reason: reason)
    end

    return manual_review_after_release_failure!(reason, blocklisted:) unless auto_select_enabled?

    replacing = downloads.where(search_result: target).order(created_at: :desc, id: :desc).pick(:replace_library_file)
    attempt_next_candidate!(failure_reason: reason, replace_library_file: replacing)
  end

  def cancel!(allow_direct_recovery: false)
    cancelled_download_ids = with_acquisition_transition_lock do
      yield self if block_given?
      raise CancellationBlockedError, upload_cancellation_blocked_message if upload_cancellation_blocked?
      if post_processing_recovery_pending?
        raise CancellationBlockedError, post_processing_recovery_message
      end
      if direct_acquisition_recovery_pending? && !allow_direct_recovery
        raise CancellationBlockedError, direct_acquisition_recovery_message
      end
      if completed?
        raise CancellationBlockedError, "Cannot cancel request in completed status"
      end

      # Claim cancellation in SQLite before doing network I/O. DownloadJob and
      # post-processing compare-and-swaps can no longer start after this commit.
      active_downloads = downloads.where(status: [ :queued, :downloading, :paused ])
      download_ids = active_downloads.pluck(:id)
      active_downloads.update_all(status: Download.statuses[:failed], updated_at: Time.current)
      # Cancellation does not import an unclaimed completed download. Release
      # its client id before the request can be grabbed again.
      release_completed_external_ids!(release_import_owner: false)

      update!(
        status: :failed,
        attention_needed: false,
        issue_description: nil
      )
      download_ids
    end

    # Never hold Shelfarr's SQLite writer lock across a remote-client call.
    client_removals = Download.where(id: cancelled_download_ids).includes(:download_client).find_each.filter_map do |download|
      remove_download_from_client(download)
    end

    NotificationService.request_failed(self)
    client_removals
  end

  # Manual-upload attachment, API cancellation, and destructive web
  # cancellation all use this same transition lock. The UPDATE is deliberately
  # the first statement: PostgreSQL obtains a row lock and SQLite obtains its
  # writer lock before either side checks status or recovery associations.
  # This closes the gap where a cancellation could pass its guard immediately
  # before a pending Upload was inserted.
  def with_acquisition_transition_lock
    self.class.transaction do
      serialize_acquisition_transition!
      reload
      yield self
    end
  end

  # SQLite does not provide row-level SELECT ... FOR UPDATE locking. Making a
  # no-op UPDATE the first statement serializes search state transitions there,
  # while also taking the request row lock on databases that support it.
  def with_search_transition_lock
    self.class.transaction do
      locked = self.class.where(id: id).update_all("search_generation = search_generation")
      raise ActiveRecord::RecordNotFound, "Request is no longer available" unless locked == 1

      reload
      yield self
    end
  end

  def upload_fulfillable?
    status.in?(UPLOAD_FULFILLABLE_STATUSES)
  end

  # Claims destructive web cancellation before the controller talks to a
  # download client or records activity. Persisting a non-fulfillable status
  # and failing active Download rows under the same admission lock prevents a
  # queued upload/direct dispatch from starting in the side-effect window. A
  # process killed after this claim can safely call it again and resume the
  # destroy flow.
  def claim_destructive_cancellation!
    with_acquisition_transition_lock do
      yield self if block_given?
      raise CancellationBlockedError, upload_cancellation_blocked_message if upload_cancellation_blocked?
      if post_processing_recovery_pending?
        raise CancellationBlockedError, post_processing_recovery_message
      end
      if direct_acquisition_recovery_pending?
        raise CancellationBlockedError, direct_acquisition_recovery_message
      end
      if completed?
        raise CancellationBlockedError, "Cannot cancel request in completed status"
      end

      now = Time.current
      downloads.where(status: [ :queued, :downloading, :paused ]).update_all(
        status: Download.statuses[:failed],
        updated_at: now
      )
      release_completed_external_ids!(release_import_owner: false)
      update!(
        status: :failed,
        attention_needed: false,
        issue_description: nil,
        updated_at: now
      )
    end
  end

  def cancel_download(download)
    return unless download.queued? || download.downloading? || download.paused?

    remove_download_from_client(download)
    download.update!(status: :failed)
  end

  def remove_download_from_client(download)
    return if download.external_id.blank?
    return :client_missing if download.download_client.nil?

    begin
      client = download.download_client.client_instance
      removed = client.remove_torrent(download.external_id, delete_files: true)
      if removed
        Rails.logger.info "[Request] Removed download #{download.id} from #{download.download_client.name}"
        :removed
      else
        Rails.logger.warn "[Request] Client did not confirm removal for download #{download.id}; scheduling cleanup"
        enqueue_stale_client_cleanup(download)
      end
    rescue => e
      Rails.logger.warn "[Request] Failed to remove download from client: #{e.class}; scheduling cleanup"
      enqueue_stale_client_cleanup(download)
    end
  end

  def can_retry?
    return false if completed?
    pending? || awaiting_purchase? || not_found? || failed? || attention_needed?
  end

  def failed_copy_retry_required?
    failed_selected_download.present? && !post_processing_recovery_pending?
  end

  def needs_manual_selection?
    searching? && search_results.pending.any?
  end

  def can_be_cancelled?
    !completed? &&
      !upload_cancellation_blocked? &&
      !post_processing_recovery_pending? &&
      !direct_acquisition_recovery_pending?
  end

  def can_delete_completed_history?
    completed? && completed_history_removal_blocked_message.nil?
  end

  # Completed requests are history, not acquisition admission. Keep the Book
  # and its files while deleting history under the same recovery lock as imports.
  def destroy_completed_history!
    with_acquisition_transition_lock do
      message = completed_history_removal_blocked_message
      raise CancellationBlockedError, message if message

      LibraryDownloadRoots.new(book.reload).preserve_legacy_reference_roots!
      destroy!
    end
  rescue LibraryDownloadRoots::UnavailableRootError => error
    raise CancellationBlockedError, error.message
  end

  def search_refresh_allowed?
    status.in?(SEARCH_REFRESHABLE_STATUSES) && !search_refresh_acquisition_blocked?
  end

  def search_refresh_blocked_message
    if completed?
      "Cannot refresh search for a completed request."
    elsif downloading? || processing? || search_refresh_acquisition_blocked?
      "Cannot refresh search while an acquisition or library import is active or awaiting recovery."
    else
      "Cannot refresh search from the current request state."
    end
  end

  def upload_cancellation_blocked?
    return false unless persisted?
    return true if uploads.cancellation_blocking.exists?

    upload_ids = uploads.select(:id)
    direct_imports = OwnedMediaImport.cancellation_blocking.where(request_id: id)
    upload_imports = OwnedMediaImport.cancellation_blocking.where(upload_id: upload_ids)
    direct_imports.or(upload_imports).exists?
  end

  def upload_cancellation_blocked_message
    "This request has an upload or Audible backup in progress. " \
      "Wait for it to finish, or retry its recovery, before cancelling the request."
  end

  # A non-nil owner on a completed Download is the durable recovery claim for
  # filesystem publication performed by PostProcessingJob. Owners that are
  # proven finished are ignored once the Request is completed so older
  # successful jobs, which retained their owner id, do not block deletion.
  # A queued or running importer remains a live claim.
  def next_import_recovery
    recoverable_import_downloads.order(updated_at: :desc, id: :desc).first
  end

  def import_recovery_current?
    download = next_import_recovery
    download.present? && (download.search_result_id.nil? || search_results.selected.exists?(download.search_result_id))
  end

  def post_processing_recovery_pending?
    return false unless persisted?
    return true if downloads.completed.where.not(post_processing_cleanup_state: [ nil, "" ]).exists?
    return true if LibraryReplacement.cleanup_actionable_for_request?(self)
    return true if live_post_processing_owner?

    return false if completed?

    recoverable_import_downloads.exists?
  end

  def live_post_processing_owner?
    PostProcessingRecoveryJob.unfinished_active_job_ids(post_processing_owner_ids).any?
  end

  def post_processing_recovery_message
    "This request has a completed download whose library import is still in progress or awaiting recovery. " \
      "Wait for post-processing recovery to finish before cancelling the request."
  end

  # Direct downloads publish outside the database transaction and retain a
  # durable recovery row while bytes are staged or awaiting finalization.
  # Destroying that row would strand a Book reservation or an already
  # published file with no safe recovery owner.
  def direct_acquisition_recovery_pending?
    predicate = DIRECT_RECOVERY_COLUMNS.map { |column| "#{column} IS NOT NULL" }.join(" OR ")
    downloads.where(predicate).exists?
  end

  def direct_acquisition_recovery_message
    "This request has a direct download awaiting safe recovery. " \
      "Wait for recovery to finish before deleting the request."
  end

  def retry_due?
    not_found? && next_retry_at.present? && next_retry_at <= Time.current
  end

  def manual_download_allowed?
    return false if processing? || download_dispatch_in_progress?

    !completed? || book.acquired?
  end

  alias_method :manual_magnet_allowed?, :manual_download_allowed?
  alias_method :manual_nzb_allowed?, :manual_download_allowed?

  def select_result!(search_result, replace_library_file: false)
    raise ArgumentError, "Result not downloadable" unless search_result.downloadable?
    raise ArgumentError, "Result does not belong to this request" unless search_result.request_id == id

    with_lock do
      raise ArgumentError, "Cannot replace a download while dispatch is in progress" if download_dispatch_in_progress?

      select_result_under_lock!(search_result, replace_library_file: replace_library_file)
    end
  end

  def add_manual_magnet!(magnet_link, replace_library_file: false)
    magnet_link = magnet_link.to_s.strip
    raise ArgumentError, "Enter a valid magnet link" unless magnet_link.start_with?("magnet:?")

    info_hash = MagnetLink.info_hash(magnet_link)
    raise ArgumentError, "Enter a magnet link with a valid info hash" unless info_hash.is_a?(String)

    with_lock do
      if completed? && !library_replacement_requested?(replace_library_file)
        raise ArgumentError, "Cannot add a magnet link to a completed request"
      end
      raise ArgumentError, "Cannot add a magnet link while post-processing is active" if processing?
      raise ArgumentError, "Cannot replace a download while dispatch is in progress" if download_dispatch_in_progress?

      search_result = search_results.find_or_initialize_by(guid: manual_magnet_guid(info_hash))
      search_result.assign_attributes(
        title: "Manual magnet for #{book.display_name}",
        magnet_url: magnet_link,
        source: SearchResult::SOURCE_MANUAL_MAGNET,
        indexer: "Manual Magnet",
        seeders: nil,
        leechers: nil,
        download_url: nil,
        status: :pending
      )
      search_result.save!

      select_result_under_lock!(search_result, replace_library_file: replace_library_file)
    end
  end

  def add_manual_nzb!(nzb_url, replace_library_file: false)
    nzb_url = nzb_url.to_s.strip
    raise ArgumentError, "Enter a valid HTTP(S) NZB URL" unless valid_manual_nzb_url?(nzb_url)

    with_lock do
      if completed? && !library_replacement_requested?(replace_library_file)
        raise ArgumentError, "Cannot add an NZB URL to a completed request"
      end
      raise ArgumentError, "Cannot add an NZB URL while post-processing is active" if processing?
      raise ArgumentError, "Cannot replace a download while dispatch is in progress" if download_dispatch_in_progress?

      search_result = search_results.find_or_initialize_by(guid: manual_nzb_guid(nzb_url))
      search_result.assign_attributes(
        title: "Manual NZB for #{book.display_name}",
        download_url: nzb_url,
        magnet_url: nil,
        source: SearchResult::SOURCE_MANUAL_NZB,
        indexer: "Manual NZB",
        seeders: nil,
        leechers: nil,
        status: :pending
      )
      search_result.save!

      select_result_under_lock!(search_result, replace_library_file: replace_library_file)
    end
  end

  # Stops in-flight work that can be stopped safely, then deletes the row.
  # A live importer, an unfinished cleanup journal, or direct-download bytes
  # that cannot be removed inside the managed library keep the record.
  def remove_as_admin!
    message = admin_removal_blocked_message
    raise CancellationBlockedError, message if message

    jobs = neutralize_for_admin_removal!
    self.class.remove_download_client_jobs!(jobs)
    clear_direct_recovery_for_admin_removal!
    finish_admin_removal!(preserve_reference_roots: true)
  end

  def admin_removal_blocked_message
    if downloads.completed.where.not(post_processing_cleanup_state: [ nil, "" ]).exists?
      return post_processing_recovery_message
    end
    return post_processing_recovery_message if LibraryReplacement.cleanup_actionable_for_request?(self)
    return post_processing_recovery_message if live_post_processing_owner?
    return direct_acquisition_recovery_message if direct_publication_in_progress?
    return upload_cancellation_blocked_message if admin_upload_or_backup_blocked?

    nil
  end

  def record_removal_blocked_message
    message = admin_removal_blocked_message
    return message if message
    return direct_acquisition_recovery_message if direct_acquisition_recovery_pending?

    publications_need_files = downloads.where.not(library_replacement_state: [ nil, "" ]).any? do |download|
      !LibraryReplacement.metadata_only_cancellation?(download)
    end
    post_processing_recovery_message if publications_need_files
  end

  def neutralize_for_admin_removal!(record_only: false)
    with_acquisition_transition_lock do
      message = record_only ? record_removal_blocked_message : admin_removal_blocked_message
      raise CancellationBlockedError, message if message

      # Releasing the id only drops Shelfarr's claim. A copy or hardlink import
      # leaves the torrent seeding, so historical handles are removed too
      # unless another request now owns that client job.
      jobs = downloads.where.not(external_id: [ nil, "" ])
        .where.not(download_client_id: nil)
        .pluck(:download_client_id, :external_id, :id)
      owner_scope = downloads.completed.where.not(post_processing_job_id: [ nil, "" ])
      live_ids = PostProcessingRecoveryJob.unfinished_active_job_ids(owner_scope.pluck(:post_processing_job_id))
      if live_ids.any?
        raise CancellationBlockedError, post_processing_recovery_message
      end

      # A finished importer can leave library files the Book row does not name.
      # Reconcile those before forgetting the owner; if they cannot be
      # identified, the owner stays.
      record_only ? release_retained_publications! : reconcile_finished_imports!

      now = Time.current
      downloads.where(status: [ :queued, :downloading, :paused ]).update_all(
        status: Download.statuses[:failed],
        updated_at: now
      )
      # A cleanup journal is the only record of source bytes still to remove.
      owner_scope.where(post_processing_cleanup_state: [ nil, "" ]).update_all(
        post_processing_job_id: nil,
        updated_at: now
      )
      unless completed?
        update!(
          status: :failed,
          attention_needed: false,
          issue_description: nil
        )
      end
      jobs
    end
  end

  def reconcile_finished_imports!
    downloads.find_each do |download|
      next if download.post_processing_cleanup_state.present?

      finished_owner = download.completed? && download.post_processing_job_id.present?
      next if download.library_replacement_state.blank? && !finished_owner

      prepared = LibraryReplacement.prepare_cancellation!(download)
      next if prepared == true

      raise CancellationBlockedError, post_processing_recovery_message
    end
  end

  def release_retained_publications!
    downloads.where.not(library_replacement_state: [ nil, "" ]).find_each do |download|
      next if LibraryReplacement.metadata_only_cancellation?(download) &&
        LibraryReplacement.prepare_cancellation!(download) == true

      raise CancellationBlockedError, post_processing_recovery_message
    end
  end

  def self.remove_download_client_jobs!(jobs)
    Array(jobs).uniq.each do |client_id, external_id, download_id|
      next if client_id.blank? || external_id.blank?
      next unless external_id.is_a?(String) && external_id.match?(StaleClientDispatchCleanupJob::SAFE_EXTERNAL_ID)
      if Download.current_external_id_owner(external_id, download_client_id: client_id, except_id: download_id)
        Rails.logger.info "[Request] Left a download client job that another request now owns"
        next
      end

      client_record = DownloadClient.find_by(id: client_id)
      adapter = client_record&.adapter
      next unless adapter
      next if client_job_removed!(adapter, external_id)

      Rails.logger.warn "[Request] Client did not confirm removal for download client ##{client_id}; scheduling cleanup"
      enqueue_admin_client_cleanup(client_id, external_id, download_id)
      raise CancellationBlockedError,
        "Shelfarr could not confirm that the download client removed this download, so the request was kept."
    end
  end

  def self.client_job_removed!(adapter, external_id)
    return true if adapter.remove_torrent(external_id, delete_files: false)

    adapter.torrent_info(external_id).blank?
  rescue StandardError => error
    Rails.logger.warn "[Request] Failed to remove download client job: #{error.class}"
    false
  end

  def self.enqueue_admin_client_cleanup(client_id, external_id, download_id)
    StaleClientDispatchCleanupJob.perform_later(
      client_id,
      external_id,
      delete_files: false,
      except_download_id: download_id
    )
  rescue StandardError => e
    Rails.logger.error "[Request] Failed to enqueue download client cleanup: #{e.class}"
  end

  def clear_direct_recovery_for_admin_removal!
    downloads.reload.find_each do |download|
      next unless DIRECT_RECOVERY_COLUMNS.any? { |column| download.public_send(column).present? }
      next if DirectDownloadFileService.release_stopped_acquisition!(download) == true

      raise CancellationBlockedError, direct_acquisition_recovery_message
    end
  end

  def finish_admin_removal!(preserve_reference_roots: true)
    with_acquisition_transition_lock do
      message = admin_removal_blocked_message
      raise CancellationBlockedError, message if message
      if direct_acquisition_recovery_pending?
        raise CancellationBlockedError, direct_acquisition_recovery_message
      end
      if downloads.where(status: [ :queued, :downloading, :paused ]).exists?
        raise CancellationBlockedError, "This request still has an active download. Wait for it to finish before removing it."
      end

      if preserve_reference_roots && completed?
        LibraryDownloadRoots.new(book.reload).preserve_legacy_reference_roots!
      end

      @removing_as_admin = true
      destroy!
    end
  rescue LibraryDownloadRoots::UnavailableRootError => error
    raise CancellationBlockedError, error.message
  end

  def next_retry_in_words
    return nil unless next_retry_at.present? && next_retry_at > Time.current

    distance = next_retry_at - Time.current
    if distance < 1.hour
      "#{(distance / 60).round} minutes"
    elsif distance < 1.day
      "#{(distance / 1.hour).round} hours"
    else
      "#{(distance / 1.day).round} days"
    end
  end

  def effective_language
    language.presence || SettingsService.get(:default_language)
  end

  def language_display_name
    info = ReleaseParserService.language_info(effective_language)
    info ? info[:name] : effective_language
  end

  def broadcast_show_refresh_later
    broadcast_refresh_later_to self
  end

  private

  def failed_selected_download(selected_result = search_results.selected.first)
    selected_result && downloads.where(status: :failed, search_result: selected_result).order(created_at: :desc, id: :desc).first
  end

  # Failed rows are normally history. An archive-only torrent keeps its import
  # owner so Retry can import the folder after the user unpacks it.
  def recoverable_import_downloads
    downloads.recoverable_import
  end

  def queue_fresh_search_under_lock!(**attributes)
    update!(
      {
        attention_needed: false,
        issue_description: nil
      }.merge(attributes).merge(
        status: :pending,
        search_generation: search_generation + 1,
        search_claimed_at: nil
      )
    )
  end

  def clear_search_claim_when_not_searching
    self.search_claimed_at = nil unless searching?
  end

  def prevent_destroy_during_active_acquisition
    serialize_acquisition_transition!

    message = if @removing_as_admin
      admin_removal_blocked_message
    elsif upload_cancellation_blocked?
      upload_cancellation_blocked_message
    elsif post_processing_recovery_pending?
      post_processing_recovery_message
    end
    message ||= direct_acquisition_recovery_message if direct_acquisition_recovery_pending?
    return unless message

    errors.add(:base, message)
    throw :abort
  end

  def completed_history_removal_blocked_message
    return "Only completed request history can be deleted" unless completed?
    return upload_cancellation_blocked_message if upload_cancellation_blocked?
    return post_processing_recovery_message if post_processing_recovery_pending?
    return direct_acquisition_recovery_message if direct_acquisition_recovery_pending?
    return "This request still has an active download. Wait for it to finish before deleting its history." if
      downloads.where(status: [ :queued, :downloading, :paused ]).exists?

    nil
  end

  def serialize_acquisition_transition!
    locked = self.class.where(id: id).update_all(updated_at: Time.current)
    raise ActiveRecord::RecordNotFound, "Request is no longer available" unless locked == 1
  end

  # Unclaimed completed downloads stop owning their client id. Cleanup state,
  # direct recovery, and an in-progress import claim keep it.
  def release_completed_external_ids!(release_import_owner:)
    scope = downloads.completed.where(external_id_released_at: nil)
    scope = scope.where(post_processing_cleanup_state: [ nil, "" ])
    DIRECT_RECOVERY_COLUMNS.each do |column|
      scope = scope.where(column => nil)
    end
    scope = scope.where(post_processing_job_id: [ nil, "" ]) unless release_import_owner
    scope.update_all(external_id_released_at: Time.current, updated_at: Time.current)
  end

  def select_result_under_lock!(search_result, replace_library_file: false)
    # Same lock import claims use, so replacement cannot retire an id that
    # post-processing has just claimed. Selection during processing is
    # otherwise allowed, but the copy does not change request status.
    with_acquisition_transition_lock do
      if live_post_processing_owner?
        raise ArgumentError, "Cannot replace a download while its library import is still running"
      end

      replacing = library_replacement_requested?(replace_library_file)
      reject_unfinished_library_replacement!(search_result) if replacing
      release_legacy_completed_import_owner!
      release_completed_external_ids!(release_import_owner: false)
      select_result_after_releasing_external_ids!(search_result, replace_library_file: replacing)
    end
  end

  def post_processing_owner_ids
    downloads.completed.where.not(post_processing_job_id: [ nil, "" ]).pluck(:post_processing_job_id)
  end

  # Reopening a completed request must drop a job id left by an import that
  # already finished, or that id becomes a recovery claim. A queued or running
  # importer still owns its publication. Source cleanup stays a live claim.
  def release_legacy_completed_import_owner!
    return unless completed?
    return if downloads.completed.where.not(post_processing_cleanup_state: [ nil, "" ]).exists?

    scope = downloads.completed.where.not(post_processing_job_id: [ nil, "" ])
    live_ids = PostProcessingRecoveryJob.unfinished_active_job_ids(scope.pluck(:post_processing_job_id))
    scope = scope.where.not(post_processing_job_id: live_ids) if live_ids.any?
    scope.update_all(post_processing_job_id: nil, updated_at: Time.current)
  end

  def select_result_after_releasing_external_ids!(search_result, replace_library_file: false)
    downloads.where(status: [ :queued, :downloading, :paused ]).find_each do |download|
      cancel_download(download)
    end

    if override_blocklisted_release!(search_result)
      track_diagnostic(
        "blocklist_overridden",
        message: "Blocklist overridden for selected release",
        level: :warn,
        user_visible: true,
        details: {
          search_result_id: search_result.id,
          title: search_result.title
        }
      )
    end

    search_results.where.not(id: search_result.id).update_all(status: :rejected)
    search_result.update!(status: :selected)

    download = downloads.create!(
      name: search_result.title,
      size_bytes: search_result.size_bytes,
      search_result: search_result,
      status: :queued,
      replace_library_file: replace_library_file
    )

    update!(
      status: :downloading,
      next_retry_at: nil,
      attention_needed: false,
      issue_description: nil
    )

    track_diagnostic(
      "download_queued",
      download: download,
      message: "Download queued from manual result selection",
      details: {
        search_result_id: search_result.id,
        title: search_result.title,
        trigger: "manual_select"
      }
    )

    download_id = download.id
    monitor_direct_download = search_result.direct_download?
    ActiveRecord.after_all_transactions_commit do
      DownloadJob.perform_later(download_id)
      begin
        DownloadMonitorJob.ensure_running! if monitor_direct_download
      rescue StandardError => e
        Rails.logger.error "[Request] Failed to start direct download monitor: #{e.class}"
      end
    end
    download
  end

  def broadcast_show_refresh_later_if_needed
    broadcast_show_refresh_later if (previous_changes.keys & SHOW_PAGE_BROADCAST_ATTRIBUTES).any?
  end

  def manual_review_after_release_failure!(reason, blocklisted:)
    manual_message = if blocklisted
      "Download failed: #{reason}. The failed release was blocklisted. Select another release manually."
    else
      "Download failed: #{reason}. Select another release manually."
    end
    mark_for_attention_after_idle_failure!(manual_message)
    :manual_review
  end

  def attempt_next_candidate!(failure_reason:, mark_exhausted: true, replace_library_file: false)
    search_results.rejected.not_blocklisted.update_all(
      status: SearchResult.statuses[:pending],
      updated_at: Time.current
    )

    selection = AutoSelectService.call(self, replace_library_file: replace_library_file)
    if selection.success?
      track_diagnostic(
        "fallback_selected",
        message: "Selected the next eligible release after a failed download",
        user_visible: true,
        details: {
          search_result_id: selection.search_result&.id,
          title: selection.search_result&.title,
          failure_reason: failure_reason
        }
      )
      return :selected_next
    end

    mark_candidate_exhausted!(failure_reason, selection.reason) if mark_exhausted
    :exhausted
  end

  def mark_candidate_exhausted!(failure_reason, selection_reason)
    blocklisted_count = search_results.blocklisted.count
    remaining_reason = selection_reason.to_s.humanize.downcase
    mark_for_attention!(
      "Download failed: #{failure_reason}. No suitable alternative release found - " \
        "#{blocklisted_count} release(s) blocklisted, remaining results #{remaining_reason}. " \
        "Select a release manually or refresh the search.",
      status: :not_found
    )
  end

  def blocklist_result!(search_result, reason:, download: nil)
    download ||= search_result && downloads.where(search_result: search_result).order(created_at: :desc, id: :desc).first
    hashes = release_info_hashes(search_result, download)
    remember_blocklisted_release!(download, search_result, hashes)
    return false unless search_result

    remember_release_info_hash!(search_result, download)
    blocklisted = persist_blocklist!(search_result, reason:, download:)
    blocklist_same_info_hash!(hashes, reason:, download:)
    blocklisted
  end

  def remember_blocklisted_release!(download, search_result, hashes)
    return if download.nil? || hashes.empty? || download.blocklisted_info_hash.present?

    download.update!(
      blocklisted_info_hash: download.torrent_info_hash || hashes.first,
      blocklisted_release_guid: search_result&.guid
    )
  end

  def override_blocklisted_release!(search_result)
    recorded = downloads.where.not(blocklisted_info_hash: [ nil, "" ]).to_a
    known_hash = search_result.torrent_info_hash
    same_release = recorded.select do |download|
      download.search_result_id == search_result.id ||
        (search_result.dispatched_magnet_info_hash.nil? && download.blocklisted_release_guid == search_result.guid)
    end
    hashes = [ known_hash, *same_release.map(&:blocklisted_info_hash) ].compact.uniq
    overridden = recorded.select { |download| same_release.include?(download) || hashes.include?(download.blocklisted_info_hash) }
    downloads.where(id: overridden.map(&:id)).update_all(blocklisted_info_hash: nil, blocklisted_release_guid: nil, updated_at: Time.current)

    same_torrent = search_results.blocklisted.select { |result| result.id == search_result.id || hashes.include?(result.torrent_info_hash) }
    same_torrent.each(&:clear_blocklist!)
    overridden.any? || same_torrent.any?
  end

  def persist_blocklist!(search_result, reason:, download:)
    return false if search_result.blocklisted?

    search_result.blocklist!(reason)
    track_diagnostic(
      "release_blocklisted",
      download: download,
      message: "Blocklisted release after failed download",
      level: :warn,
      user_visible: true,
      details: {
        search_result_id: search_result.id,
        title: search_result.title,
        reason: reason,
        info_hash: search_result.torrent_info_hash
      }
    )
    true
  end

  def blocklist_same_info_hash!(hashes, reason:, download:)
    return if hashes.empty?

    search_results.not_blocklisted.find_each do |result|
      next unless hashes.intersect?(result.torrent_info_hashes)

      persist_blocklist!(result, reason:, download:)
      result.update!(status: :rejected) if result.pending?
    end
  end

  def release_info_hashes(search_result, download)
    [ download&.torrent_info_hash || search_result&.torrent_info_hash ].compact
  end

  def remember_release_info_hash!(search_result, download)
    hash = download&.torrent_info_hash
    return if hash.nil? || search_result.dispatched_magnet_info_hash

    search_result.update!(info_hash: hash) unless search_result.info_hash == hash
  end

  def auto_select_enabled?
    SettingsService.get(:auto_select_enabled, default: false)
  end

  def track_diagnostic(event_type, message: nil, level: :info, download: nil, details: {}, user_visible: false)
    RequestEvent.record!(
      request: self,
      download: download,
      event_type: event_type,
      source: "request",
      message: message,
      level: level,
      details: details,
      user_visible: user_visible
    )
  end

  def manual_magnet_guid(info_hash)
    "#{MANUAL_MAGNET_GUID_PREFIX}:#{info_hash}"
  end

  def manual_nzb_guid(nzb_url)
    "#{MANUAL_NZB_GUID_PREFIX}:#{Digest::SHA256.hexdigest(nzb_url)}"
  end

  def valid_manual_nzb_url?(value)
    uri = URI.parse(value)
    uri.is_a?(URI::HTTP) && uri.host.present?
  rescue URI::InvalidURIError
    false
  end

  def download_dispatch_in_progress?
    downloads.downloading.where(external_id: [ nil, "" ]).exists?
  end

  def direct_publication_in_progress?
    downloads.any? { |download| DirectDownloadFileService.live_recovery_lease?(download) }
  end

  # Pending uploads have no published bytes yet. Processing uploads, uploads
  # that already reserved a destination, and Audible backups still do.
  def admin_upload_or_backup_blocked?
    return false unless persisted?
    return true if uploads.processing.exists?
    return true if uploads.where.not(status: Upload.statuses[:completed]).any?(&:recovery_state?)

    upload_ids = uploads.select(:id)
    OwnedMediaImport.cancellation_blocking.where(request_id: id)
      .or(OwnedMediaImport.cancellation_blocking.where(upload_id: upload_ids))
      .exists?
  end

  def library_replacement_requested?(value)
    ActiveModel::Type::Boolean.new.cast(value) == true && book.reload.acquired?
  end

  def reject_unfinished_library_replacement!(search_result)
    if downloads.completed.where.not(post_processing_cleanup_state: [ nil, "" ]).exists?
      raise ArgumentError, "Cannot replace the library file while post-processing cleanup is still in progress"
    end
    if direct_acquisition_recovery_pending?
      raise ArgumentError, "Cannot replace the library file while a direct download is awaiting recovery"
    end

    released = LibraryReplacement.release_conflicting_plans!(book, artifact_id: search_result.id)
    if RemoteResult.failed?(released)
      raise ArgumentError, "Cannot replace the library file while an earlier replacement plan cannot be read"
    end
    return if released == true

    raise ArgumentError, "Cannot replace the library file while an earlier replacement still has files to remove"
  end

  def search_refresh_acquisition_blocked?
    downloads.where(status: SEARCH_REFRESH_BLOCKING_DOWNLOAD_STATUSES).exists? ||
      upload_cancellation_blocked? ||
      post_processing_recovery_pending? ||
      direct_acquisition_recovery_pending?
  end

  def attention_status_after_idle_failure
    return {} if search_refresh_acquisition_blocked?

    { status: :not_found }
  end

  def enqueue_stale_client_cleanup(download)
    StaleClientDispatchCleanupJob.perform_later(download.download_client_id, download.external_id) ? :cleanup_scheduled : :cleanup_unscheduled
  rescue StandardError => e
    Rails.logger.error "[Request] Failed to enqueue stale client cleanup for download #{download.id}: #{e.class}"
    :cleanup_unscheduled
  end

  def set_default_language
    self.language ||= SettingsService.get(:default_language)
  end
end
