# frozen_string_literal: true

class KoboDelivery < ApplicationRecord
  belongs_to :kobo_device
  belongs_to :book, optional: true
  belongs_to :kobo_account_book, optional: true
  belongs_to :kobo_account_share, optional: true
  belongs_to :kobo_account_book_file, optional: true
  belongs_to :kobo_kepub_copy, optional: true

  def private_source?
    kobo_account_book_id.present?
  end

  def deliverable?
    !private_source? || Kobo::HouseholdAccess.delivery_allowed?(self)
  end

  def kepub_copy?
    !private_source? && publication&.fetch("kepub", nil).is_a?(Hash)
  end

  def open_file
    return open_private_file if private_source?
    return open_source unless kepub_copy?

    source = open_source
    Kobo::KepubCache.open(kobo_kepub_copy, sha256: publication.dig("kepub", "sha256"), source: source)
  ensure
    source&.close unless source&.closed?
  end

  def open_source
    raise KoboPublication::Unavailable, "This book is no longer in the library" unless book

    KoboPublication.new(book).open_file(expected_fingerprint: publication.fetch("fingerprint"))
  end

  def cover
    file = private_source? ? open_file : open_source
    KoboPublication.new(book).cover(file)
  ensure
    file&.close unless file&.closed?
  end

  private

  def open_private_file
    raise KoboPublication::Unavailable, "Access to this shared book has ended" unless deliverable?

    cached = kobo_account_book_file
    unless publication.fetch("fingerprint") == self.class.private_fingerprint(cached)
      raise KoboPublication::Unavailable, "The shared copy changed; send it again"
    end
    file = Kobo::BookCache.open(cached)
    cached.update_columns(last_used_at: Time.current)
    file
  end

  class << self
    def private_fingerprint(cached)
      "kobo-account:#{cached.id}:#{cached.sha256}"
    end
  end
end
