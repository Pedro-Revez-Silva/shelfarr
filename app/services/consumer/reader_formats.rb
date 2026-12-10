# frozen_string_literal: true

#
module Consumer::ReaderFormats
  class Invalid < StandardError; end

  HEADER = "X-Shelfarr-Reader-Formats"
  SUPPORTED = %w[cbz epub pdf].freeze
  DEFAULT = %w[epub].freeze
  GRAPHIC = %w[cbz pdf].freeze
  MAX_BYTES = 64

  Selection = Data.define(:formats, :declared) do
    def include?(format) = formats.include?(format)
    def graphic? = formats.intersect?(GRAPHIC)
    def default? = formats == DEFAULT
  end

  LEGACY = Selection.new(formats: DEFAULT, declared: false)
  WEB = Selection.new(formats: SUPPORTED, declared: true)

  module_function

  def from(request)
    parse(request.headers[HEADER])
  end

  def parse(value)
    return LEGACY if value.nil?
    raise Invalid, "Declare reader formats as a comma-separated list such as epub,pdf,cbz" unless value.is_a?(String) && value.bytesize.between?(1, MAX_BYTES)

    names = value.split(",", -1).map { |name| name.strip }
    unless names.all? { |name| SUPPORTED.include?(name) }
      raise Invalid, "Unknown or empty reader format; supported formats are #{SUPPORTED.join(",")}"
    end

    Selection.new(formats: names.uniq.sort.freeze, declared: true)
  end
end
