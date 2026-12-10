# frozen_string_literal: true

#
module Consumer::ReaderFeatures
  class Invalid < StandardError; end

  HEADER = "X-Shelfarr-Reader-Features"
  SUPPORTED = %w[read-along].freeze
  MAX_BYTES = 128
  NAME = /\A[a-z][a-z0-9-]{0,31}\z/

  Selection = Data.define(:features) do
    def read_along? = features.include?("read-along")
  end

  NONE = Selection.new(features: [].freeze)
  WEB = Selection.new(features: SUPPORTED)

  module_function

  def from(request)
    parse(request.headers[HEADER])
  end

  def parse(value)
    return NONE if value.nil?
    raise Invalid, "Declare reader features as a comma-separated list such as read-along" unless value.is_a?(String) && value.bytesize.between?(1, MAX_BYTES)

    names = value.split(",", -1).map(&:strip)
    raise Invalid, "Reader feature names are lowercase words joined by hyphens" unless names.all? { |name| name.match?(NAME) }

    Selection.new(features: (names & SUPPORTED).sort.freeze)
  end
end
