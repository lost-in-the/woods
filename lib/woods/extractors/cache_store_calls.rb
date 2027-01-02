# frozen_string_literal: true

require 'prism'
require_relative 'cache_call_arguments'

module Woods
  module Extractors
    # Finds calls on cache stores a Ruby file obtains itself, rather than
    # through `Rails.cache`. A store expression is `X.cache_store(...)` (X
    # not `config`), `ActiveSupport::Cache.lookup_store(...)`,
    # `ActiveSupport::Cache::*Store.new(...)`, or an `||`/`or` with a store
    # on either side. A receiver is a store when it is:
    #
    # - a local, instance or class variable, or constant assigned from one;
    # - a method whose last expression is one, assigns one, or reads a bound
    #   variable; an `attr_reader`/`attr_accessor` of a bound instance
    #   variable; or a forwarder or alias of such a method;
    # - a store expression (or an assignment of one) chained directly.
    #
    # Each call records `store` (the receiver at the call site) and
    # `store_origin` (the store expression the receiver was bound from; the
    # receiver itself for a chained call). Local variables follow Ruby's
    # lexical scopes (methods, classes/modules, blocks/lambdas, parameter
    # shadowing, and reassignment). Helpers share only their declaration body
    # and receiver side; instance/class variables and constants remain file-scoped.
    # The file is parsed once; the lexical walk is linear, with returned
    # bindings linked to their helper origins.
    module CacheStoreCalls
      module_function

      # Files without one of these never parse.
      PREFILTER = /\.cache_store\b|ActiveSupport::Cache(?:\.lookup_store\b|::\w+Store\.new\b)/

      # Store method name => cache call type.
      STORE_METHODS = { read: :read, write: :write, fetch: :fetch, delete: :delete, exist?: :exist }.freeze

      STORE_CLASS = /\A(?:::)?ActiveSupport::Cache::\w+Store\z/
      CACHE_MODULE = /\A(?:::)?ActiveSupport::Cache\z/
      ORIGIN_LIMIT = 120

      # Assignment nodes whose target is a name a later call can use.
      BINDINGS = {
        Prism::LocalVariableWriteNode => :local, Prism::LocalVariableOrWriteNode => :local,
        Prism::InstanceVariableWriteNode => :variable, Prism::InstanceVariableOrWriteNode => :variable,
        Prism::ClassVariableWriteNode => :variable, Prism::ClassVariableOrWriteNode => :variable,
        Prism::ConstantWriteNode => :constant, Prism::ConstantOrWriteNode => :constant
      }.freeze

      # File-wide assignment nodes (everything except lexically scoped locals).
      FILE_BINDINGS = {
        Prism::InstanceVariableWriteNode => :variable, Prism::InstanceVariableOrWriteNode => :variable,
        Prism::ClassVariableWriteNode => :variable, Prism::ClassVariableOrWriteNode => :variable,
        Prism::ConstantWriteNode => :constant, Prism::ConstantOrWriteNode => :constant
      }.freeze

      # Receiver reads matched against the bound names of the same kind.
      READS = {
        Prism::LocalVariableReadNode => :local, Prism::InstanceVariableReadNode => :variable,
        Prism::ClassVariableReadNode => :variable, Prism::ConstantReadNode => :constant
      }.freeze

      LOCAL_RESULTS = [Prism::LocalVariableReadNode, Prism::LocalVariableWriteNode, Prism::LocalVariableOrWriteNode,
                       Prism::LocalVariableAndWriteNode].freeze
      SELF_CHANGING = %i[instance_exec instance_eval class_exec class_eval module_exec module_eval class_methods].freeze
      ATTR_READERS = %i[attr_reader attr_accessor].freeze

      HelperReference = Struct.new(:key)
      ConditionalValue = Struct.new(:guard, :truthy, :falsey)
      ReturnedBinding = Struct.new(:target, :pending, :resolved)
      private_constant :HelperReference, :ConditionalValue, :ReturnedBinding

      # Lexically scoped local-variable stack with O(1) lookup, write, push,
      # pop, and transactional rollback for deferred closures (`->`, `lambda`,
      # `proc`, `Proc.new`). Each isolated scope (`ProgramNode`, `DefNode`,
      # `ClassNode`, `ModuleNode`, `SingletonClassNode`) pushes a fresh {Env},
      # while blocks push frames onto the current {Env} and register only their
      # own newly declared locals in `@owners`, giving direct O(1) access to
      # each local's owning frame without copying or scanning enclosing frames.
      class ScopeStack
        # One isolated lexical root (top-level, class/module, or method body).
        class Env
          def initialize
            @frames = []
            @owners = {}
            @undo_stack = []
          end

          def push_frame(locals, counter)
            owned = Array(locals)
            frame = { owned: owned, bindings: {} }
            @frames << frame
            counter.step
            owned.each do |name|
              (@owners[name] ||= []) << frame
              counter.step
            end
          end

          def pop_frame(counter)
            frame = @frames.pop
            return unless frame

            counter.step
            frame[:owned].each do |name|
              stack = @owners[name]
              stack.pop
              @owners.delete(name) if stack.empty?
              counter.step
            end
          end

          def push_deferred(counter)
            @undo_stack << {}.compare_by_identity
            counter.step
          end

          def pop_deferred(counter, condition = nil)
            trail = @undo_stack.pop
            return unless trail

            counter.step
            trail.each do |bindings, saved|
              saved.each do |name, before|
                restore_binding(bindings, name, before, condition)
                counter.step
              end
            end
          end

          # Save only changed bindings and rewind before visiting the other arm.
          def capture_branch
            trail = @undo_stack.pop
            trail.each do |bindings, saved|
              saved.each do |name, before|
                saved[name] = bindings[name]
                replace_binding(bindings, name, before)
              end
            end
            trail
          end

          # One call has room for one origin. Prefer a possible store to a
          # non-store, and use source order if both arms supply stores.
          def join_branches(first)
            second = capture_branch
            first.each_key { |bindings| second[bindings] ||= {} }
            second.each do |bindings, right|
              left = first.fetch(bindings, {})
              (left.keys | right.keys).each do |name|
                a = left.fetch(name, bindings[name])
                b = right.fetch(name, bindings[name])
                value = if a.is_a?(String) || a.equal?(b)
                          a
                        elsif b.is_a?(String)
                          b
                        end
                write_binding(bindings, name, value)
              end
            end
          end

          def lookup(name, counter)
            counter.step
            owner = @owners[name]&.last
            owner ? owner[:bindings][name] : nil
          end

          def write(name, value, counter)
            counter.step
            owner = @owners[name]&.last || @frames.last
            return unless owner

            write_binding(owner[:bindings], name, value)
          end

          private

          def restore_binding(bindings, name, before, condition)
            after = bindings[name]
            replace_binding(bindings, name, before)
            return unless condition && !after.equal?(before)

            guard, and_write = condition
            yes, no = and_write ? [after, before] : [before, after]
            write_binding(bindings, name, ConditionalValue.new(guard, yes, no))
          end

          def write_binding(bindings, name, value)
            if (trail = @undo_stack.last)
              saved = (trail[bindings] ||= {})
              saved[name] = bindings[name] unless saved.key?(name)
            end
            replace_binding(bindings, name, value)
          end

          def replace_binding(bindings, name, value)
            value ? bindings[name] = value : bindings.delete(name)
          end
        end

        attr_reader :work_count

        def initialize(root_node, track_helpers: false)
          @envs = []
          @work_count = 0
          @track_helpers = track_helpers
          push_env(root_node)
        end

        def step
          @work_count += 1
        end

        def push_env(node)
          env = Env.new
          @envs << env
          env.push_frame(node_locals(node), self)
        end

        def pop_env
          @envs.pop
          step
        end

        def push_block(node)
          @envs.last.push_frame(node_locals(node), self)
        end

        def pop_block
          @envs.last.pop_frame(self)
        end

        def push_deferred
          @envs.last.push_deferred(self)
        end

        def pop_deferred(condition = nil)
          @envs.last.pop_deferred(self, condition)
        end

        def capture_branch
          @envs.last.capture_branch
        end

        def join_branches(first)
          @envs.last.join_branches(first)
        end

        def helper_reference(key)
          HelperReference.new(key) if @track_helpers && key
        end

        def lookup(name)
          binding = value(name)
          binding if binding.is_a?(String)
        end

        def value(name)
          @envs.last.lookup(name, self)
        end

        def write(name, value)
          @envs.last.write(name, value, self)
        end

        private

        def node_locals(node)
          node.respond_to?(:locals) ? node.locals : []
        end
      end
      private_constant :ScopeStack

      # @param code [String] Ruby source with comments blanked
      # @return [Array<Hash>] Cache call entries in source order, each with
      #   :type, :key_pattern, :ttl, :options, :store, :store_origin, and
      #   :argument_range
      def find(code)
        return [] unless code.match?(PREFILTER)

        root = Prism.parse(code).value
        nodes = all_nodes(root).sort_by { |node,| node.location.start_offset }
        bound = bound_names(nodes)
        entries = []
        walk_node(root, bound, ScopeStack.new(root), entries)
        entries.sort_by! { |offset, _| offset }
        entries.map(&:last)
      end

      def walk_node(root, bound, scope, entries)
        stack = [[:visit, root]]
        until stack.empty?
          op, node = stack.pop
          dispatch_op(op, node, stack, bound, scope, entries)
        end
        scope
      end

      def dispatch_op(action, node, stack, bound, scope, entries)
        case action
        when :visit then push_visit(stack, node, bound, scope, entries) if node
        when :visit_deferred_block then push_block_visit(stack, node, deferred: true) if node
        when :bind_local then bind_local_node(node, bound, scope)
        when :clear_local then scope.write(node.name, nil)
        when :capture_local_value then capture_local_value(node, bound, scope)
        when :bind_multi then bind_multi_write_locals(*node, scope)
        when :clear_multi then clear_multi_write_locals(node, scope)
        when :push_env then scope.push_env(node)
        when :pop_env then scope.pop_env
        when :push_block then scope.push_block(node)
        when :pop_block then scope.pop_block
        when :next_branch
          node << scope.capture_branch
          scope.push_deferred
        when :join_branches then scope.join_branches(node.first)
        when :push_deferred then scope.push_deferred
        when :pop_deferred then scope.pop_deferred(node)
        end
      end

      def bind_local_node(node, bound, scope)
        scope.write(node.name, local_value(node.value, bound, scope))
      end

      def local_value(node, bound, scope)
        node = unwrap(node)
        return scope.value(node.name) if LOCAL_RESULTS.include?(node.class)

        value = literal_value(node) || store_origin(node) || receiver_origin(node, bound, scope) ||
                constructor_truthiness(node)
        return value if value || !bare_call?(node)

        key = bound[:call_keys][node]
        bound[:method][key] || scope.helper_reference(key)
      end

      def literal_value(node)
        case node
        when Prism::NilNode, Prism::FalseNode then :falsey
        when Prism::TrueNode, Prism::StringNode, Prism::SymbolNode, Prism::IntegerNode, Prism::FloatNode,
             Prism::ArrayNode, Prism::HashNode, Prism::RegularExpressionNode, Prism::InterpolatedRegularExpressionNode,
             Prism::InterpolatedStringNode, Prism::InterpolatedSymbolNode, Prism::RangeNode, Prism::RationalNode,
             Prism::ImaginaryNode then :truthy
        end
      end

      def constructor_truthiness(node)
        :truthy if node.is_a?(Prism::CallNode) && node.name == :new && node.receiver.is_a?(Prism::ConstantReadNode)
      end

      def push_local_write(stack, node, scope)
        return push_compound_write(stack, node, scope) unless node.is_a?(Prism::LocalVariableWriteNode)

        push_write_rhs(stack, node)
      end

      def push_compound_write(stack, node, scope)
        prior = scope.value(node.name)
        and_write = node.is_a?(Prism::LocalVariableAndWriteNode)
        if prior.is_a?(HelperReference) || prior.is_a?(ConditionalValue)
          # Visit the RHS once, preserving conditional writes to other locals
          # as well as the assignment's own result.
          stack << [:pop_deferred, [prior, and_write]]
          push_write_rhs(stack, node)
          stack << [:push_deferred]
        elsif and_write == truthy?(prior)
          push_write_rhs(stack, node)
        end
      end

      def push_write_rhs(stack, node)
        stack << [:bind_local, node]
        stack << [:visit, node.value]
      end

      def truthy?(value)
        value == :truthy || value.is_a?(String)
      end

      def push_visit(stack, node, bound, scope, entries)
        case node
        when Prism::ProgramNode
          stack << [:visit, node.statements]
        when Prism::ClassNode, Prism::ModuleNode
          push_isolated_body(stack, node, node.body) if entries
          stack << [:visit, node.superclass] if node.is_a?(Prism::ClassNode)
          stack << [:visit, node.constant_path]
        when Prism::SingletonClassNode
          push_isolated_body(stack, node, node.body) if entries
          stack << [:visit, node.expression]
        when Prism::DefNode
          push_def_body(stack, node) if entries
          stack << [:visit, node.receiver]
        when Prism::BlockNode
          push_block_visit(stack, node, deferred: false)
        when Prism::LambdaNode
          push_block_visit(stack, node, deferred: true)
        when Prism::LocalVariableWriteNode, Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode
          push_local_write(stack, node, scope)
        when Prism::LocalVariableOperatorWriteNode
          stack << [:clear_local, node]
          stack << [:visit, node.value]
        when Prism::IfNode, Prism::UnlessNode
          push_conditional(stack, node)
        when Prism::BeginNode
          stack << [:visit, node.ensure_clause]
          if node.rescue_clause
            push_branches(stack, node.else_clause, node.rescue_clause)
          else
            stack << [:visit, node.else_clause]
          end
          stack << [:visit, node.statements]
        when Prism::MultiWriteNode
          push_multi_write(stack, node)
        when Prism::CallNode
          if entries && (found = entry(node, bound, scope))
            entries << [node.location.start_offset, found]
          end
          push_call_children(stack, node)
        else
          push_children(stack, node)
        end
      end

      def push_conditional(stack, node)
        positive = node.is_a?(Prism::IfNode)
        alternative = positive ? node.subsequent : node.else_clause
        predicate = literal_value(unwrap(node.predicate))
        if predicate
          stack << [:visit, truthy?(predicate) == positive ? node.statements : alternative]
        else
          push_branches(stack, node.statements, alternative)
        end
        stack << [:visit, node.predicate]
      end

      def push_branches(stack, first, second)
        branches = []
        stack << [:join_branches, branches]
        stack << [:visit, second]
        stack << [:next_branch, branches]
        stack << [:visit, first]
        stack << [:push_deferred]
      end

      def push_isolated_body(stack, node, body)
        stack << [:pop_env]
        stack << [:visit, body]
        stack << [:push_env, node]
      end

      def push_def_body(stack, node)
        stack << [:pop_env]
        stack << [:visit, node.body]
        stack << [:visit, node.parameters]
        stack << [:push_env, node]
      end

      def push_block_visit(stack, node, deferred:)
        stack << [:pop_deferred] if deferred
        stack << [:pop_block]
        stack << [:visit, node.body]
        stack << [:visit, node.parameters]
        stack << [:push_block, node]
        stack << [:push_deferred] if deferred
      end

      def push_multi_write(stack, node)
        if positional_multi_write?(node)
          values = []
          stack << [:bind_multi, [node.lefts, values]]
          node.value.elements.reverse_each do |item|
            stack << [:capture_local_value, [item, values]]
            stack << [:visit, item]
          end
        else
          stack << [:clear_multi, node]
          stack << [:visit, node.value]
        end
        (node.lefts + [node.rest].compact + node.rights).reverse_each do |target|
          stack << [:visit, target]
        end
      end

      def push_call_children(stack, node)
        return push_children(stack, node) unless deferred_block_call?(node)

        stack << [:visit_deferred_block, node.block]
        stack << [:visit, node.arguments]
        stack << [:visit, node.receiver]
      end

      def deferred_block_call?(node)
        return false unless node.block.is_a?(Prism::BlockNode)

        recv = node.receiver&.slice&.delete_prefix('::')
        ((recv.nil? || recv == 'Kernel') && %i[lambda proc].include?(node.name)) ||
          (node.name == :new && recv == 'Proc')
      end

      def push_children(stack, node)
        node.compact_child_nodes.reverse_each { |child| stack << [:visit, child] }
      end

      def capture_local_value(payload, bound, scope)
        item, values = payload
        values << local_value(item, bound, scope)
      end

      def bind_multi_write_locals(targets, values, scope)
        targets.each_with_index do |target, index|
          scope.write(target.name, values.fetch(index, :falsey)) if target.is_a?(Prism::LocalVariableTargetNode)
        end
      end

      def clear_multi_write_locals(root, scope)
        pending = root.lefts + [root.rest].compact + root.rights
        while (target = pending.pop)
          if target.is_a?(Prism::LocalVariableTargetNode)
            scope.write(target.name, nil)
          elsif target.is_a?(Prism::MultiTargetNode)
            pending.concat(target.lefts + [target.rest].compact + target.rights)
          elsif target.is_a?(Prism::SplatNode) && target.expression
            pending << target.expression
          end
        end
      end

      def positional_multi_write?(root)
        return false if root.rest || !root.rights.empty? || root.lefts.any?(Prism::MultiTargetNode)

        root.value.is_a?(Prism::ArrayNode) && root.value.elements.none?(Prism::SplatNode)
      end

      def entry(node, bound, scope)
        return unless node.is_a?(Prism::CallNode) && STORE_METHODS.key?(node.name) && node.receiver

        origin = receiver_origin(node.receiver, bound, scope)
        return unless origin

        described = CacheCallArguments.describe(node)
        { type: STORE_METHODS[node.name], key_pattern: described[:key_pattern], ttl: described[:ttl],
          options: described[:options], store: node.receiver.slice, store_origin: origin[0, ORIGIN_LIMIT],
          argument_range: described[:argument_range] }
      end

      def all_nodes(root)
        nodes = []
        top = Object.new
        pending = [[root, top, top]]
        until pending.empty?
          node, receiver_owner, declaration_owner = pending.pop
          next unless node

          owner = declaration_owner
          owner = definition_owner(node, receiver_owner, declaration_owner) if node.is_a?(Prism::DefNode)
          nodes << [node, receiver_owner, owner]
          push_owned_children(pending, node, receiver_owner, declaration_owner, owner)
        end
        nodes
      end

      # Declaration tokens are syntax identities, not resolved constants. Do
      # not join reopening bodies, follow inheritance, or guess other receivers.
      def push_owned_children(pending, node, receiver_owner, declaration_owner, owner)
        case node
        when Prism::ClassNode, Prism::ModuleNode
          pending << [node.body, Object.new, Object.new]
          pending << [node.constant_path, receiver_owner, nil]
          pending << [node.superclass, receiver_owner, nil] if node.is_a?(Prism::ClassNode)
        when Prism::SingletonClassNode
          singleton = singleton_owner(node.expression, receiver_owner, declaration_owner)
          pending << [node.body, nil, singleton]
          pending << [node.expression, receiver_owner, nil]
        when Prism::DefNode
          pending << [node.body, owner, nil]
          pending << [node.parameters, owner, nil]
          pending << [node.receiver, receiver_owner, nil]
        when Prism::CallNode
          pending << [node.receiver, receiver_owner, declaration_owner]
          pending << [node.arguments, receiver_owner, declaration_owner]
          if node.block
            pending << [node.block, block_receiver(node, receiver_owner, declaration_owner),
                        declaration_owner]
          end
        when Prism::BlockNode, Prism::LambdaNode
          block_owner = Object.new
          node.compact_child_nodes.each { |child| pending << [child, receiver_owner, block_owner] }
        else
          node.compact_child_nodes.each { |child| pending << [child, receiver_owner, declaration_owner] }
        end
      end

      def block_receiver(node, receiver_owner, declaration_owner)
        if node.name == :define_method
          return declaration_owner if node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)

          return
        end
        return if SELF_CHANGING.include?(node.name)
        return if node.name == :new && %w[Class Module Struct].include?(node.receiver&.slice&.delete_prefix('::'))

        receiver_owner
      end

      def definition_owner(node, receiver_owner, declaration_owner)
        return unless declaration_owner
        return declaration_owner unless node.receiver

        singleton_owner(node.receiver, receiver_owner, declaration_owner)
      end

      def singleton_owner(expression, receiver_owner, declaration_owner)
        receiver_owner if expression.is_a?(Prism::SelfNode) && declaration_owner && receiver_owner != declaration_owner
      end

      # Variable and constant names are file-wide. Helper keys pair a
      # declaration token with a name, and carry known non-store truthiness.
      def bound_names(nodes)
        bound = Hash.new { |hash, kind| hash[kind] = {} }
        bound[:call_keys].compare_by_identity
        nodes.each do |node, receiver_owner, owner|
          if (kind = FILE_BINDINGS[node.class])
            origin = store_origin(node.value)
            bound[kind][node.name] ||= origin if origin
          elsif owner && node.is_a?(Prism::DefNode)
            origin = returned_origin(node.body)
            bound[:method][[owner, node.name]] ||= origin if origin
          elsif receiver_owner && bare_call?(node)
            bound[:call_keys][node] = [receiver_owner, node.name]
          end
        end
        propagate_methods(nodes, bound)
        bound
      end

      # Methods that reach a bound store through another name: a reader of a
      # bound instance variable, constant, or its own local variable; an attr
      # reader; a forwarder of a bound method; or an alias. Each known value
      # enters the queue once and can wake helpers that read it through a local.
      def propagate_methods(nodes, bound)
        edges = Hash.new { |hash, name| hash[name] = [] }
        dependents = Hash.new { |hash, name| hash[name] = [] }
        nodes.each do |node, _, owner|
          next unless owner

          case node
          when Prism::DefNode then link_def(node, [owner, node.name], bound, edges, dependents)
          when Prism::AliasMethodNode then link_alias(node.old_name, node.new_name, owner, edges)
          when Prism::CallNode then link_call(node, owner, bound, edges)
          end
        end

        pending = bound[:method].keys
        cursor = 0
        while cursor < pending.length
          name = pending[cursor]
          cursor += 1
          edges[name].each do |target|
            next if bound[:method].key?(target)

            bound[:method][target] = bound[:method][name]
            pending << target
          end
          dependents.delete(name)&.each do |binding|
            next if bound[:method].key?(binding.target)

            pending << binding.target if resolve_return(binding, bound[:method], dependents)
          end
        end
      end

      def link_def(node, key, bound, edges, dependents)
        last = unwrap(last_expression(node.body))
        if node.body.nil?
          bound[:method][key] ||= :falsey
        elsif LOCAL_RESULTS.include?(last.class)
          link_local_def(node, key, last.name, bound, dependents)
        elsif (kind = READS[last.class])
          origin = bound[kind][last.name]
          bound[:method][key] ||= origin if origin
        elsif (source = bound[:call_keys][last])
          edges[source] << key
        elsif (value = literal_value(unwrap(last)))
          bound[:method][key] ||= value
        end
      end

      def link_local_def(def_node, key, name, bound, dependents)
        return if bound[:method].key?(key)

        scope = ScopeStack.new(def_node, track_helpers: true)
        walk_node(def_node.body, bound, scope, nil)
        binding = ReturnedBinding.new(key, [scope.value(name)], {}.compare_by_identity)
        resolve_return(binding, bound[:method], dependents)
      end

      # A helper body is walked only once. Evaluate only the guard and selected
      # branch of a conditional. Park at the first unknown helper, retaining
      # both the stack and completed values so a wake-up never replays a prefix.
      def resolve_return(binding, methods, dependents)
        value = resolve_value(binding, methods)
        return methods[binding.target] = value if truthy?(value) || value == :falsey

        dependents[value.key] << binding if value.is_a?(HelperReference)
        nil
      end

      def resolve_value(binding, methods)
        resolved = binding.resolved
        pending = binding.pending
        root = pending.first
        until pending.empty?
          current = pending.last
          if current.is_a?(ConditionalValue)
            input = conditional_input(current, resolved)
            unless resolved.key?(input)
              pending << input
              next
            end

            resolved[current] = resolved[input]
          elsif current.is_a?(HelperReference)
            value = methods[current.key]
            return current unless value

            resolved[current] = value
          else
            resolved[current] = current
          end
          pending.pop
        end
        resolved[root]
      end

      def conditional_input(value, resolved)
        return value.guard unless resolved.key?(value.guard)

        truthy?(resolved[value.guard]) ? value.truthy : value.falsey
      end

      def link_alias(old_name, new_name, owner, edges)
        old_name = literal_name(old_name)
        new_name = literal_name(new_name)
        edges[[owner, old_name]] << [owner, new_name] if old_name && new_name
      end

      def link_call(node, owner, bound, edges)
        return unless node.receiver.nil? && node.arguments

        arguments = node.arguments.arguments
        if node.name == :alias_method && arguments.size == 2
          link_alias(arguments[1], arguments[0], owner, edges)
        elsif ATTR_READERS.include?(node.name)
          arguments.each do |argument|
            name = literal_name(argument)
            origin = name && bound[:variable][:"@#{name}"]
            bound[:method][[owner, name]] ||= origin if origin
          end
        end
      end

      # @return [Symbol, nil] The name a `:sym` or `"str"` argument spells
      def literal_name(node)
        node.unescaped.to_sym if node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
      end

      def returned_origin(body)
        last = unwrap(last_expression(body))
        return if !last || LOCAL_RESULTS.include?(last.class)

        store_origin(last) || (BINDINGS.key?(last.class) && store_origin(last.value)) || nil
      end

      def last_expression(body)
        body.is_a?(Prism::StatementsNode) ? body.body.last : body
      end

      def bare_call?(node)
        node.is_a?(Prism::CallNode) && (node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)) &&
          node.arguments.nil? && node.block.nil?
      end

      # @return [String, nil] The origin of a receiver: its binding's origin,
      #   or its own source when it is a store expression chained directly
      def receiver_origin(receiver, bound, scope)
        inner = unwrap(receiver)
        if inner.is_a?(Prism::LocalVariableReadNode)
          scope.lookup(inner.name)
        elsif (kind = READS[inner.class])
          bound[kind][inner.name]
        elsif (key = bound[:call_keys][inner]) && (value = bound[:method][key]).is_a?(String)
          value
        elsif store_origin(inner) || (BINDINGS.key?(inner.class) && store_origin(inner.value))
          receiver.slice
        end
      end

      # @return [String, nil] Source of the store expression a value is, or
      #   of the first store side of an `||`/`or`
      def store_origin(node)
        node = unwrap(node)
        return store_origin(node.left) || store_origin(node.right) if node.is_a?(Prism::OrNode)
        return unless node.is_a?(Prism::CallNode) && node.receiver

        node.slice if factory?(node)
      end

      def factory?(node)
        case node.name
        when :cache_store then !(node.receiver.is_a?(Prism::CallNode) && node.receiver.name == :config)
        when :lookup_store then node.receiver.slice.match?(CACHE_MODULE)
        when :new then node.receiver.slice.match?(STORE_CLASS)
        else false
        end
      end

      # `(store = X.cache_store)` reads as its single inner expression.
      def unwrap(node)
        while node.is_a?(Prism::ParenthesesNode) && node.body.is_a?(Prism::StatementsNode) && node.body.body.one?
          node = node.body.body.first
        end
        node
      end
      private_class_method :walk_node, :dispatch_op, :bind_local_node, :push_visit, :push_isolated_body,
                           :push_def_body, :push_block_visit, :push_multi_write, :push_call_children,
                           :deferred_block_call?, :push_children, :bind_multi_write_locals, :positional_multi_write?,
                           :clear_multi_write_locals, :capture_local_value,
                           :local_value, :literal_value, :constructor_truthiness,
                           :push_local_write, :push_compound_write, :push_write_rhs, :truthy?, :entry, :all_nodes,
                           :push_conditional, :push_branches, :block_receiver,
                           :push_owned_children, :definition_owner, :singleton_owner, :bound_names, :propagate_methods,
                           :link_def, :link_local_def, :link_alias, :link_call,
                           :resolve_return, :resolve_value, :conditional_input,
                           :literal_name, :returned_origin, :last_expression, :bare_call?, :receiver_origin,
                           :store_origin, :factory?, :unwrap
    end
  end
end
