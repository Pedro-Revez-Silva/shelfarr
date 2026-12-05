# frozen_string_literal: true

module Kobo
  #
  module HouseholdAccess
    class Denied < StandardError; end
    Grant = Data.define(:account, :viewer, :share) do
      def owner?
        share.nil?
      end
    end

    module_function

    def visible_books(viewer)
      KoboAccountBook.where(kobo_account_id: visible_accounts(viewer).select(:id))
    end

    def visible_accounts(viewer)
      return KoboAccount.none unless viewer && !viewer.deleted?

      shared = KoboAccountShare.effective.where(recipient_id: viewer.id).select(:kobo_account_id)
      active = KoboAccount.where(user_id: User.active.select(:id))
      active.where(user_id: viewer.id).or(active.where(id: shared))
    end

    def grant(viewer, account)
      return unless viewer && account && !viewer.deleted? && account.user && !account.user.deleted?
      return Grant.new(account: account, viewer: viewer, share: nil) if account.user_id == viewer.id

      share = account.kobo_account_shares.effective.find_by(recipient_id: viewer.id)
      Grant.new(account: account, viewer: viewer, share: share) if share
    end

    def grant!(viewer, account)
      grant(viewer, account) || raise(Denied)
    end

    def delivery_allowed?(delivery)
      book = delivery.kobo_account_book
      file = delivery.kobo_account_book_file
      device = delivery.kobo_device
      return false unless book && file&.ready? && file.kobo_account_book_id == book.id && device && book.deliverable?

      current = grant(device.user, book.kobo_account)
      return false unless current

      current.owner? ? delivery.kobo_account_share_id.nil? : current.share.id == delivery.kobo_account_share_id
    end
  end
end
