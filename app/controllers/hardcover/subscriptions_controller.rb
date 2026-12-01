# frozen_string_literal: true

module Hardcover
  # Previewing, following, and managing Hardcover lists, Want to Read
  # shelves, and authors. Every lookup is scoped to the signed-in user.
  class SubscriptionsController < ApplicationController
    PER_PAGE = 48
    FILTERS = Following::FILTERS

    before_action :require_hardcover
    before_action :set_subscription, except: [ :index, :create ]

    def index
      return if open_web_app { web_preview_following_path }

      @connection = Current.user.hardcover_connection
      @subscriptions = Current.user.hardcover_subscriptions.order(Arel.sql("status = 'draft'"), :title).to_a
      @item_counts = HardcoverSubscriptionItem.where(hardcover_subscription_id: @subscriptions.map(&:id)).group(:hardcover_subscription_id, :state).count
      load_account_lists if @connection&.usable?
    end

    def create
      kind = params[:kind].to_s
      started = following.start(kind: kind, target_id: params[:hardcover_target_id])
      if started.existing
        redirect_to hardcover_subscription_path(started.subscription), notice: "You already follow #{started.subscription.title}."
      else
        redirect_to hardcover_subscription_path(started.subscription)
      end
    rescue Following::Refused => e
      if e.reason == :needs_connection
        redirect_to profile_path, alert: "Connect your Hardcover account to use your Want to Read shelf."
      else
        redirect_to hardcover_subscriptions_path, alert: "Choose a list, Want to Read shelf, or author to follow."
      end
    rescue HardcoverClient::NotFoundError
      redirect_to hardcover_subscriptions_path, alert: "Hardcover could not find that #{kind}, or it is private."
    rescue HardcoverClient::RateLimitError
      redirect_to hardcover_subscriptions_path, alert: "Hardcover's rate limit was reached. Try again in a few minutes."
    rescue HardcoverClient::Error, Credentials::Unavailable => e
      redirect_to hardcover_subscriptions_path, alert: "Could not load that #{kind} from Hardcover: #{e.message}"
    rescue ActiveRecord::RecordInvalid => e
      redirect_to hardcover_subscriptions_path, alert: e.record.errors.full_messages.to_sentence
    end

    def show
      return if open_web_app { web_preview_following_item_path(@subscription, web_app_query(:filter, :page)) }

      @filter = FILTERS.key?(params[:filter]) ? params[:filter] : Following.default_filter(@subscription)
      scope = Following.items(@subscription, @filter)
      @state_counts = @subscription.items.group(:state).count
      @total_items = scope.count
      @page_count = [ (@total_items.to_f / PER_PAGE).ceil, 1 ].max
      @page = params[:page].to_i.clamp(1, @page_count)
      @items = scope.limit(PER_PAGE).offset((@page - 1) * PER_PAGE).to_a
      @existing_books_lookup = Book.preload_by_work_ids(@items.map(&:work_id))
      @available_book_types = RequestOptionPolicy.book_types_for(ContentKinds::BOOK)
    end

    # Confirms a draft (baseline + optional automatic sync) or changes the settings of a followed subscription.
    def update
      book_types = Following.permitted_book_types(params[:book_types])
      if book_types.empty?
        redirect_to hardcover_subscription_path(@subscription), alert: "Choose at least one format to request."
        return
      end

      automatic = ActiveModel::Type::Boolean.new.cast(params[:automatic]) == true
      if @subscription.draft?
        confirm_draft(book_types, automatic)
      else
        held = @subscription.update_settings!(book_types: book_types, automatic: automatic)
        notice = "Settings saved."
        notice += " #{helpers.pluralize(held, 'book')} waiting for an automatic request moved to New for you to review." if held.positive?
        redirect_to hardcover_subscription_path(@subscription), notice: notice
      end
    end

    def request_items
      book_types = Following.permitted_book_types(params[:book_types])
      items = selected_items
      if book_types.empty? || items.empty?
        redirect_to hardcover_subscription_path(@subscription, filter: params[:filter]), alert: "Select at least one book and one format."
        return
      end
      if @subscription.draft?
        redirect_to hardcover_subscription_path(@subscription), alert: "Confirm the preview first."
        return
      end

      queued = following.request(@subscription, items: items, book_types: book_types)
      redirect_to hardcover_subscription_path(@subscription, filter: "requested"),
        notice: queued.positive? ? "Queued #{helpers.pluralize(queued, 'book')} for request." : "Nothing to request."
    end

    def refresh
      case following.check(@subscription)
      when :paused
        redirect_to hardcover_subscription_path(@subscription), alert: "Resume this subscription first."
      when :loading
        redirect_to hardcover_subscription_path(@subscription), notice: "Already loading from Hardcover."
      when :recent
        redirect_to hardcover_subscription_path(@subscription), notice: "Checked recently. Try again in a few minutes."
      else
        redirect_to hardcover_subscription_path(@subscription), notice: "Checking Hardcover for changes."
      end
    end

    def pause
      following.pause(@subscription)
      redirect_to hardcover_subscription_path(@subscription), notice: "Paused. Nothing new will be requested until you resume.", status: :see_other
    end

    def resume
      case following.resume(@subscription)
      when :needs_connection
        redirect_to profile_path, alert: "Reconnect your Hardcover account first."
      when :other_account
        redirect_to hardcover_subscription_path(@subscription), alert: "This follows a different Hardcover account than the one connected now.", status: :see_other
      else
        redirect_to hardcover_subscription_path(@subscription), notice: "Resumed.", status: :see_other
      end
    end

    def destroy
      title = @subscription.title
      @subscription.destroy!
      redirect_to hardcover_subscriptions_path, notice: "Stopped following #{title}. Existing requests were kept.", status: :see_other
    end

    def update_item
      item = @subscription.items.find(params[:item_id])
      if following.update_item(@subscription, item, params[:item_action]) == :unknown
        redirect_to hardcover_subscription_path(@subscription), alert: "Unknown action."
        return
      end
      redirect_to hardcover_subscription_path(@subscription, filter: params[:filter], page: params[:page]), status: :see_other
    end

    private

    def following
      @following ||= Following.new(Current.user)
    end

    def require_hardcover
      return if HardcoverIntegration.enabled?

      redirect_to root_path, alert: "Hardcover is disabled on this Shelfarr instance."
    end

    def set_subscription
      @subscription = Current.user.hardcover_subscriptions.find_by(id: params[:id])
      return if @subscription

      redirect_to hardcover_subscriptions_path, alert: "That subscription was not found."
    end

    def load_account_lists
      lists = Following.account_lists(@connection)
      @account_lists = lists.lists
      @account_lists_error = case lists.problem
      when :rate_limited then "Hardcover's rate limit was reached; your lists will load again shortly."
      when :unavailable then "Your Hardcover lists could not be loaded right now."
      end
    end

    def confirm_draft(book_types, automatic)
      queued = following.confirm(@subscription, book_types: book_types, automatic: automatic, ids: params[:item_ids], select_all: params[:select_all] == "1")
      message = "Following #{@subscription.title}."
      message += " Queued #{helpers.pluralize(queued, 'book')} for request." if queued.positive?
      message += automatic ? " New additions will be requested automatically." : " New additions will be listed here for you to review."
      redirect_to hardcover_subscription_path(@subscription), notice: message
    rescue Following::Refused
      redirect_to hardcover_subscription_path(@subscription), alert: "Wait for the preview to finish loading."
    end

    def selected_items
      following.selected_items(@subscription, ids: params[:item_ids], select_all: params[:select_all] == "1")
    end
  end
end
