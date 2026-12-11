# frozen_string_literal: true

require 'strscan'
require 'yaml'

module Woods
  # Bounded YAML loading and static ERB neutralization for host config files.
  #
  # Verifies nesting depth and alias-expanded node count on the Psych AST
  # before calling `YAML.safe_load`, preventing Billion Laughs memory/CPU
  # exhaustion on untrusted YAML inputs across all supported Ruby versions
  # (including Ruby 3.0 / Psych 3.3). Never evaluates ERB.
  module SafeYaml
    class ExpansionError < StandardError; end

    MAX_BYTES = 1_048_576
    MAX_DEPTH = 32
    MAX_NODES = 50_000
    ERB_PLACEHOLDER = '__WOODS_ERB__'

    module_function

    # Parse +source+ as YAML after enforcing byte, depth, and alias-expansion
    # node bounds.
    #
    # @param source [String] UTF-8 YAML text
    # @param permitted_classes [Array<Class>] classes permitted by YAML.safe_load
    # @param aliases [Boolean] whether YAML aliases are allowed (still bounded)
    # @return [Object] parsed YAML value
    # @raise [ExpansionError] when byte, depth, or alias-expansion limits exceed bounds
    def load(source, permitted_classes: [Symbol], aliases: true)
      text = source.to_s
      raise ExpansionError, 'YAML byte size limit exceeded' if text.bytesize > MAX_BYTES

      stream = Psych.parse_stream(text)
      verify_bounds!(stream) if stream

      if YAML.method(:safe_load).parameters.any? { |_, name| name == :aliases }
        YAML.safe_load(text, permitted_classes: permitted_classes, aliases: aliases)
      else
        YAML.safe_load(text, permitted_classes: permitted_classes)
      end
    end

    # Replace ERB tags statically without evaluating Ruby so YAML files
    # containing `<%= ... %>` remain parseable as static data.
    #
    # @param text [String]
    # @param placeholder [String]
    # @return [String]
    def neutralize_erb(text, placeholder: ERB_PLACEHOLDER)
      return text unless text.include?('<%')

      output = +''
      scanner = StringScanner.new(text)
      until scanner.eos?
        chunk = scanner.scan_until(/<%/)
        break output << scanner.rest unless chunk

        output << chunk.byteslice(0, chunk.bytesize - 2)
        printing = scanner.peek(1) == '='
        break unless scanner.scan_until(/%>/)

        output << placeholder if printing
      end
      output
    end

    def verify_bounds!(stream)
      walk_node(stream, {}, [0], 0)
    end
    private_class_method :verify_bounds!

    def walk_node(node, anchors, visits, depth)
      check_limits!(visits, depth)
      return walk_alias(node, anchors, visits, depth) if node.is_a?(Psych::Nodes::Alias)

      record_anchor(node, anchors)
      walk_children(node, anchors, visits, depth)
    end
    private_class_method :walk_node

    def check_limits!(visits, depth)
      raise ExpansionError, 'YAML nesting depth limit exceeded' if depth > MAX_DEPTH

      visits[0] += 1
      raise ExpansionError, 'YAML expansion node limit exceeded' if visits[0] > MAX_NODES
    end
    private_class_method :check_limits!

    def walk_alias(node, anchors, visits, depth)
      target = anchors[node.anchor]
      walk_node(target, anchors, visits, depth + 1) if target
    end
    private_class_method :walk_alias

    def record_anchor(node, anchors)
      anchors[node.anchor] = node if node.respond_to?(:anchor) && node.anchor
    end
    private_class_method :record_anchor

    def walk_children(node, anchors, visits, depth)
      return unless node.respond_to?(:children) && node.children

      node.children.each { |child| walk_node(child, anchors, visits, depth + 1) }
    end
    private_class_method :walk_children
  end
end
