# frozen_string_literal: true

require "test_helper"
require "nokogiri"

class MobileAppNameTest < ActiveSupport::TestCase
  test "both mobile apps carry the beta name while this source releases a beta" do
    channel = Shelfarr::ReleaseChannel.load(Rails.root)
    expected = channel.beta? ? "Shelfarr Beta" : "Shelfarr"

    assert_equal expected, android_app_name
    %w[Info.plist Info-Debug.plist].each do |plist|
      assert_equal expected, ios_display_name(plist), plist
    end
  end

  private

  def android_app_name
    strings = Nokogiri::XML(Rails.root.join("apps/android/app/src/main/res/values/strings.xml").read)
    strings.at_xpath("/resources/string[@name='app_name']")&.text
  end

  def ios_display_name(plist)
    document = Nokogiri::XML(Rails.root.join("apps/ios/Shelfarr", plist).read)
    document.at_xpath("/plist/dict/key[text()='CFBundleDisplayName']/following-sibling::string[1]")&.text
  end
end
