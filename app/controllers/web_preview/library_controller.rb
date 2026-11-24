# frozen_string_literal: true

class WebPreview::LibraryController < WebPreview::APIController
  include ConsumerWebPublication

  class RoleChanged < StandardError; end
  class SessionEnded < StandardError; end

  RETRY_OUTCOMES = {
    post_processing_queued: [ "queued", "Post-processing has been queued for retry." ],
    post_processing_recovery_pending: [ "recovery_pending", "The retry could not be queued now. Shelfarr kept its recovery claim and will retry by itself." ],
    active: [ "active", "Post-processing recovery is already running." ],
    superseded: [ "superseded", "Another post-processing recovery attempt took over this book." ]
  }.freeze
  NOTHING_TO_RETRY = "This book has no post-processing that can be retried now."
  LIBRARY_CHANGED = "This book changed since the page was read. The page now shows it as it is; check what removing it does and choose again."
  FILES_KEPT = "Shelfarr stopped removing this book's files because it could not do so safely. The library record was kept; check the location on disk before trying again."

  before_action :require_admin, only: [ :retry_post_processing, :remove ]
  rescue_from RoleChanged, with: -> { render_error("not_found", :not_found) }
  rescue_from SessionEnded, with: -> { render_error("signed_out", :unauthorized) }

  rescue_from Consumer::Catalog::Invalid, with: ->(error) { render_error("invalid_request", :bad_request, message: error.message) }

  def index
    result = Consumer::Catalog.new(user: Current.user, reader_formats: web_reader_formats)
      .call(query: params[:q] || "", type: params[:type], cursor: params[:cursor], limit: params[:limit] || "30", status: params[:status], sort: params[:sort])
    publications = Consumer::Publication.many(result.books, user: Current.user, routes: self, reader_formats: web_reader_formats)
    render json: { account: web_preview_account_id, items: result.books.map { |book| summary(book, publications.fetch(book)) }, next_cursor: result.next_cursor }
  end

  def continue
    reading = Consumer::ContinueReading.new(user: Current.user, routes: self, reader_formats: web_reader_formats).call(limit: 3, type: params[:type])
    render json: { account: web_preview_account_id, items: reading.map { |book, publication| summary(book, publication) } }
  end

  def show
    book = web_book(params[:id])
    render json: { account: web_preview_account_id, publication: detail(book) }
  end

  def reading_status
    book = web_book(params[:id])
    Consumer::ReadingStatus.set(user: Current.user, book: book, status: params[:status])
    render json: { account: web_preview_account_id, publication: detail(book) }
  rescue Consumer::ReadingStatus::Invalid => error
    render_error("invalid_reading_status", :unprocessable_entity, message: error.message)
  end

  def retry_post_processing
    book = web_book(params[:id])
    request = WebPreview::LibraryManagement.new(book).retry_request
    return render_error("cannot_retry", :conflict, message: NOTHING_TO_RETRY) unless request

    outcome, message = RETRY_OUTCOMES[request.retry_post_processing_now! { confirm_still_admin! }]
    return render_error("cannot_retry", :conflict, message: NOTHING_TO_RETRY) unless outcome

    render json: { account: web_preview_account_id, retry: { outcome: outcome, message: message } }
  end

  def remove
    revision = params[:expected_revision]
    delete_files = params[:delete_files]
    return render_error("invalid_request", :bad_request) unless revision.is_a?(String) && [ true, false ].include?(delete_files)

    book = web_book(params[:id])
    confirm_still_admin!
    confirmed = WebPreview::LibraryManagement.facts(book)
    return render_error("library_changed", :conflict, message: LIBRARY_CHANGED) unless revision == confirmed.revision

    LibraryRemoval.call(book, delete_files: delete_files, user: Current.user) { |removing| admit_removal!(removing, confirmed) }
    render json: { account: web_preview_account_id, removed: { id: book.id.to_s, files_deleted: delete_files } }
  rescue SafeLibraryDeletionService::Error
    render_error("cannot_remove", :conflict, message: FILES_KEPT)
  rescue ActiveRecord::RecordNotDestroyed, Request::CancellationBlockedError => error
    message = error.respond_to?(:record) ? error.record&.errors&.full_messages&.to_sentence : error.message
    render_error("cannot_remove", :conflict, message: message.to_s.first(300).presence || "This book can't be removed from the library now.")
  end

  private

  def require_admin
    render_error("not_found", :not_found) unless Current.user.admin?
  end

  def confirm_still_admin!
    raise SessionEnded unless Current.session && Session.exists?(Current.session.id)
    raise RoleChanged unless User.where(id: Current.user.id, role: :admin).exists?
  end

  def admit_removal!(book, confirmed)
    confirm_still_admin!
    admitted = WebPreview::LibraryManagement.facts(book).target == confirmed.target && WebPreview::LibraryManagement.claim!(confirmed)
    raise Request::CancellationBlockedError, LIBRARY_CHANGED unless admitted
  end

  def summary(book, representation)
    json_for(book, representation).summary
  end

  def detail(book)
    value = json_for(book, Consumer::Publication.new(book, user: Current.user, routes: self, reader_formats: web_reader_formats).representation).detail
      .merge(book_page: WebPreview::BookPage.path_for(book))
    Current.user.admin? ? value.merge(management: WebPreview::LibraryManagement.new(book).representation) : value
  end

  def json_for(book, representation)
    WebPreview::PublicationJson.new(book: book, representation: representation, reader_path: consumer_publication_path(book),
      progress_label: helpers.consumer_progress_label(representation), format_label: helpers.consumer_format_label(book, representation),
      cover_style: helpers.consumer_cover_style(book))
  end
end
