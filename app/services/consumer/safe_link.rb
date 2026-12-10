# frozen_string_literal: true

module Consumer
  module SafeLink
    module_function

    def call(value)
      uri = parse(value.to_s)
      return nil if RemoteResult.failed?(uri)

      uri.to_s if uri.is_a?(URI::HTTPS) && uri.host.present? && uri.userinfo.nil?
    end

    def parse(value)
      URI.parse(value)
    rescue URI::InvalidURIError => error
      RemoteResult::Failed.new(error)
    end
  end
end
