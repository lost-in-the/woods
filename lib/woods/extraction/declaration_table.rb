# frozen_string_literal: true

require 'digest'
require 'json'
require_relative '../atomic_file'
require_relative '../parse_cache'
require_relative '../source_file'

module Woods
  module Extraction
    # Per-file Ruby declaration table used by incremental early cutoff (WDS-245).
    #
    # Captures every structural declaration in a Ruby file (classes, modules,
    # superclasses, constants, method signatures and visibilities, and
    # class/module-level macro calls) while ignoring comments, formatting, and
    # ordinary method body edits. Persisted per generation as
    # `declarations.json` so an incremental run can prove a changed file's
    # declarations are unchanged before cutting off blast-radius propagation.
    module DeclarationTable
      FILE_NAME = 'declarations.json'
      VERSION = 1
      VISIBILITY_MODIFIERS = %i[public protected private].freeze

      module_function

      # Compute a canonical SHA-256 digest of all declarations in `source`.
      # Returns nil when `source` cannot be parsed cleanly so syntax errors
      # never allow early cutoff.
      #
      # @param source [String, nil]
      # @return [String, nil]
      def digest_for(source)
        return nil unless source.is_a?(String)

        result = Woods::ParseCache.parse(source)
        return nil unless result && result.errors.empty?

        entries = Collector.new.collect(result.value)
        Digest::SHA256.hexdigest(JSON.generate(entries))
      rescue StandardError
        nil
      end

      # Compute the declaration digest for a Ruby file on disk.
      #
      # @param path [String, Pathname]
      # @return [String, nil]
      def digest_for_file(path)
        return nil unless path && File.file?(path)

        digest_for(SourceFile.read(path))
      rescue StandardError
        nil
      end

      # Build the full `{ relative_path => digest }` map for a list of
      # `[relative_path, absolute_path]` Ruby pairs.
      #
      # @param ruby_files [Array<Array(String, String)>]
      # @return [Hash{String => String}]
      def build(ruby_files)
        ruby_files.sort_by(&:first).each_with_object({}) do |(relative, absolute), map|
          next unless relative.end_with?('.rb')

          digest = digest_for_file(absolute)
          map[relative] = digest if digest
        end
      end

      # Persist `files` (`relative_path => digest`) to `<payload_dir>/declarations.json`.
      #
      # @param payload_dir [Pathname, String]
      # @param files [Hash{String => String}]
      # @param durable [Boolean]
      # @return [void]
      def write(payload_dir, files, durable: true)
        payload = {
          'version' => VERSION,
          'files' => files.sort_by(&:first).to_h
        }
        Woods::AtomicFile.write(File.join(payload_dir.to_s, FILE_NAME), JSON.generate(payload), durable: durable)
      end

      # Read the persisted `{ relative_path => digest }` map, or nil if absent
      # or unreadable.
      #
      # @param payload_dir [Pathname, String]
      # @return [Hash{String => String}, nil]
      def read(payload_dir)
        path = File.join(payload_dir.to_s, FILE_NAME)
        return nil unless File.file?(path)

        parsed = JSON.parse(Woods::AtomicFile.read(path))
        return nil unless parsed.is_a?(Hash) && parsed['version'] == VERSION && parsed['files'].is_a?(Hash)

        parsed['files']
      rescue StandardError
        nil
      end

      CONSTANT_WRITE_NODES = [
        Prism::ConstantWriteNode, Prism::ConstantPathWriteNode,
        Prism::ConstantOrWriteNode, Prism::ConstantPathOrWriteNode,
        Prism::ConstantOperatorWriteNode, Prism::ConstantPathOperatorWriteNode,
        Prism::ConstantAndWriteNode, Prism::ConstantPathAndWriteNode
      ].freeze

      # Walks a Prism AST collecting declarations in lexical order.
      class Collector
        def initialize
          @entries = []
          @nesting = []
        end

        def collect(program_node)
          visit_statements(program_node.statements, visibility: :public) if program_node.respond_to?(:statements)
          @entries
        end

        private

        def visit_statements(statements_node, visibility:)
          return unless statements_node

          current_visibility = visibility
          statements_node.body.each do |stmt|
            current_visibility = visit_statement(stmt, current_visibility)
          end
        end

        def visit_statement(node, visibility)
          case node
          when Prism::ClassNode
            visit_class(node)
          when Prism::ModuleNode
            visit_module(node)
          when Prism::SingletonClassNode
            visit_singleton_class(node)
          when Prism::DefNode
            record_def(node, visibility)
          when Prism::CallNode
            return visit_call(node, visibility)
          when *CONSTANT_WRITE_NODES
            record_constant(node)
          else
            @entries << ['stmt', @nesting.dup, node.class.name, normalized_slice(node)]
          end
          visibility
        end

        def visit_class(node)
          name = node.constant_path.slice
          superclass = node.superclass ? normalized_slice(node.superclass) : nil
          @entries << ['class', @nesting.dup, name, superclass]
          @nesting.push(name)
          visit_statements(node.body, visibility: :public) if node.body.is_a?(Prism::StatementsNode)
          @nesting.pop
        end

        def visit_module(node)
          name = node.constant_path.slice
          @entries << ['module', @nesting.dup, name]
          @nesting.push(name)
          visit_statements(node.body, visibility: :public) if node.body.is_a?(Prism::StatementsNode)
          @nesting.pop
        end

        def visit_singleton_class(node)
          expr = normalized_slice(node.expression)
          @entries << ['sclass', @nesting.dup, expr]
          @nesting.push("<<#{expr}")
          visit_statements(node.body, visibility: :public) if node.body.is_a?(Prism::StatementsNode)
          @nesting.pop
        end

        def visit_call(node, visibility)
          visibility_result = handle_visibility_call(node, visibility)
          return visibility_result if visibility_result

          @entries << ['macro', @nesting.dup, node.name.to_s, normalized_slice(node)]
          visibility
        end

        def handle_visibility_call(node, visibility)
          return nil unless node.receiver.nil? && VISIBILITY_MODIFIERS.include?(node.name)

          args = Array(node.arguments&.arguments)
          return node.name if args.empty?
          return nil unless args.size == 1 && args.first.is_a?(Prism::DefNode)

          record_def(args.first, node.name)
          visibility
        end

        def record_def(node, visibility)
          receiver = node.receiver ? normalized_slice(node.receiver) : nil
          params = node.parameters ? normalized_slice(node.parameters) : ''
          @entries << ['def', @nesting.dup, receiver, node.name.to_s, visibility.to_s, params]
          scan_def_body_for_declarations(node.body) if node.body
        end

        def record_constant(node)
          target = node.respond_to?(:target) ? node.target.slice : node.name.to_s
          @entries << ['const', @nesting.dup, target]
        end

        # Catch rare dynamic/nested class, module, or constant declarations
        # inside a method body without hashing ordinary method expressions.
        def scan_def_body_for_declarations(node)
          return unless node

          case node
          when Prism::ClassNode, Prism::ModuleNode, *CONSTANT_WRITE_NODES
            @entries << ['nested_decl', @nesting.dup, normalized_slice(node)]
            return
          when Prism::CallNode
            if %i[const_set include extend prepend].include?(node.name)
              @entries << ['nested_call', @nesting.dup, normalized_slice(node)]
            end
          end

          node.compact_child_nodes.each { |child| scan_def_body_for_declarations(child) }
        end

        def normalized_slice(node)
          node.slice.gsub(/\s+/, ' ').strip
        end
      end
    end
  end
end
