# frozen_string_literal: true

Rails.application.config.after_initialize do
  AndroidUpdates::InitialRefresh.call if defined?(Rails::Server)
rescue StandardError => e
  Rails.logger.error "[AndroidUpdates] Could not schedule the Android build refresh: #{e.class.name}"
end
