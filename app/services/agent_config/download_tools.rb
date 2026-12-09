# frozen_string_literal: true

module AgentConfig
  class DownloadTools
    CLIENT_ATTRIBUTES = (DownloadClientAdministration::ATTRIBUTES.map(&:to_s) - [ "clear_api_key" ]).freeze
    RULE_ATTRIBUTES = %w[provider indexer_name download_type download_client_id enabled].freeze
    SCALARS = [ String, Integer, TrueClass, FalseClass, NilClass ].freeze

    def initialize(context)
      @context = context
    end

    def clients(action, id: nil, client: nil)
      case action
      when "list" then representation.slice(:clients, :client_types, :health)
      when "upsert" then upsert_client(id, scalars(client, CLIENT_ATTRIBUTES, "client"))
      when "test" then test_client(find(DownloadClient, id))
      when "delete" then delete_client(find(DownloadClient, id))
      end
    end

    def rules(action, id: nil, rule: nil)
      case action
      when "list" then representation.slice(:rules, :providers, :download_types)
      when "create" then create_rule(scalars(rule, RULE_ATTRIBUTES, "rule"))
      when "delete" then delete_rule(find(DownloadRoutingRule, id))
      end
    end

    private

    attr_reader :context

    def representation
      WebPreview::DownloadManagement.new.representation
    end

    def find(model, id)
      raise InvalidArguments, "id is required for this action" if id.blank?

      model.find_by(id: id) or raise ToolFailure, "No #{model.model_name.human.downcase} has id #{id}"
    end

    def scalars(values, allowed, name)
      raise InvalidArguments, "#{name} is required for this action" unless values.is_a?(Hash) && values.any?

      unknown = values.keys.map(&:to_s) - allowed
      raise InvalidArguments, "#{name} has unknown fields: #{unknown.join(', ')}. Allowed: #{allowed.join(', ')}" if unknown.any?

      complex = values.reject { |_, value| SCALARS.any? { |type| value.is_a?(type) } }.keys
      raise InvalidArguments, "#{name} fields must be text, numbers or true/false: #{complex.join(', ')}" if complex.any?

      values.transform_keys(&:to_s)
    end

    def upsert_client(id, attributes)
      if attributes.key?("client_type") && !DownloadClient.client_types.key?(attributes["client_type"].to_s)
        raise ToolFailure, "client_type must be one of: #{DownloadClient.client_types.keys.join(', ')}"
      end

      if id.present?
        client = find(DownloadClient, id)
        result = DownloadClientAdministration.update(client, attributes)
        rejected!(client) unless result.saved?
      else
        client = DownloadClientAdministration.create(attributes)
        rejected!(client) unless client.persisted?
      end
      audit("upsert", client_id: client.id, fields: attributes.keys)
      { saved: true, client: client_json(client), next: "Run manage_download_clients action test, or request_secret_from_user for a missing password or API key." }
    rescue ActiveRecord::RecordNotUnique
      raise ToolFailure, "A download client with this name already exists."
    end

    def test_client(client)
      outcome = DownloadClientAdministration.test(client)
      { client_id: client.id.to_s, success: outcome.success?, message: outcome.summary }
    end

    def delete_client(client)
      rules = client.download_routing_rules.count
      DownloadClientAdministration.destroy(client)
      rejected!(client) unless client.destroyed?
      audit("delete", client_id: client.id)
      { deleted: true, client_id: client.id.to_s, removed_routing_rules: rules }
    end

    def create_rule(attributes)
      rule = DownloadRoutingRule.new(attributes)
      rejected!(rule) unless rule.save
      audit("create_rule", rule_id: rule.id)
      { saved: true, rule: representation[:rules].find { |entry| entry[:id] == rule.id.to_s } }
    rescue ActiveRecord::RecordNotUnique
      raise ToolFailure, "A rule for this indexer and download type already exists."
    end

    def delete_rule(rule)
      rule.destroy!
      audit("delete_rule", rule_id: rule.id)
      { deleted: true, rule_id: rule.id.to_s }
    end

    def client_json(client)
      representation[:clients].find { |entry| entry[:id] == client.id.to_s }
    end

    def rejected!(record)
      raise ToolFailure.new("#{record.model_name.human} was not saved.", errors: record.errors.map { |error| { field: error.attribute.to_s, message: error.full_message } })
    end

    def audit(action, **details)
      tool = action.end_with?("_rule") ? "manage_routing_rules" : "manage_download_clients"
      ActivityLog.track(action: "agent.configured", user: context.user, details: context.audit_details.merge(tool: tool, action: action, **details))
    end
  end
end
