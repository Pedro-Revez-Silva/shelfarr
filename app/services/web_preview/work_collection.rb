# frozen_string_literal: true

module WebPreview
  class WorkCollection
    MAX_ITEMS = 10_000
    IDENTIFIER = /\A[A-Za-z0-9_-]{1,64}\z/
    COMIC_VINE_VOLUME = /\A4050-\d{1,18}\z/
    LOOKUP_ERRORS = [ HardcoverClient::Error, ComicVineClient::Error, MetadataCollectionService::Error ].freeze
    Unavailable = Class.new(StandardError)
    Identity = Data.define(:source, :id, :title)

    def self.handoff_details(result)
      source = result.respond_to?(:collection_source) ? result.collection_source.to_s : ""
      id = result.respond_to?(:collection_id) ? result.collection_id.to_s : ""
      return {} unless MetadataCollectionService::SUPPORTED_SOURCES.include?(source) && id.match?(IDENTIFIER)

      { collection_source: source, collection_id: id, collection_title: result.collection_title.to_s.first(300).presence }
    end

    def initialize(page:, details:, user:)
      @page = page
      @details = details
      @user = user
    end

    def identity
      return @identity if defined?(@identity)

      @identity = handoff_identity || looked_up_identity
    end

    def content_kind
      ContentKinds.resolve(@page.content_kind, collection_source: identity&.source)
    end

    def formats
      BookPage::FORMAT_ORDER & RequestOptionPolicy.book_types_for(content_kind)
    end

    def representation
      found = items
      {
        source: identity.source,
        id: identity.id,
        title: identity.title,
        content_kind: content_kind,
        formats: formats,
        truncated: found.size > MAX_ITEMS,
        items: item_rows(found.first(MAX_ITEMS))
      }
    end

    private

    def handoff_identity
      source, id = @details.values_at(:collection_source, :collection_id).map(&:to_s)
      return unless MetadataCollectionService::SUPPORTED_SOURCES.include?(source) && id.match?(IDENTIFIER)

      Identity.new(source: source, id: id, title: @details[:collection_title].to_s.presence || @page.metadata[:title])
    end

    def looked_up_identity
      @page.work_ids.each do |work_id|
        source, source_id = Book.parse_work_id(work_id)
        found = case source
        when "comic_vine" then comic_vine_identity(source_id)
        when "hardcover" then hardcover_identity(source_id)
        end
        return found if found
      end
      nil
    rescue *LOOKUP_ERRORS => error
      Rails.logger.warn("[WebPreview::WorkCollection] Collection lookup failed: #{error.class}")
      raise Unavailable
    end

    def comic_vine_identity(source_id)
      return unless ComicVineClient.configured?
      return Identity.new(source: "comic_vine", id: source_id, title: @page.metadata[:title]) if source_id.match?(COMIC_VINE_VOLUME)

      details = ComicVineClient.details(source_id, content_kind: ContentKinds::GRAPHIC)
      volume = details&.collection_id.to_s
      Identity.new(source: "comic_vine", id: volume, title: details.collection_title.presence || details.series_name) if volume.match?(IDENTIFIER)
    end

    def hardcover_identity(source_id)
      return unless HardcoverClient.configured?

      details = hardcover_book(source_id)
      return if RemoteResult.failed?(details)

      series = details&.series_id.to_s
      Identity.new(source: "hardcover", id: series, title: details.series_name) if series.match?(IDENTIFIER)
    end

    def hardcover_book(source_id)
      HardcoverClient.book(source_id)
    rescue HardcoverClient::NotFoundError => error
      RemoteResult::Failed.new(error)
    end

    def items
      MetadataCollectionService.expand(source: identity.source, collection_id: identity.id, collection_title: identity.title, content_kind: content_kind, limit: MAX_ITEMS + 1)
    rescue *LOOKUP_ERRORS => error
      Rails.logger.warn("[WebPreview::WorkCollection] Collection items failed: #{error.class}")
      raise Unavailable
    end

    def item_rows(found)
      lookup = Book.preload_by_work_ids(found.flat_map(&:source_work_ids))
      found.filter_map do |item|
        match = BookPage::WORK_ID.match(item.work_id)
        next unless match && item.title.present?

        {
          book: { source: match[:source], id: match[:id] },
          title: item.title.to_s,
          cover: { url: Consumer::SafeLink.call(item.cover_url), style: BookPage.cover_style(item.work_id) },
          position: position(item),
          released: item.release_date.to_s.first(10).presence,
          formats: formats.map { |book_type| { book_type: book_type, state: state(lookup, item, book_type) } }
        }
      end
    end

    def position(item)
      value = item.issue_number.presence || item.series_position
      value = value.to_i if value.is_a?(Float) && value == value.floor
      value.to_s.first(20).presence
    end

    def state(lookup, item, book_type)
      book = Book.find_in_lookup(lookup, item.source_work_ids, book_type: book_type)
      return "requestable" unless book
      return "in_library" if book.acquired?

      open = book.requests.select(&:open?)
      return "requestable" if open.empty?

      open.any? { |request| request.user_id == @user.id } || @user.admin? ? "requested" : "requested_by_someone"
    end
  end
end
