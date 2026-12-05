# frozen_string_literal: true

class Consumer::Catalog
  class Invalid < StandardError; end
  Result = Data.define(:books, :next_cursor)
  TITLE_SORT = "LOWER(COALESCE(books.title, ''))".freeze
  FOLD_FUNCTION = "shelfarr_consumer_catalog_fold"

  def self.fold(value)
    value.to_s.scrub.unicode_normalize(:nfc).downcase(:fold)
  end

  def initialize(user:, reader_formats: Consumer::ReaderFormats::LEGACY)
    @user = user
    @reader_formats = reader_formats
  end

  SOURCES = %w[audible].freeze

  def call(query:, type:, cursor:, limit:, status: nil, sort: nil, source: nil)
    raise Invalid, "Unknown publication type" unless type.blank? || %w[ebook audiobook].include?(type)
    raise Invalid, "Unknown library source" unless source.blank? || SOURCES.include?(source)
    raise Invalid, "Search is too long" unless query.is_a?(String) && query.bytesize <= 200
    raise Invalid, "Unknown reading status" unless status.blank? || ConsumerReadingState.statuses.key?(status)
    sort = sort.presence || "recent"
    raise Invalid, "Unknown library sort" unless %w[recent title].include?(sort)

    limit = limit.is_a?(String) && limit.match?(/\A\d{1,3}\z/) ? limit.to_i.clamp(1, 50) : 30
    # Cursors bind to the normalized format selection. The default keeps the
    # identity it had before formats were negotiable, so stored cursors work.
    parts = [ @user.id, query, type, status, sort ]
    parts << @reader_formats.formats.join(",") unless @reader_formats.default?
    parts << "source:#{source}" if source.present?
    key = Digest::SHA256.hexdigest(parts.join("\0"))
    before = decode_cursor(cursor, key, sort)
    relation = Consumer::LibraryScope.for(@user, graphic: @reader_formats.graphic?)
    relation = relation.where(book_type: Consumer::LibraryScope.types(type, graphic: @reader_formats.graphic?)) if type.present?
    relation = relation.where("#{Consumer::LibraryScope::STATUS_SQL} = ?", status) if status.present?
    relation = audible(relation) if source == "audible"
    relation = matching(relation, query) if query.present?
    if sort == "title"
      relation = relation.select("#{TITLE_SORT} AS consumer_title_sort")
      if before
        # The leading range lets SQLite seek the expression index; the ID keeps equal titles stable.
        relation = relation.where("#{TITLE_SORT} >= ?", before[0])
          .where("#{TITLE_SORT} > ? OR (#{TITLE_SORT} = ? AND books.id > ?)", before[0], before[0], before[1])
      end
      relation = relation.order(Arel.sql("#{TITLE_SORT} ASC"), id: :asc)
    else
      relation = relation.where("books.id < ?", before) if before
      relation = relation.order(id: :desc)
    end
    books = relation.limit(limit + 1).to_a
    more = books.size > limit
    books = books.first(limit)
    next_cursor = if more
      boundary = sort == "title" ? [ books.last[:consumer_title_sort], books.last.id ] : books.last.id
      verifier.generate({ "key" => key, "before" => boundary }, purpose: "consumer-library")
    end
    Result.new(books: books, next_cursor: next_cursor)
  end

  private

  def audible(relation)
    connection = OwnedLibraryConnection.enabled.for_provider("libation").first if @user.admin?
    matched = connection ? OwnedLibraryItem.audible_identifier_book_ids(connection) : []
    relation.where(id: OwnedLibraryItem.audible_purchase_book_ids).or(relation.where(id: matched))
  end

  def matching(relation, query)
    register_fold_function!
    escaped = "%#{Book.sanitize_sql_like(self.class.fold(query))}%"
    relation.where("#{FOLD_FUNCTION}(books.title) LIKE :query ESCAPE '\\' OR #{FOLD_FUNCTION}(books.author) LIKE :query ESCAPE '\\'", query: escaped)
  end

  def register_fold_function!
    Book.connection.raw_connection.create_function(FOLD_FUNCTION, 1) { |function, value| function.result = self.class.fold(value) }
  end

  def decode_cursor(cursor, key, sort)
    return if cursor.blank?

    value = verifier.verified(cursor.to_s, purpose: "consumer-library") if cursor.is_a?(String) && cursor.bytesize <= 4096
    boundary = value["before"] if value.is_a?(Hash) && value["key"] == key
    valid = sort == "title" ? boundary.is_a?(Array) && boundary.size == 2 && boundary[0].is_a?(String) && boundary[1].is_a?(Integer) && boundary[1].positive? : boundary.is_a?(Integer) && boundary.positive?
    raise Invalid, "Invalid library cursor" unless valid

    boundary
  end

  def verifier
    Rails.application.message_verifier("consumer-catalog-v1")
  end
end
