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
    NOT_SAVED = "This request could not be changed. Nothing was changed for it; try again."
    CLIENT_UNCONFIRMED = "The download client did not confirm removing its download and files. Shelfarr keeps trying to remove them."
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
        request.downloads.sort_by(&:id).map { |download| [ download.id, download.status ] } ]
      Digest::SHA256.hexdigest(shown.to_json).first(32)
    end

    def self.eligibility(request)
      { retry: request.can_retry?, cancel: request.can_be_cancelled?, revision: revision(request) }
    end

    def self.retry_all_count
      Request.needs_attention.find_each.count(&:can_retry?)
    end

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
      request = Request.includes(:book).find_by(id: id)
      return missing(id) unless request

      yield request
    rescue ActiveRecord::RecordNotFound
      missing(id)
    rescue Changed => error
      outcome(request, "changed", error.message)
    rescue Refused, ArgumentError, Request::CancellationBlockedError, Request::SearchRefreshBlockedError => error
      outcome(request, "refused", error.message.first(MESSAGE_LIMIT))
    rescue ActiveRecord::ActiveRecordError => error
      Rails.logger.warn("[RequestBulk] request #{id} was not changed: #{error.class}")
      request ? outcome(request, "failed", NOT_SAVED) : { id: id.to_s, outcome: "failed", message: NOT_SAVED }
    end

    def admit_shown(locked, row)
      admit_waiting(locked)
      raise Changed, CHANGED unless self.class.revision(locked) == row.revision
    end

    def admit_waiting(locked)
      raise Changed, SETTLED unless locked.attention_needed?
    end

    def retry_one(request, &admission)
      return retry_import(request, &admission) if request.post_processing_recovery_pending?

      request.with_acquisition_transition_lock do |locked|
        admission.call(locked)
        raise Changed, CHANGED if locked.post_processing_recovery_pending?
        raise Refused, NOT_RETRYABLE unless locked.can_retry?

        locked.retry_now!
      end
      outcome(request, "done", nil)
    end

    def retry_import(request, &admission)
      result = request.retry_post_processing_now! do |locked|
        admission.call(locked)
        raise Refused, NOT_RETRYABLE unless locked.can_retry?
      end
      raise Refused, RETRY_REFUSALS[result] if RETRY_REFUSALS.key?(result)
      raise Changed, CHANGED if result == :not_pending

      outcome(request, "done", RETRY_DEFERRED[result])
    end

    def cancel_one(request, &admission)
      unconfirmed = request.cancel!(&admission)
      outcome(request, "done", unconfirmed.positive? ? CLIENT_UNCONFIRMED : nil)
    end

    def missing(id)
      { id: id.to_s, outcome: "missing", message: MISSING }
    end

    def outcome(request, kind, message)
      { id: request.id.to_s, title: request.book&.title.to_s, book_type: request.book&.book_type.to_s, outcome: kind, message: message }.compact
    end
  end
end
