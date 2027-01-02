# frozen_string_literal: true

require 'json'
require 'time' # Time#iso8601 — the file is loadable standalone (EXTB-13)

module Woods
  # Value object representing an assembled execution flow trace.
  #
  # Contains an ordered list of steps from an entry point through the dependency graph,
  # with each step holding operations extracted from source code in line order.
  #
  # @example Creating and serializing a flow document
  #   doc = FlowDocument.new(
  #     entry_point: "PostsController#create",
  #     route: { verb: "POST", path: "/posts" },
  #     max_depth: 5,
  #     steps: [{ unit: "PostsController#create", type: "controller", operations: [...] }]
  #   )
  #   doc.to_h        # => JSON-serializable Hash
  #   doc.to_markdown  # => human-readable table
  #
  class FlowDocument
    attr_reader :entry_point, :route, :max_depth, :steps, :generated_at

    # @param entry_point [String] The entry point identifier (e.g., "PostsController#create")
    # @param route [Hash, nil] Route info with :verb and :path keys
    # @param max_depth [Integer] Maximum recursion depth used during assembly
    # @param steps [Array<Hash>] Ordered list of step hashes
    # @param generated_at [String, nil] ISO8601 timestamp (defaults to now)
    def initialize(entry_point:, route: nil, max_depth: 5, steps: [], generated_at: nil)
      @entry_point = entry_point
      @route = route
      @max_depth = max_depth
      @steps = steps
      @generated_at = generated_at || Time.now.iso8601
    end

    # Serialize to a JSON-compatible Hash.
    #
    # @return [Hash] Complete flow document data
    def to_h
      {
        entry_point: @entry_point,
        route: @route,
        max_depth: @max_depth,
        generated_at: @generated_at,
        steps: @steps
      }
    end

    # Reconstruct a FlowDocument from a serialized Hash.
    #
    # Handles both symbol and string keys for JSON round-trip compatibility.
    #
    # @param data [Hash] Previously serialized flow document data
    # @return [FlowDocument]
    def self.from_h(data)
      data = deep_symbolize_keys(data)

      new(
        entry_point: data[:entry_point],
        route: data[:route],
        max_depth: data[:max_depth] || 5,
        steps: data[:steps] || [],
        generated_at: data[:generated_at]
      )
    end

    def self.deep_symbolize_keys(obj)
      case obj
      when Hash
        obj.each_with_object({}) do |(key, value), result|
          result[key.to_sym] = deep_symbolize_keys(value)
        end
      when Array
        obj.map { |item| deep_symbolize_keys(item) }
      else
        obj
      end
    end
    private_class_method :deep_symbolize_keys

    # Render as human-readable Markdown.
    #
    # Produces a document with a header showing the route and entry point,
    # followed by one section per step with an operations table.
    #
    # @return [String] Markdown-formatted flow document
    def to_markdown
      lines = []
      lines << format_header
      lines << ''

      @steps.each_with_index do |step, idx|
        lines << format_step(step, idx + 1)
        lines << ''
      end

      lines.join("\n")
    end

    private

    # Format the document header with route and entry point info.
    def format_header
      if @route
        verb = @route[:verb] || '?'
        path = @route[:path] || '?'
        "## #{verb} #{path} → #{@entry_point}"
      else
        "## #{@entry_point}"
      end
    end

    # Format a single step as a Markdown section with operations table.
    def format_step(step, number)
      unit = step[:unit]
      file_path = step[:file_path]
      operations = step[:operations] || []

      lines = []
      lines << "### #{number}. #{unit}"
      lines << "_#{file_path}_" if file_path
      lines << ''

      if operations.any?
        lines << '| # | Operation | Target | Line |'
        lines << '|---|-----------|--------|------|'
        format_operations(operations, lines, file: file_path)
      else
        lines << '_No significant operations_'
      end

      lines.join("\n")
    end

    # Format operations into table rows, handling nesting for transactions and conditionals.
    def format_operations(operations, lines, file:, prefix: '')
      operations.each_with_index do |op, idx|
        num = "#{prefix}#{idx + 1}"
        op_type = op[:type]
        op_type_str = op_type.to_s

        case op_type_str
        when 'transaction'
          receiver = op[:receiver]
          tx_method = op[:method] || 'transaction'
          line = location(op, file)
          lines << "| #{num} | transaction | #{receiver}.#{tx_method} | #{line} |"
          nested = op[:nested] || []
          format_operations(nested, lines, file: file, prefix: "#{num}.")
        when 'conditional'
          condition = op[:condition]
          kind = op[:kind] || 'if'
          line = location(op, file)
          lines << "| #{num} | #{kind} #{condition} | | #{line} |"
          then_ops = op[:then_ops] || []
          else_ops = op[:else_ops] || []
          primary, secondary = kind == 'unless' ? [else_ops, then_ops] : [then_ops, else_ops]
          format_operations(primary, lines, file: file, prefix: "#{num}a.")
          format_operations(secondary, lines, file: file, prefix: "#{num}b.")
        when 'return'
          line = location(op, file)
          lines << "| #{num} | return | #{format_return_value(op[:value])} | #{line} |"
        when 'response'
          status = op[:status_code]
          method = op[:render_method]
          line = location(op, file)
          status_text = status ? status.to_s : '?'
          lines << "| #{num} | response | #{status_text} (via #{method}) | #{line} |"
        when 'async'
          target = op[:target]
          method = op[:method]
          args = op[:args_hint]
          line = location(op, file)
          args_text = args&.any? ? "(#{args.join(', ')})" : ''
          lines << "| #{num} | async | #{target}.#{method}#{args_text} | #{line} |"
        when 'cycle'
          target = op[:target]
          line = location(op, file)
          lines << "| #{num} | cycle | #{target} (revisit) | #{line} |"
        when 'callback'
          line = location(op, file)
          note = op[:unexpanded] ? " (unexpanded: #{op[:unexpanded]})" : ''
          lines << "| #{num} | #{op[:callback]} | #{op[:target]}##{op[:method]}#{note} | #{line} |"
        when 'dynamic_dispatch'
          target = op[:target]
          method = op[:method]
          line = location(op, file)
          lines << "| #{num} | dynamic_dispatch | #{target}.#{method} | #{line} |"
        else
          target = op[:target]
          method = op[:method]
          line = location(op, file)
          target_text = [target, method].compact.join('.')
          lines << "| #{num} | #{op_type_str} | #{target_text} | #{line} |"
        end
      end
    end

    # Keep a display-only return value on one physical table row.
    def format_return_value(value)
      text = value.to_s.split(/\r\n|[\r\n]/).map(&:strip).reject(&:empty?).join(' ')
      # Consume every backslash run even when it does not precede a pipe.
      text.gsub(/\\+\|?|\|/) do |token|
        token.end_with?('|') ? "#{token.delete_suffix('|') * 2}\\|" : token
      end
    end

    # An operation's line, prefixed with its file when it was read from a
    # file other than the step's (an action defined in a concern).
    #
    # @param operation [Hash]
    # @param file [String, nil] the step's file
    # @return [String, Integer, nil]
    def location(operation, file)
      line = operation[:line]
      op_file = operation[:file]
      op_file && op_file != file && line ? "#{op_file}:#{line}" : line
    end
  end
end
