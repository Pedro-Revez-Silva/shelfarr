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
  MAX_DOWNLOAD_FILENAME_BYTES = 120
  MAX_DIRECTORY_ENTRIES = 500
  MAX_DIRECTORY_DEPTH = 5

  def index
    response.headers["Cache-Control"] = "private, no-store"
    @query = params[:q].to_s.strip.first(200)
    @page = params[:page].to_i.clamp(1, 1_000_000)
    books = requested_ebooks
    if @query.present?
      term = "%#{ActiveRecord::Base.sanitize_sql_like(@query)}%"
      books = books.where("title LIKE :term OR author LIKE :term", term: term)
    end
    ranked = books.select("books.*, ROW_NUMBER() OVER (" \
      "PARTITION BY LOWER(TRIM(books.title)), LOWER(TRIM(COALESCE(books.author, ''))) " \
      "ORDER BY #{format_priority_sql}, books.id) AS kindle_rank")
    @books = Book.from("(#{ranked.to_sql}) books").where("kindle_rank = 1")
      .order(Arel.sql("created_at DESC, id DESC"))
      .offset((@page - 1) * PAGE_SIZE).limit(PAGE_SIZE + 1).to_a
    @next_page = @books.length > PAGE_SIZE
    @books = @books.first(PAGE_SIZE)
    @downloads = @books.to_h { |book| [ book.id, kindle_file_for(book) ] }
  end

  def download
    @book = requested_ebooks.find(params[:id])
    selected = kindle_file_for(@book)
    raise ActiveRecord::RecordNotFound if selected.nil? || RemoteResult.failed?(selected)

    boundary, input_format = selected

    if CONVERTIBLE_FORMATS.include?(input_format)
      file = KindleConversionService.call(boundary: boundary,
        input_format: input_format, book: @book)
      send_pinned_file(file, filename: kindle_download_filename(@book),
        type: "application/x-mobipocket-ebook")
    elsif input_format == "mobi"
      file = KindleMobiPersonalDocumentService.call(boundary: boundary)
      send_pinned_file(file, filename: kindle_download_filename(@book),
        type: "application/x-mobipocket-ebook")
    else
      send_single_file(boundary, @book)
    end
  rescue KindleConversionService::Error, KindleMobiPersonalDocumentService::Error => error
    Rails.logger.warn "[Kindle] Download preparation failed for book ##{@book&.id}: #{error.message}"
    redirect_to kindle_path, alert: "This book could not be prepared. Please try another file."
  rescue LibraryFileDownload::UnsafeDownloadPathError, Errno::ENOENT, SystemCallError, ArgumentError
    head :not_found
  end

  private

  # Admins manage all acquired ebooks (including uploads with no request).
  # Regular users only see ebooks linked to their own requests. Apply the
  # ownership filter before title/author deduplication to avoid cross-user
  # preferred-format results hiding a user's eligible copy.
  def requested_ebooks
    ebooks = Book.acquired.ebooks
    return ebooks if Current.user.admin?

    ebooks.where(id: Request.for_user(Current.user).select(:book_id))
  end

  # Use metadata rather than a source path or database ID for Kindle downloads.
  # Keep names short and portable for older Kindle browsers and USB transfers.
  def kindle_download_filename(book)
    extension = ".mobi"
    parts = [ book.title, book.author ].filter_map do |part|
      value = part.to_s.encode(Encoding::UTF_8, invalid: :replace,
        undef: :replace, replace: "_").unicode_normalize(:nfc)
      value = value.gsub(/[\/\\:*?"<>|\x00-\x1f\x7f]/, "_").gsub(/\s+/, " ").strip
      value = value.sub(/[ .]+\z/, "")
      value.presence
    end
    limit = MAX_DOWNLOAD_FILENAME_BYTES - extension.bytesize
    stem = parts.join("-")
    if stem.bytesize > limit && parts.length == 2
      # Keep the author's name even when a long title needs truncation.
      author = FilenameBytes.utf8(parts.last.byteslice(0, 50).to_s.scrub(""))
      title_limit = limit - author.bytesize - 1
      title = FilenameBytes.utf8(parts.first.byteslice(0, title_limit).to_s.scrub(""))
      stem = "#{title}-#{author}"
    end
    stem = "book-#{book.id}" if stem.blank?
    stem = FilenameBytes.utf8(stem.byteslice(0, limit).to_s.scrub(""))
      .sub(/[ .]+\z/, "")
    stem = "book-#{book.id}" if stem.blank?
    "#{stem}#{extension}"
  end

  def format_priority_sql
    "CASE #{FORMAT_PRIORITY.each_with_index.map { |format, rank|
      "WHEN LOWER(books.file_path) LIKE '%.#{format}' THEN #{rank}"
    }.join(" ")} ELSE #{FORMAT_PRIORITY.length} END"
  end

  def kindle_file_for(book)
    boundary = canonical_download_boundary(book.file_path)
    return authorized_kindle_file(book.file_path, boundary) if boundary.kind == :file
    return if boundary.target == boundary.root

    best = nil
    stack = [ [ boundary.target, 0 ] ]
    scanned = 0
    until stack.empty?
      directory, depth = stack.pop
      Dir.each_child(directory) do |name|
        scanned += 1
        return best if scanned > MAX_DIRECTORY_ENTRIES

        path = File.join(directory, name)
        stat = File.lstat(path)
        if stat.directory?
          stack << [ path, depth + 1 ] if depth < MAX_DIRECTORY_DEPTH
          next
        end
        next unless stat.file? || stat.symlink?

        candidate = authorized_kindle_file(path)
        next if candidate.nil? || RemoteResult.failed?(candidate)

        best = candidate if best.nil? || format_rank(candidate.last) < format_rank(best.last)
        return best if format_rank(best.last).zero?
      end
    end
    best
  rescue UnsafeDownloadPathError, FileCopyService::UnsafePathError,
    SystemCallError, ArgumentError => error
    RemoteResult::Failed.new(error)
  end

  def authorized_kindle_file(path, boundary = nil)
    format = File.extname(path).delete_prefix(".").downcase
    return unless AVAILABLE_FORMATS.include?(format)

    boundary ||= canonical_download_boundary(path)
    return unless boundary.kind == :file

    [ boundary, format ]
  rescue UnsafeDownloadPathError, FileCopyService::UnsafePathError,
    SystemCallError, ArgumentError => error
    RemoteResult::Failed.new(error)
  end

  def format_rank(format)
    FORMAT_PRIORITY.index(format) || FORMAT_PRIORITY.length
  end

  def download_book
    @book
  end

  def download_failure_location
    kindle_path
  end
end
