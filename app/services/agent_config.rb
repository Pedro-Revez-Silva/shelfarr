# frozen_string_literal: true

module AgentConfig
  class ToolFailure < StandardError
    attr_reader :details

    def initialize(message, details = {})
      super(message)
      @details = details
    end
  end

  class InvalidArguments < StandardError; end

  def self.version
    Shelfarr::ReleaseChannel.current.label
  rescue StandardError
    "Shelfarr"
  end
end
