# frozen_string_literal: true

class WebPreview::BooksController < WebPreview::APIController
  include ConsumerWebPublication

  CREATION_LOCK = Mutex.new
  Outcome = Data.define(:created, :results)

  def show
    render json: { account: web_preview_account_id, book: book_representation(book_page) }
  end

  def collection
    found = work_collection(book_page)
    listed = found.identity && found.representation
    return render json: { account: web_preview_account_id, collection: nil } if listed.nil? || listed[:items].empty?

    render json: { account: web_preview_account_id, collection: listed.merge(request_options: collection_options(found).representation) }
  rescue WebPreview::WorkCollection::Unavailable
    render_error("collection_unavailable", :service_unavailable)
  end

  def create_collection_request
    page = book_page
    found = work_collection(page)
    return render_error("not_found", :not_found) unless found.identity

    choice = collection_options(found).choice(params)
    items = chosen_items(params[:items])
    return render_error("invalid_request", :unprocessable_entity) unless choice && items

    metadata = collection_metadata(page, found)
    return web_preview_without_session unless Session.exists?(Current.session.id)
    return web_preview_refused unless WebPreview::Access.current.allows?(Current.session.user.reload)

    result = RequestCreationService.call(user: Current.user, work_id: page.work_ids.first, source_work_ids: page.work_ids.drop(1), book_types: choice.book_types,
      metadata_attrs: metadata, language: choice.language, notes: choice.notes, collection_item_ids: items, origin: { created_via: "web" })
    return render_error("request_rejected", :unprocessable_entity, message: rejection(result.errors.first)) unless result.queued?

    render json: { account: web_preview_account_id, outcome: "queued", book_types: choice.book_types, count: items.size }, status: :accepted
  rescue WebPreview::WorkCollection::Unavailable
    render_error("collection_unavailable", :service_unavailable)
  end

  def create_request
    outcome = CREATION_LOCK.synchronize do
      API::Consumer::V1::RequestsController.creation_lock(Current.user.id).synchronize { request_chosen_formats(book_page) }
    end
    return render_error("invalid_request", :unprocessable_entity) if outcome == :invalid
    return web_preview_without_session if outcome == :signed_out || !Session.exists?(Current.session.id)
    return web_preview_refused unless WebPreview::Access.current.allows?(Current.session.user.reload)
    return render_error("request_rejected", :unprocessable_entity, message: outcome) if outcome.is_a?(String)

    render json: { account: web_preview_account_id, outcome: outcome.created ? :created : :existing, results: outcome.results, book: book_representation(book_page) },
      status: outcome.created ? :created : :ok
  end

  private

  def request_chosen_formats(page)
    choice = request_options(page).choice(params)
    choice ? request_formats(page, choice) : :invalid
  end

  def request_options(page)
    WebPreview::RequestOptions.new(content_kind: page.content_kind)
  end

  def request_formats(page, choice)
    wanted = choice.book_types.select { |book_type| page.requestable?(book_type) }
    return Outcome.new(created: false, results: choice.book_types.map { |book_type| { book_type: book_type, outcome: "existing" } }) if wanted.empty?
    return "This book's details could not be loaded, so it cannot be requested yet. Try again later." if page.metadata[:title].blank?
    return :signed_out unless Session.exists?(Current.session.id)

    result = RequestCreationService.call(
      user: Current.user,
      work_id: page.work_ids.first,
      source_work_ids: page.work_ids.drop(1),
      book_types: wanted,
      metadata_attrs: page.metadata.slice(:title, :author, :cover_url, :year, :description).merge(content_kind: page.content_kind),
      language: choice.language,
      notes: choice.notes,
      origin: { created_via: "web" }
    )
    created = result.created_requests.map { |request| request.book.book_type }
    return rejection(result.errors.first) if created.empty?

    Outcome.new(created: true, results: choice.book_types.map { |book_type| format_result(book_type, wanted, created, result.errors) })
  end

  def format_result(book_type, wanted, created, errors)
    return { book_type: book_type, outcome: "created" } if created.include?(book_type)
    return { book_type: book_type, outcome: "existing" } unless wanted.include?(book_type)

    label = RequestOptionPolicy.book_type_label(book_type)
    { book_type: book_type, outcome: "rejected", message: rejection(errors.find { |error| error.to_s.include?(" #{label}: ") } || errors.first) }
  end

  def rejection(error)
    error.to_s.first(300).presence || "The request could not be made."
  end

  def work_collection(page)
    WebPreview::WorkCollection.new(page: page, details: book_details, user: Current.user)
  end

  def collection_options(found)
    WebPreview::RequestOptions.new(content_kind: found.content_kind)
  end

  def chosen_items(value)
    return unless value.is_a?(Array) && value.size.between?(1, WebPreview::WorkCollection::MAX_ITEMS)
    return unless value.all? { |item| item.is_a?(String) && item.match?(WebPreview::BookPage::WORK_ID) }

    value.uniq
  end

  def collection_metadata(page, found)
    identity = found.identity
    page.metadata.slice(:title, :author, :cover_url).merge(title: page.metadata[:title].presence || identity.title, content_kind: found.content_kind, series: identity.title,
      request_scope: "collection", collection_source: identity.source, collection_id: identity.id, collection_title: identity.title)
  end

  def book_representation(page)
    page.representation.merge(request_options: request_options(page).representation)
  end

  def book_page
    WebPreview::BookPage.new(user: Current.user, work_id: book_work_id, links: book_details[:links], details: book_details, publication: ->(book) { publication_summary(book) })
  end

  def book_details
    @book_details ||= begin
      handoff = WebPreview::BookHandoff.fetch(user: Current.user, token: params[:metadata], work_id: book_work_id)
      handoff[:content_kind].present? ? handoff : handoff.merge(content_kind: linked_content_kind)
    end
  end

  def linked_content_kind
    params[:content_kind].is_a?(String) ? ContentKinds.normalize(params[:content_kind], default: nil) : nil
  end

  def book_work_id
    WebPreview::BookPage.work_id(params[:source], params[:source_id]) || raise(ActiveRecord::RecordNotFound)
  end

  def publication_summary(book)
    representation = Consumer::Publication.new(book, user: Current.user, routes: self, reader_formats: web_reader_formats).representation
    WebPreview::PublicationJson.new(book: book, representation: representation, reader_path: consumer_publication_path(book),
      progress_label: helpers.consumer_progress_label(representation), format_label: helpers.consumer_format_label(book, representation),
      cover_style: helpers.consumer_cover_style(book)).summary
  end
end
