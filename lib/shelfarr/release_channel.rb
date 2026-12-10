# frozen_string_literal: true

require "date"
require "yaml"

module Shelfarr
  class ReleaseChannel
    class Invalid < StandardError; end

    SOURCE = "config/release_channel.yml"
    KEYS = %w[branch channel series].freeze
    NAMES = %w[stable beta].freeze
    SERIES_FORMAT = /\A(?<major>[1-9]\d{0,2})\.\d{1,3}\z/
    FIRST_SEPARATE_MAJOR = 2
    CALENDAR_VERSION = /\A(?<date>20\d{2}\.\d{2}\.\d{2})\.(?<number>[1-9]\d{0,5})\z/
    BETA_SUFFIX = "-beta"
    REGISTRY = "ghcr.io"
    REPOSITORY_FORMAT = %r{\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\z}
    COMPANION_SUFFIX = "-libation"
    DEFAULT_REPOSITORY = "Pedro-Revez-Silva/shelfarr"

    attr_reader :name, :series, :branch

    def self.load(root)
      path = File.join(root.to_s, SOURCE)
      raise Invalid, "#{SOURCE} is missing" unless File.file?(path)

      document = YAML.safe_load(File.read(path, 4096))
      raise Invalid, "#{SOURCE} must be a mapping" unless document.is_a?(Hash)
      raise Invalid, "#{SOURCE} must name exactly #{KEYS.join(', ')}" unless document.keys.sort == KEYS

      new(name: document["channel"], series: document["series"], branch: document["branch"])
    rescue Psych::Exception => error
      raise Invalid, "#{SOURCE} is not valid YAML: #{error.message}"
    end

    def self.current
      @current ||= load(Rails.root)
    end

    def self.repository_or_default(repository)
      repository.is_a?(String) && repository.match?(REPOSITORY_FORMAT) ? repository : DEFAULT_REPOSITORY
    end

    def self.calendar_version?(version)
      match = CALENDAR_VERSION.match(version.to_s)
      return false unless match

      year, month, day = match[:date].split(".").map { |part| Integer(part, 10) }
      Date.valid_date?(year, month, day)
    end

    def self.published_version?(version)
      calendar_version?(version.to_s.delete_suffix(BETA_SUFFIX))
    end

    def self.beta_version?(version)
      published_version?(version) && version.end_with?(BETA_SUFFIX)
    end

    def initialize(name:, series:, branch:)
      raise Invalid, "Release channel must be one of #{NAMES.join(', ')}, not #{name.inspect}" unless NAMES.include?(name)
      match = series.match(SERIES_FORMAT) if series.is_a?(String)
      raise Invalid, "Release series must look like 2.0, not #{series.inspect}" unless match

      major = Integer(match[:major], 10)
      raise Invalid, "Shelfarr #{series} is released from main without a release channel" if major < FIRST_SEPARATE_MAJOR

      line = "v#{major}"
      raise Invalid, "Release series #{series} is published from branch #{line}, not #{branch.inspect}" unless branch == line

      @name = name
      @series = series
      @branch = branch
      @line = line
      freeze
    end

    def beta?
      name == "beta"
    end

    def stable?
      name == "stable"
    end

    def label
      beta? ? "Shelfarr #{series} Beta" : "Shelfarr #{series}"
    end

    def image_channel_tag
      beta? ? "beta" : "latest"
    end

    def package_suffix
      "-#{@line}"
    end

    def tag_prefix
      "#{@line}-"
    end

    def image_name(repository)
      "#{REGISTRY}/#{package_path(repository)}#{package_suffix}"
    end

    def companion_image_name(repository)
      "#{image_name(repository)}#{COMPANION_SUFFIX}"
    end

    def version_for(calendar_version)
      raise Invalid, "#{calendar_version.inspect} is not a calendar build number" unless self.class.calendar_version?(calendar_version)

      beta? ? "#{calendar_version}#{BETA_SUFFIX}" : calendar_version
    end

    def tag_for(version)
      raise Invalid, "#{version.inspect} is not a published build number" unless self.class.published_version?(version)

      "#{tag_prefix}#{version}"
    end

    def release_version_from_tag(tag_name)
      tag = tag_name.to_s
      return nil unless tag.start_with?(tag_prefix)

      version = tag.delete_prefix(tag_prefix)
      version if self.class.published_version?(version)
    end

    def offers?(version)
      return false unless self.class.published_version?(version)

      beta? || !self.class.beta_version?(version)
    end

    private

    def package_path(repository)
      raise Invalid, "GitHub repository must look like owner/name, not #{repository.inspect}" unless repository.is_a?(String) && repository.match?(REPOSITORY_FORMAT)

      repository.downcase
    end
  end
end
