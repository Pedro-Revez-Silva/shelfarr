# frozen_string_literal: true

module WebPreview
  class RequestBulk
    Row = Data.define(:id, :updated_at)

    LIMIT = RequestListing::PER_PAGE
    IDENTIFIER = /\A[1-9]\d{0,18}\z/
    STAMP_LIMIT = 40
    CHANGED = "This request changed after the page was read, so it was left as it is now."
    SETTLED = "This request no longer needs attention, so it was left as it is now."
    NOT_RETRYABLE = "This request can't be retried in its current state."
    NOT_SAVED = "This request could not be changed. Nothing was changed for it; try again."
    RETRY_REFUSALS = {
      active: "A recovery for this request is already running.",
      superseded: "Another recovery attempt took over this request."
    }.freeze
    RETRY_CHANGED = :not_pending
    RETRY_DEFERRED = {
      post_processing_recovery_pending: "The retry could not be queued now. Shelfarr kept its recovery claim and will retry by itself."
    }.freeze

    def self.rows(value)
      return unless value.is_a?(Array) && value.size.between?(1, LIMIT)

      rows = value.map do |entry|
        id = entry.respond_to?(:key?) && entry[:id]
        stamp = entry.respond_to?(:key?) && entry[:updated_at]
        return unless id.is_a?(String) && id.match?(IDENTIFIER) && stamp.is_a?(String) && stamp.length <= STAMP_LIMIT

        Row.new(id: id, updated_at: stamp)
      end
      rows.map(&:id).uniq.size == rows.size ? rows : nil
    end

    def self.eligibility(request)
      { retry: request.can_retry?, cancel: request.can_be_cancelled? }
    end

    def self.retry_all_count
      Request.needs_attention.find_each.count(&:can_retry?)
    end

    def retry_selected(rows)
      selected(rows) { |request| retry_one(request) }
    end

    def cancel_selected(rows)
      selected(rows) { |request| cancel_one(request) }
    end

    def retry_all
      Request.needs_attention.includes(:book).find_each.select(&:can_retry?).map { |request| guarded(request) { retry_one(request) } }
    end

    private

    def selected(rows)
      rows.map do |row|
        request = Request.find_by(id: row.id)
        next missing(row) unless request

        guarded(request) { current?(request, row) ? yield(request) : outcome(request, "changed", CHANGED) }
      end
    end

    def missing(row)
      { id: row.id, outcome: "missing", message: "This request no longer exists." }
    end

    def current?(request, row)
      request.updated_at.iso8601(3) == row.updated_at
    end

    def guarded(request)
      return outcome(request, "changed", SETTLED) unless request.attention_needed?

      yield
    rescue ActiveRecord::ActiveRecordError => error
      Rails.logger.warn("[RequestBulk] request #{request.id} was not changed: #{error.class}")
      outcome(request, "failed", NOT_SAVED)
    end

    def retry_one(request)
      return outcome(request, "refused", NOT_RETRYABLE) unless request.can_retry?

      result = request.retry_now!
      return outcome(request, "refused", RETRY_REFUSALS[result]) if RETRY_REFUSALS.key?(result)
      return outcome(request, "changed", CHANGED) if result == RETRY_CHANGED

      outcome(request, "done", RETRY_DEFERRED[result])
    end

    def cancel_one(request)
      request.cancel!
      outcome(request, "done", nil)
    rescue Request::CancellationBlockedError => error
      outcome(request, "refused", error.message.first(300))
    end

    def outcome(request, kind, message)
      { id: request.id.to_s, title: request.book&.title.to_s, outcome: kind, message: message }.compact
    end
  end
end
