# frozen_string_literal: true

module AgentConfig
  class SettingsTools
    DOWNLOAD_CLIENTS_CATEGORY = "download_clients"
    MAX_SETTINGS = 100
    MAX_VALUE_LENGTH = WebPreview::AdminSettings::MAX_VALUE_LENGTH

    def initialize(context)
      @context = context
    end

    def describe(category)
      return overview if category.blank?
      return download_clients if category == DOWNLOAD_CLIENTS_CATEGORY

      keys = keys_in(category)
      raise ToolFailure.new("Unknown category: #{category}", categories: category_names + [ DOWNLOAD_CLIENTS_CATEGORY ]) if keys.empty?

      { category: category, settings: keys.map { |key| setting_json(key) } }
    end

    def apply(settings, dry_run:)
      raise InvalidArguments, "settings must name at least one setting" if settings.empty?
      raise InvalidArguments, "settings can name at most #{MAX_SETTINGS} settings at once" if settings.size > MAX_SETTINGS

      values = settings.to_h { |key, value| [ key.to_s, scalar_or_list(key, value) ] }
      rejections = values.filter_map { |key, _| refusal(key) }
      candidates = values.reject { |key, value| rejections.any? { |rejection| rejection[:key] == key } || skipped?(key, value) }.to_a
      lookup = ->(key) { values.key?(key.to_s) ? values[key.to_s] : SettingsService.get(key) }
      change = ServerSettings::Change.new(lookup: lookup)

      dry_run ? preview(change, candidates, rejections) : commit(change, candidates, rejections)
    end

    private

    attr_reader :context

    def overview
      {
        categories: category_names.map { |category| { category: category, keys: keys_in(category).map(&:to_s) } } + [
          { category: DOWNLOAD_CLIENTS_CATEGORY, keys: [], note: "Download clients and routing rules are records, not settings. Use manage_download_clients and manage_routing_rules." }
        ],
        secret_handling: "Secret settings are write-only. Read configured: true/false, never the value. Prefer request_secret_from_user so the user types secrets straight into Shelfarr.",
        next: "Call describe_configuration with a category for types, defaults, descriptions and allowed values."
      }
    end

    def download_clients
      downloads = WebPreview::DownloadManagement.new.representation
      {
        category: DOWNLOAD_CLIENTS_CATEGORY,
        client_types: downloads[:client_types],
        attributes: DownloadClientAdministration::ATTRIBUTES.map(&:to_s) - [ "clear_api_key" ],
        secret_attributes: AgentSecretHandoff::DOWNLOAD_CLIENT_FIELDS,
        routing: { providers: downloads[:providers], download_types: downloads[:download_types] },
        defaults: downloads[:defaults]
      }
    end

    def category_names
      SettingsService::DEFINITIONS.values.map { |definition| definition[:category] }.uniq
    end

    def keys_in(category)
      SettingsService::DEFINITIONS.select { |_, definition| definition[:category] == category }.keys
    end

    def setting_json(key)
      definition = SettingsService::DEFINITIONS.fetch(key)
      secret = write_only?(key)
      {
        key: key.to_s,
        label: SettingsService.label_for(key),
        type: definition[:type],
        description: definition[:description].to_s,
        secret: secret,
        value: secret ? nil : SettingsService.get(key),
        configured: secret ? SettingsService.configured?(key) : nil,
        default: secret ? nil : definition[:default],
        options: options(key),
        env_managed: SettingsService.env_managed?(key),
        env_var: definition[:env_overridable] ? SettingsService.env_override_name(key) : nil
      }.compact
    end

    def options(key)
      choices = WebPreview::AdminSettings::CHOICES[key]
      choices&.map { |value, label, _| { value: value, label: label } }
    end

    def write_only?(key)
      SettingsService.secret_setting_key?(key) || WebPreview::AdminSettings::WRITE_ONLY_ADDRESSES.include?(key.to_sym)
    end

    def refusal(key)
      return { key: key, message: "Unknown setting. Call describe_configuration to list settings." } unless SettingsService::DEFINITIONS.key?(key.to_sym)
      return { key: key, message: "Managed by DISABLE_AUTH and cannot be changed from Shelfarr." } if key == "auth_disabled" && SettingsService.auth_disabled_by_environment?
      return { key: key, message: "Managed by #{SettingsService.env_override_name(key)} and cannot be changed from Shelfarr." } if SettingsService.env_managed?(key)

      nil
    end

    def skipped?(key, value)
      ServerSettings::Change.unchanged_secret?(key, value) ||
        (WebPreview::AdminSettings::WRITE_ONLY_ADDRESSES.include?(key.to_sym) && value.to_s.strip.empty?)
    end

    def scalar_or_list(key, value)
      case value
      when String
        raise InvalidArguments, "#{key} is too long" if value.length > MAX_VALUE_LENGTH

        value
      when true, false, Integer then value.to_s
      when nil then ""
      when Array
        raise InvalidArguments, "#{key} must be a list of text" unless value.all?(String) && value.sum(&:length) <= MAX_VALUE_LENGTH

        value
      else
        raise InvalidArguments, "#{key} must be text, a number, true, false or a list of text"
      end
    end

    def preview(change, candidates, rejections)
      checked = candidates.map do |key, value|
        normalized = ServerSettings::Change.normalize(key, value)
        error = change.error_for(key, normalized)
        error ? { key: key, message: "#{SettingsService.label_for(key)}: #{error}" } : nil
      end
      all_rejections = rejections + checked.compact
      {
        dry_run: true,
        valid: all_rejections.empty?,
        would_change: candidates.map(&:first) - all_rejections.map { |rejection| rejection[:key] },
        rejections: all_rejections
      }
    end

    def commit(change, candidates, rejections)
      raise ToolFailure.new("Nothing was saved because some settings were refused.", rejections: rejections) if rejections.any?

      result = change.apply(candidates)
      if result.rejected?
        refused = result.rejections.map { |rejection| { key: rejection.key, message: rejection.text } }
        raise ToolFailure.new("Nothing was saved because some settings were refused.", rejections: refused)
      end

      if result.changed_keys.any?
        ActivityLog.track(action: "agent.configured", user: context.user, details: context.audit_details.merge(tool: "apply_settings", keys: result.changed_keys))
      end
      {
        dry_run: false,
        changed_keys: result.changed_keys,
        unchanged_keys: candidates.map { |key, _| key.to_s } - result.changed_keys,
        follow_up_error: result.follow_up_error&.message,
        checklist: InstanceSnapshot.checklist
      }
    rescue ArgumentError => error
      raise ToolFailure, error.message
    end
  end
end
