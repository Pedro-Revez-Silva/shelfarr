# frozen_string_literal: true

module Hardcover
  class Following
    MANUAL_REFRESH_COOLDOWN = 5.minutes
    MAX_SELECTION = 1_000
    RELEASED_STATES = HardcoverSubscriptionItem::REQUESTABLE_STATES - %w[ignored]
    DEFAULT_BOOK_TYPES = [ "ebook" ].freeze
    ACCOUNT_LISTS_TTL = 10.minutes
    FILTERS = {
      "all" => nil,
      "new" => %w[pending],
      "upcoming" => %w[upcoming],
      "requested" => %w[queued requested],
      "attention" => %w[failed],
      "not_requested" => %w[known ignored]
    }.freeze

    class Refused < StandardError
      attr_reader :reason

      def initialize(reason)
        @reason = reason
        super(reason.to_s)
      end
    end

    Started = Data.define(:subscription, :existing)
    AccountLists = Data.define(:lists, :problem)

    def self.permitted_book_types(raw)
      allowed = RequestOptionPolicy.book_types_for(ContentKinds::BOOK)
      requested = Array(raw).map(&:to_s).compact_blank.uniq
      return [] if (requested - allowed).any?

      requested
    end

    def self.target_id(raw)
      id = Integer(raw.to_s, exception: false)
      id if id&.positive?
    end

    def self.default_filter(subscription)
      return "all" if subscription.draft?

      items = subscription.items
      if items.pending.exists? then "new"
      elsif items.failed.exists? then "attention"
      else "all"
      end
    end

    def self.items(subscription, filter)
      scope = subscription.items
      scope = scope.where(state: FILTERS[filter]) if FILTERS[filter]
      scope.order(item_order(subscription))
    end

    def self.item_order(subscription)
      if subscription.author?
        Arel.sql("release_date IS NULL, release_date DESC, title ASC")
      elsif subscription.list?
        Arel.sql("position IS NULL, position ASC, entry_added_at DESC, id ASC")
      else
        Arel.sql("entry_added_at IS NULL, entry_added_at DESC, id ASC")
      end
    end

    def self.account_lists(connection)
      lists = Rails.cache.fetch("hardcover:account-lists:v1:#{connection.id}:#{connection.hardcover_user_id}", expires_in: ACCOUNT_LISTS_TTL) do
        Credentials.with_connection(connection) do |credential|
          API.user_lists(user_id: connection.hardcover_user_id, credential: credential)
        end
      end
      AccountLists.new(lists: lists, problem: nil)
    rescue HardcoverClient::Error, Credentials::Unavailable => e
      AccountLists.new(lists: [], problem: e.is_a?(HardcoverClient::RateLimitError) ? :rate_limited : :unavailable)
    end

    def initialize(user)
      @user = user
    end

    def connection
      @user.hardcover_connection
    end

    def start(kind:, target_id:)
      raise Refused, :invalid_kind unless HardcoverSubscription::KINDS.include?(kind)

      attrs = resolve_target(kind, target_id)
      subscription = @user.hardcover_subscriptions.find_or_initialize_by(target_key: HardcoverSubscription.target_key_for(kind, attrs[:hardcover_target_id]))
      return Started.new(subscription: subscription, existing: true) if subscription.persisted? && !subscription.draft?

      HardcoverSubscription.transaction do
        if subscription.persisted? && subscription.hardcover_account_id != attrs[:hardcover_account_id]
          subscription.items.delete_all
          subscription.sync_generation += 1
        end
        subscription.assign_attributes(attrs.merge(kind: kind, status: "draft", snapshot_state: "pending", last_error: nil))
        subscription.book_types = DEFAULT_BOOK_TYPES if subscription.book_types.empty?
        subscription.save!
      end
      HardcoverSubscriptionSyncJob.perform_later(subscription.id, mode: "snapshot")
      Started.new(subscription: subscription, existing: false)
    end

    def confirm(subscription, book_types:, automatic:, ids:, select_all:, released_only: false)
      raise Refused, :not_ready unless subscription.snapshot_ready?

      queued = 0
      HardcoverSubscription.transaction do
        baseline = subscription.snapshot_completed_at || Time.current
        subscription.update!(
          status: "active",
          book_types: book_types,
          automatic: automatic,
          automatic_enabled_at: automatic ? Time.current : nil,
          baseline_established_at: baseline,
          sync_cursor_at: baseline,
          next_sync_at: Time.current + subscription.sync_interval,
          consecutive_failures: 0,
          last_error: nil
        )
        queued = queue(selected_items(subscription, ids: ids, select_all: select_all, released_only: released_only), book_types)
      end
      HardcoverImportJob.perform_later if queued.positive?
      queued
    end

    def request(subscription, items:, book_types:)
      raise Refused, :draft if subscription.draft?

      queued = queue(items, book_types)
      HardcoverImportJob.perform_later if queued.positive?
      queued
    end

    def check(subscription)
      return :paused if subscription.paused?
      return :loading if subscription.snapshot_loading?
      return :recent if subscription.last_synced_at.present? && subscription.last_synced_at > MANUAL_REFRESH_COOLDOWN.ago

      mode = subscription.draft? || subscription.author? ? "snapshot" : "manual"
      subscription.update!(snapshot_state: "pending") if mode == "snapshot"
      HardcoverSubscriptionSyncJob.perform_later(subscription.id, mode: mode)
      :checking
    end

    def pause(subscription)
      subscription.pause!("Paused by you.") unless subscription.draft?
    end

    def resume(subscription)
      if subscription.requires_connection?
        return :needs_connection unless connection&.usable?
        return :other_account unless subscription.owned_by_connection?(connection)
      end

      subscription.resume! if subscription.paused?
      :resumed
    end

    def update_item(subscription, item, action)
      case action
      when "ignore"
        item.update!(state: "ignored") if item.state.in?(%w[known pending failed upcoming])
      when "restore"
        item.update!(state: item.unreleased? ? "upcoming" : "pending") if item.ignored?
      when "retry"
        if item.failed? && !subscription.draft?
          item.update!(state: "queued", wanted: true, next_attempt_at: nil, claim_token: nil, claimed_at: nil, attempts: 0)
          HardcoverImportJob.perform_later
        end
      else
        return :unknown
      end
      :done
    end

    def eligible_items(subscription)
      subscription.items.where(state: RELEASED_STATES).order(:id).limit(MAX_SELECTION).to_a.select(&:requestable?)
    end

    def selected_items(subscription, ids:, select_all:, released_only: false)
      return eligible_items(subscription) if select_all
      return chosen_items(subscription, ids).select { |item| item.state.in?(RELEASED_STATES) && item.requestable? } if released_only

      chosen_items(subscription, ids)
    end

    def chosen_items(subscription, ids)
      ids = Array(ids).filter_map { |value| Integer(value.to_s, exception: false) }.uniq.first(MAX_SELECTION)
      return [] if ids.empty?

      subscription.items.where(id: ids).to_a
    end

    private

    def queue(items, book_types)
      queued = 0
      items.each do |item|
        if item.upcoming?
          item.update!(wanted: true, book_types: book_types)
        elsif item.requestable?
          item.queue_for_import!(book_types)
          queued += 1
        end
      end
      queued
    end

    def resolve_target(kind, target_id)
      case kind
      when "want_to_read"
        raise Refused, :needs_connection unless connection&.usable?

        { title: "Want to Read", hardcover_target_id: nil, owner_username: connection.hardcover_username, slug: nil,
          hardcover_account_id: connection.hardcover_user_id, personal: true }
      when "list"
        list = with_reader(kind) { |credential, owner_read| find_list(valid_target_id(target_id), credential, owner_read) }
        { title: list.name, hardcover_target_id: list.id, slug: list.slug, description: list.description, owner_username: list.owner_username,
          hardcover_account_id: list.owner_id, personal: list.public != true }
      when "author"
        id = valid_target_id(target_id)
        author = with_reader(kind) do |credential|
          found = API.author(id, credential: credential)
          found.canonical_id.present? ? API.author(found.canonical_id, credential: credential) : found
        end
        { title: author.name, hardcover_target_id: author.id, slug: author.slug, description: author.bio, image_url: author.image_url,
          hardcover_account_id: nil, personal: false }
      end
    end

    def valid_target_id(raw)
      self.class.target_id(raw) || raise(HardcoverClient::NotFoundError, "Invalid Hardcover identifier")
    end

    def find_list(id, credential, owner_read)
      return API.list(id, credential: credential, public_only: true) unless owner_read

      list = API.list(id, credential: credential, public_only: false)
      return list if list.public == true || list.owner_id == connection.hardcover_user_id

      raise HardcoverClient::NotFoundError, "List not found or not visible to this account"
    end

    def with_reader(kind)
      if kind == "list" && connection&.usable?
        Credentials.with_connection(connection, account_id: connection.hardcover_user_id) { |credential| yield credential, true }
      else
        Credentials.with_catalog(user: @user) { |credential| yield credential, false }
      end
    end
  end
end
