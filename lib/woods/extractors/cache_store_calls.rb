# frozen_string_literal: true

require 'prism'
require 'set'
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
    # shadowing, and reassignment), while instance/class variables, constants,
    # and methods remain file-scoped. The file is parsed once and walked
    # linearly in its AST size.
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

      ATTR_READERS = %i[attr_reader attr_accessor].freeze

      # @param code [String] Ruby source with comments blanked
      # @return [Array<Hash>] Cache call entries in source order, each with
      #   :type, :key_pattern, :ttl, :options, :store, :store_origin, and
      #   :argument_range
      def find(code)
        return [] unless code.match?(PREFILTER)

        root = Prism.parse(code).value
        nodes = all_nodes(root).sort_by { |node| node.location.start_offset }
        bound = bound_names(nodes)
        entries = []
        walk_node(root, bound, [new_frame(root)], entries)
        entries.sort_by! { |offset, _| offset }
        entries.map(&:last)
      end

      def new_frame(node)
        locals = node.respond_to?(:locals) ? node.locals.to_set : Set.new
        { owned: locals, bindings: {} }
      end

      def lookup_local(frames, name)
        frames.reverse_each do |frame|
          return frame[:bindings][name] if frame[:owned].include?(name)
        end
        nil
      end

      def write_local(frames, name, origin, or_write: false)
        frame = frames.reverse_each.find { |f| f[:owned].include?(name) } || frames.last
        if origin
          frame[:bindings][name] = or_write ? (frame[:bindings][name] || origin) : origin
        elsif !or_write
          frame[:bindings].delete(name)
        end
      end

      def walk_node(root, bound, initial_frames, entries)
        stack = [[:visit, root, initial_frames]]
        until stack.empty?
          op, node, frames = stack.pop
          next unless node

          case op
          when :bind_local
            origin = store_origin(node.value) || receiver_origin(node.value, bound, frames)
            write_local(frames, node.name, origin, or_write: node.is_a?(Prism::LocalVariableOrWriteNode))
          when :clear_multi
            clear_multi_write_locals(node, frames)
          when :visit
            push_visit(stack, node, bound, frames, entries)
          end
        end
      end

      def push_visit(stack, node, bound, frames, entries)
        case node
        when Prism::ProgramNode
          stack << [:visit, node.statements, frames]
        when Prism::ClassNode, Prism::ModuleNode
          stack << [:visit, node.body, [new_frame(node)]] if entries
          stack << [:visit, node.superclass, frames] if node.is_a?(Prism::ClassNode)
          stack << [:visit, node.constant_path, frames]
        when Prism::SingletonClassNode
          stack << [:visit, node.body, [new_frame(node)]] if entries
          stack << [:visit, node.expression, frames]
        when Prism::DefNode
          if entries
            def_frames = [new_frame(node)]
            stack << [:visit, node.body, def_frames]
            stack << [:visit, node.parameters, def_frames]
          end
          stack << [:visit, node.receiver, frames]
        when Prism::BlockNode, Prism::LambdaNode
          child_frames = frames + [new_frame(node)]
          stack << [:visit, node.body, child_frames]
          stack << [:visit, node.parameters, child_frames]
        when Prism::LocalVariableWriteNode, Prism::LocalVariableOrWriteNode
          stack << [:bind_local, node, frames]
          stack << [:visit, node.value, frames]
        when Prism::MultiWriteNode
          stack << [:clear_multi, node, frames]
          stack << [:visit, node.value, frames]
        when Prism::CallNode
          if entries && (found = entry(node, bound, frames))
            entries << [node.location.start_offset, found]
          end
          push_children(stack, node, frames)
        else
          push_children(stack, node, frames)
        end
      end

      def push_children(stack, node, frames)
        node.compact_child_nodes.reverse_each { |child| stack << [:visit, child, frames] }
      end

      def clear_multi_write_locals(root, frames)
        pending = root.lefts + [root.rest].compact + root.rights
        while (target = pending.pop)
          if target.is_a?(Prism::LocalVariableTargetNode)
            write_local(frames, target.name, nil)
          elsif target.is_a?(Prism::MultiTargetNode)
            pending.concat(target.lefts + [target.rest].compact + target.rights)
          elsif target.is_a?(Prism::SplatNode) && target.expression.is_a?(Prism::LocalVariableTargetNode)
            write_local(frames, target.expression.name, nil)
          end
        end
      end

      def entry(node, bound, frames)
        return unless node.is_a?(Prism::CallNode) && STORE_METHODS.key?(node.name) && node.receiver

        origin = receiver_origin(node.receiver, bound, frames)
        return unless origin

        described = CacheCallArguments.describe(node)
        { type: STORE_METHODS[node.name], key_pattern: described[:key_pattern], ttl: described[:ttl],
          options: described[:options], store: node.receiver.slice, store_origin: origin[0, ORIGIN_LIMIT],
          argument_range: described[:argument_range] }
      end

      def all_nodes(root)
        nodes = []
        pending = [root]
        while (node = pending.pop)
          nodes << node
          pending.concat(node.compact_child_nodes)
        end
        nodes
      end

      # File-wide names bound to a store (`:variable`, `:constant`, `:method`),
      # each mapped to its origin source. `nodes` are in source order, so the
      # first binding of a name wins. Local variables are tracked lexically in
      # {#walk_node} rather than file-wide.
      #
      # @return [Hash{Symbol => Hash{Symbol => String}}]
      def bound_names(nodes)
        bound = Hash.new { |hash, kind| hash[kind] = {} }
        nodes.each do |node|
          kind = FILE_BINDINGS[node.class]
          origin = kind ? store_origin(node.value) : (node.is_a?(Prism::DefNode) && returned_origin(node.body))
          bound[kind || :method][node.name] ||= origin if origin
        end
        propagate_methods(nodes, bound)
        bound
      end

      # Methods that reach a bound store through another name: a reader of a
      # bound instance variable, constant, or its own local variable; an attr
      # reader; a forwarder of a bound method; or an alias. Edges are followed
      # breadth first, once.
      def propagate_methods(nodes, bound)
        edges = Hash.new { |hash, name| hash[name] = [] }
        nodes.each do |node|
          case node
          when Prism::DefNode then link_def(node, bound, edges)
          when Prism::AliasMethodNode then link_alias(node.old_name, node.new_name, edges)
          when Prism::CallNode then link_call(node, bound, edges)
          end
        end

        pending = bound[:method].keys
        until pending.empty?
          name = pending.shift
          edges[name].each do |target|
            next if bound[:method].key?(target)

            bound[:method][target] = bound[:method][name]
            pending << target
          end
        end
      end

      def link_def(node, bound, edges)
        last = last_expression(node.body)
        if last.is_a?(Prism::LocalVariableReadNode)
          origin = def_local_origin(node, last.name, bound)
          bound[:method][node.name] ||= origin if origin
        elsif (kind = READS[last.class])
          origin = bound[kind][last.name]
          bound[:method][node.name] ||= origin if origin
        elsif bare_call?(last)
          edges[last.name] << node.name
        end
      end

      def def_local_origin(def_node, name, bound)
        def_frames = [new_frame(def_node)]
        walk_node(def_node.body, bound, def_frames, nil)
        lookup_local(def_frames, name)
      end

      def link_alias(old_name, new_name, edges)
        old_name = literal_name(old_name)
        new_name = literal_name(new_name)
        edges[old_name] << new_name if old_name && new_name
      end

      def link_call(node, bound, edges)
        return unless node.receiver.nil? && node.arguments

        arguments = node.arguments.arguments
        if node.name == :alias_method && arguments.size == 2
          link_alias(arguments[1], arguments[0], edges)
        elsif ATTR_READERS.include?(node.name)
          arguments.each do |argument|
            name = literal_name(argument)
            origin = name && bound[:variable][:"@#{name}"]
            bound[:method][name] ||= origin if origin
          end
        end
      end

      # @return [Symbol, nil] The name a `:sym` or `"str"` argument spells
      def literal_name(node)
        node.unescaped.to_sym if node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
      end

      def returned_origin(body)
        last = last_expression(body)
        return unless last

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
      def receiver_origin(receiver, bound, frames)
        inner = unwrap(receiver)
        if inner.is_a?(Prism::LocalVariableReadNode)
          lookup_local(frames, inner.name)
        elsif (kind = READS[inner.class])
          bound[kind][inner.name]
        elsif bare_call?(inner) && bound[:method].key?(inner.name)
          bound[:method][inner.name]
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
      private_class_method :new_frame, :lookup_local, :write_local, :walk_node, :push_visit, :push_children,
                           :clear_multi_write_locals, :entry, :all_nodes, :bound_names, :propagate_methods,
                           :link_def, :def_local_origin, :link_alias, :link_call, :literal_name, :returned_origin,
                           :last_expression, :bare_call?, :receiver_origin, :store_origin, :factory?, :unwrap
    end
  end
end
