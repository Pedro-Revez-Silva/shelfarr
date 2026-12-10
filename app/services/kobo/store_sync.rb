# frozen_string_literal: true

module Kobo
  class StoreSync
    Result = Data.define(:items, :token, :more, :headers)

    def initialize(device, endpoint:, proxy: StoreProxy.new)
      @device = device
      @local = KoboSync.new(device, endpoint: endpoint)
      @proxy = proxy
    end

    def call(raw_cursor, headers:, query: "")
      authorization = headers.find { |name, _| name.to_s.casecmp?("Authorization") }&.last
      cursor = SyncCursor.new(@device, authorization: authorization)
      parts = cursor.read(raw_cursor)
      local = @local.call(parts.local)
      store_token = parts.store
      store_items = []
      store_more = false
      extra = {}
      unless local.more
        begin
          response = @proxy.call(method: "GET", path: "/v1/library/sync", query: query, headers: headers, sync_token: store_token)
          if [ 401, 403 ].include?(response.status)
            record("authorization")
            return response
          end
          store_items, store_token, store_more = page(response)
          extra = response.headers.select { |name, _| name.start_with?("x-kobo-") }.except("x-kobo-synctoken", "x-kobo-sync")
          record("ok")
        rescue StoreProxy::Unavailable, StoreProxy::InvalidRequest
          record(response && response.status.between?(400, 499) ? "rejected" : "unavailable")
        end
      end
      Result.new(items: local.items + store_items, token: cursor.write(local: local.token, store: store_token),
        more: local.more || store_more, headers: extra)
    rescue StoreProxy::Unavailable
      StoreProxy::Response.new(status: 503, headers: { "content-type" => "application/json" }, body: "")
    end

    private

    def page(response)
      raise StoreProxy::Unavailable unless response.status == 200

      items = response.json(Array)
      token = response.headers["x-kobo-synctoken"]
      unless items.all? { |item| item.is_a?(Hash) } && StoreProxy.safe_header_value?(token, SyncCursor::MAX_STORE_BYTES)
        raise StoreProxy::Unavailable
      end

      local_ids = @device.kobo_deliveries.pluck(:entitlement_id).to_set
      items = items.reject { |item| item.values.any? { |value| value.is_a?(Hash) && local_ids.include?(entitlement_id(value)) } }
      [ items, token, response.headers["x-kobo-sync"].to_s.casecmp?("continue") ]
    end

    def entitlement_id(value)
      %w[BookEntitlement BookSubscriptionEntitlement AudiobookEntitlement].each do |key|
        id = value.dig(key, "Id") if value[key].is_a?(Hash)
        return id if id
      end
      value.dig("ReadingState", "EntitlementId") if value["ReadingState"].is_a?(Hash)
    end

    def record(status)
      @device.update_columns(store_status: status, store_checked_at: Time.current)
    end
  end
end
