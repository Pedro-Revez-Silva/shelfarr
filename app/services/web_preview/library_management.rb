# frozen_string_literal: true

module WebPreview
  class LibraryManagement
    ISSUE_LIMIT = 500
    UNDESCRIBED_ISSUE = "This book needs attention."
    PLATFORMS_THAT_REMOVE_ITEMS = %w[audiobookshelf].freeze

    Facts = Data.define(:book_id, :file_path, :book_type, :updated_at, :file_identity, :requests, :platform) do
      def revision
        Digest::SHA256.hexdigest([ book_id, file_path, book_type, updated_at&.iso8601(6), file_identity, requests, platform ].to_json).first(32)
      end

      def target
        [ file_path, file_identity, requests.map(&:first), platform ]
      end
    end

    def self.facts(book)
      file_path, book_type, updated_at = Book.where(id: book.id).pick(:file_path, :book_type, :updated_at)
      Facts.new(
        book_id: book.id,
        file_path: file_path,
        book_type: book_type,
        updated_at: updated_at,
        file_identity: file_identity(file_path),
        requests: Request.where(book_id: book.id).order(:id).pluck(:id, :status, :attention_needed),
        platform: platform_destination
      )
    end

    def self.file_identity(path)
      return if path.blank?

      stat = File.lstat(path)
      [ stat.dev, stat.ino, stat.ftype, stat.size, stat.mtime.to_r.to_s ]
    rescue SystemCallError, ArgumentError, EncodingError => error
      [ "unreadable", error.class.name ]
    end

    def self.platform_destination
      platform = LibraryPlatformClient.active_platform.to_s
      [ platform, LibraryPlatformClient.base_url_for(platform).to_s.strip ] if LibraryPlatformClient.configured?
    end

    def self.claim!(facts)
      Book.where(id: facts.book_id, updated_at: facts.updated_at).update_all(updated_at: Time.current) == 1
    end

    def initialize(book)
      @facts = self.class.facts(book)
    end

    def representation
      {
        revision: @facts.revision,
        file_location: @facts.file_path,
        attention: attention,
        removal: { requests: @facts.requests.size, library_platform: removing_platform_name }
      }
    end

    def retry_request
      request = attention_request
      request if request && retryable?(request)
    end

    private

    def removing_platform_name
      platform, = @facts.platform
      LibraryPlatformClient.display_name(platform) if PLATFORMS_THAT_REMOVE_ITEMS.include?(platform)
    end

    def attention
      request = attention_request
      return unless request

      { issue: request.issue_description.to_s.strip.first(ISSUE_LIMIT).presence || UNDESCRIBED_ISSUE, retryable: retryable?(request) }
    end

    def attention_request
      id = @facts.requests.find { |_id, _status, attention_needed| attention_needed }&.first
      Request.find_by(id: id) if id
    end

    def retryable?(request)
      request.downloads.completed.where.not(post_processing_job_id: [ nil, "" ]).exists?
    end
  end
end
