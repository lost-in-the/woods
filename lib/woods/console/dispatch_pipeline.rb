# frozen_string_literal: true

require 'json'
require_relative 'response_context'
require_relative 'diagnostic_sanitizer'
require_relative 'response_budget'

module Woods
  module Console
    # Per-tool dispatch flow for the Console MCP server.
    #
    # Encapsulates everything that happens between MCP's `define_tool` block
    # firing and the `MCP::Tool::Response` returning to the client:
    #
    #   1. Coerce integer strings using the legacy Console contract.
    #   2. Run the Layer 1 table gate ({ResponseContext#enforce!}).
    #   3. Translate the tool args into a bridge/executor request via the
    #      handler proc supplied in the {ToolSpec}.
    #   4. Send the request through the connection manager / embedded executor.
    #   5. Apply Layer 3 column + EAV redaction to the result
    #      ({ResponseContext#redact}).
    #   6. Apply Layer 2 credential scanning to the result and/or error text
    #      ({ResponseContext#scan}), logging hit counts when any fire.
    #   7. Render the result via the optional renderer or JSON, wrap in a
    #      response object.
    #
    # Previously this flow lived inline in `Server.register` with four
    # `method(:...)` captures closing over module-level methods. Pulling it
    # into a first-class object collapses that wiring, removes the need for
    # the captures, and makes the pipeline directly testable without going
    # through the full server build path.
    class DispatchPipeline # rubocop:disable Metrics/ClassLength
      # @param tool_name [String]
      # @param handler [#call] Maps a Hash of tool args to a bridge request Hash.
      # @param integer_keys [Array<Symbol>] Integer-valued tool properties.
      # @param conn_mgr [#send_request] ConnectionManager or EmbeddedExecutor.
      # @param ctx [ResponseContext] Bundles the three response-safety layers.
      #   Defaults to the Null context so tests can stub minimally.
      # @param diagnostic_scanner [CredentialScanner, nil] Registered log-only scanner.
      # @param renderer [#render_default, nil] Optional response renderer.
      # @param logger [#warn, nil] Structured logger used for credential-scan
      #   and table-gate telemetry. Failures are swallowed so observability
      #   issues never break a tool response.
      def initialize(tool_name:, handler:, integer_keys:, conn_mgr:, # rubocop:disable Metrics/ParameterLists
                     ctx: NullResponseContext.instance, renderer: nil, logger: nil, diagnostic_scanner: nil)
        @budget = ResponseBudget.new
        @tool_name = tool_name
        @handler = handler
        @integer_keys = integer_keys
        @conn_mgr = conn_mgr
        @ctx = ctx
        @renderer = renderer
        @logger = logger
        @diagnostics = DiagnosticSanitizer.new(scanner: diagnostic_scanner || ctx.credential_scanner)
      end

      # Run the full dispatch pipeline for a single tool call.
      #
      # @param args [Hash] Tool arguments (symbol keys from MCP).
      # @return [MCP::Tool::Response]
      def call(args)
        coerce_integer_args!(args)
        @ctx.enforce!(args)
        request = @handler.call(args).transform_keys(&:to_s)
        send_to_bridge(request)
      rescue ResponseBudget::Exceeded
        budget_refusal
      rescue TableGateError => e
        log_table_gate_rejection(args, e)
        error_response(scan_early_error(e.message))
      rescue SqlValidationError, ForbiddenExpressionError => e
        error_response(scan_early_error(e.message))
      rescue StandardError => e
        # Catch-all for pipeline bugs — a renderer NoMethodError, an encoding
        # oddity, a handler defect (L9). Without it the exception escaped into
        # the `mcp` gem's own handling of a raising tool block, which can echo
        # `Class: message` to the client: a leak channel the executor's
        # responses are already sanitized against. Answer with the same
        # sanitized shape the executor uses (class name only, details logged
        # server-side), still routed through the credential scan so nothing an
        # exception message picked up reaches the client either.
        log_unexpected_error(e)
        error_response(scan_early_error(sanitized_unexpected_error(e)))
      end

      private

      def coerce_integer_args!(args)
        @integer_keys.each { |k| args[k] = args[k].to_i if args[k].is_a?(String) }
      end

      # Client-safe stand-in for an unexpected exception. Names the tool so an
      # agent can retry or report, and nothing else — the class and message
      # go to the log instead.
      def sanitized_unexpected_error(_error)
        "Internal error in #{@tool_name} (details logged server-side)"
      end

      def log_unexpected_error(error)
        return unless @logger

        @logger.warn(
          'console.dispatch.unexpected_error',
          tool: @tool_name,
          error_class: @diagnostics.text(error.class.name),
          message: @diagnostics.text(error.message)
        )
      rescue StandardError
        nil
      end

      def send_to_bridge(request)
        response = @conn_mgr.send_request(request)
        return error_from_response(response, request) unless response['ok']

        render_response(response['result'], request)
      rescue ConnectionError => e
        error_response(scan_for_credentials("Connection error: #{e.message}", request))
      end

      def render_response(result, request)
        # Materialize the wire representation before policy checks. Otherwise
        # Symbols and custom serializers can introduce unscanned strings later.
        # Redact first so protected serializers never run; redact again after
        # normalization to cover fields introduced by a custom serializer.
        # Both renderers consume this same JSON-compatible data tree.
        @budget.verify_shape!(result)
        result = @ctx.redact(result)
        result = @budget.apply(result)
        result = JSON.parse(@budget.check_encoded!(JSON.generate(result)))
        result = @ctx.redact(result)
        result = scan_for_credentials(@budget.apply(result), request)
        @budget.verify_render_shape!(result)
        text = @renderer ? @renderer.render_default(result) : JSON.pretty_generate(result)
        success_response(text)
      rescue ResponseBudget::Exceeded
        budget_refusal
      rescue StandardError => e
        log_unexpected_error(e)
        error_response(scan_early_error('Console response could not be serialized safely.'))
      end

      def error_from_response(response, request)
        error_text = "#{response['error_type']}: #{response['error']}"
        error_text = scan_for_credentials(error_text, request)
        error_response(error_text)
      end

      def scan_for_credentials(result, request)
        scanned, counts = @ctx.scan(@budget.apply(result))
        log_credential_hits(request, counts) unless counts.empty?
        scanned
      end

      def scan_early_error(message)
        scan_for_credentials(message, 'tool' => @tool_name.delete_prefix('console_'))
      rescue ResponseBudget::Exceeded
        @budget.refusal
      end

      def log_credential_hits(request, counts)
        return unless @logger

        @logger.warn(
          'console.credential_scan.hits',
          tool: request['tool'],
          counts: counts.transform_keys(&:to_s),
          total: counts.values.sum
        )
      rescue StandardError
        nil
      end

      def log_table_gate_rejection(args, error)
        return unless @logger

        @logger.warn(
          'console.table_gate.rejected',
          tool: @tool_name,
          model: args[:model] && @diagnostics.text(args[:model]),
          table: args[:table] && @diagnostics.text(args[:table]),
          has_sql: args[:sql] ? true : false,
          message: @diagnostics.text(error.message)
        )
      rescue StandardError
        nil
      end

      def budget_refusal
        ::MCP::Tool::Response.new([{ type: 'text', text: @budget.refusal }], error: true)
      end

      def bounded_response(text, error:)
        text = JSON.generate(text) unless text.is_a?(String)
        response = ::MCP::Tool::Response.new([{ type: 'text', text: text }], error: error)
        # Reserve the SDK's modern result discriminator even for legacy clients.
        # Tools/call has no cache-hint fields; the JSON-RPC envelope is separate.
        @budget.check_encoded!(JSON.generate(response.to_h.merge(resultType: 'complete')))
        response
      rescue ResponseBudget::Exceeded
        budget_refusal
      end

      def success_response(text)
        bounded_response(text, error: false)
      end

      def error_response(text)
        bounded_response(text, error: true)
      end
    end
  end
end
