# frozen_string_literal: true

class Consumer::LibraryController < ApplicationController
  include ConsumerMediaResponse
  include ConsumerWebPublication
  include ConsumerReadAlongResponse
  include ConsumerReadShell
  layout "consumer"
  before_action :private_response
  before_action :verify_reader_account, only: %i[progress reading_status],
    if: -> { action_name == "progress" || request.headers.key?("X-Shelfarr-Account") }

  def index
    return if params[:cursor].blank? && open_web_app { web_preview_library_path(web_app_library_query) }

    @query = params[:q] || ""
    @type = params[:type]
    @status = params[:status]
    @sort = params[:sort].presence || "recent"
    result = Consumer::Catalog.new(user: Current.user, reader_formats: web_reader_formats).call(query: @query, type: @type, cursor: params[:cursor], limit: "30", status: @status, sort: @sort)
    @next_cursor = result.next_cursor
    @books = result.books
    continuing = @query.blank? && params[:cursor].blank? && @status.blank? ? Consumer::ContinueReading.new(user: Current.user, routes: self, reader_formats: web_reader_formats).call(limit: 3, type: @type) : {}
    @continue_books = continuing.keys
    @publications = Consumer::Publication.many((@books + @continue_books).uniq(&:id), user: Current.user, routes: self, reader_formats: web_reader_formats).merge(continuing)
  rescue Consumer::Catalog::Invalid => error
    redirect_to consumer_library_path, alert: error.message
  end

  def show
    @book = find_book
    return render_read_shell if read_in_web_app?

    # Binds this browser's progress outbox and downloads to the account and deployment subpath.
    @publication = web_publication(@book, Consumer::Publication.new(@book, user: Current.user, routes: self, reader_formats: web_reader_formats, read_along: true).representation)
  end

  def asset
    serve_consumer_asset(find_book, params[:asset_id])
  end

  # The CBZ page order of this exact asset generation, for the page reader.
  def reading_order
    render json: consumer_reading_order(find_book, params[:asset_id])
  rescue Consumer::LibraryAssets::Unavailable
    render json: { error: "asset_unavailable" }, status: :gone
  end

  # The read-along manifest for this exact EPUB generation (docs/read-along.md).
  def read_along
    render_read_along_manifest(find_book, params[:asset_id], routes: :web)
  end

  def read_along_resource
    serve_read_along_resource(find_book, params[:asset_id], params[:path])
  end

  def read_along_audio
    serve_read_along_audio(find_book, params[:asset_id], params[:audio_asset_id])
  end

  def progress
    result = Consumer::ProgressWriter.new(user: Current.user, book: find_book).call(Consumer::ProgressWriter.attributes(params))
    render json: { progress: result.representation }
  rescue Consumer::ProgressWriter::Invalid, Consumer::LibraryAssets::Unavailable => error
    render json: { error: "invalid_progress", message: error.message }, status: :unprocessable_entity
  rescue Consumer::ProgressWriter::Conflict => error
    render json: { error: "progress_conflict", progress: error.progress&.representation }, status: :conflict
  end

  def reading_status
    book = find_book
    Consumer::ReadingStatus.set(user: Current.user, book: book, status: params[:status])
    if request.format.json?
      render json: Consumer::Publication.new(book, user: Current.user, routes: self, reader_formats: web_reader_formats).representation
    else
      redirect_to consumer_publication_path(book), status: :see_other, notice: "Reading status saved. Your saved place is kept."
    end
  rescue Consumer::ReadingStatus::Invalid => error
    if request.format.json?
      render json: { error: "invalid_reading_status", message: error.message }, status: :unprocessable_entity
    else
      redirect_to consumer_publication_path(book), status: :see_other, alert: error.message
    end
  end

  private

  def web_app_library_query
    query = web_app_query(:q, :type, :status, :sort)
    query.delete("sort") if query["sort"] == "recent"
    query.reject { |_, value| value.blank? }
  end

  # A reader tab may outlive its cookie session after another tab switches users.
  # Its durable outbox belongs to the account that rendered that reader.
  def verify_reader_account
    return if request.headers["X-Shelfarr-Account"] == Current.user.id.to_s

    render json: { error: "account_changed" }, status: :unauthorized
  end

  def find_book
    web_book(params[:id])
  end

  def private_response
    headers["Cache-Control"] = "private, no-store"
  end
end
