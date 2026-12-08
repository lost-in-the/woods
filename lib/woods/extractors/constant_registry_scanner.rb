# frozen_string_literal: true

require 'active_support/inflector'
require 'set'
require_relative '../source_references/prism_adapter'
require_relative '../source_references/runtime_lookup'

module Woods
  module Extractors
    # Collects possible class names from literal registries. Only the reference
    # pass can turn a candidate into an edge, once every typed unit is known.
    class ConstantRegistryScanner
      LOOKUPS = %i[const_get constantize safe_constantize].freeze
      HANDLER = /(?:Webhook|Event)Handler\z|(?:\A|::)(?:WebhookHandlers|EventHandlers|(?:Webhooks|Events)::Handlers)::/
      EVENT_NAMESPACE = /(?:\A|::)(?:Webhooks?|Events?)(?:::|\z)/
      NAME = SourceReferences::RuntimeLookup::CONSTANT
      COLLECTION_MUTATORS = %i[clear delete delete_if keep_if pop reject! replace shift].freeze

      # @param source [String] original Ruby source
      # @return [Array<Hash>] JSON-compatible owner hints and candidate constant paths
      def self.call(source)
        lookups = source.include?('const_get') || source.include?('constantize')
        return [] unless lookups || source.match?(/Webhook|Event/)

        parsed = ParseCache.parse(source)
        parsed.success? ? new.call(parsed.value, lookups: lookups) : []
      end

      # @param root [Prism::Node] parsed source
      # @param lookups [Boolean] whether the source contains a lookup selector
      # @return [Array<Hash>] declarations that supply dispatch evidence
      def call(root, lookups:)
        @syntax = SourceReferences::PrismAdapter.new
        @lookups = lookups
        @records = Set.new
        declarations(root, [])
        @records.to_a
      end

      private

      def declarations(node, nesting)
        case @syntax.kind(node)
        when :declaration
          name = @syntax.declaration_name(node)
          return unless name

          owner = name.start_with?('::') ? name.delete_prefix('::') : [nesting.first, name].compact.join('::')
          nesting = [owner, *nesting]
          scan_owner(node, nesting)
        when :dynamic_scope, :method, :singleton then return
        end
        node.compact_child_nodes.each { |child| declarations(child, nesting) }
      end

      def scan_owner(node, nesting)
        @nesting = nesting
        statements = node.body&.type == :statements_node ? node.body.body : []
        parent = @syntax.constant_name(@syntax.superclass(node)).to_s
        owner = nesting.first
        if node.type == :class_node && handler?(owner, parent, statements)
          @records << { 'owner' => owner, 'role' => 'handler' }
        end
        return unless @lookups

        @collections = statements.select { |stmt| stmt.type == :constant_write_node }
                                 .group_by(&:name).transform_values do |writes|
          literal_collection(writes.first.value) if writes.one?
        end.compact
        mutated_constants(node.body).each { |name| @collections.delete(name) }
        return if @collections.empty?

        @class_receiver = true
        scan(node.body, {})
      end

      def mutated_constants(node)
        mutated = Set.new
        pending = [node].compact
        until pending.empty?
          current = pending.pop
          next if %i[class_node module_node].include?(current.type) && !current.equal?(node)

          if current.type == :call_node && COLLECTION_MUTATORS.include?(current.name) &&
             current.receiver&.type == :constant_read_node
            mutated.add(current.receiver.name)
          end
          pending.concat(current.compact_child_nodes)
        end
        mutated
      end

      def handler?(owner, parent, statements)
        return true if [owner, parent].any? { |path| HANDLER.match?(path) }
        return false unless EVENT_NAMESPACE.match?(owner) || EVENT_NAMESPACE.match?(parent)

        owner.end_with?('Handler') || parent.end_with?('Handler') ||
          statements.any? { |stmt| stmt.type == :def_node && %i[call handle process perform].include?(stmt.name) }
      end

      def literal_collection(node)
        node = node.receiver if plain_call?(node, :freeze)
        case node&.type
        when :array_node
          node.elements.map(&:unescaped) if node.elements.all? { |item| literal?(item) }
        when :hash_node
          entries = node.elements
          return unless entries.all? { |pair| pair.type == :assoc_node && literal?(pair.key) && literal?(pair.value) }

          entries.to_h { |pair| [[pair.key.type, pair.key.unescaped], pair.value.unescaped] }
        end
      end

      def literal?(node)
        %i[symbol_node string_node].include?(node&.type) && node.unescaped.dup.force_encoding(Encoding::UTF_8).valid_encoding?
      end

      def plain_call?(node, *names)
        node&.type == :call_node && names.include?(node.name) && !node.arguments && !node.block
      end

      def scan(node, bindings)
        return unless node

        return node.body.each { |stmt| scan_statement(stmt, bindings) } if node.type == :statements_node

        if node.type == :if_node
          scan(node.predicate, bindings)
          scan(node.statements, bindings.merge(included_members(node.predicate)))
          return scan(node.respond_to?(:subsequent) ? node.subsequent : node.consequent, bindings)
        end

        case @syntax.kind(node)
        when :declaration, :dynamic_scope then nil
        when :singleton
          return unless @syntax.self_receiver?(node)

          previous = @singleton_methods
          @singleton_methods = true
          scan(node.body, {})
          @singleton_methods = previous
        when :method
          return unless @syntax.local_method?(node)

          previous = @class_receiver
          @class_receiver = !node.receiver.nil? || @singleton_methods
          scan(node.body, resolver_parameters(node))
          @class_receiver = previous
        when :call
          record_lookup(node, bindings) if LOOKUPS.include?(node.name)
          scan(node.receiver, bindings)
          scan(node.arguments, bindings)
          scan_block(node, bindings) if node.block&.type == :block_node
        else
          node.compact_child_nodes.each { |child| scan(child, bindings) }
        end
      end

      # Keep straight-line aliases within their scope. A write under a branch
      # or block invalidates the outer binding before later statements use it.
      def scan_statement(stmt, bindings)
        if stmt.type == :unless_node && stmt.compact_child_nodes.size == 2 &&
           stmt.statements&.body&.one? && stmt.statements.body.first.type == :return_node
          scan(stmt, bindings.dup)
          bindings.merge!(included_members(stmt.predicate))
        elsif stmt.type == :local_variable_write_node
          names = member_names(stmt.value, bindings)
          scan(stmt.value, bindings)
          names.empty? ? bindings.delete(stmt.name) : bindings[stmt.name] = names
        else
          scan(stmt, bindings.dup)
          return if bindings.empty?

          pending = [stmt]
          until pending.empty?
            child = pending.pop
            next if %i[def_node class_node module_node].include?(child.type)

            if child.type.to_s.start_with?('local_variable_') && child.type != :local_variable_read_node
              bindings.delete(child.name)
            end
            pending.concat(child.compact_child_nodes)
          end
        end
      end

      def included_members(predicate)
        return {} unless predicate&.type == :call_node && predicate.name == :include? && !predicate.block

        entries = collection(predicate.receiver)
        args = @syntax.arguments(predicate)
        return {} unless entries.is_a?(Array) && args.one? && args.first.type == :local_variable_read_node

        { args.first.name => entries }
      end

      # A conventional Registry.fetch(key) or .resolve(key) may take its key
      # from outside the file. Its single declared list supplies candidates.
      def resolver_parameters(node)
        return {} unless @nesting.first.end_with?('Registry') && %i[fetch resolve lookup []].include?(node.name)
        return {} unless @collections.size == 1 && @collections.values.first.is_a?(Array)
        return {} unless %i[ITEMS TYPES HANDLERS NAMES KEYS].include?(@collections.keys.first)

        params = node.parameters&.requireds
        return {} unless params&.one? && params.first.type == :required_parameter_node

        { params.first.name => @collections.values.first }
      end

      def scan_block(call, bindings)
        block = call.block
        locals = bindings.except(*block.locals)
        names = block_parameters(block.parameters)
        values = iteration_values(call)
        unless values.size == 2 && names.one? # a hash yields a pair to a single parameter
          names.zip(values).each { |name, members| locals[name] = members if name && members }
        end
        scan(block.body, locals)
      end

      def block_parameters(params)
        case params&.type
        when :block_parameters_node
          Array(params.parameters&.requireds).map { |param| param.name if param.type == :required_parameter_node }
        when :numbered_parameters_node
          (1..params.maximum).map { |index| :"_#{index}" }
        else []
        end
      end

      def collection(node)
        @collections[node.name] if node&.type == :constant_read_node
      end

      def iteration_values(call)
        receiver = call.receiver
        entries = collection(receiver)
        if plain_call?(receiver, :keys, :values) && (hash = collection(receiver.receiver)).is_a?(Hash)
          entries = receiver.name == :keys ? hash.keys.map(&:last) : hash.values
        end
        if entries.is_a?(Hash)
          return [entries.keys.map(&:last)] if call.name == :each_key
          return [entries.values] if call.name == :each_value
          return [entries.keys.map(&:last), entries.values] if %i[each each_pair map collect].include?(call.name)
        elsif entries && %i[each map collect filter_map].include?(call.name)
          return [entries]
        end
        []
      end

      # Follow only a registry member, a hash access or a small set of explicit
      # string operations. Unknown expression shapes have no candidate values.
      def member_names(node, bindings)
        case node&.type
        when :local_variable_read_node then bindings.fetch(node.name, [])
        when :interpolated_string_node then interpolated_names(node, bindings)
        when :call_node
          hash = collection(node.receiver)
          if hash.is_a?(Hash) && %i[fetch []].include?(node.name) && !node.block
            args = @syntax.arguments(node)
            return [] unless args.one?

            key = args.first
            return hash.slice([key.type, key.unescaped]).values if literal?(key)
            return hash.values if key.type == :local_variable_read_node

            return []
          end
          return [] unless plain_call?(node, :to_s, :camelize, :classify)

          names = member_names(node.receiver, bindings)
          return names if node.name == :to_s

          names.map do |name|
            node.name == :camelize ? ActiveSupport::Inflector.camelize(name) : ActiveSupport::Inflector.classify(name)
          end
        else []
        end
      end

      def interpolated_names(node, bindings)
        prefix, expression = node.parts
        return [] unless node.parts.size == 2 && prefix.type == :string_node
        return [] unless expression.type == :embedded_statements_node && expression.statements&.body&.one?

        member_names(expression.statements.body.first, bindings).map { |name| prefix.unescaped + name }
      end

      def record_lookup(node, bindings)
        if node.name == :const_get
          args = @syntax.arguments(node)
          return unless args.one? || (args.size == 2 && %i[true_node false_node].include?(args.last.type))

          namespace = const_get_namespace(node.receiver)
          return unless namespace

          names = member_names(args.first, bindings)
        else
          return unless plain_call?(node, :constantize, :safe_constantize)

          namespace = ''
          names = member_names(node.receiver, bindings)
        end
        return if names.empty?

        @records << { 'owner' => @nesting.first, 'role' => 'registry' }
        names.uniq.each do |name|
          next unless NAME.match?(name)

          next if name.start_with?('::') && !['', 'Object'].include?(namespace)

          path = name.start_with?('::') ? name : "#{namespace}::#{name}"
          @records << { 'owner' => @nesting.first, 'role' => 'registry', 'name' => path, 'nesting' => @nesting }
        end
      end

      def const_get_namespace(receiver)
        if !receiver || receiver.type == :self_node
          return "::#{@nesting.first}" if @class_receiver

          return
        end
        if plain_call?(receiver, :module_parent) && (!receiver.receiver || receiver.receiver.type == :self_node)
          return unless @class_receiver

          parent = @nesting.first.rpartition('::').first
          return parent.empty? ? '' : "::#{parent}"
        end

        path = @syntax.constant_name(receiver)
        path == '::Object' ? '' : path
      end
    end
  end
end
