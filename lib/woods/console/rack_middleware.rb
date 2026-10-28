# frozen_string_literal: true

require 'json'
require 'woods/mcp/http_transport_options'
require 'woods/observability/structured_logger'
require 'woods/mcp/bearer_auth'
require 'woods/mcp/origin_guard'
require 'rack/request'

module Woods
  module Console
    # Rack middleware that serves the embedded console MCP server over HTTP.
    #
    # Lazy-builds the MCP server on first request so Rails has fully booted
    # and all models are loaded. Uses ActiveRecord connection pool for thread
    # safety under Puma.
    #
    # == Basic setup (Tier 1 tools only)
    #
    # Add to config/application.rb or an initializer:
    #
    #   config.middleware.use Woods::Console::RackMiddleware, path: '/mcp/console'
    #
    # This mounts 31 console tools at /mcp/console. By default, console_sql and
    # console_query are blocked in embedded mode and return an "unsupported" error
    # pointing users to enable the flag.
    #
    # == Enabling the feature
    #
    # The Console MCP is disabled by default. Enable it in your Woods initializer:
    #
    #   Woods.configure do |config|
    #     config.console_mcp_enabled = true
    #     config.console_blocked_tables = %w[authorizations credentials]
    #     config.console_redacted_columns = %w[api_token password_digest]
    #   end
    #
    # With the flag off, requests to the mounted path return 410 Gone so
    # operators can see the endpoint exists but is gated. See
    # docs/CONSOLE_MCP_SETUP.md for the full security posture (blocked tables,
    # credential scanner, column/EAV redaction, SafeContext rollback).
    #
    # == Enabling read tools (console_sql + console_query)
    #
    # Set embedded_read_tools: true to unlock the sql and query tools:
    #
    #   # config/initializers/woods_console.rb
    #   Rails.application.config.middleware.use \
    #     Woods::Console::RackMiddleware,
    #     path: '/mcp/console',
    #     embedded_read_tools: true
    #
    # Security posture with embedded_read_tools: true:
    #
    # 1. SqlValidator denylist — console_sql rejects INSERT/UPDATE/DELETE/DROP/TRUNCATE/
    #    ALTER/CREATE/REPLACE and similar DML/DDL at the string level before any database
    #    interaction. Only SELECT and WITH...SELECT are allowed.
    #
    # 2. SafeContext rollback — every request (including console_query) runs inside
    #    a database transaction that is always rolled back on completion. Even if a
    #    query somehow mutated state (e.g. a function with side effects), the rollback
    #    ensures nothing persists.
    #
    # 3. Per-request connection pooling — each HTTP request draws a connection from
    #    ActiveRecord::Base's pool and returns it after the response. No shared
    #    mutable state leaks between requests.
    #
    # These three layers make embedded_read_tools: true safe for read-only workloads.
    # If your threat model requires stricter isolation, use the bridge mode instead
    # (docs/CONSOLE_MCP_SETUP.md) which runs the executor in a separate process.
    #
    class RackMiddleware # rubocop:disable Metrics/ClassLength -- mount-local authentication precedes legacy construction
      # @param app [#call] The next Rack app in the middleware stack
      # @param path [String] URL path to mount the MCP endpoint (default: '/mcp/console')
      # @param embedded_read_tools [Boolean] Enable sql/query tools in embedded mode (default: false)
      # @param unsafe_eval_confirmation [Confirmation, nil] Approval callback for the
      #   `console_eval` opt-in. Required when `WOODS_CONSOLE_UNSAFE_EVAL=true` (or
      #   `config.console_unsafe_eval_enabled = true`); the server refuses to boot
      #   without it. Takes precedence over `config.console_unsafe_eval_confirmation`.
      # @param unsafe_eval_audit_log_path [String, Pathname, nil] JSONL audit log
      #   path for every `console_eval` run. Required on the opt-in path. Takes
      #   precedence over `config.console_unsafe_eval_audit_log_path`.
      def initialize(app, options = {}, **keywords)
        raise TypeError, 'middleware options must be a Hash' unless options.is_a?(Hash)

        initialize_options(app, **options, **keywords)
      end

      def initialize_options(app, path: '/mcp/console', embedded_read_tools: false, origin_policy: nil, # rubocop:disable Metrics/ParameterLists -- preserves legacy eval options alongside the shared HTTP policy
                             unsafe_eval_confirmation: nil, unsafe_eval_audit_log_path: nil)
        @app = app
        @path = path
        @embedded_read_tools = embedded_read_tools
        @unsafe_eval_confirmation = unsafe_eval_confirmation
        @unsafe_eval_audit_log_path = unsafe_eval_audit_log_path
        @mutex = Mutex.new
        @transport = nil
        @origin_policy = origin_policy || Woods::MCP::OriginPolicy.new(
          allowed_origins: Woods.configuration&.console_mcp_allowed_origins
        )
        authenticated = Woods::MCP::BearerAuth.new(
          method(:handle_request), token: -> { Woods.configuration.console_mcp_token }
        )
        @guarded_request = Woods::MCP::OriginGuard.new(authenticated, policy: @origin_policy)
      end
      private :initialize_options

      DISABLED_BODY = JSON.generate(
        error: 'woods_console_disabled',
        message: 'Woods Console MCP is disabled. Set ' \
                 'Woods.configuration.console_mcp_enabled = true to enable. ' \
                 'See docs/CONSOLE_MCP_SETUP.md for the full security posture.'
      ).freeze

      # Rack interface — intercepts requests at the configured path.
      #
      # Returns 410 Gone when Woods.configuration.console_mcp_enabled is false
      # (the default). This keeps the middleware inert on hosts that have
      # mounted it but not yet opted into the feature. All other requests at
      # non-matching paths pass through to the wrapped app unchanged.
      #
      # @param env [Hash] Rack environment
      # @return [Array] Rack response triple
      def call(env)
        return @app.call(env) unless env['PATH_INFO'].start_with?(@path)
        return [410, { 'content-type' => 'application/json' }, [DISABLED_BODY]] unless enabled?

        @guarded_request.call(env)
      end

      private

      def handle_request(env)
        ensure_transport.handle_request(Rack::Request.new(env))
      end

      def enabled?
        Woods.configuration.console_mcp_enabled
      end

      # Thread-safe lazy initialization of the MCP server and transport.
      #
      # @return [::MCP::Server::Transports::StreamableHTTPTransport]
      def ensure_transport
        return @transport if @transport

        @mutex.synchronize do
          return @transport if @transport

          check_blocked_tables_config!

          require 'woods/console/server'
          Rails.application.eager_load!

          server = build_embedded_server
          @transport = ::MCP::Server::Transports::StreamableHTTPTransport.new(
            server, **@origin_policy.transport_options
          )
          server.transport = @transport
          @transport
        end
      end

      # Emit a prominent warning (or raise in production) when the Console MCP
      # is enabled but no tables are blocked. An empty block list means Layer 1
      # of the defense stack is fully inactive — every table in the database is
      # reachable via console_sql, console_query, and the model tools.
      #
      # Remediation:
      #   Woods.configure { |c| c.console_blocked_tables =
      #     Woods::DEFAULT_CONSOLE_BLOCKED_TABLES + %w[your_sensitive_table] }
      #
      # @raise [Woods::ConfigurationError] in production environments
      def check_blocked_tables_config!
        return unless Woods.configuration.console_blocked_tables.empty?

        message =
          '[Woods Console] console_blocked_tables is empty — Layer 1 (table gate) is INACTIVE. ' \
          'All tables are reachable via the Console MCP. ' \
          'Set console_blocked_tables in your Woods initializer to restrict access. ' \
          'Example: Woods.configure { |c| c.console_blocked_tables = ' \
          'Woods::DEFAULT_CONSOLE_BLOCKED_TABLES + %w[your_table] }'

        raise Woods::ConfigurationError, message if defined?(Rails) && Rails.env.production?

        warn message
      end

      # Build the embedded MCP server. SafeContext is given the writing
      # connection pool (not a connection) so each request leases a fresh
      # connection via `pool.with_connection { ... }` and returns it to the
      # pool when the rolled-back transaction completes. Capturing a
      # connection at build time would leak it out of its lease and pin it
      # for the lifetime of the process.
      #
      # Multi-DB / sharded hosts are still served from the writing pool
      # only — extending SafeContext to route per role/shard is tracked as
      # `WOODS-CONSOLE-PERREQ-CONN`.
      def build_embedded_server
        config = Woods.configuration
        introspection = build_model_introspection
        Server.build_embedded(
          model_validator: ModelValidator.new(registry: introspection[:registry], table_names: introspection[:tables]),
          safe_context: SafeContext.new(pool: ActiveRecord::Base.connection_pool),
          redacted_columns: Array(config&.console_redacted_columns),
          redacted_key_values: Array(config&.console_redacted_key_values),
          read_tools_enabled: @embedded_read_tools,
          model_tables: introspection[:tables],
          model_reflections: introspection[:reflections],
          unsafe_eval_confirmation: @unsafe_eval_confirmation,
          unsafe_eval_audit_log_path: @unsafe_eval_audit_log_path
        )
      end

      # Walk ActiveRecord::Base.descendants once and collect the registry,
      # table map, and reflection map in a single pass. Models that raise
      # during introspection are logged with scanned diagnostics and skipped;
      # other models remain available.
      #
      # Map every model to its association-name → target-table registry so
      # TableGate can resolve `joins:` / `association:` arguments before the
      # executor loads data. Polymorphic associations and anything that
      # raises during reflection are skipped gracefully.
      #
      # @return [Hash] frozen hash with keys :registry, :tables, :reflections
      def build_model_introspection
        registry = {}
        tables = {}
        reflections = {}

        ActiveRecord::Base.descendants.each do |model|
          next if model.abstract_class?
          next unless model.table_exists?

          registry[model.name] = model.column_names
          tables[model.name] = model.table_name
          reflections[model.name] = reflections_for(model)
        rescue StandardError => e
          log_introspection_error(model, e)
          next
        end

        { registry: registry, tables: tables, reflections: reflections }.freeze
      end

      def log_introspection_error(model, error)
        @diagnostics ||= DiagnosticSanitizer.new(scanner: Server.build_diagnostic_scanner)
        structured_logger.warn(
          'console.model_introspection.skipped',
          model: @diagnostics.text(model.name),
          error_class: @diagnostics.text(error.class.name),
          error_message: @diagnostics.text(error.message)
        )
      rescue StandardError
        # Diagnostics must not abort introspection or fall back to raw text.
        nil
      end

      def reflections_for(model)
        model.reflect_on_all_associations.each_with_object({}) do |reflection, assoc_map|
          next if reflection.polymorphic?

          klass = reflection.klass
          assoc_map[reflection.name.to_s] = klass.table_name if klass.respond_to?(:table_name)
        rescue StandardError
          next
        end
      end

      def structured_logger
        @structured_logger ||= Woods::Observability::StructuredLogger.new
      end
    end
  end
end
