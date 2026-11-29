# frozen_string_literal: true

require "capybara/selenium/driver_specializations/chrome_driver"

module ChromeStorageReset
  private

  def execute_cdp(cmd, params = {})
    return super unless cmd == "Storage.clearDataForOrigin" && params[:origin] == "*"

    super("Network.clearBrowserCookies")
    return unless params[:storageTypes].to_s.include?("local_storage")

    origin = session&.server&.base_url
    return unless origin

    super(cmd, { origin: origin, storageTypes: "local_storage" })
  end
end

Capybara::Selenium::Driver::ChromeDriver.prepend(ChromeStorageReset)
