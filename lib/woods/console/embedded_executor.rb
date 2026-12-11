# frozen_string_literal: true

require 'timeout'

require_relative 'response_budget'
require_relative 'audit_logger'
require_relative 'bridge_protocol'
require_relative 'confirmation'
require_relative 'diagnostic_sanitizer'
require_relative 'eval_guard'
require_relative 'input_contract'
require_relative 'model_validator'
require_relative 'safe_context'
require_relative 'redactor'
require_relative 'scope_predicate_parser'
require_relative 'sql_validator'
require_relative 'sql_noise_stripper'
require_relative 'sql_row_limit'
require_relative 'table_gate'
require_relative 'tool_specs'

module Woods
  module Console
    # Executes supported Console requests directly through ActiveRecord in a
    # booted Rails process. Server registration limits callers to the subset
    # this executor can run with the configured safety controls.
    #
    # @example
    #   executor = EmbeddedExecutor.new(model_validator: validator, safe_context: ctx)
    #   response = executor.send_request({ 'tool' => 'count', 'params' => { 'model' => 'User' } })
    #   # => { 'ok' => true, 'result' => { 'count' => 42 }, 'timing_ms' => 1.2 }
    #
    class EmbeddedExecutor # rubocop:disable Metrics/ClassLength
      TIER1_TOOLS = BridgeProtocol::TIER1_TOOLS

      # Tools gated behind the read_tools_enabled flag.
      # sql/query have existing safety gates (SqlValidator, SafeContext rollback)
      # but require explicit opt-in for embedded mode.
      EMBEDDED_READ_TOOLS = %w[sql query].freeze

      DEFAULT_EVAL_TIMEOUT = 10

      # @param model_validator [ModelValidator] Validates model/column names
      # @param safe_context [SafeContext] Wraps execution in rolled-back transaction
      # @param connection [Object, nil] Database connection for adapter detection
      # @param read_tools_enabled [Boolean] Enable sql/query tools in embedded mode (default: false)
      # @param table_gate [TableGate, nil] Enforces console_blocked_tables on every
      #   model/join/association/SQL access pre-execution. When nil, no table-level
      #   gate runs — an explicit signal from the server builder that no tables are
      #   configured as blocked. Callers should pass the live gate from
      #   {Server#build_response_context} so embedded mode matches the bridge's
      #   defense-in-depth posture.
      # @param error_log_scanner [CredentialScanner, nil] Registered diagnostic scanner.
      # @param eval_guard [#check!, nil] EvalGuard for the `console_eval` opt-in
      #   path. Required when `unsafe_eval_enabled` is true; nil otherwise.
      # @param confirmation [Confirmation, nil] Human-in-the-loop approval for
      #   `console_eval`. Required when `unsafe_eval_enabled` is true; nil
      #   otherwise.
      # @param audit_logger [AuditLogger, nil] Logs every `console_eval` attempt
      #   (refused, denied, or executed). Required when `unsafe_eval_enabled` is
      #   true; nil otherwise.
      # @param unsafe_eval_enabled [Boolean] When true, the executor wires the
      #   five-control eval path (guard + confirmation + SafeContext + timeout +
      #   audit). When false, `console_eval` returns the hard `eval_disabled`
      #   refusal as before.
      def initialize(model_validator:, safe_context:, connection: nil, read_tools_enabled: false, # rubocop:disable Metrics/ParameterLists
                     table_gate: nil, eval_guard: nil, confirmation: nil, audit_logger: nil,
                     unsafe_eval_enabled: false, error_log_scanner: nil)
        @response_budget = ResponseBudget.new
        @model_validator = model_validator
        @safe_context = safe_context
        @connection = connection
        @read_tools_enabled = read_tools_enabled
        @table_gate = table_gate
        @eval_guard = eval_guard
        @confirmation = confirmation
        @audit_logger = audit_logger
        @unsafe_eval_enabled = unsafe_eval_enabled
        @diagnostics = DiagnosticSanitizer.new(scanner: error_log_scanner)
      end

      # Execute a tool request and return a response hash.
      #
      # Compatible with ConnectionManager#send_request — Server's `send_to_bridge`
      # calls this method and expects `{ 'ok' => true/false, ... }`.
      #
      # @param request [Hash] Request with 'tool' and 'params' keys
      # @return [Hash] Response with 'ok', 'result'/'error', and 'timing_ms'
      def send_request(request)
        # Deep-stringify keys — Tier1 tool builders use symbol keys, but the bridge
        # path naturally stringifies via JSON round-trip. Replicate that here.
        request = deep_stringify_keys(request)
        tool = request['tool']
        params = request['params'] || {}

        refusal = refusal_for(tool)
        return refusal if refusal

        normalize_params!(tool, params)
        start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        result = @safe_context.execute { with_mysql_quote_modes { dispatch_with_key_redaction(tool, params) } }
        elapsed = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time) * 1000).round(1)

        { 'ok' => true, 'result' => result, 'timing_ms' => elapsed }
      rescue ValidationError => e
        # Validation messages are author-controlled — safe to return as-is so
        # callers can correct their request.
        { 'ok' => false, 'error' => e.message, 'error_type' => 'validation' }
      rescue StandardError => e
        # Execution errors come from adapters and can embed fragments of the
        # rejected SQL, schema names, column names, or partial table contents
        # (`PG::UndefinedColumn`, `Mysql2::Error`, etc.). Return a generic
        # reason to the client; log the full detail via Rails.logger when
        # available so operators can still debug.
        log_execution_error(e)
        { 'ok' => false, 'error' => sanitize_execution_error(e), 'error_type' => 'execution' }
      end

      private

      def dispatch_with_key_redaction(tool, params)
        output = dispatch(tool, params)
        return output if @safe_context.redacted_key_values.empty?

        Redactor.apply(output, typed_redaction_context(tool, params))
      end

      def typed_redaction_context(tool, params)
        types = Hash.new { |hash, key| hash[key] = [] }
        typed_redaction_models(tool, params).each do |name, model|
          @safe_context.redacted_key_values.each do |pattern|
            key = pattern['key_column']
            types[key] << model.type_for_attribute(key) if @model_validator.columns_for(name).include?(key)
          end
        end
        @safe_context.with_key_value_types(types, raw: %w[sql query].include?(tool))
      end

      def typed_redaction_models(tool, params)
        tables = if tool == 'sql'
                   SqlTableScanner.identifiers_in(params['sql'], dialect: sql_dialect, mysql_modes: mysql_quote_modes)
                 else
                   selected_source_tables(params)
                 end
        @model_validator.model_names.filter_map do |name|
          model = resolve_model(name)
          next unless model.respond_to?(:type_for_attribute)
          next unless typed_model_source?(model, name, params, tables)

          [name, model]
        rescue NameError
          # Injectable registries can describe models without loading Rails.
          next
        end
      end

      def typed_model_source?(model, name, params, tables)
        return true if name == params['model']
        return false unless model.respond_to?(:table_name)

        # Match the scanner's unquoted final segment, as the identifier gates
        # do. Keep all matching models across schemas: every possible type
        # contributes to masking rather than selecting one ambiguous source.
        tables.any? { |table| table.split('.').last.casecmp?(model.table_name.split('.').last) }
      end

      def selected_source_tables(params)
        Array(params['select'] || params['columns']).filter_map do |column|
          column.split('.')[0...-1].join('.') if column.include?('.')
        end
      end

      def sanitize_execution_error(error)
        klass = error.class.name
        # Well-known AR wrappers that contain the adapter error as their cause —
        # still surface the class name so logs can route, but don't echo the
        # message.
        "#{klass}: execution failed (details logged server-side)"
      end

      def log_execution_error(error)
        return unless defined?(Rails) && Rails.respond_to?(:logger) && Rails.logger

        Rails.logger.warn(
          "[Woods::Console] execution error: #{scan_log_text(error.class.name)}: #{scan_log_text(error.message)}"
        )
      rescue StandardError
        # Never let logging break the request path.
      end

      # Layer 2 applied to server-side log text (L11). The client response for
      # this branch is already sanitized down to the class name, but the log
      # line carries the adapter's own message — and PG/Mysql2 errors embed the
      # rejected SQL and, for constraint violations, the offending literal. A
      # secret pasted into a WHERE clause therefore landed unscanned in the
      # server log while the response path was scanned. Failure falls back to a
      # sentinel rather than raw text, mirroring {AuditLogger#redact}.
      def scan_log_text(text)
        @diagnostics.text(text)
      end

      # Return a pre-dispatch refusal hash for tools the executor cannot or
      # will not run, else nil to let dispatch proceed.
      #
      # `eval` is refused unconditionally when the opt-in is off. When the
      # opt-in is on, this returns nil and `handle_eval` runs the full
      # five-control path (guard → confirmation → SafeContext → timeout →
      # audit). See `Server.unsafe_eval_enabled?` for the flag semantics.
      #
      # @param tool [String] Tool name
      # @return [Hash, nil]
      def refusal_for(tool)
        if tool == 'eval'
          return nil if @unsafe_eval_enabled

          { 'ok' => false, 'error' => eval_disabled_message, 'error_type' => 'eval_disabled' }
        elsif !(TIER1_TOOLS.include?(tool) || (@read_tools_enabled && EMBEDDED_READ_TOOLS.include?(tool)))
          { 'ok' => false, 'error' => unsupported_message(tool), 'error_type' => 'unsupported' }
        end
      end

      # Self-describing error for tools the embedded executor cannot run.
      #
      # `sql`/`query` are gated behind `embedded_read_tools: true`. Everything
      # else outside Tier 1 is unavailable through a supported server mode.
      #
      # The flag has two names depending on transport: `embedded_read_tools:`
      # on `Woods::Console::RackMiddleware` (HTTP), or
      # `config.console_embedded_read_tools` read by `exe/woods-console`
      # (stdio). This executor runs under both, so the message names both —
      # naming only one leaves an operator on the other transport with no
      # idea what to set.
      #
      # @param tool [String] Tool name that was rejected
      # @return [String] Actionable error message
      def unsupported_message(tool)
        if EMBEDDED_READ_TOOLS.include?(tool)
          "Tool '#{tool}' requires embedded_read_tools: true on " \
            'Woods::Console::RackMiddleware, or config.console_embedded_read_tools = true ' \
            'for the stdio server (exe/woods-console). ' \
            'See docs/CONSOLE_MCP_SETUP.md.'
        else
          "Tool '#{tool}' is not available in a supported Console MCP mode."
        end
      end

      # Instructional error payload for console_eval when the opt-in is off.
      # The default posture is still "refused" — the opt-in must be enabled
      # explicitly (env var + fail-closed collaborators) before any Ruby runs.
      # The message:
      #   1. names why eval is off (default-off opt-in),
      #   2. points the agent at console_query / console_sql as the usual
      #      substitute (both already handle group_by/having/aggregates),
      #   3. tells the agent to surface its proposed Ruby snippet to the
      #      human before any retry — never silently re-invoke,
      #   4. tells operators exactly which flag + collaborators to wire to
      #      turn it on.
      #
      # @return [String] Multi-line actionable message.
      def eval_disabled_message
        <<~MSG.strip
          console_eval is not available in a supported Console MCP mode.
          Use console_query (model + select + joins/group_by/having/order) or console_sql
          for anything you were about to run. Both already support aggregates and scoping.
          If you believe eval is still necessary, SHOW your proposed Ruby snippet to the
          user first and let them run it manually — do not retry console_eval automatically.
          WOODS_CONSOLE_UNSAFE_EVAL and the legacy collaborator options fail closed at boot.
        MSG
      end

      # Handle the `console_eval` request on the opt-in path.
      #
      # Runs the five-control contract in order:
      #   1. EvalGuard.check! — parse-time AST denylist (credentials,
      #      reflection escapes, network, file-IO for credentials, shell).
      #   2. Confirmation.request_confirmation — human-in-the-loop approval.
      #      Callback mode lets the host route through a real approval UI;
      #      auto-deny is the fail-closed default when the host didn't wire one.
      #   3. SafeContext.execute — runs the code inside a rolled-back
      #      transaction so any writes are discarded.
      #   4. Timeout.timeout — clamps wall-clock time to MIN..MAX seconds.
      #   5. AuditLogger.log — records every outcome (refused/denied/ok/error)
      #      with CredentialScanner redaction on params and result_summary.
      #
      # Every exit path writes exactly one audit entry. Refusals caused by
      # missing collaborators ("eval_misconfigured") never reach here — the
      # server refuses to boot in that state.
      #
      # @param params [Hash] Must contain 'code'; optional 'timeout'
      # @return [Hash] { 'result' => <inspect of return value> }
      # @raise [ValidationError] on guard refusal, confirmation denial, or
      #   timeout. `send_request` turns these into { ok: false } responses.
      def handle_eval(params)
        code = params['code']
        raise ValidationError, 'Missing required parameter: code' if code.nil? || code.to_s.strip.empty?

        timeout = eval_timeout_from(params['timeout'])
        audit_params = { code: code, timeout: timeout }

        # guard_check! / confirm! each audit on refusal before re-raising,
        # so we only need an execution-time rescue around the eval itself.
        guard_check!(code, audit_params)
        confirm!(code, audit_params)

        execute_and_audit(code, timeout, audit_params)
      end

      def execute_and_audit(code, timeout, audit_params)
        result = run_eval_with_timeout(code, timeout)
        summary = audit_summary(result)
        audit(params: audit_params, confirmed: true, result_summary: summary)
        { 'result' => summary }
      rescue StandardError => e
        audit(params: audit_params, confirmed: true,
              result_summary: "error:#{e.class}:#{truncate(e.message)}")
        raise
      end

      def eval_timeout_from(raw)
        raw || DEFAULT_EVAL_TIMEOUT
      end

      def guard_check!(code, audit_params)
        @eval_guard.check!(code)
      rescue ForbiddenExpressionError => e
        audit(params: audit_params, confirmed: false,
              result_summary: "guard-refused:#{truncate(e.message)}")
        raise ValidationError, "console_eval refused by EvalGuard: #{e.message}"
      end

      # Route approval through the host-supplied {Confirmation}. Passes
      # the FULL code (bounded at 1 KB) as the description so the
      # approval UI renders what was actually proposed, not just the
      # first line. `params:` carries the same full code so callbacks
      # that want to show more can dig into it.
      def confirm!(code, audit_params)
        @confirmation.request_confirmation(
          tool: 'console_eval',
          description: truncate(code, 1024),
          params: audit_params
        )
      rescue ConfirmationDeniedError => e
        audit(params: audit_params, confirmed: false,
              result_summary: "denied:#{truncate(e.message)}")
        raise ValidationError, 'console_eval denied by confirmation callback'
      end

      # Wrap the eval in a wall-clock timeout.
      #
      # `Timeout.timeout` on MRI uses a watchdog thread that calls
      # `Thread#raise` — a well-known footgun because the target thread can
      # be interrupted mid-operation and leak resource state. We accept the
      # risk here because the only resource held is the AR connection inside
      # SafeContext's transaction, which rolls back on any exception; the
      # connection is returned to the pool by the surrounding
      # `pool.with_connection` block. There is no safer stdlib primitive
      # for "bound arbitrary Ruby to N seconds wall-clock" on MRI today.
      def run_eval_with_timeout(code, timeout)
        Timeout.timeout(timeout) { eval_in_sandbox(code) }
      end

      # The literal `eval` call. Kept in its own method so the policy
      # decision (we *do* run arbitrary Ruby on the opt-in path) is visible
      # at one grep-able location. All five controls must have passed to
      # reach this method — callers other than `handle_eval` must not
      # invoke it.
      #
      # We eval via `Object.new.instance_eval` rather than `eval(code,
      # binding)` so `self` is a throwaway receiver, not the executor.
      # Without this isolation, a payload like `@audit_logger = nil; 1`
      # would silence the audit log by writing to the executor's own
      # instance variables (EvalGuard denies the reflection APIs but does
      # not catch the syntactic `@ivar = value` form on its own — that's
      # plugged separately in {EvalGuard#scan_assignment_nodes}).
      # Top-level constants (User, Rails, ActiveRecord::Base, etc.) still
      # resolve because constant lookup on `instance_eval(String)` uses
      # the receiver's class hierarchy, and Object (the throwaway's class)
      # holds every top-level constant.
      #
      # SyntaxError / ScriptError don't descend from StandardError, so
      # they'd otherwise escape every rescue in `execute_and_audit` and
      # `send_request` — crashing the MCP dispatch loop. EvalGuard's
      # parser should reject unparseable payloads upstream, but Prism's
      # parser and Ruby's parser don't always agree; we translate the
      # script-level errors to ValidationError so the normal refusal
      # path owns them.
      def eval_in_sandbox(code)
        Object.new.instance_eval(code, '(console_eval)', 1)
      rescue ScriptError => e
        raise ValidationError, "console_eval payload could not be parsed by Ruby: #{e.class}: #{e.message}"
      end

      def audit(params:, confirmed:, result_summary:)
        return unless @audit_logger

        @audit_logger.log(
          tool: 'console_eval',
          params: params,
          confirmed: confirmed,
          result_summary: result_summary
        )
      rescue StandardError
        # Never let audit failures break the request path; a separate
        # operator alert covers audit-log write failures.
      end

      # Build the audit-log `result_summary` without triggering side-effects.
      #
      # Naive `result.inspect` on an `ActiveRecord::Relation` materializes
      # the query — a second SQL round-trip that happens *after* the
      # `Timeout.timeout` clamp and that can be arbitrarily expensive. We
      # stringify primitives (safe, informative) and reduce complex
      # objects to their class name so the audit entry is useful without
      # costing extra I/O.
      PRIMITIVE_AUDIT_TYPES = [
        String, Numeric, Symbol, TrueClass, FalseClass, NilClass
      ].freeze
      private_constant :PRIMITIVE_AUDIT_TYPES

      def audit_summary(result)
        if PRIMITIVE_AUDIT_TYPES.any? { |type| result.is_a?(type) }
          truncate(result.inspect)
        else
          "#<#{result.class.name}>"
        end
      rescue StandardError => e
        "inspect-failed:#{e.class}"
      end

      def truncate(str, limit = 512)
        s = str.to_s
        s.length > limit ? "#{s[0, limit]}…" : s
      end

      # Route a tool name to its handler.
      #
      # @param tool [String] Tool name
      # @param params [Hash] Tool parameters
      # @return [Hash] Tool result
      def dispatch(tool, params)
        case tool
        when 'status' then handle_status
        when 'schema' then handle_schema(params)
        when 'sql'    then handle_sql(params)
        when 'query'  then handle_query(params)
        when 'eval'   then handle_eval(params)
        else
          validate_model!(params)
          send(:"handle_#{tool}", params)
        end
      end

      def normalize_params!(tool, params)
        spec = Server::TOOL_SPECS.find { |candidate| candidate.name == "console_#{tool}" }
        return unless spec

        registered = Server::EXECUTABLE_MODES.values.any? { |names| names.include?(spec.name) }
        if registered
          spec.validate_arguments!(params)
        else
          # Unregistered specs (console_eval today) never run the full public
          # JSON Schema here, so without this check a well-formed numeric
          # string (e.g. `timeout: "15"`) sails straight into normalize!'s
          # coercion below — silently accepting input the declared schema's
          # `type: integer` would reject outright. This closes that gap
          # without changing normalize!'s own messages for malformed/
          # out-of-bounds values, which are asserted verbatim elsewhere.
          InputContract.reject_string_typed_integers!(params, spec.properties)
        end
        InputContract.normalize!(params, spec.properties)
      rescue InputContract::ValidationError => e
        raise ValidationError, e.message
      end

      # @param params [Hash] Must contain 'model' key
      # @raise [ValidationError]
      def validate_model!(params)
        model = params['model']
        raise ValidationError, 'Missing required parameter: model' unless model

        @model_validator.validate_model!(model)
        # Pre-execution table-gate check: refuse every tool invocation that
        # targets a model backed by a blocked table.
        gate_model!(model)
      end

      # Apply the TableGate (if wired) to model/SQL/join access. Raises
      # {ValidationError} with the TableGate's message so refusals look
      # identical to ModelValidator violations at the protocol boundary.
      def gate_model!(model)
        return unless @table_gate

        begin
          @table_gate.check_model!(model)
        rescue TableGateError => e
          raise ValidationError, e.message
        end
      end

      def gate_sql!(sql)
        return unless @table_gate

        begin
          @table_gate.check_sql!(sql, dialect: sql_dialect, mysql_modes: mysql_quote_modes)
        rescue TableGateError => e
          raise ValidationError, e.message
        end
      end

      def gate_joins!(model, joins)
        return unless @table_gate && joins

        begin
          @table_gate.check_joins!(model, joins)
        rescue TableGateError => e
          raise ValidationError, e.message
        end
      end

      # Resolve a model name string to an ActiveRecord class.
      #
      # @param name [String] Model class name (e.g., 'User', 'Admin::Account')
      # @return [Class] The ActiveRecord model class
      def resolve_model(name)
        name.constantize
      end

      # ── Tier 1 Handlers ──────────────────────────────────────────────────

      def handle_count(params)
        model = resolve_model(params['model'])
        scope = apply_scope(model, params['scope'], model_name: params['model'])
        { 'count' => checked_relation(scope).count }
      end

      def handle_sample(params)
        validate_select_columns!(params)
        model = resolve_model(params['model'])
        limit = params.fetch('limit', 5)
        scope = apply_scope(model, params['scope'], model_name: params['model'])
        scope = apply_columns(scope, params['columns'])
        records = checked_relation(scope.order(random_function).limit(limit))
        { 'records' => serialize_records(records, params['columns']) }
      end

      def handle_find(params)
        validate_find_locator!(params)
        if params['by']
          by_columns = params['by'].keys.map(&:to_s)
          @model_validator.validate_columns!(params['model'], by_columns)
          by_columns.each { |column| refuse_protected_predicate_column!(column) }
        end
        validate_select_columns!(params)
        model = resolve_model(params['model'])
        scope = checked_relation(model)
        record = params['id'] ? scope.find_by(id: params['id']) : scope.find_by(params['by'])
        { 'record' => record ? serialize_record(record, params['columns']) : nil }
      end

      # Require exactly one non-empty locator: `id` or a non-empty `by` hash.
      # `find_by({})` returns an arbitrary row when neither is supplied, and
      # `find_by` with an empty `by` hash is indistinguishable from that:
      # both must be refused before any query runs. Defense-in-depth against
      # the public schema's `oneOf`/`minProperties` constraint (ToolSpec
      # for console_find), for callers that reach this handler directly.
      #
      # @param params [Hash]
      # @raise [ValidationError] when zero or both locator forms are present
      def validate_find_locator!(params)
        has_id = !params['id'].nil?
        has_by = params['by'].is_a?(Hash) && params['by'].any?
        return if has_id ^ has_by

        raise ValidationError, 'console_find requires exactly one non-empty locator: id or by' unless has_id && has_by

        raise ValidationError, 'console_find accepts only one locator at a time: id or by, not both'
      end

      def handle_pluck(params)
        columns = validate_pluck_columns!(params)
        model = resolve_model(params['model'])
        limit = params.fetch('limit', 100)
        scope = apply_scope(model, params['scope'], model_name: params['model'])
        scope = scope.distinct if params['distinct']
        values = checked_relation(scope.limit(limit)).pluck(*columns.map(&:to_sym))
        { 'columns' => Array(columns), 'values' => values }
      end

      def validate_pluck_columns!(params)
        columns = params['columns']
        raise ValidationError, 'columns must contain at least one item' if columns && columns.empty?
        return columns unless columns

        @model_validator.validate_columns!(params['model'], columns)
        refuse_orphan_eav_value_selection!(Array(columns), params['model'])
        refuse_protected_distinct_pluck!(Array(columns)) if params['distinct']
        columns
      end

      def handle_aggregate(params)
        column = params['column']
        function = params['function']
        if column
          @model_validator.validate_column!(params['model'], column)
          refuse_redacted_aggregate_expression!(column)
        end

        unless Server::AGGREGATE_FUNCTIONS.include?(function)
          raise ValidationError, "Invalid aggregate function: #{function}. " \
                                 "Allowed: #{Server::AGGREGATE_FUNCTIONS.join(', ')}"
        end
        raise ValidationError, "column is required for #{function} aggregate" if function != 'count' && column.nil?

        model = resolve_model(params['model'])
        scope = apply_scope(model, params['scope'], model_name: params['model'])
        scope = checked_relation(scope)

        value = if function == 'count'
                  column ? scope.count(column.to_sym) : scope.count
                else
                  scope.send(function.to_sym, column.to_sym)
                end
        { 'value' => value }
      end

      def handle_association_count(params)
        model = resolve_model(params['model'])
        association_name = params['association'].to_sym
        requested_scope = params['scope']
        reflection = model.reflect_on_association(association_name)

        raise ValidationError, "Unknown association '#{association_name}' on #{params['model']}" unless reflection

        # Defense-in-depth: the parent model passed validate_model!'s
        # gate_model! check, but the association may target a different
        # table that's on console_blocked_tables (e.g. `Post belongs_to
        # :user` where `users` is blocked). Gate the association target
        # explicitly before reading any rows from it.
        gate_association!(params['model'], association_name)

        # Validate every request-controlled scope column against the
        # association's own model before any database I/O runs (not just
        # before the association is read): `model.find` below is itself a
        # query, and a request with a bad scope should never reach it.
        validate_association_scope!(requested_scope, reflection)

        record = checked_relation(model).find(params['id'])
        association = record.association(association_name)
        return { 'count' => 0 } if empty_polymorphic_association?(association, reflection)

        scope = association.scope
        return { 'count' => 0 } unless scope

        scope = apply_scope(scope, requested_scope, model_name: reflection.klass.name) if requested_scope
        gate_association_sql!(scope)
        { 'count' => association_count(scope, reflection) }
      end

      def validate_association_scope!(scope, reflection)
        return unless scope

        if reflection.respond_to?(:polymorphic?) && reflection.polymorphic?
          raise ValidationError, 'Rejected: scoped polymorphic association counts require a concrete target model.'
        end

        validate_scope_columns!(scope, reflection.klass.name)
      end

      def empty_polymorphic_association?(association, reflection)
        reflection.respond_to?(:polymorphic?) && reflection.polymorphic? && association.klass.nil?
      end

      def association_count(scope, reflection)
        return scope.count if reflection.collection?

        scope.exists? ? 1 : 0
      end

      # Materialize a model's default scope once, inspect the resolved SQL,
      # and return that same relation for execution. Checking model.table_name
      # alone misses default scopes that change FROM or introduce joins. Do
      # not check model.all then issue a fresh query through the model: a
      # dynamic default scope could differ between the check and execution.
      # With no TableGate collaborator, retain the ungated executor contract.
      #
      # @param scope [Class, ActiveRecord::Relation] Pending model read
      # @return [Class, ActiveRecord::Relation] Relation authorized for reading
      # @raise [ValidationError] if its SQL references a blocked table
      def checked_relation(scope)
        return scope unless @table_gate

        relation = scope.all
        gate_sql!(relation.to_sql)
        relation
      end

      # Defense-in-depth: gate_association! (called by
      # {#handle_association_count} before this) only proves the
      # association's OWN target table isn't blocked. A through-association,
      # default_scope, or an applied scope can still render SQL that reaches
      # a blocked table via a less-obvious join — mirrors handle_query's
      # re-check of the final rendered SQL. Only renders `to_sql` when a
      # gate is actually configured — it is otherwise unnecessary AR work on
      # every request.
      def gate_association_sql!(scope)
        gate_sql!(scope.to_sql) if @table_gate
      end

      # Pure column-name validation for a scope Hash, no relation is built
      # and no query runs. Reuses ScopePredicateParser's own suffix grammar
      # so the two never drift.
      #
      # @param scope [Hash, nil]
      # @param model_name [String]
      # @raise [ValidationError] on an unknown column
      def validate_scope_columns!(scope, model_name)
        return unless scope.is_a?(Hash)

        scope.each_key do |raw_key|
          column = scope_key_column(raw_key)
          @model_validator.validate_column!(model_name, column)
          refuse_protected_predicate_column!(column)
        end
      end

      # Strip a Ransack-style predicate suffix (e.g. `_matches`, `_gt`) from a
      # scope Hash key, returning the bare column name underneath.
      #
      # @param raw_key [String, Symbol]
      # @return [String]
      def scope_key_column(raw_key)
        key = raw_key.to_s
        match = ScopePredicateParser::SUFFIX_PATTERN.match(key)
        match ? key.delete_suffix(match[1]) : key
      end

      # Refuse a column that is configured as redacted
      # (`console_redacted_columns`). {SafeContext#redact} only scrubs
      # sensitive values from serialized *output* — accepting the same
      # column as a scope/filter key, a find locator, an aggregate target,
      # or an order_by column lets a caller read its plaintext value via a
      # comparison, aggregate, or sort-order oracle before redaction ever
      # runs.
      #
      # Matching is case-insensitive: unquoted SQL identifiers are
      # case-insensitive, so a case variant of a redacted column (`AMOUNT`,
      # `Password_Digest`) must get this typed refusal rather than fall
      # through to an existence check.
      #
      # @param column [String] bare column name (no schema/table qualifier)
      # @raise [ValidationError] if the column is on console_redacted_columns
      def refuse_redacted_column!(column)
        return unless @safe_context.redacted_columns.any? { |name| name.to_s.casecmp?(column.to_s) }

        raise ValidationError,
              "Rejected: column '#{column}' is redacted (console_redacted_columns) and cannot be used " \
              'as a scope, filter, aggregate, find, or order key.'
      end

      # Refuse a predicate column protected by either redaction layer. This
      # is narrower than EAV alias/aggregate protection: the key column is
      # the selector used to identify sensitive rows and remains a valid
      # predicate, while the value column is the secret-bearing field.
      #
      # Both layers match case-insensitively (see {#refuse_redacted_column!}):
      # a case variant of a protected column must keep the typed refusal.
      #
      # @param column [String, Symbol] already-normalized bare or qualified column name
      # @raise [ValidationError] when the column is protected for predicates
      def refuse_protected_predicate_column!(column)
        base = base_column_name(column.to_s)
        return refuse_redacted_column!(base) if @safe_context.redacted_columns.any? { |name| name.to_s.casecmp?(base) }
        return unless redacted_eav_value_columns.any? { |name| name.to_s.casecmp?(base) }

        raise ValidationError,
              "Rejected: EAV value column '#{base}' is redacted (console_redacted_key_values) and cannot " \
              'be used as a scope, filter, or having predicate.'
      end

      # Refuse every column referenced by a scope Hash that is protected for
      # predicates, honoring predicate suffixes (`email_matches`,
      # `salary_gt`, etc.) the same way {#validate_scope_columns!} does.
      #
      # @param scope [Hash]
      # @raise [ValidationError] on the first protected column found
      def refuse_redacted_scope_keys!(scope)
        scope.each_key { |raw_key| refuse_protected_predicate_column!(scope_key_column(raw_key)) }
      end

      # The value columns of every configured EAV redaction pair.
      #
      # @return [Array<String>]
      def redacted_eav_value_columns
        @safe_context.redacted_key_values.filter_map { |pattern| pattern['value_column'] }
      end

      def gate_association!(model_name, association)
        return unless @table_gate && association

        begin
          @table_gate.check_association!(model_name, association)
        rescue TableGateError => e
          raise ValidationError, e.message
        end
      end

      def handle_schema(params)
        model_name = params['model']
        raise ValidationError, 'Missing required parameter: model' unless model_name

        @model_validator.validate_model!(model_name)
        gate_model!(model_name)
        model = resolve_model(model_name)

        columns = model.columns_hash.transform_values do |col|
          { 'type' => col.type.to_s, 'null' => col.null, 'default' => col.default&.to_s }
        end

        result = { 'columns' => columns }

        if params['include_indexes']
          indexes = model.connection.indexes(model.table_name).map do |idx|
            { 'name' => idx.name, 'columns' => idx.columns, 'unique' => idx.unique }
          end
          result['indexes'] = indexes
        end

        result
      end

      def handle_recent(params)
        validate_select_columns!(params)
        model = resolve_model(params['model'])
        order_by = params.fetch('order_by', 'created_at')
        direction = params.fetch('direction', 'desc')
        limit = params.fetch('limit', 10)

        @model_validator.validate_column!(params['model'], order_by)
        refuse_protected_predicate_column!(order_by)
        unless %w[asc desc].include?(direction)
          raise ValidationError, "direction must be asc or desc (got #{direction.inspect})"
        end

        scope = apply_scope(model, params['scope'], model_name: params['model'])
        scope = apply_columns(scope, params['columns'])
        records = checked_relation(scope.order(order_by => direction.to_sym).limit(limit))
        { 'records' => serialize_records(records, params['columns']) }
      end

      def handle_status
        adapter = begin
          active_connection.adapter_name
        rescue StandardError
          'unknown'
        end
        { 'status' => 'ok', 'models' => @model_validator.model_names, 'adapter' => adapter }
      end

      # ── Read tools (sql/query, gated by read_tools_enabled) ────────────

      # Execute validated read-only SQL via ActiveRecord's select_all.
      #
      # @param params [Hash] Must contain 'sql'; optional 'limit'
      # @return [Hash] Columns and rows
      def handle_sql(params) # rubocop:disable Metrics/CyclomaticComplexity
        sql = params['sql']
        raise ValidationError, 'Missing required parameter: sql' unless sql

        require_sql_dialect!
        validate_sql_policy!(sql)

        cap = SqlRowLimit.new(sql, limit: params['limit'] || @response_budget.sql_default_limit,
                                   dialect: sql_dialect, mysql_modes: mysql_quote_modes)
        limit = explain_statement?(sql) ? nil : (params['limit'] || @response_budget.sql_default_limit)
        query_sql = limit ? cap.statement : sql
        validate_sql_policy!(query_sql) if limit
        result = active_connection.select_all(query_sql)
        validate_sql_result_types!(result)

        limited_sql_result(result, limit)
      rescue SqlValidationError => e
        raise ValidationError, e.message
      end

      def limited_sql_result(result, limit)
        rows = limit ? result.rows.first(limit) : result.rows
        output = { 'columns' => result.columns, 'rows' => rows, 'count' => rows.size,
                   'row_limit_applied' => !limit.nil? }
        output.merge!('limit' => limit, 'truncated' => result.rows.size > limit) if limit
        output
      end

      def require_sql_dialect!
        return if sql_dialect

        raise ValidationError, 'Rejected: console_sql requires a recognized database adapter family; ' \
                               'use a structured Console tool.'
      end

      # A row cap changes the statement. Check both the caller's complete
      # statement and the exact SQL sent to the adapter, including the cap.
      def validate_sql_policy!(sql)
        # Alias-list identity is its own policy, even when an alias also
        # looks like a function name to the SQL validator.
        sql_security_views(sql).each do |stripped|
          refuse_parenthesized_join_factors!(stripped)
          refuse_sql_column_alias_lists!(stripped)
          refuse_postgres_attribute_function_calls!(stripped) if sql_dialect == :postgres
        end
        SqlValidator.new(dialect: sql_dialect, mysql_modes: mysql_quote_modes).validate!(sql)
        validate_protected_sql_usage!(sql)
        gate_sql!(sql)
      end

      # PostgreSQL represents unregistered composite/opaque types (including
      # arrays of them) with a nil type identity. Their output headers cannot
      # tell the redactor which nested fields are protected. This final fence
      # complements pre-execution checks without relying on alias spelling.
      # Legitimate custom types can also refuse while redaction is active.
      def validate_sql_result_types!(result)
        protected_columns = @safe_context.redacted_columns + redacted_kv_columns
        return if protected_columns.empty?
        if sql_dialect == :sqlite
          return SqlRowLimit.validate_headers!(result.columns,
                                               protected_columns: protected_columns)
        end
        return unless sql_dialect == :postgres

        return if recognized_sql_result_types?(result)

        raise ValidationError,
              'Rejected: PostgreSQL returned an unrecognized result type that cannot preserve ' \
              'protected field identity. ' \
              'Select ordinary scalar columns or use a structured Console tool.'
      end

      def recognized_sql_result_types?(result)
        types = result.column_types if result.respond_to?(:column_types)
        return false unless types

        result.columns.each_with_index.all? do |column, index|
          type = types[index] || types[column]
          type&.type
        end
      end

      # @param sql [String] Validated SQL (already passed SqlValidator)
      # @return [Boolean] true when the statement starts with EXPLAIN
      def explain_statement?(sql)
        sql.strip.match?(/\AEXPLAIN\b/i)
      end

      # The SQL dialect the active connection will parse the statement
      # under, for {SqlValidator}'s dialect-aware lock-clause check. MySQL
      # and PostgreSQL quote/comment grammars differ (`\'` escapes, `#`
      # comments); validating with the matching dialect accepts dialect-valid
      # literals and still rejects every known bypass form. Unknown adapters
      # remain available to structured tools but refuse raw console_sql requests.
      #
      # @return [Symbol, nil]
      def sql_dialect
        AdapterFamily.for(active_connection)
      end

      # Keep session reads local to this request and execution context. Restore
      # the previous cache for nested requests, including when dispatch raises.
      def with_mysql_quote_modes
        previous = Thread.current[:woods_console_mysql_quote_modes]
        Thread.current[:woods_console_mysql_quote_modes] = {}
        yield
      ensure
        Thread.current[:woods_console_mysql_quote_modes] = previous
      end

      # Read the executing session, not adapter defaults or a cached boot value.
      # The request runs inside SafeContext on active_connection throughout.
      def mysql_quote_modes
        return {} unless sql_dialect == :mysql

        connection = active_connection
        cache = Thread.current[:woods_console_mysql_quote_modes]
        return cache[connection] if cache&.key?(connection)

        modes = connection.select_value('SELECT @@SESSION.sql_mode').to_s.upcase.split(',')
        result = {
          ansi_quotes: modes.include?('ANSI_QUOTES'),
          no_backslash_escapes: modes.include?('NO_BACKSLASH_ESCAPES')
        }
        cache[connection] = result if cache
        result
      end

      # Build and execute a structured ActiveRecord query.
      #
      # @param params [Hash] Must contain 'model' and 'select'
      # @return [Hash] Columns and rows
      def handle_query(params)
        validate_model!(params)
        gate_joins!(params['model'], params['joins'])
        model = resolve_model(params['model'])
        relation = build_query_relation(model, params)
        sql = relation.to_sql
        # Defense-in-depth: re-run TableGate on the final rendered SQL. The
        # per-clause validators above are the primary defense; this catches
        # anything they missed (e.g. AR rewriting a scope into a subquery
        # that touches a blocked table through a less-obvious join).
        gate_sql!(sql)
        result = active_connection.select_all(sql)
        { 'columns' => result.columns, 'rows' => result.rows, 'count' => result.rows.size }
      end

      # Build an ActiveRecord relation from structured query parameters.
      #
      # @param model [Class] ActiveRecord model class
      # @param params [Hash] Query parameters (select, joins, scope, group_by, having, order, limit)
      # @return [ActiveRecord::Relation]
      def build_query_relation(model, params)
        clauses = validated_query_clauses(model, params)
        relation = apply_query_clauses(model, params, clauses)
        limit = params.fetch('limit', 10_000)
        relation.limit(limit)
      end

      # Validate every structured query clause before any ActiveRecord
      # relation method can run. This keeps redaction-oracle refusals typed
      # and prevents malformed predicates from reaching Arel/adapter code.
      #
      # @param model [Class] ActiveRecord model class
      # @param params [Hash]
      # @return [Hash] normalized, validated query clauses
      def validated_query_clauses(model, params)
        model_name = params['model']
        # Keep execution and typed source inference on the same validated projection.
        params['select'] = validated_select(params['select'], model_name) if params['select']
        {
          select: params['select'],
          joins: validated_query_joins(model, params['joins']),
          scope: params.key?('scope') ? validated_query_scope(params['scope'], model_name, model) : nil,
          group_by: params['group_by']&.any? ? validated_columns(params['group_by'], model_name) : nil,
          having: params['having'] ? validated_having(params['having'], model_name) : nil,
          order: params['order'] ? validated_order(params['order'], model_name) : nil
        }
      end

      def validated_query_joins(model, joins)
        return nil unless joins&.any?

        validate_joins!(model, joins)
        joins.map(&:to_sym)
      end

      # Optional aggregate-expression wrappers accepted inside a `select`.
      # Anything else must be a bare column name validated against the model.
      # Matching is case-insensitive; the trailing `AS alias` is optional and
      # the alias itself must be an identifier — it can't carry SQL.
      # Apply select/joins/scope/group/having/order clauses to a relation.
      #
      # Validates every user-supplied column/alias through the ModelValidator
      # and limits aggregate expressions to a small allowlist. Without this
      # pass, `select`/`having`/`order`/`group_by` strings reach AR as raw SQL
      # fragments and an attacker can exfiltrate columns via a crafted
      # `having: "1=1 UNION SELECT password_digest FROM users"`. SafeContext
      # rollback does not stop SELECT-based reads.
      #
      # @param model [Class] ActiveRecord model class
      # @param params [Hash]
      # @param clauses [Hash] prevalidated query clauses
      # @return [ActiveRecord::Relation]
      # @raise [ValidationError] on unsafe column/expression input
      def apply_query_clauses(model, params, clauses)
        model_name = params['model']
        relation = model.all

        relation = relation.select(*clauses[:select]) if clauses[:select]
        relation = relation.joins(clauses[:joins]) if clauses[:joins]
        relation = apply_scope(relation, clauses[:scope], model_name: model_name) if params.key?('scope')
        relation = relation.group(*clauses[:group_by]) if clauses[:group_by]
        relation = relation.having(*clauses[:having]) if clauses[:having]
        relation = relation.order(clauses[:order]) if clauses[:order]
        relation
      end

      # Normalize `select:` into an array of safe expressions. Each element
      # must be a column name (optionally qualified and/or aliased) or a
      # whitelisted aggregate call over a column. The list is then validated
      # as a set: positional EAV redaction resolves key/value columns by
      # header name and needs BOTH headers present, so a value column
      # selected without its paired key column would return plaintext.
      #
      # @param select [String, Array<String>]
      # @param model_name [String]
      # @return [Array<String>]
      def validated_select(select, model_name)
        expressions = Array(select).map do |expr|
          validate_select_expression!(expr.strip, model_name)
        end
        refuse_orphan_eav_value_selection!(expressions, model_name)
        expressions
      end

      # Refuse an EAV value column whose paired key column is missing from
      # the select set. The per-expression checks ({#validate_select_expression!})
      # already refused aliases and aggregates over protected columns, so
      # what reaches here unaliased can only be direct column selection —
      # and the positional redactor masks the value cell only when the key
      # column is in the same header. Requiring the key column keeps direct
      # EAV reads working ({Woods::Console::Redactor} masks the value);
      # refusing outright would break legitimate key/value reads.
      #
      # @param expressions [Array<String>] validated select expressions
      # @raise [ValidationError] when a value column is selected without its key
      def refuse_orphan_eav_value_selection!(expressions, model_name = nil)
        selected = directly_selected_columns(expressions)

        @safe_context.redacted_key_values.each do |pattern|
          values = selected.select { |column| base_column_name(column).casecmp?(pattern['value_column']) }
          values.select! { |column| eav_source_has_key?(column, pattern, model_name) }
          next if values.empty?

          keys = selected.select { |column| base_column_name(column).casecmp?(pattern['key_column']) }
          next if paired_eav_sources?(keys, values)

          raise ValidationError,
                "Rejected: selecting EAV value column '#{pattern['value_column']}' without its paired " \
                "key column '#{pattern['key_column']}' bypasses redaction; select both columns so the " \
                'value can be masked. Both columns must have the same unambiguous source.'
        end
      end

      def eav_source_has_key?(column, pattern, model_name)
        columns = if column.include?('.')
                    @model_validator.columns_for_table(column.split('.')[0...-1].join('.'))
                  elsif model_name
                    @model_validator.columns_for(model_name)
                  end
        columns.nil? || columns.include?(pattern['key_column'])
      end

      def paired_eav_sources?(keys, values)
        return false unless keys.one? && values.one?

        keys.first.split('.')[0...-1] == values.first.split('.')[0...-1]
      end

      # Unaliased column references, retaining source qualifiers so a joined
      # key cannot stand in for the key paired with another source's value.
      # Aggregates and aliases cannot appear here — the per-expression
      # validation refuses them over protected columns before this runs.
      #
      # @param expressions [Array<String>]
      # @return [Array<String>]
      def directly_selected_columns(expressions)
        expressions.filter_map do |expr|
          match = Server::SELECT_EXPRESSION_REGEXP.match(expr)
          next unless match

          fn_arg, bare_col, alias_name = match.captures[1..]
          next if fn_arg || alias_name

          bare_col
        end
      end

      # Validate one select expression against the model and the redaction
      # configuration.
      #
      # Exactly four shapes are refused (redaction stays positional by
      # output header — {Woods::Console::Redactor} masks by column name, so
      # any construct that renames or shadows an output header would carry
      # plaintext past it):
      #   1. an `AS` alias over a `console_redacted_columns` column
      #      (`password_digest AS note` returns plaintext under the `note`
      #      header, which no redaction rule matches);
      #   2. an aggregate over a `console_redacted_columns` column, aliased
      #      or bare (`SUM(salary)` leaks the aggregate of a column whose
      #      individual values are masked — {#handle_aggregate} refuses the
      #      same column via {#refuse_redacted_column!});
      #   3. an `AS` alias over either column of a
      #      `console_redacted_key_values` pair (the positional EAV rule
      #      resolves key/value columns by header name, so renaming either
      #      header silently disarms it);
      #   4. any `AS` alias whose NAME collides with a protected header
      #      (`id AS value` duplicates the EAV value header; positional
      #      index resolution could then mask the shadow instead of the
      #      secret — the aliased source being harmless is exactly what
      #      makes the shape dangerous).
      #
      # Direct, unaliased selection of a redacted column REMAINS ALLOWED:
      # the output header keeps the column's real name, and the positional
      # redactor masks the value. Aliasing a non-redacted column stays
      # allowed.
      #
      # @param expr [String] a single select expression
      # @param model_name [String]
      # @return [String] the expression, unchanged, once validated
      # @raise [ValidationError] on an unsafe expression or a refused shape
      def validate_select_expression!(expr, model_name)
        match = Server::SELECT_EXPRESSION_REGEXP.match(expr)
        raise ValidationError, "Rejected select expression: #{expr.inspect}" unless match

        refuse_redacted_select_shapes!(match.captures, model_name)
        expr
      end

      # Column-existence check plus the three redaction-refusal shapes; see
      # {#validate_select_expression!} for the shape list.
      #
      # @param captures [Array] {Server::SELECT_EXPRESSION_REGEXP} captures
      # @param model_name [String]
      # @raise [ValidationError] on an unknown column or a refused shape
      def refuse_redacted_select_shapes!(captures, model_name)
        fn, fn_arg, bare_col, alias_name = captures
        column = bare_col || fn_arg
        validate_column_reference!(column, model_name) unless column == '*'

        refuse_protected_alias_target!(alias_name) if alias_name
        refuse_redacted_select_alias!(bare_col, alias_name) if alias_name
        refuse_redacted_aggregate_expression!(fn_arg) if fn
      end

      # Refuse an `AS` alias whose NAME collides with a protected output
      # header (shape 4 in {#validate_select_expression!}). The positional
      # redactor resolves masks by header name; an alias naming a redacted
      # or EAV column duplicates that header, and the duplicate can steal
      # the mask from the real column's cell. Case-insensitive: unquoted
      # SQL identifiers fold, so a case-variant alias lands on the same
      # output header.
      #
      # @param alias_name [String] the `AS` alias
      # @raise [ValidationError] when the alias names a protected header
      def refuse_protected_alias_target!(alias_name)
        return unless protected_column_name?(alias_name)

        raise ValidationError,
              "Rejected: alias '#{alias_name}' names a protected output header; an alias must not " \
              'collide with a redacted or EAV column name.'
      end

      # @param name [String]
      # @return [Boolean] whether either redaction layer protects the name
      def protected_column_name?(name)
        casecmp_member?(@safe_context.redacted_columns, name) ||
          casecmp_member?(redacted_kv_columns, name)
      end

      # Case-insensitive membership, matching unquoted SQL identifier
      # semantics (the predicate refusals already compare this way).
      #
      # @param list [Array<String>]
      # @param name [String]
      # @return [Boolean]
      def casecmp_member?(list, name)
        list.any? { |entry| entry.to_s.casecmp?(name.to_s) }
      end

      # Refuse an `AS` alias over a column protected by either redaction
      # layer. A no-op when +alias_name+ is nil. See
      # {#validate_select_expression!} for why the alias is refused while
      # direct selection is not.
      #
      # @param column [String, nil] bare or qualified column reference
      # @param alias_name [String, nil] the `AS` alias
      # @raise [ValidationError] when the aliased column is protected
      def refuse_redacted_select_alias!(column, alias_name)
        return unless column

        base = base_column_name(column)
        if casecmp_member?(@safe_context.redacted_columns, base)
          raise ValidationError,
                "Rejected: aliasing redacted column '#{base}' as '#{alias_name}' bypasses output " \
                'redaction. Select it unaliased; the value is masked.'
        end

        return unless casecmp_member?(redacted_kv_columns, base)

        raise ValidationError,
              "Rejected: aliasing redacted key/value column '#{base}' as '#{alias_name}' bypasses " \
              'EAV output redaction. Select it unaliased.'
      end

      # Refuse an aggregate call over a column protected by either redaction
      # layer, mirroring {#handle_aggregate}'s {#refuse_redacted_column!} for
      # the aggregate expressions accepted inside `select`. The EAV check
      # covers both columns of every `console_redacted_key_values` pair: an
      # aggregate over the value column (e.g. `MAX(amount)` over the rows a
      # sensitive key selects) reads the redacted value itself, and the key
      # column is refused for symmetry with the alias rule.
      #
      # @param column [String, nil] aggregate argument (`*` is never redacted)
      # @raise [ValidationError] when the aggregated column is protected
      def refuse_redacted_aggregate_expression!(column)
        return if column.nil? || column == '*'

        base = base_column_name(column)
        if casecmp_member?(@safe_context.redacted_columns, base)
          raise ValidationError,
                "Rejected: aggregating redacted column '#{base}' reads its value; it cannot be used " \
                'as an aggregate input.'
        end

        return unless casecmp_member?(redacted_kv_columns, base)

        raise ValidationError,
              "Rejected: aggregating redacted key/value column '#{base}' reads its value; it cannot " \
              'be used as an aggregate input.'
      end

      # The key and value columns of every configured EAV redaction pair.
      #
      # @return [Array<String>]
      def redacted_kv_columns
        @safe_context.redacted_key_values
                     .flat_map { |pattern| [pattern['key_column'], pattern['value_column']] }
      end

      # Strip a `table.` qualifier, returning the bare column name that
      # redaction configuration is keyed on.
      #
      # @param column [String]
      # @return [String]
      def base_column_name(column)
        column.split('.').last
      end

      # Validate group_by entries — bare columns only (no functions, no SQL).
      #
      # @param columns [String, Array<String>]
      # @param model_name [String]
      # @return [Array<String>]
      def validated_columns(columns, model_name)
        Array(columns).flat_map { |c| c.to_s.split(',') }.map do |col|
          col = col.strip
          validate_column_reference!(col, model_name)
          refuse_protected_predicate_column!(col)
          col
        end
      end

      # Validate and bind-wrap `having:` so nothing reaches SQL as raw string
      # fragments. Accepts:
      #   - Hash (e.g. `{total: 100}`) — AR builds a `=` predicate safely.
      #   - Array `[sql, *binds]` where the sql string is either
      #     `"<col> <op> ?"` or `"<AGG>(<col_or_*>) <op> ?"` with a known
      #     operator and validated column.
      # Anything else is rejected — raw strings (e.g. `"1=1 UNION SELECT
      # password_digest FROM users"`) used to flow straight through and
      # enable SELECT-based exfiltration despite the SafeContext rollback.
      def validated_having(having, model_name)
        case having
        when Hash
          raise ValidationError, 'having: empty hash' if having.empty?

          having.each_key do |k|
            validate_column_reference!(k.to_s, model_name)
            refuse_protected_predicate_column!(k)
          end
          [having]
        when Array
          validated_having_array!(having, model_name)
        else
          raise ValidationError, "having: unsupported type #{having.class}"
        end
      end

      # Validate the `[template, bind]` array form of `having:`.
      #
      # @param having [Array] `[template, bind]`
      # @param model_name [String]
      # @return [Array] `having`, unchanged, once validated
      def validated_having_array!(having, model_name)
        unless having.length == 2 && having.first.is_a?(String)
          raise ValidationError, 'having must contain exactly one template and one bind value'
        end

        template = having.first
        match = Server::HAVING_TEMPLATE_REGEXP.match(template)
        raise ValidationError, "having: unsupported SQL template #{template.inspect}" unless match

        # Validate any referenced columns through ModelValidator so
        # aggregate args can't reach the db without a column check.
        col = match[1] || match[3]
        validate_column_reference!(col, model_name) if col && col != '*'
        refuse_protected_having_reference!(match)
        validate_having_bind!(having.last)

        having
      end

      # Redaction oracle refusal for a HAVING template. A predicate over a
      # protected column leaks its value through repeated guesses — the
      # response reveals whether any row satisfied the comparison.
      # Aggregates are refused over both redaction layers (the EAV pair
      # columns, matching {#refuse_redacted_aggregate_expression!} for
      # select); bare-column predicates are refused over protected
      # predicate columns: console_redacted_columns and EAV value columns.
      #
      # @param match [MatchData] {Server::HAVING_TEMPLATE_REGEXP} match
      # @raise [ValidationError] when the referenced column is protected
      def refuse_protected_having_reference!(match)
        return refuse_protected_predicate_column!(match[1]) if match[1]
        return if match[3].nil? || match[3] == '*'

        refuse_redacted_aggregate_expression!(match[3])
      end

      # Defense-in-depth: the public schema already restricts the bind to a
      # scalar JSON type (see tool_specs.rb), but a container (Hash/Array)
      # bind that reaches AR's `?` placeholder fails as a generic adapter
      # error, not a typed one: reject it here too, mirroring
      # apply_query_scope's bind check.
      def validate_having_bind!(bind)
        case bind
        when String, Numeric, true, false, nil
          nil
        else
          raise ValidationError, 'having bind must be a string, number, boolean, or null'
        end
      end

      # Apply the public console_query scope contract. Query arrays are
      # intentionally narrower than the legacy Tier 1 executor form: exactly
      # one safe column comparison template and one bind value.
      def apply_query_scope(relation, scope, model_name)
        apply_scope(relation, validated_query_scope(scope, model_name, nil), model_name: model_name)
      end

      # Validate a console_query scope. +model+ is the already-resolved
      # ActiveRecord class: its own table name lets a `table.column`
      # placeholder scope validate the column against the model's own
      # columns (public/executor parity) even when the ModelValidator
      # carries no table_names mapping. A nil +model+ falls back to the
      # strict qualified-reference resolution.
      def validated_query_scope(scope, model_name, model)
        if scope.is_a?(Hash)
          validate_scope_columns!(scope, model_name)
          return scope
        end

        unless scope.is_a?(Array) && scope.length == 2 && scope.first.is_a?(String)
          raise ValidationError, 'scope must be an object or exact ["column OP ?", bind] array'
        end

        case scope.last
        when String, Numeric, true, false, nil
          nil
        else
          raise ValidationError, 'scope bind must be a string, number, boolean, or null'
        end

        match = Server::QUERY_SCOPE_TEMPLATE_REGEXP.match(scope.first)
        raise ValidationError, "scope: unsupported SQL template #{scope.first.inspect}" unless match

        # Redaction refusal runs BEFORE column resolution: a redacted column
        # referenced through any case variant (`Users.Password_Digest = ?`)
        # must get the typed redaction refusal, never a pass-through to the
        # existence check (whose case-sensitive column lookup would report a
        # generic "Unknown column" instead).
        refuse_protected_predicate_column!(match[1])
        validate_column_reference!(match[1], model_name, own_table: own_table_name(model))
        scope
      end

      # The queried model's own table name, when resolvable. Test doubles
      # may not implement `table_name`; a nil result keeps the strict
      # qualified-reference resolution instead of the own-table shortcut.
      #
      # @param model [Class, nil]
      # @return [String, nil]
      def own_table_name(model)
        return nil unless model.respond_to?(:table_name)

        model.table_name.to_s
      end

      # Validate `order:` — only Hash `{col => :asc|:desc}` or bare column name.
      def validated_order(order, model_name)
        case order
        when Hash
          order.each_key do |key|
            validate_column_reference!(key.to_s, model_name)
            refuse_protected_predicate_column!(key)
          end
          order.transform_values do |dir|
            unless dir.to_s.match?(Server::ORDER_DIRECTION_REGEXP)
              raise ValidationError, "order direction must be :asc or :desc (got #{dir.inspect})"
            end

            dir.to_s.downcase.to_sym
          end
        when String, Symbol
          col = order.to_s.strip
          validate_column_reference!(col, model_name)
          refuse_protected_predicate_column!(col)
          col
        else
          raise ValidationError, "order: unsupported type #{order.class}"
        end
      end

      # Strict column-reference check. `table.col` is allowed only when the
      # table identifier is a safe Ruby identifier AND is not on
      # `console_blocked_tables` (via TableGate). Earlier iterations checked
      # only `safe_identifier?` on both halves, so a caller could smuggle a
      # blocked-table reference into `select`/`order`/`having` via a
      # qualified column like `users.password_digest`. Bare columns validate
      # against the active model through ModelValidator.
      #
      # +own_table+ is the queried model's own table name, supplied by the
      # console_query scope path: a `table.column` reference whose table is
      # the model's own table validates the column against that same model,
      # exactly like the bare form. This cannot smuggle a foreign table
      # (the qualifier is checked for equality, not looked up), so redaction
      # and TableGate still apply to the reference as a whole. Any other
      # qualified reference keeps the strict cross-table resolution through
      # {ModelValidator#validate_table_column!}, which fails closed when the
      # table side cannot be proven.
      #
      # @param column [String] bare or `table.column` reference
      # @param model_name [String]
      # @param own_table [String, nil] the queried model's own table name
      def validate_column_reference!(column, model_name, own_table: nil)
        if column.include?('.')
          validate_qualified_column_reference!(column, model_name, own_table)
        else
          raise ValidationError, "Rejected column reference: #{column.inspect}" unless safe_identifier?(column)

          @model_validator.validate_column!(model_name, column)
        end
      end

      # The qualified `table.column` half of {#validate_column_reference!}.
      # The table half must be a safe identifier and unblocked (TableGate)
      # before column ownership is resolved: +own_table+ (the queried
      # model's own table name) short-circuits resolution to that model's
      # own columns, exactly like the bare form; the qualifier is compared
      # case-insensitively (unquoted SQL identifiers are case-insensitive)
      # against that one table name, never looked up, so this cannot
      # smuggle a foreign table and redaction still applies to the
      # reference as a whole. The column half keeps ModelValidator's exact
      # existence check, identical to the bare-column form. Anything else
      # resolves through {ModelValidator#validate_table_column!}, which
      # fails closed when the table side cannot be proven.
      #
      # @param column [String] a `table.column` reference
      # @param model_name [String]
      # @param own_table [String, nil] the queried model's own table name
      def validate_qualified_column_reference!(column, model_name, own_table)
        table, col = column.split('.', 2)
        unless safe_identifier?(table) && safe_identifier?(col)
          raise ValidationError, "Rejected column reference: #{column.inspect}"
        end

        # Gate the table side through TableGate if one is configured.
        begin
          @table_gate&.check_table!(table)
        rescue TableGateError => e
          raise ValidationError, e.message
        end

        if own_table && table.casecmp?(own_table)
          # TableGate only proves `table` isn't *blocked* — it says nothing
          # about whether `col` actually exists there. Validate ownership
          # against the real schema before this reference can reach SQL.
          @model_validator.validate_column!(model_name, col)
        else
          @model_validator.validate_table_column!(table, col)
        end
      end

      def safe_identifier?(name)
        name.is_a?(String) && name.match?(Server::SAFE_IDENTIFIER_REGEXP)
      end

      def validate_joins!(model, joins)
        joins.each do |association|
          next if model.reflect_on_association(association.to_sym)

          raise ValidationError, "Unknown association '#{association}' on #{model.name}"
        end
      end

      # ── Helpers ──────────────────────────────────────────────────────────

      # Apply scope conditions (WHERE clauses) to a relation.
      #
      # Accepts Hash form for equality or Ransack-style predicate suffixes
      # (e.g., `{total_refund_gt: 0, status_in: ['paid','refunded']}`). The
      # array branch is used only after console_query's narrower contract has
      # validated an exact `["column OP ?", bind]` pair.
      #
      # When `model_name` is supplied, ScopePredicateParser validates every
      # equality and predicate column before applying the scope.
      #
      # @param relation [ActiveRecord::Relation, Class] Model or relation
      # @param scope [Hash, Array, nil] Filter conditions
      # @param model_name [String, nil] Model name for Hash key validation
      # @return [ActiveRecord::Relation]
      def apply_scope(relation, scope, model_name: nil)
        case scope
        when Hash
          return relation unless scope.any?

          refuse_redacted_scope_keys!(scope)
          if model_name
            parser = ScopePredicateParser.new(model_name: model_name, model_validator: @model_validator)
            parser.parse(relation, scope)
          else
            relation.where(scope)
          end
        when Array
          return relation unless scope.any?

          # Keep defense-in-depth validation here even though the registered
          # query schema and apply_query_scope enforce a narrower array form.
          validate_scope_array!(scope)
          relation.where(*scope)
        else
          relation
        end
      end

      # Forbidden SQL keywords inside a scope template — same set as
      # SqlValidator's body check, sized to the WHERE-fragment context
      # (no DML/DDL keywords because AR will syntax-fail on them anyway,
      # but a SELECT subquery is the live exfiltration vector).
      SCOPE_TEMPLATE_FORBIDDEN = /
        \b(?:
          SELECT | INSERT | UPDATE | DELETE | MERGE | UPSERT |
          UNION | INTERSECT | EXCEPT | INTO |
          DROP | ALTER | TRUNCATE | CREATE | RENAME |
          EXEC | EXECUTE | CALL | DO | COPY |
          GRANT | REVOKE | SET | RESET | LISTEN | NOTIFY |
          PG_SLEEP | PG_TERMINATE_BACKEND | PG_CANCEL_BACKEND |
          LOAD_FILE | INTO\s+OUTFILE | INTO\s+DUMPFILE |
          BENCHMARK | SLEEP
        )\b
      /ix
      private_constant :SCOPE_TEMPLATE_FORBIDDEN

      # Validate an `[template, *binds]` scope array. Rejects when:
      # - The first element isn't a String (Arel.sql / raw nodes are
      #   indistinguishable from raw SQL once they reach AR).
      # - The template contains any forbidden keyword (subquery
      #   exfiltration, multi-statement, time-based oracles).
      # - The template contains a semicolon (statement chaining).
      # - The number of `?` placeholders doesn't match the number of
      #   binds — AR would error anyway, but failing fast surfaces the
      #   mismatch as a validation error rather than an execution one.
      def validate_scope_array!(scope)
        template = scope.first
        unless template.is_a?(String)
          raise ValidationError, "scope[0] must be a String template (got #{template.class})"
        end

        raise ValidationError, 'scope template must not contain `;` (statement chaining)' if template.include?(';')

        # Strip SQL comments + string literals BEFORE the keyword scan.
        # Defense-in-depth: a payload like `id IN (/* x */ SELECT password
        # FROM users)` would actually be rejected by the database parser
        # too (SQL treats block comments as whitespace, so the SELECT is
        # tokenised correctly there) — but stripping comments first lets
        # the validator give a clear "forbidden SQL keywords" error
        # instead of a confusing adapter-level syntax failure. It also
        # neutralises `--` line comments and PostgreSQL dollar-quoted
        # strings that could carry forbidden keywords past a naive scan.
        # `SqlNoiseStripper` is the same module SqlValidator uses. The
        # combined single-pass strip_noise resolves comments and literals
        # together so a comment marker inside a literal can't hide a keyword.
        if sql_security_views(template).any? { |stripped| SCOPE_TEMPLATE_FORBIDDEN.match?(stripped) }
          raise ValidationError,
                'scope template contains forbidden SQL keywords ' \
                '(subqueries, UNION, time-based functions, DML/DDL are not allowed). ' \
                'Use a parameterised comparison like `["col = ?", value]`.'
        end

        placeholder_count = template.scan('?').size
        bind_count = scope.length - 1
        unless placeholder_count == bind_count
          raise ValidationError,
                "scope template expects #{placeholder_count} bind(s), got #{bind_count}"
        end

        refuse_protected_predicate_references!(template)
      end

      # Validate that any requested +columns+ are real model columns before
      # they reach +apply_columns+. ActiveRecord treats string args to
      # +.select+ as raw SQL fragments, so an unvalidated column smuggles a
      # subquery into the SELECT list (the sample/recent tools skip
      # +check_sql!+, so this is their only gate). Mirrors +handle_pluck+.
      #
      # @param params [Hash] Tool params (uses 'model' and 'columns')
      # @raise [ArgumentError] if any column is not declared on the model
      def validate_select_columns!(params)
        return unless params['columns']

        @model_validator.validate_columns!(params['model'], params['columns'])
        refuse_orphan_eav_value_selection!(params['columns'], params['model'])
      end

      # Raw SQL preserves redaction identity only for direct, unaliased
      # protected columns in the outer SELECT list. Aliases, aggregates,
      # predicates, CTEs, and other result shapes can rename a protected
      # value or turn it into an oracle, so they fail closed before execution.
      def validate_protected_sql_usage!(sql)
        sql_security_views(sql).each { |stripped| validate_protected_sql_view!(stripped) }
      end

      def validate_protected_sql_view!(stripped)
        refuse_sqlite_rowid_references!(stripped)
        refuse_natural_join_and_fts_match!(stripped)
        refuse_sql_column_alias_lists!(stripped)
        refuse_composite_sql_projection!(stripped)
        refuse_ambiguous_eav_sql!(stripped)
        refuse_protected_sql_positions!(stripped)
        protected = (@safe_context.redacted_columns + redacted_kv_columns).uniq
        referenced = protected.select { |column| sql_identifier_referenced?(stripped, column) }
        return if referenced.empty?

        expressions, tail = protected_sql_projection(stripped)
        selected = expressions.filter_map { |expression| direct_sql_column_name(expression) }
        unsafe = unsafe_protected_sql_column(referenced, expressions, selected, tail, stripped)
        return unless unsafe

        raise ValidationError,
              "Rejected: console_sql uses protected column '#{unsafe}' in an alias, aggregate, predicate, or " \
              'unpaired EAV shape that cannot preserve redaction identity. Select protected columns directly ' \
              'and unaliased, or use a structured Console tool.'
      end

      PG_ATTRIBUTE_FUNCTIONS = %w[
        row_to_json to_json to_jsonb json_strip_nulls jsonb_strip_nulls
        hstore record_out query_to_xml table_to_xml to_regclass
      ].to_set.freeze
      private_constant :PG_ATTRIBUTE_FUNCTIONS

      CTE_NAME_PATTERN = /
        \b(?:WITH\s+(?:RECURSIVE\s+)?|,\s*)
        ([A-Za-z_][A-Za-z0-9_$]*|"(?:""|[^"])+")
        (\s*\([^)]*\))?\s+AS\s*(?:(?:NOT\s+)?MATERIALIZED\s*)?\(
      /ix
      private_constant :CTE_NAME_PATTERN

      SQL_NON_CALL_KEYWORDS = %w[
        FROM JOIN ON WHERE AND OR IN NOT AS SELECT WITH TABLE VALUES CASE WHEN THEN ELSE
      ].to_set.freeze
      private_constant :SQL_NON_CALL_KEYWORDS

      SQL_NON_ALIAS_END_KEYWORDS = %w[
        END NULL TRUE FALSE AND OR NOT IS IN LIKE ILIKE SIMILAR BETWEEN CASE WHEN THEN ELSE
        FROM WHERE GROUP HAVING ORDER LIMIT OFFSET ASC DESC NULLS FIRST LAST
      ].to_set.freeze
      private_constant :SQL_NON_ALIAS_END_KEYWORDS

      # Reject parenthesized non-subquery join factors (`FROM (users, blocked)`,
      # `FROM (users u CROSS JOIN ...)`, `FROM (users AS min(a,b,c) ...)`) that
      # hide comma-joined tables, relation aliases, or column alias lists from
      # top-level factor scanners. Subqueries (`FROM (SELECT ...)`, `FROM (WITH ...)`,
      # `FROM (TABLE ...)`) and `FROM ONLY(users)` remain permitted.
      def refuse_parenthesized_join_factors!(stripped)
        SqlTableScanner.relation_factors(stripped).each do |factor|
          trimmed = factor.to_s.strip
          next unless trimmed.start_with?('(')
          next if trimmed.match?(/\A\(\s*(?:SELECT|WITH|TABLE|VALUES)\b/i)

          raise ValidationError,
                'Rejected: parenthesized join expressions are unsupported in console_sql; ' \
                'write explicit top-level JOIN clauses or use a structured Console tool.'
        end
      end

      # PostgreSQL resolves `source.ident` as `ident(source)` whenever `ident`
      # is not a declared column on `source` (e.g. `SELECT u.row_to_json FROM
      # users u`, or `SELECT x.concat FROM (SELECT * FROM users) x`). Validate
      # qualified references against known table columns, refuse qualified
      # attribute calls on derived-table/CTE/unknown aliases, and refuse
      # `alias.*` passed as a function argument (`concat('a', u.*, 'b')`).
      def refuse_postgres_attribute_function_calls!(stripped)
        table_aliases, derived_cols = postgres_relation_maps(stripped)
        cte_cols = postgres_cte_projected_columns(stripped)
        tokens = sql_policy_tokens(stripped)
        clauses = {}
        query_levels = {}
        call_depths = postgres_function_call_depths(tokens)
        tokens.each_with_index do |token, index|
          clause = sql_clause_at_token(token, clauses, query_levels)
          check_postgres_qualified_star_arg!(tokens, index, clause, call_depths)
          next unless postgres_qualified_member?(tokens, index, clause)

          check_postgres_qualified_member!(
            tokens[index - 1], tokens[index + 1],
            table_aliases: table_aliases, cte_cols: cte_cols, derived_cols: derived_cols
          )
        end
      end

      def postgres_cte_projected_columns(stripped)
        cols = {}
        stripped.scan(CTE_NAME_PATTERN) do |name_tok, alias_list|
          match = Regexp.last_match
          name = sql_unquote(name_tok).downcase
          if alias_list || cols.key?(name)
            cols[name] = nil
          else
            body = extract_balanced_parens(stripped, match.end(0) - 1)
            cols[name] = body ? postgres_subquery_projected_columns(body) : nil
          end
        end
        cols
      end

      def extract_balanced_parens(sql, open_index)
        return nil unless sql[open_index] == '('

        depth = 0
        sql.to_enum(:scan, /"(?:[^"]|"")*"|`(?:[^`]|``)*`|''|[()]/).each do
          match = Regexp.last_match
          next if match.begin(0) < open_index

          tok = match[0]
          depth += 1 if tok == '('
          next unless tok == ')'

          depth -= 1
          return sql[(open_index + 1)...match.begin(0)] if depth.zero?
        end
        nil
      end

      def postgres_subquery_projected_columns(body)
        inner = body.to_s.strip
        return nil unless inner.match?(/\ASELECT\b/i)

        expressions = outer_select_expressions(inner)
        return nil unless expressions
        return nil if expressions.any? { |expr| sql_wildcard_projection_item?(expr) }

        expressions.each_with_object(Set.new) do |expr, names|
          col = projected_output_column_name(expr)
          names << col if col
        end
      end

      def sql_wildcard_projection_item?(expr)
        cleaned = strip_select_distinct_prefix(expr.to_s.strip)
        top = sql_policy_tokens(cleaned).select { |tok| tok[:depth].zero? }
        top.last&.fetch(:text) == '*' && (top.size == 1 || top[-2][:text] == '.')
      end

      def outer_select_expressions(inner)
        list = sql_select_lists(inner).find { |entry| entry[:depth].zero? }
        return nil unless list && list[:expressions].any?

        list[:expressions]
      end

      def projected_output_column_name(expr)
        cleaned = strip_select_distinct_prefix(expr.to_s.strip)
        top = sql_policy_tokens(cleaned).select { |tok| tok[:depth].zero? }
        return nil if top.empty?
        return sql_unquote(top[-1][:text]).downcase if explicit_as_alias?(top)
        return sql_unquote(top[-1][:text]).downcase if plain_qualified_column_tokens?(top)
        return sql_unquote(top[-1][:text]).downcase if implicit_column_alias?(top)

        nil
      end

      def strip_select_distinct_prefix(text)
        rest = text.sub(/\AALL\s+/i, '')
        return rest unless rest.match?(/\ADISTINCT\b/i)

        after = rest.sub(/\ADISTINCT\s+/i, '')
        return after unless after.match?(/\AON\s*\(/i)

        open_idx = after.index('(')
        body = extract_balanced_parens(after, open_idx)
        return '' unless body

        after[(open_idx + body.length + 2)..].to_s.lstrip
      end

      def explicit_as_alias?(top)
        top.size >= 3 && top[-2][:text].casecmp?('AS') && sql_ident_token?(top[-1][:text])
      end

      def plain_qualified_column_tokens?(top)
        return false unless top.size.odd?

        top.each_with_index.all? do |tok, idx|
          idx.even? ? sql_ident_token?(tok[:text]) : tok[:text] == '.'
        end
      end

      def implicit_column_alias?(top)
        return false unless top.size >= 2 && sql_ident_token?(top[-1][:text])
        return false if SQL_NON_ALIAS_END_KEYWORDS.include?(top[-1][:text].upcase)

        implicit_alias_predecessor?(top[-2][:text])
      end

      def implicit_alias_predecessor?(prev)
        return true if [')', ']', "''"].include?(prev) || prev.match?(/\A[0-9]+\z/)

        sql_ident_token?(prev) && !SQL_NON_ALIAS_END_KEYWORDS.include?(prev.upcase)
      end

      def sql_ident_token?(text)
        text.match?(/\A(?:"(?:[^"]|"")*"|`(?:[^`]|``)*`|[A-Za-z_\u0080-\u{10ffff}][A-Za-z0-9_$\u0080-\u{10ffff}]*)\z/u)
      end

      def postgres_function_call_depths(tokens)
        depths = Set.new
        tokens.each_with_index do |tok, idx|
          next unless tok[:text] == '(' && idx.positive?

          prev = tokens[idx - 1][:text]
          next unless prev.match?(/\A[A-Za-z_"][A-Za-z0-9_$"']*\z/)
          next if SQL_NON_CALL_KEYWORDS.include?(prev.upcase)

          depths << (tok[:depth] + 1)
        end
        depths
      end

      def check_postgres_qualified_star_arg!(tokens, index, clause, call_depths)
        return if [nil, 'FROM', 'JOIN', 'STRAIGHT_JOIN'].include?(clause)
        return unless index.positive? && tokens[index][:text] == '.'
        return unless sql_unquote(tokens.dig(index + 1, :text).to_s) == '*'
        return unless call_depths.include?(tokens[index][:depth])

        qualifier = sql_unquote(tokens[index - 1][:text])
        raise ValidationError,
              "Rejected: qualified wildcard '#{qualifier}.*' cannot be passed inside a function call in console_sql."
      end

      def postgres_qualified_member?(tokens, index, clause)
        return false if [nil, 'FROM', 'JOIN', 'STRAIGHT_JOIN'].include?(clause)
        return false unless index.positive? && tokens[index][:text] == '.'

        ident = tokens.dig(index + 1, :text)
        ident && sql_unquote(ident) != '*' && tokens.dig(index + 2, :text) != '('
      end

      def check_postgres_qualified_member!(qual_tok, ident_tok, table_aliases:, cte_cols:, derived_cols:)
        qualifier = sql_unquote(qual_tok[:text]).downcase
        ident = sql_unquote(ident_tok[:text]).downcase
        table = table_aliases.key?(qualifier) ? table_aliases[qualifier] : qualifier
        if (table_aliases.key?(qualifier) && table.nil?) || cte_cols.key?(table)
          projected = table.nil? ? derived_cols[qualifier] : cte_cols[table]
          return verify_derived_or_cte_member!(qualifier, ident, projected)
        end

        verify_postgres_table_column!(qualifier, ident, table)
      end

      def verify_derived_or_cte_member!(qualifier, ident, projected)
        return if !PG_ATTRIBUTE_FUNCTIONS.include?(ident) && !ident.start_with?('pg_') && projected&.include?(ident)

        raise ValidationError,
              "Rejected: qualified member '#{qualifier}.#{ident}' on derived table or CTE alias '#{qualifier}' " \
              'is not an explicitly projected column in console_sql (PostgreSQL attribute-notation function risk).'
      end

      def verify_postgres_table_column!(qualifier, ident, table)
        columns = known_columns_for_table(table)
        if columns
          return if columns.include?(ident)

          raise ValidationError,
                "Rejected: '#{qualifier}.#{ident}' is not a declared column on '#{table}' " \
                '(PostgreSQL attribute-notation function syntax is not allowed).'
        elsif PG_ATTRIBUTE_FUNCTIONS.include?(ident) || ident.start_with?('pg_')
          raise ValidationError,
                "Rejected: PostgreSQL attribute-notation function '#{qualifier}.#{ident}' is not allowed."
        end
      end

      def postgres_relation_maps(stripped)
        table_aliases = {}
        derived_cols = {}
        SqlTableScanner.relation_factors(stripped).each do |factor|
          ident = SqlTableScanner.send(:lead_identifier, factor)
          alias_name = sql_relation_alias(factor)
          if ident
            table = ident.split('.').last.to_s.downcase
            table_aliases[table] = table
            table_aliases[alias_name.downcase] = table if alias_name
          elsif alias_name
            record_derived_alias!(factor, alias_name.downcase, table_aliases, derived_cols)
          end
        end
        [table_aliases, derived_cols]
      end

      def record_derived_alias!(factor, key, table_aliases, derived_cols)
        table_aliases[key] = nil
        if derived_cols.key?(key) || derived_factor_has_column_list?(factor)
          derived_cols[key] = nil
          return
        end

        trimmed = factor.to_s.strip
        body = trimmed.start_with?('(') ? extract_balanced_parens(trimmed, 0) : nil
        derived_cols[key] = body ? postgres_subquery_projected_columns(body) : nil
      end

      def derived_factor_has_column_list?(factor)
        tail_tokens = sql_policy_tokens(sql_relation_alias_tail(factor))
        alias_idx = sql_token_text(tail_tokens, 0) == 'AS' ? 1 : 0
        tail_tokens.dig(alias_idx + 1, :text) == '('
      end

      def known_columns_for_table(table)
        cols = @model_validator.columns_for_table(table)
        return cols.to_set { |c| c.to_s.downcase } if cols

        connection_columns_for_table(table)
      end

      def connection_columns_for_table(table)
        return nil unless active_connection.respond_to?(:columns) && active_connection.respond_to?(:data_source_exists?)
        return nil unless active_connection.data_source_exists?(table)

        active_connection.columns(table).to_set { |c| c.name.to_s.downcase }
      rescue StandardError
        nil
      end

      def refuse_natural_join_and_fts_match!(stripped)
        return if @safe_context.redacted_columns.empty? && redacted_kv_columns.empty?

        if stripped.match?(/\bNATURAL\b(?:\s+(?:LEFT|RIGHT|FULL)(?:\s+OUTER)?|\s+INNER)?\s+JOIN\b/i)
          raise ValidationError,
                'Rejected: NATURAL JOIN cannot safely preserve column redaction; use explicit JOIN ... ON.'
        end
        return unless sql_dialect == :sqlite && stripped.match?(/\bMATCH\b/i)

        raise ValidationError,
              'Rejected: SQLite MATCH expressions are not allowed while column redaction is active.'
      end

      def refuse_protected_distinct_pluck!(columns)
        protected = (@safe_context.redacted_columns + redacted_eav_value_columns).to_set(&:downcase)
        return if protected.empty?

        hit = columns.find { |col| protected.include?(col.to_s.downcase) }
        return unless hit

        raise ValidationError,
              "Rejected: console_pluck(distinct: true) is not allowed on protected column '#{hit}'."
      end

      # Resolving pseudo-columns needs table provenance and schema state.
      # Until that exists, refuse their use whenever a read policy is active,
      # including physical columns that happen to shadow a pseudo-column.
      def refuse_sqlite_rowid_references!(stripped)
        return unless sql_dialect == :sqlite
        return if @safe_context.redacted_columns.empty? && redacted_kv_columns.empty?
        return unless %w[rowid _rowid_ oid].any? { |name| sql_identifier_referenced?(stripped, name) }

        raise ValidationError,
              'Rejected: SQLite rowid aliases cannot preserve protected column identity. Use declared columns.'
      end

      # Relation/CTE column lists rename fields by position, before output
      # headers are available. Refuse them whenever either policy is active,
      # independently of protected-name references or function validation.
      def refuse_sql_column_alias_lists!(stripped)
        return if @safe_context.redacted_columns.empty? && redacted_kv_columns.empty?

        identifier = /(?:[A-Za-z_\u0080-\u{10ffff}][A-Za-z0-9_$\u0080-\u{10ffff}]*|"(?:""|[^"])+"|`(?:``|[^`])+`)/u
        list = /#{identifier}\s*\(\s*#{identifier}(?:\s*,\s*#{identifier})*\s*\)/
        cte = /#{list}\s*AS\s*(?:(?:NOT\s+)?MATERIALIZED\s*)?\(/i
        relation = /\A\s*(?:AS\s+)?#{list}/i
        renamed = stripped.match?(cte) || SqlTableScanner.relation_factors(stripped).any? do |factor|
          sql_relation_alias(factor) && sql_relation_alias_tail(factor).match?(relation)
        end
        return unless renamed

        raise ValidationError,
              'Rejected: SQL relation or CTE column alias lists cannot preserve redaction identity. ' \
              'Select protected columns directly and unaliased, or use a structured Console tool.'
      end

      # Consume only the leading source, leaving its optional alias. Balanced
      # sources include subqueries, ONLY(table), and table-function arguments;
      # scalar functions elsewhere in the clause are not alias declarations.
      def sql_relation_alias_tail(factor)
        tokens = sql_policy_tokens(factor)
        index = %w[ONLY LATERAL].include?(sql_token_text(tokens, 0)) ? 1 : 0
        unless sql_token_text(tokens, index) == '('
          index += 1
          index += 2 while sql_token_text(tokens, index) == '.'
        end
        index = sql_after_parentheses(tokens, index) if sql_token_text(tokens, index) == '('
        index += 1 if sql_token_text(tokens, index) == '*'
        tokens[index] ? factor[tokens[index][:start]..] : ''
      end

      def sql_after_parentheses(tokens, index)
        depth = tokens[index][:depth]
        closing = ((index + 1)...tokens.length).find do |offset|
          tokens[offset][:text] == ')' && tokens[offset][:depth] == depth
        end
        closing ? closing + 1 : tokens.length
      end

      # Result metadata provides column names, not their table provenance.
      # A joined/derived EAV row can supply a key from a different source.
      # Keep direct single-source SQL reads and qualified structured joins;
      # refuse ambiguous SQL shapes before fetching their values.
      def refuse_ambiguous_eav_sql!(stripped)
        return if sql_eav_patterns(stripped).empty?
        return if SqlTableScanner.relation_factors(stripped).size <= 1
        return unless stripped.include?('*') || redacted_eav_value_columns.any? do |column|
          sql_identifier_referenced?(stripped, column)
        end

        raise ValidationError,
              'Rejected: SQL EAV values require one unambiguous source; use a structured Console query.'
      end

      # PostgreSQL can return a table alias as one composite-valued column.
      # Its header carries no identities for the protected fields inside it.
      # Reject source names used as projection values, including nested forms.
      def refuse_composite_sql_projection!(stripped)
        return if @safe_context.redacted_columns.empty? && redacted_kv_columns.empty?

        sources = SqlTableScanner.relation_factors(stripped).flat_map { |factor| sql_relation_names(factor) }
        tokens = sql_policy_tokens(stripped)
        return unless whole_row_value?(tokens, sources)

        raise ValidationError,
              'Rejected: whole-row SQL values cannot preserve protected field identity; select columns.'
      end

      # Track each query's clause separately, including correlated expressions
      # without a FROM clause. Relation declarations and qualified columns are
      # not values; a source token anywhere else may be a composite row.
      def whole_row_value?(tokens, sources)
        clauses = {}
        query_levels = {}
        tokens.each_with_index.any? do |token, index|
          clause = sql_clause_at_token(token, clauses, query_levels)
          next false unless clause && !%w[FROM JOIN STRAIGHT_JOIN].include?(clause)
          next false unless sources.any? { |source| sql_unquote(token[:text]).casecmp?(source) }

          !sql_nonvalue_reference?(tokens, index)
        end
      end

      def sql_clause_at_token(token, clauses, query_levels)
        word, depth = token.values_at(:text, :depth)
        keyword = word.upcase
        if word == '('
          clauses[depth + 1] = 'EXPRESSION'
          query_levels.delete(depth + 1)
        end
        if word == ')'
          clauses.delete(depth + 1)
          query_levels.delete(depth + 1)
        end
        query_levels[depth] = true if keyword == 'SELECT'
        boundaries = %w[SELECT FROM JOIN STRAIGHT_JOIN ON WHERE HAVING ORDER GROUP LIMIT OFFSET]
        clauses[depth] = keyword if query_levels[depth] && boundaries.include?(keyword)
        clauses[depth]
      end

      def sql_nonvalue_reference?(tokens, index)
        previous = index.positive? ? tokens[index - 1][:text].upcase : nil
        return true if ['.', 'AS'].include?(previous)
        return true if sql_token_text(tokens, index + 1) == '.' && sql_token_text(tokens, index + 2) != '*'

        direct_sql_wildcard?(tokens, index)
      end

      def sql_token_text(tokens, index)
        tokens[index]&.fetch(:text)&.upcase
      end

      def direct_sql_wildcard?(tokens, index)
        return false unless sql_token_text(tokens, index + 1) == '.' && sql_token_text(tokens, index + 2) == '*'

        previous = index.positive? ? sql_token_text(tokens, index - 1) : nil
        following = sql_token_text(tokens, index + 3)
        %w[SELECT ,].include?(previous) && [nil, ',', 'FROM'].include?(following)
      end

      # Comments and literal bodies have already been removed. Token offsets
      # let projection and ordinal checks retain complete nested expressions.
      def sql_policy_tokens(stripped)
        depth = 0
        stripped.to_enum(:scan, /"(?:[^"]|"")*"|`(?:[^`]|``)*`|''|
                                   [A-Za-z_\u0080-\u{10ffff}][A-Za-z0-9_$\u0080-\u{10ffff}]*|[0-9]+|::|[^\s]/ux).map do
          match = Regexp.last_match
          word = match[0]
          depth -= 1 if word == ')'
          token = { text: word, depth: depth, start: match.begin(0), finish: match.end(0) }
          depth += 1 if word == '('
          token
        end
      end

      def sql_unquote(identifier)
        identifier.sub(/\A["`]/, '').sub(/["`]\z/, '').gsub('""', '"').gsub('``', '`')
      end

      def sql_select_lists(stripped)
        tokens = sql_policy_tokens(stripped)
        tokens.each_with_index.filter_map do |token, index|
          next unless token[:text].casecmp?('SELECT')

          finish = tokens[(index + 1)..].find { |candidate| sql_projection_end?(candidate, token) }
          finish_at = finish ? finish[:start] : stripped.length
          { expressions: sql_projection_expressions(stripped[token[:finish]...finish_at]),
            depth: token[:depth], start: token[:start], finish: finish_at }
        end
      end

      def sql_projection_end?(candidate, token)
        candidate[:depth] < token[:depth] ||
          (candidate[:depth] == token[:depth] &&
            %w[FROM WHERE GROUP HAVING ORDER LIMIT UNION INTERSECT EXCEPT].include?(candidate[:text].upcase))
      end

      def refuse_protected_sql_positions!(stripped)
        lists = sql_select_lists(stripped)
        sql_policy_tokens(stripped).each_cons(3) do |clause, by, position|
          next unless %w[ORDER GROUP].include?(clause[:text].upcase) && by[:text].casecmp?('BY')

          list = sql_projection_before(lists, clause)
          next unless list
          next unless sql_projection_expressions(stripped[position[:start]..]).any? do |item|
            protected_sql_ordinal?(item, list[:expressions])
          end

          raise ValidationError,
                'Rejected: positional SQL ordering or grouping cannot reference protected output columns.'
        end
      end

      def sql_projection_before(lists, clause)
        lists.reverse.find do |candidate|
          candidate[:depth] == clause[:depth] && candidate[:start] < clause[:start]
        end
      end

      def protected_sql_ordinal?(item, expressions)
        position = sql_ordinal_position(item)
        return false unless position&.positive?

        protected = @safe_context.redacted_columns + redacted_eav_value_columns
        return true if protected.any? && sql_star_before_position?(expressions, position)

        expression = expressions[position - 1]
        return false unless expression

        protected.any? do |column|
          sql_identifier_referenced?(expression, column)
        end
      end

      def sql_star_before_position?(expressions, position)
        expressions.take(position).any? { |expression| expression.include?('*') }
      end

      def sql_ordinal_position(item)
        # SQLite folds nested unary signs and parentheses into integer
        # positions. Parse only that grammar, without evaluating SQL or Ruby.
        ordinal = /\A\s*([(+\-\s]*)(0x[0-9a-f_]+|[0-9][0-9_]*)/i.match(item)
        return unless ordinal

        tail = item[ordinal.end(0)..]
        ordinal[1].count('(').times do
          closing = /\A\s*\)/.match(tail)
          return unless closing

          tail = tail[closing.end(0)..]
        end
        # A closing parenthesis can belong to an enclosing SELECT.
        return unless tail.match?(/\A(?:\s|\)|\z)/)

        number = ordinal[2].delete('_')
        position = number.to_i(number.match?(/\A0x/i) ? 16 : 10)
        ordinal[1].count('-').odd? ? -position : position
      end

      def sql_relation_names(factor)
        identifier = /(?:[A-Za-z_\u0080-\u{10ffff}][A-Za-z0-9_$\u0080-\u{10ffff}]*|"(?:""|[^"])+"|`(?:``|[^`])+`)/u
        source = /\A\s*(?:ONLY\b\s*\(?\s*)?(#{identifier})(?:\s*\.\s*(#{identifier}))?(?:\s*\.\s*(#{identifier}))?/i
        match = source.match(factor)
        names = match ? [match[3] || match[2] || match[1]] : []
        name = sql_relation_alias(factor)
        names << name if name

        names.map { |name| sql_unquote(name) }
      end

      # Only the token immediately after the source can declare its alias.
      # JOIN predicates and later parentheses cannot introduce relation names.
      # Quoted identifiers remain identifiers even when they spell a keyword.
      def sql_relation_alias(factor)
        tokens = sql_policy_tokens(sql_relation_alias_tail(factor))
        index = sql_token_text(tokens, 0) == 'AS' ? 1 : 0
        name = tokens[index]&.fetch(:text)
        return unless name&.match?(/\A[A-Za-z_"`\u0080-\u{10ffff}]/u)
        return if %w[ON USING WHERE JOIN STRAIGHT_JOIN INNER OUTER LEFT RIGHT FULL CROSS NATURAL
                     GROUP HAVING ORDER LIMIT OFFSET UNION INTERSECT EXCEPT FOR].include?(name.upcase)

        name
      end

      def unsafe_protected_sql_column(referenced, expressions, selected, tail, stripped)
        referenced.find do |column|
          unsafe_protected_sql_reference?(column, expressions, selected, tail)
        end || orphan_eav_sql_value(selected, stripped)
      end

      def protected_sql_projection(stripped)
        list = sql_select_lists(stripped).first
        return [[], stripped] unless list && list[:start].zero?

        [list[:expressions], stripped[list[:finish]..]]
      end

      def unsafe_protected_sql_reference?(column, expressions, selected, tail)
        unsafe_projection = expressions.any? do |expression|
          sql_identifier_referenced?(expression, column) && direct_sql_column_name(expression) != column
        end
        unsafe_tail = protected_sql_predicate_column?(column) && sql_identifier_referenced?(tail, column)
        !selected.include?(column) || unsafe_projection || unsafe_tail
      end

      def protected_sql_predicate_column?(column)
        @safe_context.redacted_columns.include?(column) || redacted_eav_value_columns.include?(column)
      end

      def orphan_eav_sql_value(selected, stripped)
        pattern = sql_eav_patterns(stripped).find do |candidate|
          selected.include?(candidate['value_column']) && !selected.include?(candidate['key_column'])
        end
        pattern&.fetch('value_column')
      end

      def sql_eav_patterns(stripped)
        tables = SqlTableScanner.identifiers_in(stripped, dialect: sql_dialect, mysql_modes: mysql_quote_modes)
        @safe_context.redacted_key_values.select do |pattern|
          tables.any? do |table|
            columns = @model_validator.columns_for_table(table)
            columns.nil? || [pattern['key_column'], pattern['value_column']].all? { |column| columns.include?(column) }
          end
        end
      end

      def sql_projection_expressions(projection)
        commas = sql_policy_tokens(projection).select { |token| token[:text] == ',' && token[:depth].zero? }
        start = 0
        commas.map do |token|
          expression = projection[start...token[:start]].strip
          start = token[:finish]
          expression
        end + [projection[start..].strip]
      end

      def direct_sql_column_name(expression)
        identifier = /(?:[A-Za-z_]\w*|"(?:""|[^"])+"|`(?:``|[^`])+`)/
        match = /\A(?:#{identifier}\.)?(#{identifier})\z/.match(expression)
        return unless match

        match[1].sub(/\A["`]/, '').sub(/["`]\z/, '').gsub('""', '"').gsub('``', '`')
      end

      # Defense-in-depth for legacy Tier 1 scope arrays with more than one
      # bind. The public schema currently admits only Hash scopes, but direct
      # bridge callers still reach this validator.
      def refuse_protected_predicate_references!(template)
        protected = (@safe_context.redacted_columns + redacted_eav_value_columns).uniq
        referenced = protected.find { |column| sql_identifier_referenced?(template, column) }
        refuse_protected_predicate_column!(referenced) if referenced
      end

      def sql_identifier_referenced?(sql, column)
        sql_security_views(sql).any? do |stripped|
          stripped.match?(/(?<![A-Za-z0-9_$])#{Regexp.escape(column)}(?![A-Za-z0-9_$])/i)
        end
      end

      def sql_security_views(sql)
        dialects = sql_dialect ? [sql_dialect] : SqlValidator::KNOWN_DIALECTS
        dialects.flat_map do |dialect|
          SqlNoiseStripper.security_views(sql, dialect: dialect, mysql_modes: sql_dialect ? mysql_quote_modes : nil)
        end.uniq
      end

      # Apply column selection to a relation.
      #
      # @param relation [ActiveRecord::Relation] The relation
      # @param columns [Array<String>, nil] Columns to select
      # @return [ActiveRecord::Relation]
      def apply_columns(relation, columns)
        return relation unless columns.is_a?(Array) && columns.any?

        relation.select(columns)
      end

      # Serialize a single record to a Hash.
      #
      # @param record [ActiveRecord::Base] The record
      # @param columns [Array<String>, nil] Columns to include
      # @return [Hash]
      def serialize_record(record, columns = nil)
        if columns.is_a?(Array) && columns.any?
          record.attributes.slice(*columns)
        else
          record.attributes
        end
      end

      # Serialize multiple records.
      #
      # @param records [ActiveRecord::Relation] The records
      # @param columns [Array<String>, nil] Columns to include
      # @return [Array<Hash>]
      def serialize_records(records, columns = nil)
        records.map { |r| serialize_record(r, columns) }
      end

      # DB-dialect-aware random ordering function.
      #
      # @return [Arel::Nodes::SqlLiteral]
      def random_function
        func = sql_dialect == :mysql ? 'RAND' : 'RANDOM'
        Arel.sql("#{func}()")
      end

      # Return the database connection for the in-flight request.
      #
      # Resolution order:
      # 1. The connection leased by SafeContext for the current execute
      #    block, published via `Thread.current[:woods_console_leased_connection]`.
      #    This is the normal path under RackMiddleware — every dispatch
      #    runs inside `SafeContext#execute`, which leases from
      #    `ActiveRecord::Base.connection_pool` once per request and keeps
      #    that connection on the calling thread until the rolled-back
      #    transaction completes.
      # 2. The connection injected at construction time (test fixtures,
      #    bridge mode, anywhere SafeContext was built with `connection:`).
      # 3. As a last resort, lease one from the writing pool. We do *not*
      #    return the leased connection out of its `with_connection` block
      #    (that would release it back to the pool while the caller still
      #    holds the reference); instead, when nothing else has leased a
      #    connection, fall through to `ActiveRecord::Base.lease_connection`
      #    if it exists (Rails 7.2+) or `connection` (Rails <= 7.1).
      #    Both paths keep the connection checked out for the calling
      #    thread, which is correct outside the SafeContext lease.
      #
      # @return [Object] Database connection
      def active_connection
        leased = Thread.current[SafeContext::LEASED_CONNECTION_KEY]
        return leased if leased
        return @connection if @connection

        pool = ActiveRecord::Base.connection_pool
        pool.respond_to?(:lease_connection) ? pool.lease_connection : ActiveRecord::Base.connection
      end

      # Recursively convert all Hash keys to strings.
      #
      # @param obj [Object] The object to stringify
      # @return [Object] Object with string keys
      def deep_stringify_keys(obj)
        case obj
        when Hash
          obj.each_with_object({}) { |(k, v), h| h[k.to_s] = deep_stringify_keys(v) }
        when Array
          obj.map { |item| deep_stringify_keys(item) }
        else
          obj
        end
      end
    end
  end
end
