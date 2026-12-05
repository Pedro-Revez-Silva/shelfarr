# frozen_string_literal: true

class AndroidUpdateRefreshJob < ApplicationJob
  queue_as :default

  def perform(force: false)
    outcome = AndroidUpdates::Refresher.new.call(force: force)
    Rails.logger.debug { "[AndroidUpdates] Refresh #{outcome.status}: #{outcome.channels.to_json}" }
    outcome.status
  end
end
