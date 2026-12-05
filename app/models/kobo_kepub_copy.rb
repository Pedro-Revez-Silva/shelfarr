# frozen_string_literal: true

class KoboKepubCopy < ApplicationRecord
  STORAGE_KEY = %r{\A[0-9a-f]{2}/[0-9a-f]{64}\.kepub\.epub\z}

  has_many :kobo_deliveries, dependent: :nullify

  validates :converter, :source_sha256, :sha256, :storage_key, presence: true
  validates :storage_key, format: { with: STORAGE_KEY }, uniqueness: true
  validates :size_bytes, :source_size, numericality: { only_integer: true, greater_than: 0 }

  scope :unreferenced, -> { where.not(id: KoboDelivery.where.not(kobo_kepub_copy_id: nil).select(:kobo_kepub_copy_id)) }

  def self.storage_key_for(sha256, source_sha256:)
    key = Digest::SHA256.hexdigest([ source_sha256, sha256 ].join("\0"))
    "#{key[0, 2]}/#{key}.kepub.epub"
  end
end
