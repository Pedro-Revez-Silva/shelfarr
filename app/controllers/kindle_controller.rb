# frozen_string_literal: true

# A small, script-free catalog for older Kindle browsers. Keep normal session
# authentication and the existing pinned-file download checks.
class KindleController < ActionController::Base
  include Authentication
  include LibraryFileDownload

  FORMATS = %w[azw azw3 prc mobi txt].freeze
  CONVERTIBLE_FORMATS = KindleConversionService::INPUT_FORMATS
  AVAILABLE_FORMATS = (FORMATS + CONVERTIBLE_FORMATS).freeze
  # Older Kindle models can read MOBI, so prefer an existing copy before
  # converting. Rich source formats come before plain text and PDF.
  FORMAT_PRIORITY = %w[mobi azw prc azw3 epub fb2 docx odt html rtf txt pdf djvu].freeze
  PAGE_SIZE = 25

  def index
    response.headers["Cache-Control"] = "private, no-store"
    @query = params[:q].to_s.strip.first(200)
    @page = params[:page].to_i.clamp(1, 1_000_000)
    books = kindle_books
    if @query.present?
      term = "%#{ActiveRecord::Base.sanitize_sql_like(@query)}%"
      books = books.where("title LIKE :term OR author LIKE :term", term: term)
    end
    ranked = books.select("books.*, ROW_NUMBER() OVER (" \
      "PARTITION BY LOWER(TRIM(books.title)), LOWER(TRIM(COALESCE(books.author, ''))) " \
      "ORDER BY #{format_priority_sql}, books.id) AS kindle_rank")
    @books = Book.from("(#{ranked.to_sql}) books").where("kindle_rank = 1")
      .order(Arel.sql("LOWER(title), LOWER(author), id"))
      .offset((@page - 1) * PAGE_SIZE).limit(PAGE_SIZE + 1).to_a
    @next_page = @books.length > PAGE_SIZE
    @books = @books.first(PAGE_SIZE)
  end

  def download
    @book = kindle_books.find(params[:id])
    boundary = canonical_download_boundary(@book.file_path)
    raise ActiveRecord::RecordNotFound unless boundary.kind == :file

    if CONVERTIBLE_FORMATS.include?(File.extname(@book.file_path).delete_prefix(".").downcase)
      file = KindleConversionService.call(boundary: boundary,
        input_format: File.extname(@book.file_path).delete_prefix(".").downcase)
      send_pinned_file(file, filename: "book-#{@book.id}.mobi", type: "application/x-mobipocket-ebook")
    else
      serve_library_book_download
    end
  rescue KindleConversionService::Error => error
    Rails.logger.warn "[Kindle] Conversion failed for book ##{@book&.id}: #{error.message}"
    redirect_to kindle_path, alert: "This book could not be converted. Please try another file."
  rescue LibraryFileDownload::UnsafeDownloadPathError, Errno::ENOENT, SystemCallError, ArgumentError
    head :not_found
  end

  private

  def format_priority_sql
    "CASE #{FORMAT_PRIORITY.each_with_index.map { |format, rank|
      "WHEN LOWER(books.file_path) LIKE '%.#{format}' THEN #{rank}"
    }.join(" ")} ELSE #{FORMAT_PRIORITY.length} END"
  end

  def kindle_books
    Book.acquired.ebooks.where(
      AVAILABLE_FORMATS.map { "LOWER(file_path) LIKE ?" }.join(" OR "),
      *AVAILABLE_FORMATS.map { |format| "%.#{format}" }
    )
  end

  def download_book
    @book
  end

  def download_failure_location
    kindle_path
  end
end
