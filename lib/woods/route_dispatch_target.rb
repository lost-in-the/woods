# frozen_string_literal: true

module Woods
  # Normalizes and resolves additive `target_member` records for route-dispatch
  # edges from generation-bound controller node facts.
  #
  # Route units carry only the route-table action name (`{ kind: 'action', name: ... }`),
  # while controller nodes carry runtime-reflected `action_sources`,
  # `inherited_gem_actions`, `inherited_gem_action_owners`, `actions`, and
  # `action_missing`. Resolving in {DependencyGraph} keeps controller edits from
  # leaving stale owner facts on carried route units and preserves full and
  # incremental equivalence.
  module RouteDispatchTarget
    RESOLUTIONS = %w[
      resolved
      inherited_gem_action
      implicit_render
      dynamic_action
      missing_action
      unresolved_controller
      unresolved
    ].freeze

    SOURCE_STRING_KEYS = %i[owner defined_in file].freeze
    SOURCE_INTEGER_KEYS = %i[line column].freeze

    class << self
      # @param value [Object] raw `target_member` hash (string or symbol keys)
      # @return [Hash{Symbol => Object}, nil] canonical symbol-keyed member record
      def normalize_member(value)
        return nil unless value.is_a?(Hash)

        kind = string_field(value, :kind)
        name = string_field(value, :name)
        return nil unless kind && name

        member = { kind: kind, name: name }
        resolution = string_field(value, :resolution)
        member[:resolution] = resolution if resolution && RESOLUTIONS.include?(resolution)
        member.merge(normalize_source_entry(value))
      end

      # @param value [Object] controller `metadata[:action_sources]` hash
      # @return [Hash{String => Hash{Symbol => Object}}] sorted, canonical entries
      def normalize_action_sources(value)
        return {} unless value.is_a?(Hash)

        value.each_with_object({}) do |(action, entry), normalized|
          name = action.to_s
          next if name.empty?

          source = normalize_source_entry(entry)
          normalized[name] = source unless source.empty?
        end.sort.to_h
      end

      # @param value [Object] controller `inherited_gem_actions` or persisted owner map
      # @return [Hash{String => String}] sorted action => owner map
      def normalize_owner_map(value)
        return {} unless value.is_a?(Hash)

        value.each_with_object({}) do |(action, entry), owners|
          name = action.to_s
          owner = entry.is_a?(Hash) ? string_field(entry, :owner) : non_empty_string(entry)
          owners[name] = owner if !name.empty? && owner
        end.sort.to_h
      end

      # Resolve a normalized `target_member` against the target's `:controller` node.
      #
      # @param member [Hash{Symbol => Object}]
      # @param controller_node [Hash, nil] the target's `:controller` graph node
      # @param template_actions [#call, nil] lazy Set/Array of implicit-render action names
      # @return [Hash{Symbol => Object}] freshly resolved copy
      def resolve(member, controller_node:, template_actions: nil)
        base = { kind: member[:kind], name: member[:name] }
        return member.dup unless member[:kind] == 'action'
        return base.merge(resolution: 'unresolved_controller') if controller_node.nil?

        resolve_controller_action(base, member[:name], controller_node, template_actions)
      end

      # Shape additive `target_member` / `target_members` hop attributes for the
      # selected target type. Controller action members apply only when the hop
      # selects the `:controller` unit, never a colliding non-controller type.
      #
      # @param edges [Array<Hash>] forward edge records for one target identifier
      # @param target_type [Symbol, String] the selected hop target type
      # @return [Hash] `{}` or `{ target_member: Hash }` or `{ target_members: Array<Hash> }`
      def hop_member_attributes(edges, target_type:)
        members = edges.filter_map { |edge| edge[:target_member] }
        members.reject! { |member| member[:kind] == 'action' } unless target_type.to_s == 'controller'
        distinct = members.uniq.sort_by { |member| [member[:kind].to_s, member[:name].to_s] }
        return {} if distinct.empty?

        distinct.size == 1 ? { target_member: distinct.first } : { target_members: distinct }
      end

      private

      def resolve_controller_action(base, name, node, template_actions)
        source = node[:action_sources]&.[](name)
        return base.merge(resolution: 'resolved').merge(source) if source

        if Array(node[:inherited_gem_actions]).include?(name)
          owner = node.dig(:inherited_gem_action_owners, name)
          attrs = { resolution: 'inherited_gem_action' }
          attrs[:owner] = owner if owner
          return base.merge(attrs)
        end

        return resolve_from_inventory(base, name, node, template_actions) if node[:actions].is_a?(Array)
        return base.merge(resolution: 'dynamic_action') if node[:action_missing] == true

        base.merge(resolution: 'unresolved')
      end

      def resolve_from_inventory(base, name, node, template_actions)
        return base.merge(resolution: 'resolved') if node[:actions].include?(name)
        return base.merge(resolution: 'dynamic_action') if node[:action_missing] == true
        return base.merge(resolution: 'implicit_render') if template_actions&.call&.include?(name)

        base.merge(resolution: 'missing_action')
      end

      def normalize_source_entry(entry)
        return {} unless entry.is_a?(Hash)

        normalized = {}
        SOURCE_STRING_KEYS.each do |key|
          val = string_field(entry, key)
          normalized[key] = val if val
        end
        SOURCE_INTEGER_KEYS.each do |key|
          val = integer_field(entry, key)
          normalized[key] = val unless val.nil?
        end
        normalized
      end

      def string_field(hash, key)
        non_empty_string(hash.key?(key) ? hash[key] : hash[key.to_s])
      end

      def non_empty_string(value)
        return nil if value.nil?

        str = value.to_s
        str.empty? ? nil : str
      end

      def integer_field(hash, key)
        raw = hash.key?(key) ? hash[key] : hash[key.to_s]
        raw if raw.is_a?(Integer)
      end
    end
  end
end
