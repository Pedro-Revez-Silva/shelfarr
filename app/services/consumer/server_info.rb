# frozen_string_literal: true

module Consumer
  module ServerInfo
    API_VERSIONS = [ 1 ].freeze
    FEATURES = %w[requests].freeze

    module_function

    def server_version
      path = Rails.root.join("VERSION")
      value = File.exist?(path) ? File.read(path, 64).to_s.strip : ""
      value.match?(/\A[0-9A-Za-z][0-9A-Za-z._+-]{0,63}\z/) ? value : "unknown"
    end
  end
end
