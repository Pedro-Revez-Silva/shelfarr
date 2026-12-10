# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/harness"

module Migration
  module Volume
    class HarnessIdentityTest < Minitest::Test
      def harness = Harness.new(docker: nil, scratch: nil, images: {})

      def test_containers_run_as_the_unprivileged_host_user
        Process.stub(:uid, 1001) { Process.stub(:gid, 1002) { assert_equal({ "PUID" => "1001", "PGID" => "1002" }, harness.host_owner) } }
      end

      def test_a_root_caller_is_refused_rather_than_running_the_app_as_root
        Process.stub(:uid, 0) { assert_raises(HarnessError) { harness.host_owner } }
      end
    end
  end
end
