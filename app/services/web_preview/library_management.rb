# frozen_string_literal: true

module WebPreview
  class LibraryManagement
    ISSUE_LIMIT = 500
    UNDESCRIBED_ISSUE = "This book needs attention."

    def self.revision(book)
      shown = [
        Book.where(id: book.id).pick(:file_path, :book_type, :updated_at).then { |path, type, updated_at| [ book.id, path, type, updated_at&.iso8601(6) ] },
        Request.where(book_id: book.id).order(:id).pluck(:id, :status, :attention_needed),
        library_platform
      ]
      Digest::SHA256.hexdigest(shown.to_json).first(32)
    end

    def self.library_platform
      LibraryPlatformClient.display_name if LibraryPlatformClient.configured?
    end

    def initialize(book)
      @book = book
    end

    def representation
      {
        revision: self.class.revision(@book),
        file_location: @book.file_path,
        attention: attention,
        removal: { requests: @book.requests.count, library_platform: self.class.library_platform }
      }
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
      @book.requests.where(attention_needed: true).order(:id).first
    end

    def retryable?(request)
      request.downloads.completed.exists?
    end
  end
end
