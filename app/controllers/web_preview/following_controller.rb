# frozen_string_literal: true

class WebPreview::FollowingController < WebPreview::APIController
  include WebPreviewHardcoverAnswers

  CHANGED = "This follow changed after the page was shown, for example because Hardcover was checked again or another account was connected. Review it and try again."
  NOT_CONFIRMED = "Confirm the preview first."
  NOT_READY = "Wait for the preview to finish loading."
  NO_FORMATS = "Choose at least one format to request."
  NOTHING_SELECTED = "Select at least one book and one format."
  NEEDS_CONNECTION = "Connect your Hardcover account in Account first."
  OTHER_ACCOUNT = "This follows a different Hardcover account than the one connected now."
  CHECK_NOTICES = {
    paused: "Resume this follow first.",
    loading: "Already loading from Hardcover.",
    recent: "Checked recently. Try again in a few minutes.",
    checking: "Checking Hardcover for changes."
  }.freeze

  rescue_from ActionDispatch::Http::Parameters::ParseError, with: -> { render_error("invalid_request", :bad_request) }
  before_action :set_subscription, except: [ :index, :create ]

  def index
    connection = Current.user.hardcover_connection
    render json: {
      account: web_preview_account_id,
      connection: json.connection,
      catalogue: Hardcover::Credentials.catalog_available?(user: Current.user),
      yours: connection&.usable? ? json.yours(connection) : nil,
      subscriptions: json.summaries
    }
  end

  def create
    kind = body["kind"]
    target = body["target_id"]
    return invalid unless kind.is_a?(String) && (target.nil? || target.is_a?(String))

    started = following.start(kind: kind, target_id: target)
    render json: { account: web_preview_account_id, subscription: json.summary(started.subscription), existing: started.existing }, status: started.existing ? :ok : :created
  rescue Hardcover::Following::Refused => e
    e.reason == :needs_connection ? refuse("hardcover_connection_required", NEEDS_CONNECTION) : invalid
  rescue ActiveRecord::RecordInvalid
    invalid
  end

  def show
    filter = Hardcover::Following::FILTERS.key?(params[:filter]) ? params[:filter] : Hardcover::Following.default_filter(@subscription)
    render json: { account: web_preview_account_id, **json.detail(@subscription, filter: filter, page: WebPreview::FollowingJson.page_number(params[:page])) }
  end

  def confirm
    book_types = permitted_book_types
    automatic = flag("automatic")
    ids = chosen_ids
    released_only = released_only?
    version = body["version"]
    invalid unless version.is_a?(String)
    return if performed?
    return invalid(NO_FORMATS) if book_types.empty?

    queued = locked(draft: true, version: version) { following.confirm(@subscription, book_types: book_types, automatic: automatic, ids: ids, select_all: false, released_only: released_only) }
    return if performed?

    notice = "Following #{@subscription.title}."
    notice += " Queued #{queued_books(queued)} for request." if queued.positive?
    notice += automatic ? " New additions will be requested automatically." : " New additions will be listed here for you to review."
    written(notice)
  rescue Hardcover::Following::Refused
    refuse("following_not_ready", NOT_READY)
  end

  def settings
    return refuse("following_changed", NOT_CONFIRMED) if @subscription.draft?

    book_types = permitted_book_types
    automatic = flag("automatic")
    return if performed?
    return invalid(NO_FORMATS) if book_types.empty?

    held = @subscription.update_settings!(book_types: book_types, automatic: automatic)
    notice = "Settings saved."
    notice += " #{queued_books(held)} waiting for an automatic request moved to New for you to review." if held.positive?
    written(notice)
  end

  def request_items
    book_types = permitted_book_types
    ids = chosen_ids
    released_only = released_only?
    return if performed?

    queued = locked(draft: false) do
      items = following.selected_items(@subscription, ids: ids, select_all: false, released_only: released_only)
      next invalid(NOTHING_SELECTED) if book_types.empty? || items.empty?

      following.request(@subscription, items: items, book_types: book_types)
    end
    return if performed?

    written(queued.positive? ? "Queued #{queued_books(queued)} for request." : "Nothing to request.")
  end

  def check
    outcome = following.check(@subscription)
    written(CHECK_NOTICES.fetch(outcome), outcome: outcome)
  end

  def pause
    following.pause(@subscription)
    written("Paused. Nothing new will be requested until you resume.")
  end

  def resume
    case following.resume(@subscription)
    when :needs_connection then refuse("hardcover_connection_required", NEEDS_CONNECTION)
    when :other_account then refuse("hardcover_other_account", OTHER_ACCOUNT)
    else written("Resumed.")
    end
  end

  def stop
    title = @subscription.title
    @subscription.destroy!
    render json: { account: web_preview_account_id, notice: "Stopped following #{title}. Existing requests were kept." }
  end

  def item
    item = @subscription.items.find_by(id: Hardcover::Following.target_id(params[:item_id]))
    return render_error("not_found", :not_found) unless item

    change = body["change"]
    return invalid unless change.is_a?(String) && following.update_item(@subscription, item, change) == :done

    written(nil)
  end

  private

  def body
    @body ||= request.request_parameters
  end

  def following
    @following ||= Hardcover::Following.new(Current.user)
  end

  def json
    @json ||= WebPreview::FollowingJson.new(Current.user)
  end

  def set_subscription
    id = Hardcover::Following.target_id(params[:id])
    @subscription = id && Current.user.hardcover_subscriptions.find_by(id: id)
    render_error("not_found", :not_found) unless @subscription
  end

  def permitted_book_types
    raw = body["book_types"]
    return invalid unless raw.is_a?(Array) && raw.all?(String)

    Hardcover::Following.permitted_book_types(raw)
  end

  def flag(name)
    value = body[name]
    return value if value == true || value == false

    invalid
  end

  def released_only?
    value = body.fetch("released_only", false)
    return value if value == true || value == false

    invalid
  end

  def chosen_ids
    ids = body["item_ids"]
    return invalid unless ids.is_a?(Array) && ids.all?(String) && ids.size <= Hardcover::Following::MAX_SELECTION

    ids
  end

  def locked(draft:, version: nil)
    @subscription.with_lock do
      next refuse("following_changed", draft ? CHANGED : NOT_CONFIRMED) unless @subscription.draft? == draft
      next refuse("following_changed", CHANGED) unless version.nil? || version == WebPreview::FollowingJson.version(@subscription)

      yield
    end
  end

  def queued_books(count)
    "#{count} #{'book'.pluralize(count)}"
  end

  def written(notice, **extra)
    render json: { account: web_preview_account_id, subscription: json.summary(@subscription.reload), notice: notice, **extra }.compact
  end

  def invalid(message = nil)
    render_error("invalid_request", :unprocessable_entity, message: message) unless performed?
    nil
  end

  def refuse(code, message)
    render_error(code, :conflict, message: message)
  end
end
