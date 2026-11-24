# frozen_string_literal: true

class WebPreview::LibraryController < WebPreview::APIController
  include ConsumerWebPublication

  class RoleChanged < StandardError; end
  class SessionEnded < StandardError; end

  RETRY_OUTCOMES = {
    post_processing_queued: [ "queued", "Post-processing has been queued for retry." ],
    post_processing_recovery_pending: [ "recovery_pending", "The retry could not be queued now. Shelfarr kept its recovery claim and will retry by itself." ],
    active: [ "active", "A retry of this book's post-processing has already started. Shelfarr finishes it or retries it by itself." ],
    superseded: [ "superseded", "Another post-processing recovery attempt took over this book." ]
  }.freeze
  NOTHING_TO_RETRY = "This book has no post-processing that can be retried now."

  before_action :require_admin, only: :retry_post_processing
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
    admitted = false
    transition = request&.retry_post_processing_now! { admitted = confirm_still_admin! }
    confirm_still_admin! unless admitted
    outcome, message = RETRY_OUTCOMES[transition]
    return render_error("cannot_retry", :conflict, message: NOTHING_TO_RETRY) unless outcome

    management = WebPreview::LibraryManagement.new(book).representation if administrator_now?
    render json: { account: web_preview_account_id, retry: { outcome: outcome, message: message }, management: management }.compact
  end

  private

  def require_admin
    render_error("not_found", :not_found) unless administrator_now?
  end

  def confirm_still_admin!
    raise SessionEnded unless session_current?
    raise RoleChanged unless administrator_now?

    true
  end

  def session_current?
    oldest = SettingsService.get(:session_max_age_days, default: 30).days.ago
    Current.session.present? && Session.where(id: Current.session.id, created_at: oldest..).exists?
  end

  def administrator_now?
    User.active.admin.exists?(id: Current.user.id)
  end

  def summary(book, representation)
    json_for(book, representation).summary
  end

  def detail(book)
    value = json_for(book, Consumer::Publication.new(book, user: Current.user, routes: self, reader_formats: web_reader_formats).representation).detail
      .merge(book_page: WebPreview::BookPage.path_for(book))
    administrator_now? ? value.merge(management: WebPreview::LibraryManagement.new(book).representation) : value
  end

  def json_for(book, representation)
    WebPreview::PublicationJson.new(book: book, representation: representation, reader_path: consumer_publication_path(book),
      progress_label: helpers.consumer_progress_label(representation), format_label: helpers.consumer_format_label(book, representation),
      cover_style: helpers.consumer_cover_style(book))
  end
end
