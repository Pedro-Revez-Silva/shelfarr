# frozen_string_literal: true

class KoboLocalEntitlement < ApplicationRecord
  belongs_to :kobo_device
  validates :entitlement_id, presence: true
end
