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
      INSTANCE_BLOCKS = %i[
        define_method validate before_validation after_validation before_save around_save after_save
        before_create around_create after_create before_update around_update after_update
        before_destroy around_destroy after_destroy before_commit after_commit after_rollback
        after_create_commit after_update_commit after_destroy_commit after_save_commit
        after_initialize after_find after_touch before_action around_action after_action
        prepend_before_action prepend_around_action prepend_after_action
        append_before_action append_around_action append_after_action
      ].freeze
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
          # A fork has two arms. Closing it only marks it inactive. Each local
          # joins its own writes on its next access, skipping untouched forks.
          Fork = Struct.new(:parent, :depth, :current)
          Arm = Struct.new(:fork, :right, :rights)
          Write = Struct.new(:arm, :outer, :value, :alternative)

          def initialize(counter)
            @counter = counter
            @arm = nil
            @rescues = []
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

          def push_branch
            fork = Fork.new(@arm, (@arm&.fork&.depth || 0) + 1)
            @arm = fork.current = Arm.new(fork, false, @arm&.rights || 0)
          end

          def next_branch
            @arm = @arm.fork.current = Arm.new(@arm.fork, true, @arm.rights + 1)
          end

          def join_branches
            @arm.fork.current = nil
            @arm = @arm.fork.parent
          end

          def start_rescue
            @rescues << [@undo_stack.size, {}.compare_by_identity]
          end

          def end_rescue
            @rescues.pop.last
          end

          # The exceptional path can see a store assigned before a later
          # statement raised. Never feed this summary into the success arm.
          def enter_rescue(stores)
            stores.each do |bindings, names|
              names.each do |name, value|
                @counter.join_step
                write_binding(bindings, name, value) unless read_binding(bindings, name).is_a?(String)
              end
            end
          end

          def lookup(name, counter)
            counter.step
            owner = @owners[name]&.last
            read_binding(owner[:bindings], name) if owner
          end

          def write(name, value, counter)
            counter.step
            owner = @owners[name]&.last || @frames.last
            return unless owner

            write_binding(owner[:bindings], name, value)
          end

          private

          def restore_binding(bindings, name, before, condition)
            after = read_binding(bindings, name) if condition
            replace_binding(bindings, name, before)
            return unless condition

            prior = read_binding(bindings, name)
            return if after.equal?(prior)

            guard, and_write = condition
            yes, no = and_write ? [after, prior] : [prior, after]
            write_binding(bindings, name, ConditionalValue.new(guard, yes, no))
          end

          def read_binding(bindings, name)
            value_of(settle(bindings, name))
          end

          def value_of(binding)
            binding.is_a?(Write) ? binding.value : binding
          end

          def write_binding(bindings, name, value)
            prior = settle(bindings, name)
            if (trail = @undo_stack.last)
              saved = (trail[bindings] ||= {})
              saved[name] = prior unless saved.key?(name)
            end
            if value.is_a?(String) && !@rescues.empty? && @rescues.last.first == @undo_stack.size
              (@rescues.last.last[bindings] ||= {})[name] ||= value
            end
            replace_binding(bindings, name, assign(@arm, prior, value))
          end

          def assign(arm, prior, value)
            return value unless arm

            if prior.is_a?(Write) && prior.arm.equal?(arm)
              Write.new(arm, prior.outer, value, prior.alternative)
            else
              Write.new(arm, prior, value, value_of(prior))
            end
          end

          # Compress closed paths shared by different names. No parent needs
          # to enumerate the locals from a nested branch when it closes.
          def open_parent(fork)
            path = []
            while fork.parent && !fork.parent.fork.current
              @counter.join_step
              path << fork
              fork = fork.parent.fork
            end
            path.each do |child|
              @counter.join_step
              child.parent = fork.parent
            end
            fork.parent
          end

          def settle(bindings, name)
            binding = bindings[name]
            while binding.is_a?(Write) && !binding.arm.fork.current
              @counter.join_step
              binding = join_write(binding)
            end
            if binding.is_a?(Write) && !binding.arm.equal?(binding.arm.fork.current)
              @counter.join_step
              binding = Write.new(binding.arm.fork.current, binding.outer, value_of(binding.outer), binding.value)
            end
            replace_binding(bindings, name, binding)
            binding
          end

          def join_write(binding)
            arm = binding.arm
            outer = binding.outer
            parent = open_parent(arm.fork)
            parent = outer.arm if outer.is_a?(Write) && outer.arm.fork.depth >= (parent&.fork&.depth || 0)
            left, right = arm.right ? [binding.alternative, binding.value] : [binding.value, binding.alternative]
            value = possible_store(left, right)
            # A skipped fork has no other write for this name. Its untouched
            # first arm takes precedence if this write was inside its else.
            if arm.fork.depth > (parent&.fork&.depth || 0) + 1
              prior = value_of(outer)
              skipped_else = arm.rights - (arm.right ? 1 : 0) > (parent&.rights || 0)
              value = skipped_else ? possible_store(prior, value) : possible_store(value, prior)
            end
            assign(parent, outer, value)
          end

          def possible_store(left, right)
            return left if left.is_a?(String) || left.equal?(right)

            return right if right.is_a?(String)

            # A helper may not have reached the worklist yet. Keep its dependency
            # when the other arm has no store, including an optional block clear.
            [left, right].find { |value| value.is_a?(HelperReference) || value.is_a?(ConditionalValue) }
          end

          def replace_binding(bindings, name, value)
            value ? bindings[name] = value : bindings.delete(name)
          end
        end

        attr_reader :work_count, :join_work
        attr_accessor :inside_loop

        def first_call?(node)
          return true unless inside_loop

          @reported ||= {}.compare_by_identity
          return false if @reported.key?(node)

          @reported[node] = true
        end

        def initialize(root_node, track_helpers: false)
          @envs = []
          @work_count = 0
          @join_work = 0
          @track_helpers = track_helpers
          push_env(root_node)
        end

        def step
          @work_count += 1
        end

        def join_step
          @join_work += 1
          step
        end

        def push_env(node)
          env = Env.new(self)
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

        def branch_event(action, stores)
          case action
          when :push_branch then @envs.last.push_branch
          when :next_branch then @envs.last.next_branch
          when :join_branches then @envs.last.join_branches
          when :start_rescue then @envs.last.start_rescue
          when :end_rescue then stores << @envs.last.end_rescue
          when :enter_rescue then @envs.last.enter_rescue(stores.first)
          end
          step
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
        when :leave_loop then scope.inside_loop = false
        when :bind_local then bind_local_node(node, bound, scope)
        when :clear_local then scope.write(node.name, nil)
        when :capture_local_value then capture_local_value(node, bound, scope)
        when :bind_multi then bind_multi_write_locals(*node, scope)
        when :clear_multi then clear_multi_write_locals(node, scope)
        when :push_env then scope.push_env(node)
        when :pop_env then scope.pop_env
        when :push_block then scope.push_block(node)
        when :pop_block then scope.pop_block
        when :push_branch, :next_branch, :join_branches, :start_rescue, :end_rescue, :enter_rescue
          scope.branch_event(action, node)
        when :push_deferred then scope.push_deferred
        when :pop_deferred then scope.pop_deferred(node)
        end
      end

      def bind_local_node(node, bound, scope)
        scope.write(node.name, local_value(node.value, bound, scope))
      end

      def local_value(node, bound, scope)
        node = selected_expression(node)
        return scope.value(node.name) if LOCAL_RESULTS.include?(node.class)

        value = literal_value(node) || store_origin(node) || receiver_origin(node, bound, scope) ||
                constructor_truthiness(node)
        return value if value || !bare_call?(node)

        key = bound[:call_keys][node]
        bound[:method][key] || scope.helper_reference(key)
      end

      def selected_expression(node)
        node = unwrap(node)
        while node.is_a?(Prism::IfNode) || node.is_a?(Prism::UnlessNode)
          predicate = literal_value(unwrap(node.predicate))
          break unless predicate

          positive = node.is_a?(Prism::IfNode)
          alternative = positive ? node.subsequent : node.else_clause
          arm = truthy?(predicate) == positive ? node.statements : alternative
          arm = arm.statements if arm.is_a?(Prism::ElseNode)
          node = unwrap(last_expression(arm))
        end
        node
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
        when Prism::WhileNode, Prism::UntilNode
          push_loop(stack, node, scope)
        when Prism::AndNode, Prism::OrNode
          push_guarded(stack, node.left, node.right, node.is_a?(Prism::AndNode))
        when Prism::BeginNode
          node.rescue_clause ? push_rescue(stack, node) : push_children(stack, node)
        when Prism::RescueNode
          # Sibling handlers are alternatives. Only the selected handler runs.
          if node.subsequent
            stack << [:join_branches]
            stack << [:visit, node.subsequent]
            stack << [:next_branch]
          end
          stack << [:visit, node.statements]
          stack << [:visit, node.reference]
          node.exceptions.reverse_each { |exception| stack << [:visit, exception] }
          stack << [:push_branch] if node.subsequent
        when Prism::MultiWriteNode
          push_multi_write(stack, node)
        when Prism::CallNode
          if entries && (found = entry(node, bound, scope)) && scope.first_call?(node)
            entries << [node.location.start_offset, found]
          end
          push_call_children(stack, node)
        else
          push_children(stack, node)
        end
      end

      # Scan a loop nest at most twice. The second pass takes the first
      # pass's outgoing bindings, while each call site is emitted only once.
      def push_loop(stack, node, scope)
        positive = node.is_a?(Prism::WhileNode)
        nested = scope.inside_loop
        unless nested
          scope.inside_loop = true
          stack << [:leave_loop]
          push_guarded(stack, node.predicate, node.statements, positive)
        end

        if node.begin_modifier?
          stack << [:visit, node.predicate] if nested
          stack << [:visit, node.statements]
        else
          push_guarded(stack, node.predicate, node.statements, positive)
        end
      end

      def push_conditional(stack, node)
        positive = node.is_a?(Prism::IfNode)
        alternative = positive ? node.subsequent : node.else_clause
        push_guarded(stack, node.predicate, node.statements, positive, alternative)
      end

      def push_guarded(stack, test, body, positive, alternative = nil)
        predicate = literal_value(unwrap(test))
        if predicate
          stack << [:visit, truthy?(predicate) == positive ? body : alternative]
        else
          push_branches(stack, body, alternative)
        end
        stack << [:visit, test]
      end

      def push_branches(stack, first, second)
        stack << [:join_branches]
        stack << [:visit, second]
        stack << [:next_branch]
        stack << [:visit, first]
        stack << [:push_branch]
      end

      def push_rescue(stack, node)
        stores = []
        stack << [:visit, node.ensure_clause]
        stack << [:join_branches]
        stack << [:visit, node.rescue_clause]
        stack << [:enter_rescue, stores]
        stack << [:next_branch]
        stack << [:visit, node.else_clause]
        stack << [:end_rescue, stores]
        stack << [:visit, node.statements]
        stack << [:start_rescue]
        stack << [:push_branch]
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
        stack << [deferred ? :pop_deferred : :join_branches]
        push_block_frame(stack, node)
        stack << [deferred ? :push_deferred : :push_branch]
      end

      def push_block_frame(stack, node)
        stack << [:pop_block]
        stack << [:visit, node.body]
        stack << [:visit, node.parameters]
        stack << [:push_block, node]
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
        return push_children(stack, node) unless node.block.is_a?(Prism::BlockNode)

        if deferred_block_call?(node)
          push_block_visit(stack, node.block, deferred: true)
        elsif kernel_yield?(node)
          # Kernel yields once. Keep the lexical frame without a skipped branch.
          push_block_frame(stack, node.block)
        else
          stack << [:visit, node.block]
        end
        stack << [:visit, node.arguments]
        stack << [:visit, node.receiver]
      end

      # An arbitrary receiver can implement its own non-yielding then or tap.
      def kernel_yield?(node)
        return false unless %i[tap then yield_self].include?(node.name) && node.arguments.nil? && !node.safe_navigation?

        receiver = unwrap(node.receiver)
        receiver.is_a?(Prism::CallNode) && receiver.name == :new && receiver.block.nil? &&
          receiver.arguments.nil? && %w[Object ::Object].include?(receiver.receiver&.slice)
      end

      def deferred_block_call?(node)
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
        if INSTANCE_BLOCKS.include?(node.name)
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
                           :push_def_body, :push_block_frame, :push_block_visit, :push_multi_write, :push_call_children,
                           :deferred_block_call?, :push_children, :bind_multi_write_locals, :positional_multi_write?,
                           :clear_multi_write_locals, :capture_local_value,
                           :local_value, :literal_value, :constructor_truthiness,
                           :push_local_write, :push_compound_write, :push_write_rhs, :truthy?, :entry, :all_nodes,
                           :push_conditional, :push_guarded, :selected_expression, :push_branches, :push_rescue,
                           :block_receiver, :push_loop, :kernel_yield?,
                           :push_owned_children, :definition_owner, :singleton_owner, :bound_names, :propagate_methods,
                           :link_def, :link_local_def, :link_alias, :link_call,
                           :resolve_return, :resolve_value, :conditional_input,
                           :literal_name, :returned_origin, :last_expression, :bare_call?, :receiver_origin,
                           :store_origin, :factory?, :unwrap
    end
  end
end
