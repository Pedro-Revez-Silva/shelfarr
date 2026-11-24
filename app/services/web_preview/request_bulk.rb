# frozen_string_literal: true

module WebPreview
  class RequestBulk
    Row = Data.define(:id, :revision)
    Changed = Class.new(StandardError)
    Refused = Class.new(StandardError)

    LIMIT = RequestListing::PER_PAGE
    IDENTIFIER = /\A[1-9]\d{0,18}\z/
    REVISION = /\A[0-9a-f]{32}\z/
    MESSAGE_LIMIT = 300
    CHANGED = "This request changed after the page was read, so it was left as it is now."
    SETTLED = "This request no longer needs attention, so it was left as it is now."
    MISSING = "This request no longer exists."
    NOT_RETRYABLE = "This request can't be retried in its current state."
    INDIVIDUAL_RETRY = "A download for the selected copy failed. Open this request to retry it individually."
    NOT_SAVED = "This request could not be changed. Nothing was changed for it; try again."
    UNCONFIRMED = "Shelfarr could not finish this request's step, and the request is no longer as the page showed it. Open it to check where it is."
    UNREAD = "Shelfarr could not finish this request's step and could not read the request back to see whether anything changed. Open it to check where it is."
    CLIENT_UNCONFIRMED = "The download client did not confirm removing its download and files. Shelfarr scheduled another attempt."
    CLIENT_LEFT = "Shelfarr could not ask the download client to remove its download and files, or schedule that for later. Remove them in the download client."
    CLIENT_LEFT_OUTCOMES = %i[client_missing cleanup_unscheduled].freeze
    RETRY_REFUSALS = {
      active: "A recovery for this request is already running.",
      superseded: "Another recovery attempt took over this request."
    }.freeze
    RETRY_DEFERRED = {
      post_processing_recovery_pending: "The retry could not be queued now. Shelfarr kept its recovery claim and will retry by itself."
    }.freeze

    def self.rows(value)
      return unless value.is_a?(Array) && value.size.between?(1, LIMIT)

      rows = value.map do |entry|
        id = entry.respond_to?(:key?) && entry[:id]
        revision = entry.respond_to?(:key?) && entry[:revision]
        return unless id.is_a?(String) && id.match?(IDENTIFIER) && revision.is_a?(String) && revision.match?(REVISION)

        Row.new(id: id, revision: revision)
      end
      rows.map(&:id).uniq.size == rows.size ? rows : nil
    end

    def self.revision(request)
      shown = [ request.id, request.user_id, request.status, request.attention_needed, request.issue_description, request.search_generation,
        request.downloads.sort_by(&:id).map { |download| download_facts(download) } ]
      Digest::SHA256.hexdigest(shown.to_json).first(32)
    end

    def self.footprint(request)
      [ revision(request), request.search_results.order(:id).pluck(:id, :status, :blocklisted_at) ]
    end

    def self.download_facts(download)
      client = download.download_client
      [ download.id, download.status, download.external_id, download.download_client_id, client&.client_type, client&.url, client&.updated_at&.iso8601(6) ]
    end

    def self.eligibility(request)
      { retry: retryable?(request), cancel: request.can_be_cancelled?, revision: revision(request) }
    end

    def self.retry_all_count
      Request.needs_attention.find_each.count { |request| retryable?(request) }
    end

    def self.retryable?(request)
      request.can_retry? && !request.failed_copy_retry_required?
    end
    private_class_method :retryable?

    def retry_selected(rows)
      rows.map { |row| attempt(row.id) { |request| retry_one(request) { |locked| admit_shown(locked, row) } } }
    end

    def cancel_selected(rows)
      rows.map { |row| attempt(row.id) { |request| cancel_one(request) { |locked| admit_shown(locked, row) } } }
    end

    def retry_all
      Request.needs_attention.order(:id).pluck(:id).map do |id|
        attempt(id) { |request| retry_one(request) { |locked| admit_waiting(locked) } }
      end
    end

    private

    def attempt(id)
      request = Request.includes(:book, :user).find_by(id: id)
      return missing(id) unless request

      before = self.class.footprint(request)
      yield request
    rescue ActiveRecord::RecordNotFound
      missing(id)
    rescue Changed => error
      outcome(request, "changed", error.message)
    rescue Refused, ArgumentError, Request::CancellationBlockedError, Request::SearchRefreshBlockedError => error
      outcome(request, "refused", error.message.first(MESSAGE_LIMIT))
    rescue StandardError => error
      request ? unfinished(request, before, error) : { id: id.to_s, outcome: "failed", message: NOT_SAVED }
    end

    def unfinished(request, before, error)
      Rails.logger.warn("[RequestBulk] request #{request.id} did not finish: #{error.class}")
      now = Request.includes(:book, downloads: :download_client).find_by(id: request.id)
      return missing(request.id) unless now
      return outcome(request, "failed", NOT_SAVED) if self.class.footprint(now) == before

      outcome(request, "unconfirmed", UNCONFIRMED)
    rescue StandardError
      outcome(request, "unconfirmed", UNREAD)
    end

    def admit_shown(locked, row)
      admit_waiting(locked)
      raise Changed, CHANGED unless self.class.revision(locked) == row.revision
    end

    def admit_waiting(locked)
      raise Changed, SETTLED unless locked.attention_needed?
    end

    def retry_one(request, &admission)
      result = request.retry_now! do |locked|
        admission.call(locked)
        raise Refused, NOT_RETRYABLE unless locked.can_retry?
        raise Refused, INDIVIDUAL_RETRY if locked.failed_copy_retry_required?
      end
      raise Refused, RETRY_REFUSALS[result] if RETRY_REFUSALS.key?(result)
      raise Changed, CHANGED if result == :not_pending

      outcome(request, "done", RETRY_DEFERRED[result])
    end

    def cancel_one(request, &admission)
      removals = request.cancel!(&admission)
      message = if removals.intersect?(CLIENT_LEFT_OUTCOMES)
        CLIENT_LEFT
      elsif removals.include?(:cleanup_scheduled)
        CLIENT_UNCONFIRMED
      end
      outcome(request, "done", message)
    end

    def missing(id)
      { id: id.to_s, outcome: "missing", message: MISSING }
    end

    def outcome(request, kind, message)
      { id: request.id.to_s, title: request.book&.title.to_s, book_type: request.book&.book_type.to_s, requested_by: request.user&.name.to_s, outcome: kind, message: message }.compact
    end
  end
end
