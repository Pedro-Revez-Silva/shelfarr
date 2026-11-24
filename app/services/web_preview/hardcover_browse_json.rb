# frozen_string_literal: true

module WebPreview
  class HardcoverBrowseJson
    SOURCE = "hardcover"
    Series = Data.define(:collection_source, :collection_id, :collection_title)

    def initialize(user)
      @user = user
    end

    def books(entries)
      entries.filter_map { |entry| book(entry) }
    end

    def book(entry)
      work_id = WebPreview::BookPage.work_id(SOURCE, entry.id.to_s)
      return unless work_id

      page = WebPreview::BookPage.new(user: @user, work_id: work_id, details: { content_kind: ContentKinds::BOOK })
      {
        book: { source: SOURCE, id: entry.id.to_s, metadata: handoff(entry, work_id) },
        title: entry.title.to_s,
        author: entry.author.presence,
        year: year(entry),
        released: released(entry)&.iso8601,
        cover: cover(entry.cover_url, work_id),
        source_name: "Hardcover",
        content_kind: page.content_kind,
        series: entry.series_name.to_s.first(300).presence,
        formats: page.states
      }
    end

    def list(list)
      {
        id: list.id.to_s,
        name: list.name.to_s,
        owner: list.owner_username.presence,
        description: list.description.to_s.first(2_000).presence,
        books: list.books_count.to_i,
        likes: list.likes_count.to_i,
        public: list.public,
        hardcover_url: Consumer::SafeLink.call(list.hardcover_url)
      }
    end

    def author(author)
      {
        id: author.id.to_s,
        name: author.name.to_s,
        bio: author.bio.to_s.first(4_000).presence,
        books: author.books_count,
        image: Consumer::SafeLink.call(author.image_url),
        top_titles: Array(author.top_titles).map(&:to_s).first(5),
        hardcover_url: Consumer::SafeLink.call(author.hardcover_url)
      }
    end

    def hidden(excluded)
      Array(excluded).filter_map do |reason, count|
        next unless count.to_i.positive?

        { reason: Hardcover::AuthorCatalog::REASONS.fetch(reason.to_sym, reason.to_s.humanize.downcase), count: count.to_i }
      end
    end

    def cover(url, key)
      { url: Consumer::SafeLink.call(url), style: WebPreview::BookPage.cover_style(key) }
    end

    private

    def released(entry)
      entry.release_date if entry.release_date.is_a?(Date)
    end

    def year(entry)
      entry.release_year.is_a?(Integer) ? entry.release_year : released(entry)&.year
    end

    def handoff(entry, work_id)
      series = Series.new(collection_source: SOURCE, collection_id: entry.series_id.to_s, collection_title: entry.series_name)
      WebPreview::BookHandoff.store(user: @user, details: { work_id: work_id, links: [], title: entry.title, author: entry.author, year: year(entry),
        description: entry.description.to_s.first(2_000).presence, cover_url: entry.cover_url, content_kind: ContentKinds::BOOK,
        **WebPreview::WorkCollection.handoff_details(series) })
    end
  end
end
