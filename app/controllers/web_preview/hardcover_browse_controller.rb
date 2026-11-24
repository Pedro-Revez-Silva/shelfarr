# frozen_string_literal: true

class WebPreview::HardcoverBrowseController < WebPreview::APIController
  include WebPreviewHardcoverAnswers

  MAX_QUERY = 100
  MAX_GENRE = 60

  before_action :require_catalogue
  before_action :set_page

  def shelves
    view = Hardcover::Discovery::BOOK_VIEWS.include?(params[:view]) ? params[:view] : "trending"
    period = Hardcover::Discovery::TRENDING_PERIODS.key?(params[:period]) ? params[:period] : "month"
    genre = text_param(:genre, MAX_GENRE)
    result = with_catalog { |credential| Hardcover::Discovery.books(view: view, credential: credential, page: @page, period: period, genre: genre) }
    render json: answer(view: view, period: period, genre: genre.presence, has_more: more?(result.has_more), request_options: request_options, items: json.books(result.entries),
      periods: Hardcover::Discovery::TRENDING_PERIODS.map { |key, label| { id: key, label: label } }, genres: Hardcover::Discovery::GENRES)
  end

  def lists
    query = text_param(:q, MAX_QUERY)
    result = with_catalog { |credential| Hardcover::Discovery.lists(credential: credential, query: query, page: @page) }
    render json: answer(query: query.presence, has_more: more?(result.has_more), lists: result.entries.map { |list| json.list(list) })
  end

  def list
    id = Hardcover::Following.target_id(params[:id])
    return render_error("hardcover_not_found", :not_found, message: WebPreviewHardcoverAnswers::NOT_FOUND) unless id

    view = with_catalog { |credential| Hardcover::Discovery.list(id, credential: credential, page: @page) }
    render json: answer(list: json.list(view.list), has_more: more?(view.has_more), request_options: request_options, items: json.books(view.books),
      following: following("list", view.list.id))
  end

  def authors
    query = text_param(:q, MAX_QUERY)
    result = with_catalog { |credential| Hardcover::Discovery.authors(query, credential: credential, page: @page) }
    render json: answer(query: query.presence, has_more: more?(result.has_more), authors: result.entries.map { |author| json.author(author) })
  end

  def author
    id = Hardcover::Following.target_id(params[:id])
    return render_error("hardcover_not_found", :not_found, message: WebPreviewHardcoverAnswers::NOT_FOUND) unless id

    view = with_catalog { |credential| Hardcover::Discovery.author(id, credential: credential) }
    canonical = view.author.canonical_id
    return render(json: answer(moved_to: canonical.to_s)) if canonical.present? && canonical != id

    render json: answer(author: json.author(view.author), request_options: request_options, items: json.books(view.books), hidden: json.hidden(view.excluded),
      truncated: view.truncated == true, following: following("author", id))
  end

  private

  def require_catalogue
    return if Hardcover::Credentials.catalog_available?(user: Current.user)

    render_error("hardcover_needs_access", :conflict, message: WebPreviewHardcoverAnswers::NEEDS_ACCESS)
  end

  def set_page
    @page = WebPreview::FollowingJson.page_number(params[:page]).clamp(1, Hardcover::Discovery::MAX_PAGE)
  end

  def more?(has_more)
    has_more == true && @page < Hardcover::Discovery::MAX_PAGE
  end

  def request_options
    WebPreview::RequestOptions.new.representation
  end

  def text_param(name, limit)
    value = params[name]
    value.is_a?(String) ? value.gsub(/\p{Cc}/, " ").squish.first(limit) : ""
  end

  def with_catalog(&block)
    Hardcover::Credentials.with_catalog(user: Current.user, &block)
  end

  def json
    @json ||= WebPreview::HardcoverBrowseJson.new(Current.user)
  end

  def following(kind, target_id)
    subscription = Current.user.hardcover_subscriptions.find_by(target_key: HardcoverSubscription.target_key_for(kind, target_id))
    subscription && { id: subscription.id.to_s, status: subscription.status }
  end

  def answer(**body)
    { account: web_preview_account_id, page: @page, **body }
  end
end
