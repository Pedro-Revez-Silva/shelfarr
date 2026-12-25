SimpleCov.configure do
  load_profile "rails"
  enable_coverage :branch
  primary_coverage :branch
  coverage_dir ENV["COVERAGE_DIR"] if ENV["COVERAGE_DIR"] && !ENV["COVERAGE_DIR"].empty?
  command_name ENV.fetch("COVERAGE_COMMAND_NAME", "rails-test-#{Process.pid}")

  add_filter "/config/"
  add_filter "/db/"
  add_filter "/test/"

  minimum_coverage line: 90, branch: 40 unless ENV["COVERAGE_SKIP_MINIMUM"] == "1"
end

SimpleCov.start unless ENV["SIMPLECOV_COLLATE"] == "1"
