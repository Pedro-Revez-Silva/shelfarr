# frozen_string_literal: true

module WebPreview
  class LibraryManagement
    ISSUE_LIMIT = 500
    UNDESCRIBED_ISSUE = "This book needs attention."

    def initialize(book)
      @book = book
    end

    def representation
      { file_location: @book.file_path, attention: attention, removal: removal }
    end

    def retry_request
      request = attention_request
      request if request && retryable?(request)
    end

    private

    def removal
      { revision: @book.record_removal_revision }
    end

    def attention
      request = attention_request
      return unless request

      { issue: request.issue_description.to_s.strip.first(ISSUE_LIMIT).presence || UNDESCRIBED_ISSUE, retryable: retryable?(request) }
    end

    def attention_request
      @attention_request ||= retryable_requests.first || attention_requests.first
    end

    def attention_requests
      Request.where(book_id: @book.id, attention_needed: true).order(:id)
    end

    def retryable_requests
      attention_requests.where(id: Download.completed.select(:request_id)).where(id: Download.recoverable_import.select(:request_id))
    end

    def retryable?(request)
      retryable_requests.exists?(request.id)
    end
  end
end
