# frozen_string_literal: true

module WebPreview
  class LibraryManagement
    ISSUE_LIMIT = 500
    UNDESCRIBED_ISSUE = "This book needs attention."

    def initialize(book)
      @book = book
    end

    def representation
      { file_location: @book.file_path, attention: attention }
    end

    def retry_request
      request = attention_request
      request if request && retryable?(request)
    end

    private

    def attention
      request = attention_request
      return unless request

      { issue: request.issue_description.to_s.strip.first(ISSUE_LIMIT).presence || UNDESCRIBED_ISSUE, retryable: retryable?(request) }
    end

    def attention_request
      @attention_request ||= Request.where(book_id: @book.id, attention_needed: true).order(:id).first
    end

    def retryable?(request)
      request.downloads.completed.where.not(post_processing_job_id: [ nil, "" ]).exists?
    end
  end
end
