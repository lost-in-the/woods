# frozen_string_literal: true

require_relative 'node'
require_relative '../parse_cache'

module Woods
  class Error < StandardError; end unless defined?(Woods::Error)
  class ExtractionError < Error; end unless defined?(Woods::ExtractionError)
  module Ast
    # Parser adapter that normalizes Prism and parser gem ASTs to a common
    # {Ast::Node} structure. Auto-detects parser availability at load time.
    #
    # @example Parsing Ruby source
    #   parser = Ast::Parser.new
    #   root = parser.parse("class Foo; def bar; end; end")
    #   root.find_all(:def).first.method_name #=> "bar"
    #
    class Parser
      include SourceSpan

      # Parse Ruby source into a normalized AST.
      #
      # @param source [String] Ruby source code
      # @return [Ast::Node] Root node of the normalized tree
      # @raise [Woods::ExtractionError] if parsing fails
      def parse(source)
        with_source_lines(source) do
          if prism_available?
            parse_with_prism(source)
          else
            parse_with_parser_gem(source)
          end
        end
      rescue StandardError => e
        raise Woods::ExtractionError, "Failed to parse source: #{e.message}"
      end

      # Validate a candidate excerpt without logging expected syntax failures
      # (for example a heredoc body outside a method's syntactic AST range).
      # The parser instance owns its diagnostics; no global stderr redirection.
      def valid_fragment?(source)
        return Prism.parse(source).success? if prism_available?

        require 'parser/current' unless defined?(::Parser::CurrentRuby)
        parser = ::Parser::CurrentRuby.default_parser
        parser.diagnostics.consumer = nil
        buffer = ::Parser::Source::Buffer.new('(fragment)', source: source)
        !parser.parse(buffer).nil?
      rescue StandardError
        false
      end

      # Check if Prism is available.
      #
      # @return [Boolean]
      def prism_available?
        return @prism_available unless @prism_available.nil?

        require 'prism'
        @prism_available = true
      rescue LoadError
        @prism_available = false
      end

      private

      # Parse using Prism (Ruby 3.3+ stdlib or backport gem).
      def parse_with_prism(source)
        require 'prism' unless defined?(Prism)

        result = Woods::ParseCache.parse(source)

        unless result.success?
          errors = result.errors.map(&:message).join(', ')
          raise Woods::ExtractionError, "Parse error: #{errors}"
        end

        # The normalized tree is a pure function of the source, and no reader
        # mutates it, so a run converts each distinct source once as well.
        Woods::ParseCache.derive(:ast, source) { convert_prism_node(result.value, source) }
      end

      # Parse using the parser gem (fallback for older Ruby).
      def parse_with_parser_gem(source)
        require 'parser/current' unless defined?(::Parser::CurrentRuby)

        buffer = ::Parser::Source::Buffer.new('(source)', source: source)
        ast = ::Parser::CurrentRuby.parse(buffer.source)

        raise Woods::ExtractionError, 'Parse returned nil' unless ast

        convert_parser_node(ast, source)
      end

      # Convert a Prism node tree to Ast::Node.
      #
      # @param prism_node [Prism::Node] A Prism AST node
      # @param source [String] Original source for extracting text spans
      # @return [Ast::Node]
      def convert_prism_node(prism_node, source)
        case prism_node
        when Prism::ProgramNode
          children = convert_prism_children(prism_node.statements, source)
          Node.new(type: :program, children: children, line: line_for_prism(prism_node))
        when Prism::StatementsNode
          children = prism_node.body.map { |child| convert_prism_node(child, source) }
          Node.new(type: :begin, children: children, line: line_for_prism(prism_node))
        when Prism::ClassNode
          convert_prism_class(prism_node, source)
        when Prism::ModuleNode
          convert_prism_module(prism_node, source)
        when Prism::DefNode
          convert_prism_def(prism_node, source)
        when Prism::CallNode
          convert_prism_call(prism_node, source)
        when Prism::ConstantReadNode
          Node.new(
            type: :const,
            children: [],
            line: line_for_prism(prism_node),
            method_name: prism_node.name.to_s
          )
        when Prism::ConstantPathNode
          convert_prism_constant_path(prism_node, source)
        when Prism::IfNode, Prism::UnlessNode
          convert_prism_if(prism_node, source)
        when Prism::CaseNode
          convert_prism_case(prism_node, source)
        when Prism::BeginNode
          convert_prism_begin(prism_node, source)
        when Prism::RescueNode
          exceptions = prism_node.exceptions.filter_map do |exception|
            converted = convert_prism_node(exception, source)
            converted if converted.is_a?(Node)
          end
          reference = prism_node.reference ? [convert_prism_node(prism_node.reference, source)].grep(Node) : []
          children = exceptions + reference + convert_prism_children(prism_node.statements, source)
          Node.new(type: :rescue, children: children, line: line_for_prism(prism_node))
        when Prism::EnsureNode
          children = prism_node.statements ? prism_node.statements.body.map { |c| convert_prism_node(c, source) } : []
          Node.new(type: :ensure, children: children, line: line_for_prism(prism_node))
        when Prism::SymbolNode
          prism_node.value.to_s
        when Prism::StringNode
          prism_node.unescaped
        when Prism::IntegerNode, Prism::FloatNode
          prism_node.value
        when Prism::NilNode
          nil
        when Prism::TrueNode
          Node.new(type: true, children: [], line: line_for_prism(prism_node))
        when Prism::FalseNode
          Node.new(type: false, children: [], line: line_for_prism(prism_node))
        when Prism::SelfNode
          Node.new(type: :self, children: [], line: line_for_prism(prism_node), source: 'self')
        when Prism::LocalVariableReadNode
          Node.new(
            type: :lvar,
            children: [],
            line: line_for_prism(prism_node),
            method_name: prism_node.name.to_s,
            source: prism_node.name.to_s
          )
        when Prism::LocalVariableWriteNode
          value = prism_node.value ? convert_prism_node(prism_node.value, source) : nil
          Node.new(
            type: :lvasgn,
            children: [value].compact,
            line: line_for_prism(prism_node),
            method_name: prism_node.name.to_s,
            source: prism_node.name.to_s
          )
        when Prism::InstanceVariableReadNode
          Node.new(
            type: :ivar,
            children: [],
            line: line_for_prism(prism_node),
            method_name: prism_node.name.to_s,
            source: prism_node.name.to_s
          )
        when Prism::InstanceVariableWriteNode
          value = prism_node.value ? convert_prism_node(prism_node.value, source) : nil
          Node.new(
            type: :ivasgn,
            children: [value].compact,
            line: line_for_prism(prism_node),
            method_name: prism_node.name.to_s,
            source: prism_node.name.to_s
          )
        when Prism::BlockNode
          children = prism_node.body ? [convert_prism_node(prism_node.body, source)] : []
          children += prism_block_defaults(prism_node, source)
          Node.new(type: :block_body, children: children, line: line_for_prism(prism_node))
        when Prism::LambdaNode
          children = prism_node.body ? [convert_prism_node(prism_node.body, source)] : []
          children += prism_block_defaults(prism_node, source)
          Node.new(type: :lambda, children: children, line: line_for_prism(prism_node))
        when Prism::ReturnNode
          children = if prism_node.arguments
                       prism_node.arguments.arguments.map do |a|
                         convert_prism_node(a, source)
                       end
                     else
                       []
                     end
          return_source = prism_node.arguments ? extract_prism_source_text(prism_node.arguments, source) : nil
          Node.new(type: :return, children: children, line: line_for_prism(prism_node), source: return_source)
        when Prism::YieldNode
          Node.new(type: :yield, children: extract_prism_generic_children(prism_node, source),
                   line: line_for_prism(prism_node))
        when Prism::ArrayNode
          children = prism_node.elements.map { |e| convert_prism_node(e, source) }
          Node.new(type: :array, children: children, line: line_for_prism(prism_node))
        when Prism::HashNode
          Node.new(type: :hash, children: extract_prism_generic_children(prism_node, source),
                   line: line_for_prism(prism_node))
        when Prism::ParenthesesNode
          if prism_node.body
            convert_prism_node(prism_node.body, source)
          else
            Node.new(type: :begin, children: [], line: line_for_prism(prism_node))
          end
        when Prism::InterpolatedStringNode
          Node.new(type: :dstr, children: extract_prism_generic_children(prism_node, source),
                   line: line_for_prism(prism_node))
        when Prism::SingletonClassNode
          children = prism_node.body ? [convert_prism_node(prism_node.body, source)] : []
          # `class << expr` evaluates +expr+; `self` carries nothing to walk.
          unless prism_node.expression.is_a?(Prism::SelfNode)
            children.unshift(convert_prism_node(prism_node.expression, source))
          end
          Node.new(type: :sclass, children: children, line: line_for_prism(prism_node),
                   receiver: extract_prism_receiver_text(prism_node.expression, source))
        when Prism::CallTargetNode
          # `rescue => record.error` and `record.a, b = ...` call a writer,
          # as the parser gem's :send target says.
          Node.new(type: :send, children: [convert_prism_node(prism_node.receiver, source)].grep(Node),
                   line: line_for_prism(prism_node), receiver: extract_prism_receiver_text(prism_node.receiver, source),
                   method_name: prism_node.name.to_s, arguments: [])
        when Prism::ConstantWriteNode
          value = prism_node.value ? convert_prism_node(prism_node.value, source) : nil
          Node.new(
            type: :casgn,
            children: [value].compact,
            line: line_for_prism(prism_node),
            method_name: prism_node.name.to_s
          )
        else
          # Generic fallback: convert children we can find
          children = extract_prism_generic_children(prism_node, source)
          Node.new(
            type: prism_node.class.name.split('::').last.sub(/Node$/, '').gsub(/([a-z])([A-Z])/,
                                                                               '\1_\2').downcase.to_sym,
            children: children,
            line: line_for_prism(prism_node)
          )
        end
      end

      def convert_prism_class(prism_node, source)
        name_node = convert_prism_node(prism_node.constant_path, source)
        superclass = prism_node.superclass ? convert_prism_node(prism_node.superclass, source) : nil
        body_children = extract_prism_body_children(prism_node, source)

        children = [name_node, superclass] + body_children

        Node.new(
          type: :class,
          children: children,
          line: line_for_prism(prism_node),
          end_line: end_line_for_prism(prism_node),
          method_name: extract_const_name(prism_node.constant_path)
        )
      end

      def convert_prism_module(prism_node, source)
        name_node = convert_prism_node(prism_node.constant_path, source)
        body_children = extract_prism_body_children(prism_node, source)

        children = [name_node] + body_children

        Node.new(
          type: :module,
          children: children,
          line: line_for_prism(prism_node),
          end_line: end_line_for_prism(prism_node),
          method_name: extract_const_name(prism_node.constant_path)
        )
      end

      def convert_prism_def(prism_node, source)
        body_children = extract_prism_body_children(prism_node, source) +
                        prism_parameter_defaults(prism_node.parameters, source) +
                        prism_definition_receiver(prism_node.receiver, source)

        is_class_method = prism_node.respond_to?(:receiver) && prism_node.receiver
        receiver_text = if is_class_method
                          src = prism_node.receiver
                          src.is_a?(Prism::SelfNode) ? 'self' : extract_prism_source_text(src, source)
                        end

        Node.new(
          type: is_class_method ? :defs : :def,
          children: body_children,
          line: line_for_prism(prism_node),
          end_line: end_line_for_prism(prism_node),
          method_name: prism_node.name.to_s,
          receiver: receiver_text,
          source: extract_prism_source_span(prism_node, source),
          start_byte: prism_node.location.start_offset,
          end_byte: prism_node.location.end_offset
        )
      end

      def convert_prism_call(prism_node, source)
        receiver_text = (extract_prism_receiver_text(prism_node.receiver, source) if prism_node.receiver)

        args = if prism_node.arguments
                 prism_node.arguments.arguments.map { |a| extract_prism_source_text(a, source) }
               else
                 []
               end

        # Convert receiver node so tree walking finds nested calls/constants
        receiver_node = prism_node.receiver ? convert_prism_node(prism_node.receiver, source) : nil
        # Argument nodes become children too (EXTB-5). Flattening arguments to
        # source text alone hid every definition and call nested in an argument
        # list — `private def hidden` lost the whole method, `foo(Bar.baz)` lost
        # the `Bar.baz` call site. The `arguments` text field is unchanged for
        # existing consumers; the children are appended *after* the receiver so
        # nothing that reads children[0] as the receiver moves.
        children = [receiver_node].compact + convert_prism_arguments(prism_node, source)
        # `&expr` sits in the call's block slot, not its arguments; the parser
        # gem lists it as the last argument.
        children << convert_prism_node(prism_node.block, source) if prism_node.block.is_a?(Prism::BlockArgumentNode)

        # If there's a block, create a :block node wrapping this send
        if prism_node.block.is_a?(Prism::BlockNode)
          send_node = Node.new(
            type: :send,
            children: children,
            line: line_for_prism(prism_node),
            message_line: prism_message_line(prism_node),
            receiver: receiver_text,
            method_name: prism_node.name.to_s,
            arguments: args
          )

          block_body = (convert_prism_node(prism_node.block.body, source) if prism_node.block.body)

          return Node.new(
            type: :block,
            children: [send_node, block_body].compact + prism_block_defaults(prism_node.block, source),
            line: line_for_prism(prism_node),
            end_line: end_line_for_prism(prism_node.block)
          )
        end

        Node.new(
          type: :send,
          children: children,
          line: line_for_prism(prism_node),
          end_line: end_line_for_prism(prism_node),
          message_line: prism_message_line(prism_node),
          receiver: receiver_text,
          method_name: prism_node.name.to_s,
          arguments: args
        )
      end

      # The line a call names its method on: `Homepage\n  .fetch` is a call
      # on line 2 that starts on line 1. An implicit `.()` call has no method
      # name, so its dot stands in.
      #
      # @param prism_node [Prism::CallNode]
      # @return [Integer, nil]
      def prism_message_line(prism_node)
        (prism_node.message_loc || prism_node.call_operator_loc)&.start_line
      end

      # Convert a call's argument nodes into walkable children.
      #
      # Only {Node} results are kept: literals convert to bare Strings or
      # Integers, which carry nothing for a tree walker and would only make
      # the children array noisier.
      def convert_prism_arguments(prism_node, source)
        return [] unless prism_node.arguments

        prism_node.arguments.arguments.filter_map do |arg|
          converted = convert_prism_node(arg, source)
          converted if converted.is_a?(Node)
        end
      end

      def convert_prism_constant_path(prism_node, source)
        parent_text = prism_node.parent ? extract_const_path_text(prism_node.parent) : ''
        const_name = prism_node.respond_to?(:name) ? prism_node.name.to_s : prism_node.child.name.to_s
        # A parent that is not itself a constant (`builder::OPTIONS`) is an
        # expression Ruby evaluates first.
        parent = prism_node.parent
        evaluated = parent && !parent.is_a?(Prism::ConstantReadNode) && !parent.is_a?(Prism::ConstantPathNode)
        children = evaluated ? [convert_prism_node(parent, source)].grep(Node) : []

        Node.new(
          type: :const,
          children: children,
          line: line_for_prism(prism_node),
          receiver: parent_text,
          method_name: const_name
        )
      end

      def convert_prism_if(prism_node, source)
        condition = convert_prism_node(prism_node.predicate, source)
        condition_source = extract_prism_source_text(prism_node.predicate, source)
        if condition.is_a?(Node) && condition.source.nil?
          condition = Node.new(**condition.to_h, source: condition_source)
        end

        body = prism_node.statements ? convert_prism_node(prism_node.statements, source) : nil
        else_clause = prism_else_clause(prism_node)
        else_body = else_clause ? convert_prism_node(else_clause, source) : nil

        # `unless` runs its body when the predicate is FALSE, so the body
        # belongs in the else slot and the else clause in the then slot
        # (EXTB-4). Sharing the unswapped :if shape made every flow document
        # state the opposite of what the code does. After the swap the emitted
        # `if <predicate>` reading is exact, so no negation marker is needed —
        # the parser-gem branch below already normalizes `unless` the same way.
        then_body, else_body = if prism_node.is_a?(Prism::UnlessNode)
                                 [else_body, body]
                               else
                                 [body, else_body]
                               end

        Node.new(
          type: :if,
          # Positional: [condition, then, else]. NO compact — a missing slot
          # must stay a nil hole. A literal `nil` condition converts to nil
          # (the NilNode mapping below), and compacting shifted the else body
          # into children[1], which handle_conditional reported as then_ops
          # (L2). Every consumer guards with `is_a?(Ast::Node)`.
          children: [condition, then_body, else_body],
          line: line_for_prism(prism_node),
          end_line: end_line_for_prism(prism_node),
          method_name: prism_node.is_a?(Prism::UnlessNode) ? 'unless' : 'if',
          source: condition_source
        )
      end

      def convert_prism_case(prism_node, source)
        # Positional: [predicate, *branches]. The predicate slot stays a nil
        # hole for a predicate-less `case` (EXTB-15) — omitting it shifted the
        # first `when` into children[0], where every consumer's `drop(1)` threw
        # the branch away and rendered its condition as the word "when".
        # Mirrors the L2 convention in {#convert_prism_if}.
        predicate = (convert_prism_node(prism_node.predicate, source) if prism_node.predicate)
        children = [predicate]
        prism_node.conditions.each { |c| children << convert_prism_node(c, source) }
        else_clause = prism_else_clause(prism_node)
        children << convert_prism_node(else_clause, source) if else_clause
        Node.new(type: :case, children: children, line: line_for_prism(prism_node))
      end

      # Prism chains `rescue` clauses one inside the next; each becomes a
      # sibling :rescue child, in source order, ahead of the else and ensure.
      def convert_prism_begin(prism_node, source)
        children = convert_prism_children(prism_node.statements, source)
        rescue_clause = prism_node.rescue_clause
        while rescue_clause
          children << convert_prism_node(rescue_clause, source)
          rescue_clause = prism_rescue_subsequent(rescue_clause)
        end
        children << convert_prism_node(prism_node.else_clause, source) if prism_node.else_clause
        children << convert_prism_node(prism_node.ensure_clause, source) if prism_node.ensure_clause
        Node.new(type: :begin, children: children, line: line_for_prism(prism_node))
      end

      # A method's default parameter values, which run when the call leaves
      # the argument out, as one :parameter_defaults node. It goes after the
      # body statements so they keep their positions. A default that converts
      # to a plain value (a string, symbol, number or nil) adds nothing.
      #
      # @param parameters [Prism::ParametersNode, nil]
      # @return [Array<Ast::Node>] one :parameter_defaults node, or none
      def prism_parameter_defaults(parameters, source)
        return [] unless parameters

        values = (parameters.optionals + parameters.keywords).filter_map do |parameter|
          next unless parameter.respond_to?(:value)

          converted = convert_prism_node(parameter.value, source)
          converted if converted.is_a?(Node)
        end
        values.empty? ? [] : [Node.new(type: :parameter_defaults, children: values, line: values.first.line)]
      end

      # The default parameter values of a block or lambda. Numbered and `it`
      # parameters have none.
      #
      # @param prism_node [Prism::BlockNode, Prism::LambdaNode]
      # @return [Array<Ast::Node>] one :parameter_defaults node, or none
      def prism_block_defaults(prism_node, source)
        parameters = prism_node.parameters
        return [] unless parameters.is_a?(Prism::BlockParametersNode)

        prism_parameter_defaults(parameters.parameters, source)
      end

      # `def (expr).name` evaluates +expr+ when the method is defined, not
      # when it is called, so it is kept apart in a :definition_receiver node
      # after the body. A `self` receiver carries nothing to walk.
      #
      # @param receiver [Prism::Node, nil]
      # @return [Array<Ast::Node>] one :definition_receiver node, or none
      def prism_definition_receiver(receiver, source)
        return [] if receiver.nil? || receiver.is_a?(Prism::SelfNode)

        converted = convert_prism_node(receiver, source)
        converted.is_a?(Node) ? [Node.new(type: :definition_receiver, children: [converted], line: converted.line)] : []
      end

      def extract_prism_body_children(prism_node, source)
        return [] unless prism_node.body

        if prism_node.body.is_a?(Prism::StatementsNode)
          prism_node.body.body.map { |c| convert_prism_node(c, source) }
        else
          [convert_prism_node(prism_node.body, source)]
        end
      end

      def convert_prism_children(statements_node, source)
        return [] unless statements_node

        if statements_node.is_a?(Prism::StatementsNode)
          statements_node.body.map { |c| convert_prism_node(c, source) }
        else
          [convert_prism_node(statements_node, source)]
        end
      end

      def extract_prism_generic_children(prism_node, source)
        prism_node.child_nodes.compact.filter_map { |child| convert_prism_node(child, source) }
      end

      # Portable accessor for the else/consequent clause of if/unless/case nodes.
      # Prism < 1.0 uses :consequent, Prism >= 1.0 uses :else_clause/:subsequent.
      def prism_else_clause(node)
        if node.respond_to?(:consequent)
          node.consequent
        elsif node.respond_to?(:else_clause)
          node.else_clause
        elsif node.respond_to?(:subsequent)
          node.subsequent
        end
      end

      # Portable accessor for the rescue clause after this one. Prism >= 1.0
      # names it :subsequent and keeps :consequent only as an alias it marks
      # for removal in its next major version; older versions have
      # :consequent alone.
      def prism_rescue_subsequent(node)
        node.respond_to?(:subsequent) ? node.subsequent : node.consequent
      end

      def line_for_prism(node)
        node.location.start_line
      end

      def end_line_for_prism(node)
        node.location.end_line
      end

      def extract_prism_source_span(node, source)
        extract_source_span(source, node.location.start_line, node.location.end_line)
      end

      def extract_prism_source_text(node, source)
        source.byteslice(node.location.start_offset, node.location.length) || ''
      rescue StandardError
        ''
      end

      def extract_prism_receiver_text(receiver_node, source)
        case receiver_node
        when Prism::SelfNode
          'self'
        when Prism::ConstantReadNode, Prism::LocalVariableReadNode, Prism::InstanceVariableReadNode
          receiver_node.name.to_s
        when Prism::ConstantPathNode
          extract_const_path_text(receiver_node)
        when Prism::CallNode
          text = extract_prism_receiver_text(receiver_node.receiver, source) if receiver_node.receiver
          [text, receiver_node.name.to_s].compact.join('.')
        else
          extract_prism_source_text(receiver_node, source)
        end
      end

      def extract_const_path_text(node)
        # Constant paths can be thousands of segments deep without needing
        # a Ruby stack frame or a copied prefix for every segment.
        names = []
        while node.is_a?(Prism::ConstantPathNode)
          names << (node.respond_to?(:name) ? node.name.to_s : node.child.name.to_s)
          node = node.parent
        end
        names << node.name.to_s if node.is_a?(Prism::ConstantReadNode)
        names << '' if node.nil?
        names.reverse.join('::') unless names.empty?
      end

      def extract_const_name(node)
        extract_const_path_text(node)
      end

      # ── Parser gem fallback ──────────────────────────────────────────────

      def convert_parser_node(parser_node, source)
        return nil unless parser_node
        return nil unless parser_node.is_a?(::Parser::AST::Node)

        case parser_node.type
        when :begin
          children = parser_node.children.map { |c| convert_parser_node(c, source) }.compact
          Node.new(type: :begin, children: children, line: parser_node.loc&.line || 1)
        when :class
          name_node = convert_parser_node(parser_node.children[0], source)
          superclass = parser_node.children[1] ? convert_parser_node(parser_node.children[1], source) : nil
          body = parser_node.children[2] ? convert_parser_node(parser_node.children[2], source) : nil
          body_children = parser_body_children(body)
          children = [name_node, superclass] + body_children
          Node.new(
            type: :class,
            children: children,
            line: parser_node.loc.line,
            end_line: parser_node.loc.expression.last_line,
            method_name: extract_parser_const_name(parser_node.children[0])
          )
        when :module
          name_node = convert_parser_node(parser_node.children[0], source)
          body = parser_node.children[1] ? convert_parser_node(parser_node.children[1], source) : nil
          body_children = parser_body_children(body)
          children = [name_node] + body_children
          Node.new(
            type: :module,
            children: children,
            line: parser_node.loc.line,
            end_line: parser_node.loc.expression.last_line,
            method_name: extract_parser_const_name(parser_node.children[0])
          )
        when :sclass
          expression = parser_node.children[0]
          children = parser_node.children.filter_map { |child| convert_parser_node(child, source) }
          Node.new(type: :sclass, children: children, line: parser_node.loc.line,
                   receiver: extract_parser_receiver_text(expression, source))
        when :def
          body = parser_node.children[2] ? convert_parser_node(parser_node.children[2], source) : nil
          body_children = parser_body_children(body) + parser_parameter_defaults(parser_node.children[1], source)
          Node.new(
            type: :def,
            children: body_children,
            line: parser_node.loc.line,
            end_line: parser_node.loc.expression.last_line,
            method_name: parser_node.children[0].to_s,
            source: extract_parser_source_span(parser_node, source),
            start_byte: original_byte_offset(source, parser_node.loc.expression.line,
                                             parser_node.loc.expression.column),
            end_byte: original_byte_offset(source, parser_node.loc.expression.last_line,
                                           parser_node.loc.expression.last_column)
          )
        when :defs
          body = parser_node.children[3] ? convert_parser_node(parser_node.children[3], source) : nil
          body_children = parser_body_children(body) + parser_parameter_defaults(parser_node.children[2], source) +
                          parser_definition_receiver(parser_node.children[0], source)
          receiver = extract_parser_receiver_text(parser_node.children[0], source)
          Node.new(
            type: :defs,
            children: body_children,
            line: parser_node.loc.line,
            end_line: parser_node.loc.expression.last_line,
            method_name: parser_node.children[1].to_s,
            receiver: receiver,
            source: extract_parser_source_span(parser_node, source),
            start_byte: original_byte_offset(source, parser_node.loc.expression.line,
                                             parser_node.loc.expression.column),
            end_byte: original_byte_offset(source, parser_node.loc.expression.last_line,
                                           parser_node.loc.expression.last_column)
          )
        when :send, :csend
          receiver_text = parser_node.children[0] ? extract_parser_receiver_text(parser_node.children[0], source) : nil
          method_name = parser_node.children[1].to_s
          arguments = parser_node.children[2..].compact
          args = arguments.reject { |child| child.type == :block_pass }.map do |argument|
            extract_parser_source_text(argument, source)
          end
          receiver_node = convert_parser_node(parser_node.children[0], source)
          children = [receiver_node].compact + arguments.filter_map do |argument|
            converted = convert_parser_node(argument, source)
            converted if converted.is_a?(Node)
          end
          Node.new(
            type: :send,
            children: children,
            line: parser_node.loc.line,
            end_line: parser_node.loc.expression&.last_line,
            message_line: (parser_node.loc.selector || parser_node.loc.dot)&.line,
            receiver: receiver_text,
            method_name: method_name,
            arguments: args
          )
        when :block, :numblock, :itblock
          send_child = convert_parser_node(parser_node.children[0], source)
          body = parser_node.children[2] ? convert_parser_node(parser_node.children[2], source) : nil
          Node.new(
            type: :block,
            children: [send_child, body].compact + parser_parameter_defaults(parser_node.children[1], source),
            line: parser_node.loc.line,
            end_line: parser_node.loc.expression.last_line
          )
        when :if
          condition = convert_parser_node(parser_node.children[0], source)
          condition_source = extract_parser_source_text(parser_node.children[0], source)
          if condition.is_a?(Node) && condition.source.nil?
            condition = Node.new(**condition.to_h, source: condition_source)
          end
          then_body = parser_node.children[1] ? convert_parser_node(parser_node.children[1], source) : nil
          else_body = parser_node.children[2] ? convert_parser_node(parser_node.children[2], source) : nil
          keyword = if parser_node.loc.respond_to?(:keyword) && parser_node.loc.keyword&.source == 'unless'
                      'unless'
                    else
                      'if'
                    end
          Node.new(
            type: :if,
            # Positional [condition, then, else] with nil holes — see the
            # Prism branch of convert_prism_if (L2).
            children: [condition, then_body, else_body],
            line: parser_node.loc.line,
            end_line: parser_node.loc.expression&.last_line,
            method_name: keyword,
            source: condition_source
          )
        when :return
          children = parser_node.children.filter_map do |child|
            child.is_a?(::Parser::AST::Node) ? convert_parser_node(child, source) : nil
          end
          return_source = parser_node.children.filter_map do |child|
            child.is_a?(::Parser::AST::Node) ? extract_parser_source_text(child, source) : nil
          end.join(', ')
          Node.new(
            type: :return,
            children: children,
            line: parser_node.loc&.line || 1,
            source: return_source.empty? ? nil : return_source
          )
        when :const
          scope = parser_node.children[0]
          parent = scope ? extract_parser_const_name(scope) : nil
          # See convert_prism_constant_path: a non-constant scope is evaluated.
          evaluated = scope.is_a?(::Parser::AST::Node) && !%i[const cbase].include?(scope.type)
          Node.new(
            type: :const,
            children: evaluated ? [convert_parser_node(scope, source)].grep(Node) : [],
            line: parser_node.loc.line,
            receiver: parent,
            method_name: parser_node.children[1].to_s
          )
        when :sym
          parser_node.children[0].to_s
        when :str, :int, :float
          parser_node.children[0]
        when :nil
          nil
        when true
          Node.new(type: true, children: [], line: parser_node.loc.line)
        when false
          Node.new(type: false, children: [], line: parser_node.loc.line)
        when :self
          Node.new(type: :self, children: [], line: parser_node.loc.line, source: 'self')
        else
          children = parser_node.children.filter_map do |child|
            child.is_a?(::Parser::AST::Node) ? convert_parser_node(child, source) : nil
          end
          Node.new(
            type: parser_node.type,
            children: children,
            line: parser_node.loc&.line || 1
          )
        end
      end

      # parser gem normalizes CRLF in its source buffer. Its line/character
      # columns still identify the original source, but absolute positions do
      # not. Map through original lines to preserve both CRLF and Unicode bytes.
      def original_byte_offset(source, line, column)
        table = source_line_table(source)
        table.byte_start(line - 1) + table.byte_column(line - 1, column)
      end

      def parser_body_children(body_node)
        body_node.is_a?(Node) && body_node.type == :begin ? body_node.children : [body_node].compact
      end

      # The parser gem's counterpart of {#prism_parameter_defaults}.
      #
      # @param args_node [::Parser::AST::Node, nil] a definition's :args
      # @return [Array<Ast::Node>] one :parameter_defaults node, or none
      def parser_parameter_defaults(args_node, source)
        return [] unless args_node.is_a?(::Parser::AST::Node)

        values = args_node.children.filter_map do |argument|
          next unless argument.is_a?(::Parser::AST::Node) && %i[optarg kwoptarg].include?(argument.type)

          converted = convert_parser_node(argument.children[1], source)
          converted if converted.is_a?(Node)
        end
        values.empty? ? [] : [Node.new(type: :parameter_defaults, children: values, line: values.first.line)]
      end

      # The parser gem's counterpart of {#prism_definition_receiver}.
      def parser_definition_receiver(receiver, source)
        return [] if !receiver.is_a?(::Parser::AST::Node) || receiver.type == :self

        converted = convert_parser_node(receiver, source)
        converted.is_a?(Node) ? [Node.new(type: :definition_receiver, children: [converted], line: converted.line)] : []
      end

      def extract_parser_source_span(node, source)
        extract_source_span(source, node.loc.line, node.loc.expression.last_line)
      end

      def extract_parser_source_text(node, source)
        return node.to_s unless node.is_a?(::Parser::AST::Node) && node.loc&.expression

        loc = node.loc.expression
        source[loc.begin_pos...loc.end_pos] || ''
      rescue StandardError
        ''
      end

      def extract_parser_receiver_text(node, source)
        case node.type
        when :self
          'self'
        when :const
          extract_parser_const_name(node)
        when :send, :csend
          recv = node.children[0] ? extract_parser_receiver_text(node.children[0], source) : nil
          [recv, node.children[1].to_s].compact.join('.')
        when :lvar, :ivar
          node.children[0].to_s
        else
          extract_parser_source_text(node, source)
        end
      end

      def extract_parser_const_name(node)
        return nil unless node.is_a?(::Parser::AST::Node)

        case node.type
        when :cbase
          ''
        when :const
          parent = node.children[0] ? extract_parser_const_name(node.children[0]) : nil
          [parent, node.children[1].to_s].compact.join('::')
        end
      end
    end
  end
end
