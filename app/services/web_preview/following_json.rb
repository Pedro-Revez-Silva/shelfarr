# frozen_string_literal: true

module WebPreview
  class FollowingJson
    PER_PAGE = 48
    COUNTED_STATES = %w[pending upcoming queued requested failed].freeze
    CHECK_FAILED = "The last check of Hardcover did not finish. Use Check now to try again."

    def self.version(subscription)
      parts = [ subscription.id, subscription.status, subscription.sync_generation, subscription.snapshot_completed_at&.utc&.iso8601(6) ]
      Digest::SHA256.hexdigest(parts.join(":")).first(24)
    end

    def self.page_number(raw)
      raw.is_a?(String) ? raw.to_i : 1
    end

    def initialize(user)
      @user = user
      @browse = HardcoverBrowseJson.new(user)
    end

    def connection
      connection = @user.hardcover_connection
      return { state: "none", username: nil } unless connection

      { state: connection.usable? ? "active" : "needs_reconnecting", username: connection.hardcover_username.presence }
    end

    def yours(connection)
      lists = Hardcover::Following.account_lists(connection)
      followed = @user.hardcover_subscriptions.pluck(:target_key, :id, :status).to_h { |key, id, status| [ key, { id: id.to_s, status: status } ] }
      {
        want_to_read: { following: followed["want_to_read"] },
        lists: lists.lists.map { |list| @browse.list(list).merge(following: followed[HardcoverSubscription.target_key_for("list", list.id)]) },
        problem: lists.problem&.to_s
      }
    end

    def summaries
      subscriptions = @user.hardcover_subscriptions.order(Arel.sql("status = 'draft'"), :title).to_a
      counts = HardcoverSubscriptionItem.where(hardcover_subscription_id: subscriptions.map(&:id)).group(:hardcover_subscription_id, :state).count
      subscriptions.map do |subscription|
        mine = COUNTED_STATES.to_h { |state| [ state, counts[[ subscription.id, state ]].to_i ] }
        summary(subscription).merge(counts: mine)
      end
    end

    def summary(subscription)
      {
        id: subscription.id.to_s,
        kind: subscription.kind,
        title: subscription.title.to_s,
        owner: subscription.author? ? nil : subscription.owner_username.presence,
        status: subscription.status,
        pause_reason: subscription.paused? ? subscription.pause_reason.presence : nil,
        automatic: subscription.automatic?,
        book_types: subscription.book_types,
        snapshot: subscription.snapshot_state,
        problem: subscription.last_error.present? ? CHECK_FAILED : nil,
        version: self.class.version(subscription),
        catching_up: subscription.catching_up?,
        checked_at: subscription.last_synced_at&.iso8601(3)
      }
    end

    def detail(subscription, filter:, page:)
      HardcoverSubscription.transaction { coherent_detail(subscription.reload, filter, page) }
    end

    private

    def coherent_detail(subscription, filter, page)
      scope = Hardcover::Following.items(subscription, filter)
      total = scope.count
      pages = [ (total.to_f / PER_PAGE).ceil, 1 ].max
      page = page.clamp(1, pages)
      items = scope.limit(PER_PAGE).offset((page - 1) * PER_PAGE).to_a
      {
        subscription: summary(subscription).merge(
          image: Consumer::SafeLink.call(subscription.image_url),
          hardcover_url: Consumer::SafeLink.call(subscription.hardcover_url),
          truncated: subscription.entries_truncated == true,
          entries_seen: subscription.entries_seen_count.to_i,
          hidden: subscription.author? ? @browse.hidden(subscription.exclusions) : [],
          automatic_limit: HardcoverIntegration.max_automatic_requests_per_run
        ),
        filter: filter,
        counts: filter_counts(subscription.items.group(:state).count),
        page: page,
        pages: pages,
        total: total,
        formats: RequestOptionPolicy.book_types_for(ContentKinds::BOOK),
        items: items.map { |item| item(subscription, item) },
        every_released: every_released(subscription)
      }
    end

    def every_released(subscription)
      ids = Hardcover::Following.new(@user).eligible_items(subscription).map { |item| item.id.to_s }
      { item_ids: ids, limit: Hardcover::Following::MAX_SELECTION, capped: ids.size >= Hardcover::Following::MAX_SELECTION }
    end

    def filter_counts(by_state)
      Hardcover::Following::FILTERS.to_h do |filter, states|
        [ filter, states ? states.sum { |state| by_state[state].to_i } : by_state.values.sum ]
      end
    end

    def item(subscription, item)
      page = WebPreview::BookPage.new(user: @user, work_id: item.work_id, details: { content_kind: ContentKinds::BOOK })
      {
        id: item.id.to_s,
        book: { source: "hardcover", id: item.hardcover_book_id.to_s, metadata: handoff(item) },
        title: item.title.to_s,
        author: item.author.presence,
        series: item.series_name.presence,
        series_position: item.series_position.presence&.to_s,
        cover: @browse.cover(item.cover_url, item.work_id),
        state: item.state,
        wanted: item.wanted?,
        released: item.release_date&.iso8601,
        unreleased: item.unreleased?,
        year: item.release_year,
        problem: item.failed? ? item.last_error.to_s.first(500).presence : nil,
        retrying: item.failed? && item.next_attempt_at.present?,
        resolution: item.resolution.to_s.first(500).presence,
        selectable: item.requestable? || item.upcoming?,
        actions: actions(subscription, item),
        formats: page.states
      }
    end

    def actions(subscription, item)
      [
        ("retry" if item.failed? && !subscription.draft?),
        ("ignore" if item.state.in?(%w[known pending failed upcoming])),
        ("restore" if item.ignored?)
      ].compact
    end

    def handoff(item)
      WebPreview::BookHandoff.store(user: @user, details: { work_id: item.work_id, links: [], title: item.title, author: item.author, year: item.release_year,
        description: item.description.to_s.first(2_000).presence, cover_url: item.cover_url, content_kind: ContentKinds::BOOK })
    end
  end
end
