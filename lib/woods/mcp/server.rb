# frozen_string_literal: true

require 'digest'
require 'json'
require 'logger'
require 'mcp'
require_relative '../index_file'
require 'open3'
require 'time'
require 'set'
require 'uri'
require_relative '../atomic_file'
require_relative '../diagnostic_redaction'
require_relative '../deprecation'
require_relative '../generation'
require_relative '../generation_pins'
require_relative '../git_enrichment_summary'
require_relative '../git_provenance'
require_relative '../resilience/incremental_readiness'
require_relative 'served_identity'
require_relative 'build_gap'
require_relative '../tasks'
require_relative '../watch/status'
require_relative '../watch/supervision_status'
require_relative '../filename_utils'
require_relative '../update_check'
require_relative '../retrieval/source_evidence'
require_relative '../session_tracer/unit_resolver'
require_relative 'bootstrap_state'
require_relative 'change_impact'
require_relative 'diagram_tool'
require_relative 'errors'
require_relative 'hydration'
require_relative 'index_reader'
require_relative 'index_reader_pinning'
require_relative 'index_wait'
require_relative 'initialization_guidance'
require_relative 'lookup_member'
require_relative 'lookup_pages'
require_relative 'path_tool'
require_relative 'protocol_policy'
require_relative 'routes_without_action'
require_relative 'tasks/extension'
require_relative 'tasks/request_capture'
require_relative 'tasks/store'
require_relative 'tool_contract'
require_relative 'tool_response_renderer'
require_relative 'traversal_response'
require_relative 'dependent_families'
require_relative 'dependent_selection'
require_relative 'version_aware_tool_dispatch'
require_relative 'worktree_routing'
require_relative 'zero_dependent_mentions'

module Woods
  module MCP
    # Builds an MCP::Server with up to 30 tools, 2 resources, and 2 resource templates
    # for querying Woods extraction output, managing pipelines, and collecting feedback.
    # 14 tools are always registered; 16 more register conditionally based on wiring:
    # 5 operator tools, 4 feedback tools, 5 snapshot/impact tools, 1 session_trace tool,
    # 1 Notion sync tool.
    #
    # All tools are defined inline via closures over an IndexReader instance.
    # No Rails required at runtime — reads JSON files from disk.
    #
    # @example
    #   server = Woods::MCP::Server.build(index_dir: "/path/to/output")
    #   transport = Woods::MCP::StdioTransport.new(server) # SDK transport + frame guard
    #   transport.open
    #
    module Server
      # Module-level pipeline serialization state, eagerly initialized at load
      # time (self == Server here). The HTTP transport dispatches tool handlers
      # concurrently, so a lazy `@pipeline_mutex ||= Mutex.new` inside
      # pipeline_start would let two handlers each create a DIFFERENT mutex and
      # synchronize on separate locks — defeating the exclusion and allowing two
      # concurrent pipelines of the same kind.
      @pipeline_mutex = Mutex.new
      @pipeline_in_flight = {}

      # Seconds `pipeline_extract` will wait for the on-disk extraction lock
      # before reporting contention (#170). Deliberately short: the tool
      # answers a live agent, and "another writer is mid-run, retry" is a
      # better answer than a multi-minute stall (the rake writers wait
      # `LOCK_STALE_TIMEOUT` because a human started them and asked them to
      # finish). Module-level rather than inside `class << self`, so specs can
      # stub it and lexical lookup from the tool definitions still finds it.
      PIPELINE_LOCK_WAIT = 2.0

      # Human-readable pipeline names for the `already_running` message.
      PIPELINE_LABELS = { extraction: 'Extraction', embedding: 'Embedding' }.freeze

      # How many traversal nodes `dependents` and `dependencies` return when
      # the caller names no limit. A hub at the default depth 2 used to return
      # about 178 KB with nothing saying it had been anything but complete. The
      # controls that actually shrink the answer are `depth`, `types` and
      # `via`; `limit` and `offset` only page what those leave (B-183).
      DEFAULT_TRAVERSAL_LIMIT = 50

      # `retry_after_seconds` of a `warming` answer (see {Hydration}). Short on
      # purpose: the retry itself waits for the warm-up, up to the wait cap.
      HYDRATION_RETRY_AFTER_SECONDS = 1
      DEFAULT_GRAPH_ANALYSIS_LIMIT = 20
      DEFAULT_DOMAIN_CLUSTERS_LIMIT = 20
      DEFAULT_DOMAIN_CLUSTERS_MEMBER_LIMIT = 50

      # Names exactly the controls each evidence mode refuses, so the hint is
      # no stricter than the rule: compact with include_source: true or empty
      # sections is accepted.
      LOOKUP_EVIDENCE_HINT = 'Incompatible controls: evidence: "compact" or "outline" cannot take ' \
                             'include_source: false or non-empty sections, and evidence: "full" (the default) ' \
                             'cannot take query or budget. Drop the incompatible control, or change evidence.'

      class << self
        # Build a configured MCP::Server with all tools and resources.
        #
        # @param index_dir [String] Path to extraction output directory
        # @param retriever [Woods::Retriever, nil] Optional retriever for semantic search
        # @param operator [Hash, nil] Optional operator config with :status_reporter, :error_escalator,
        #   :pipeline_guard, :pipeline_lock
        # @param feedback_store [Woods::Feedback::Store, nil] Optional feedback store
        # @param bootstrap_state [Woods::MCP::BootstrapState, nil] Optional state
        #   from the bootstrap flow. When provided, woods_status reports the
        #   hydrated/degraded/failed lifecycle plus the reason so operators can
        #   diagnose "why is semantic search disabled" without reading the Ruby
        #   source. Nil just means the caller didn't go through Bootstrapper.
        # @param warmup [Symbol, Boolean] When to pre-populate the index reader's
        #   and retriever's caches (see {Hydration}):
        #   - `:after_handshake` (default, also `true`): on a background thread
        #     started once the MCP `initialize` response is on the wire, so the
        #     handshake is answered in milliseconds and a tool call that arrives
        #     during the warm-up waits for it (bounded) before answering.
        #   - `:before_handshake`: synchronously, inside this method, before the
        #     transport starts — the behaviour before answer-first startup. A warm-up
        #     exception propagates out of `build`.
        #   - `:none` (also `false`): never; every cache fills on first use.
        #   `woods_status` reports the state under `hydration`.
        # @param await_index [Boolean] start when +index_dir+ holds no
        #   published index yet, or does not exist (see {IndexWait}). Such a
        #   server has nothing to warm, so its warm-up mode is `:none`.
        # @return [MCP::Server] Configured server ready for transport
        def build(index_dir:, retriever: nil, operator: nil, feedback_store: nil, snapshot_store: nil,
                  bootstrap_state: nil, response_format: nil, warmup: :after_handshake, retriever_reloader: nil,
                  await_index: false)
          launch_reader = await_index ? IndexReader.new(index_dir, require_index: false) : IndexReader.new(index_dir)
          if await_index
            index_wait = IndexWait.new(index_dir: index_dir, reader: launch_reader,
                                       boot: { snapshots: !snapshot_store.nil?, retriever: !retriever.nil? })
            awaiting = !index_wait.ready?
          end
          warmup = :none if awaiting
          retriever.bind_reader(launch_reader) if retriever.respond_to?(:bind_reader)
          # A feedback log below the served index is an index file even when
          # the configured output directory is elsewhere.
          feedback_store.add_index_dir(index_dir) if feedback_store.respond_to?(:add_index_dir)
          # Warm the lexical corpus against the reader just bound, once, so the
          # first codebase_retrieve does not build it (F17). bind_reader keeps
          # clearing any earlier snapshot: a corpus warmed against another
          # reader, or mutated through the public metadata store, never
          # survives a bind.
          # Restarted from the top whenever a reload or a refresh drain waits
          # for its generation pins (IndexReader#yielding_to_drains).
          hydration = Hydration.new(mode: hydration_mode(warmup)) do
            launch_reader.yielding_to_drains do
              launch_reader.warmup!
              retriever.warmup! if retriever.respond_to?(:warmup!)
            end
          end
          hydration.run! if hydration.mode == :before_handshake
          # Read tools close over this stand-in. It forwards to the launch reader
          # unless the call named a worktree `root` (see WorktreeRouting).
          router = WorktreeRouting::Router.new(reader: launch_reader, index_dir: index_dir)
          reader = WorktreeRouting::RoutedReader.new(router)
          config = Woods.configuration
          format = response_format || (config.respond_to?(:context_format) ? config.context_format : nil) || :markdown
          renderer = ToolResponseRenderer.for(format)
          resources = build_resources
          resource_templates = build_resource_templates

          # Lambda captured by all tool blocks for building responses.
          respond = method(:text_response)
          respond_err = method(:error_response)
          op_missing = lambda do |tool|
            error_response(
              'Pipeline operator is not configured. Pass `operator:` (a StatusReporter, ' \
              'ErrorEscalator, and PipelineGuard) to Woods::MCP::Server.build when embedding ' \
              'the server — neither packaged executable wires one today.',
              code: :not_configured, config_key: 'operator',
              doc_link: 'docs/MCP_TOOL_COOKBOOK.md#conditional-tools--wiring', tool: tool
            )
          end
          fb_missing = lambda do |tool|
            error_response(
              'Feedback store is not configured. Pass `feedback_store:` to Woods::MCP::Server.build ' \
              'to enable retrieval feedback capture.',
              code: :not_configured, config_key: 'feedback_store',
              doc_link: 'docs/MCP_TOOL_COOKBOOK.md#conditional-tools--wiring', tool: tool
            )
          end
          snap_missing = lambda do |tool|
            error_response(
              'Snapshot store is not configured. Set `enable_snapshots: true` in Woods.configure ' \
              'and pass `snapshot_store:` to Woods::MCP::Server.build.',
              code: :not_configured, config_key: 'enable_snapshots',
              doc_link: 'docs/MCP_TOOL_COOKBOOK.md#conditional-tools--wiring', tool: tool
            )
          end

          server = ::MCP::Server.new(
            name: 'woods',
            version: Woods::VERSION,
            resources: resources,
            resource_templates: resource_templates,
            configuration: ::MCP::Configuration.new.merge(::MCP.configuration),
            **ProtocolPolicy.cache_hints
          )
          # Rewrite "Tool not found" into version-aware update guidance for agents
          # running against an older gem than the skill they're following assumes.
          server.singleton_class.prepend(VersionAwareToolDispatch)
          # Make the per-request Tasks opt-in reachable from a tool handler,
          # which otherwise only sees `arguments`.
          server.singleton_class.prepend(Tasks::RequestCapture)

          # The Tasks extension backs the two long-running tools. Registered
          # unconditionally rather than only alongside `operator`, because
          # `tasks/get` must keep answering for a handle minted by a *previous*
          # process — the crash-resilience case is precisely the one where this
          # server was restarted and may come up wired differently.
          task_store = Tasks::Store.new(index_dir)
          Tasks::Extension.install(server, store: task_store)

          define_lookup_tool(server, reader, respond, respond_err, renderer)
          define_search_tool(server, reader, respond, respond_err, renderer)
          define_traversal_tool(server, reader, respond, respond_err, renderer,
                                name: 'dependencies',
                                description: 'Traverse forward dependencies of a unit (what it depends on). ' \
                                             'Narrow with depth, types and via first: they shrink the answer, ' \
                                             'while limit and offset only page it. Returns a BFS tree with ' \
                                             "depth, paged to #{DEFAULT_TRAVERSAL_LIMIT} nodes by default. " \
                                             'max_nodes/max_edges bound the walk independently; ' \
                                             'partial_reason reports a budget cutoff and total_is_exact is false. ' \
                                             'Published relationships are not exhaustive source-reference coverage. ' \
                                             'Use explain:true for recorded directed relationships ' \
                                             'and bounded witnesses; ambiguous types remain explicit.',
                                reader_method: :traverse_dependencies,
                                render_key: :dependencies)
          define_traversal_tool(server, reader, respond, respond_err, renderer,
                                name: 'dependents',
                                description: 'Traverse reverse dependencies of a unit (what depends on it). ' \
                                             'Narrow with depth, types and via first: they shrink the answer, ' \
                                             'while limit and offset only page it. Returns a BFS tree with ' \
                                             "depth, paged to #{DEFAULT_TRAVERSAL_LIMIT} nodes by default. " \
                                             'max_nodes/max_edges bound the walk independently; ' \
                                             'partial_reason reports a budget cutoff and total_is_exact is false. ' \
                                             'Published relationships are not exhaustive source-reference coverage. ' \
                                             'Use explain:true for recorded directed relationships ' \
                                             'and bounded witnesses; ambiguous types remain explicit.',
                                reader_method: :traverse_dependents,
                                render_key: :dependents)
          define_path_tool(server, reader, respond, respond_err, renderer)
          define_structure_tool(server, reader, respond, renderer)
          define_graph_analysis_tool(server, reader, respond, renderer)
          define_domain_clusters_tool(server, reader, respond, renderer)
          define_pagerank_tool(server, reader, respond, renderer)
          define_framework_tool(server, reader, respond, renderer)
          define_recent_changes_tool(server, reader, respond, renderer)
          define_reload_tool(server, launch_reader, respond, respond_err, retriever_reloader, bootstrap_state)
          define_retrieve_tool(server, retriever, respond, respond_err, bootstrap_state, hydration)
          define_trace_flow_tool(server, reader, respond, respond_err, renderer)
          define_diagram_tool(server, reader, router, respond, respond_err)
          # Conditionally register collaborator-dependent tools. Historically
          # all 15 stubs were registered unconditionally and returned
          # isError: true when the wiring was missing — that added token
          # noise to every LLM turn's tool catalog and invited the model to
          # try tools guaranteed to fail. Only register when the collaborator
          # is wired, so tools/list reflects what the server can actually do.
          define_session_trace_tool(server, launch_reader, respond, respond_err) if session_tracer_wired?
          define_operator_tools(server, operator, respond, respond_err, op_missing, task_store, index_dir) if operator
          define_feedback_tools(server, feedback_store, respond, respond_err, fb_missing) if feedback_store
          define_snapshot_tools(server, snapshot_store, respond, respond_err, snap_missing) if snapshot_store
          define_change_impact_tool(server, index_dir, respond, respond_err) if snapshot_store
          define_notion_sync_tool(server, launch_reader, index_dir, respond, respond_err) if notion_wired?
          define_woods_status_tool(server, reader, retriever, router, bootstrap_state, hydration, respond, index_wait)
          register_resource_handler(server, launch_reader)
          WorktreeRouting.declare_root!(server)
          ToolContract.apply!(server)
          # Innermost of the dispatch prepends: inside the pin and the route,
          # so it compares the manifest the call actually read.
          BuildGap.install(server, router: router)
          # Inside the pin, so a call is judged on the generation it reads.
          server.singleton_class.prepend(IndexWait::Judge) if index_wait
          IndexReaderPinning.install(server, reader: launch_reader)
          WorktreeRouting.install(server, router: router)
          # Outermost of the dispatch prepends: a call waits for the warm-up
          # before it takes a generation pin, so a waiting call never holds a
          # pin an exclusive reload would have to drain.
          install_hydration(server, hydration)
          # Outside even the warm-up: a call made before the first index
          # exists answers at once (see IndexWait).
          install_index_wait(server, index_wait) if index_wait
          server.instructions = InitializationGuidance.for(
            server.tools.keys, identity: ServedIdentity.read(index_dir), awaiting: (index_dir.to_s if awaiting)
          )

          # Last, after every conditional registration above — the whole point is
          # that a host with Notion wired advertises the same tool order as one
          # without it.
          ProtocolPolicy.sort_tools!(server)
        end

        private

        # @param warmup [Symbol, Boolean] the `build` keyword
        # @return [Symbol] a {Hydration::MODES} member
        def hydration_mode(warmup)
          case warmup
          when true, :after_handshake then :after_handshake
          when :before_handshake then :before_handshake
          when false, nil, :none then :none
          else
            raise ArgumentError,
                  "warmup: must be :after_handshake, :before_handshake, :none, true or false, got #{warmup.inspect}"
          end
        end

        # @param server [MCP::Server]
        # @param hydration [Hydration]
        # @return [MCP::Server]
        def install_hydration(server, hydration)
          server.instance_variable_set(:@woods_hydration, hydration)
          server.singleton_class.prepend(Hydration::Dispatch)
          server
        end

        # @param server [MCP::Server]
        # @param index_wait [IndexWait]
        # @return [MCP::Server]
        def install_index_wait(server, index_wait)
          server.instance_variable_set(:@woods_index_wait, index_wait)
          server.singleton_class.prepend(IndexWait::Dispatch)
          server
        end

        # Session tracer requires a configured session_store on Woods.configuration.
        # The tool reads the store inside its handler; skipping registration when
        # the store is absent keeps tools/list honest.
        #
        # The `session_trace` handler itself only calls `store.read`. We
        # ALSO probe `:sessions` as a defense-in-depth cheap contract
        # check — every shipped store (File/Redis/SolidCache) implements
        # both, so if a misconfigured store lacks `:sessions` it is almost
        # certainly missing `:read` too, and we'd rather fail at wire-up
        # than at first invocation. A record-only store (permitted by the
        # middleware for backward-compatibility) will correctly drop out
        # of tools/list here.
        def session_tracer_wired?
          config = Woods.configuration
          return false unless config
          return false unless config.respond_to?(:session_store)

          store = config.session_store
          return false if store.nil?

          %i[read sessions].all? { |m| store.respond_to?(m) }
        end

        # Notion export needs both an API token and at least one database ID.
        # A non-blank NOTION_API_TOKEN env var overrides the config token (see
        # docs/NOTION_INTEGRATION.md). Resolution goes through
        # Woods.resolve_notion_token so a blank env var is treated as absent
        # (rather than masking a valid configured token) — matching the
        # exporter and the notion_sync handler.
        def notion_wired?
          config = Woods.configuration
          return false unless config

          token = Woods.resolve_notion_token(config)
          ids = config.respond_to?(:notion_database_ids) ? config.notion_database_ids : nil
          !token.nil? && ids && !ids.empty?
        end

        # @param error [Boolean] flag the result as an error while keeping
        #   its structured payload (a traversal of an identifier the index
        #   lacks still answers `found: false` with suggestions)
        def text_response(text, data: nil, meta: nil, error: false)
          structured = { text: text }
          structured[:data] = data.nil? ? JSON.parse(text) : data
          ::MCP::Tool::Response.new(
            [{ type: 'text', text: text }],
            error: error,
            structured_content: structured,
            meta: meta
          )
        rescue JSON::ParserError
          ::MCP::Tool::Response.new(
            [{ type: 'text', text: text }],
            error: error,
            structured_content: structured,
            meta: meta
          )
        end

        # Build a structured error response that carries machine-readable
        # metadata alongside the human-readable text. Agents can branch on
        # `_meta.error_code` (e.g. `:not_configured`, `:not_found`,
        # `:rate_limited`, `:unsupported_argument`) without parsing the text.
        #
        # @param message [String] Human-readable explanation
        # @param code [Symbol] Stable error code (machine-readable)
        # @param config_key [String, nil] Offending configuration key when relevant
        # @param doc_link [String, nil] Relative docs path explaining the fix
        # @param extra [Hash] Additional meta fields (e.g., identifier:, tool:)
        def error_response(message, code:, config_key: nil, doc_link: nil, **extra)
          meta = { error_code: code }
          meta[:config_key] = config_key if config_key
          meta[:doc_link] = doc_link if doc_link
          meta.merge!(extra) unless extra.empty?
          ::MCP::Tool::Response.new(
            [{ type: 'text', text: message }],
            error: true,
            structured_content: { text: message },
            meta: meta
          )
        end

        def truncate_section(array, limit)
          return array unless array.is_a?(Array)

          limit = [limit, 0].max
          array.first(limit).map do |item|
            next item unless item.is_a?(Hash) && item['dependents'].is_a?(Array) && item['dependents'].size > limit

            item.merge(
              'dependents' => item['dependents'].first(limit),
              'dependents_truncated' => true,
              'dependents_total' => item['dependents'].size
            )
          end
        end

        # Coerce a value to an Array. Wraps a single String in an Array;
        # leaves existing Arrays and nil unchanged.
        #
        # @param value [String, Array, nil] The input value
        # @return [Array, nil]
        def coerce_array(value)
          value.is_a?(String) ? [value] : value
        end

        # Coerce a value to an Integer.
        #
        # - `nil` passes through unchanged.
        # - `Integer` passes through unchanged.
        # - `String` is accepted iff it represents a decimal integer with an
        #   optional leading `+`/`-`. `"abc"` and `"1abc"` used to silently
        #   coerce to `0` via `String#to_i`; that was a footgun for tools with
        #   integer bounds (limit, offset, budget, timeout) — they'd receive
        #   the wrong value without any feedback to the client. Now we raise
        #   `ArgumentError` so the MCP dispatch layer can surface a proper
        #   JSON-RPC error back to the caller.
        # - Any other type raises `ArgumentError`.
        #
        # @param value [String, Integer, nil]
        # @return [Integer, nil]
        # @raise [ArgumentError] if `value` is not nil, Integer, or an Integer-shaped String.
        INTEGER_STRING = /\A[+-]?\d+\z/
        private_constant :INTEGER_STRING
        def coerce_integer(value)
          return nil if value.nil?
          return value if value.is_a?(Integer)

          return Integer(value, 10) if value.is_a?(String) && value.match?(INTEGER_STRING)

          raise ArgumentError, "expected integer, got #{value.class}: #{value.inspect}"
        end

        # Load a precomputed flow document written by FlowPrecomputer, when
        # `config.precompute_flows` was enabled during extraction. Returns nil
        # when the entry point is missing a method suffix, the JSON file isn't
        # on disk, or the file can't be read or parsed — callers fall back to
        # FlowAssembler.
        #
        # @param index_dir [String]
        # @param entry_point [String] e.g., "PostsController#create"
        # @return [Woods::FlowDocument, nil]
        def load_precomputed_flow(index_dir, entry_point)
          return nil unless entry_point.to_s.include?('#')

          controller, action = entry_point.split('#', 2)
          return nil if controller.empty? || action.empty?

          # entry_point is client input — FilenameUtils.flow_filename
          # allow-lists both parts (so `/` and `..` can't traverse outside
          # flows/) using the SAME transform FlowPrecomputer writes with, so a
          # legitimately precomputed flow always resolves to the file on disk.
          filename = Woods::FilenameUtils.flow_filename(controller, action)
          # The path is derived from the entry point and joined against THIS
          # process's index_dir — the path *values* in flow_index.json /
          # metadata[:flow_paths] are never consulted. That is what keeps
          # both formats working unchanged: post-#190 indexes persist
          # output_dir-relative values ("flows/X_y.json"), while pre-#190
          # indexes persisted the extraction machine's absolute paths (e.g.
          # container-side "/app/tmp/woods/flows/X_y.json"), which need not
          # resolve on the reading host at all.
          # IndexFile reads as UTF-8 whatever the locale: flow documents carry
          # free-text (args_hint / condition strings) that can be non-ASCII.
          text = Woods::IndexFile.read_if_present(index_dir, File.join('flows', filename))
          text && Woods::FlowDocument.from_h(
            Woods::IndexFile.parse_json(text, File.join('flows', filename), expect: Hash)
          )
        rescue JSON::ParserError, EncodingError, Woods::IndexFile::Refused
          # ANY unreadable precomputed flow (torn, corrupt, mis-encoded bytes,
          # or a symlink or non-regular file the index read refuses) degrades
          # to query-time reassembly over guarded unit reads, as documented,
          # instead of escaping to trace_flow's generic handler.
          nil
        end

        # Apply offset+limit pagination to a single section key within a container hash.
        # Adds `_total`, `_truncated`, and `_offset` metadata keys when truncating.
        #
        # @param container [Hash] The hash to mutate
        # @param key [String] The section key whose value is an Array
        # @param limit [Integer, nil] Max items to retain; nil means no limit
        # @param offset [Integer] Items to skip from the front
        # @return [void]
        def paginate_section(container, key, limit, offset)
          original = container[key]
          return unless original.is_a?(Array)

          sliced = offset.positive? ? original.drop(offset) : original
          container[key] = limit ? truncate_section(sliced, limit) : sliced
          if offset.positive? || container[key].size < original.size
            container["#{key}_total"] = original.size
            container["#{key}_truncated"] = true
          end
          container["#{key}_offset"] = offset if offset.positive?
        end

        # Page a traversal result's `nodes` hash in place, in BFS order.
        #
        # Mirrors {#paginate_section}'s metadata keys (`nodes_total`,
        # `nodes_truncated`, `nodes_offset`). A page that holds every admitted
        # node adds no pagination keys (B-183). TraversalResponse separately
        # annotates scope and total exactness before pagination.
        #
        # `nodes_total` marks *any* paged answer, not only one with more
        # behind it. Keying it on `total > offset + limit` left the last page
        # of a walk indistinguishable from a complete one: 21 nodes of 121,
        # with nothing saying 100 were skipped. `nodes_truncated` still means
        # what it always did, "there is more after this page".
        #
        # @param result [Hash] traversal result, mutated
        # @param limit [Integer] maximum nodes to retain
        # @param offset [Integer] nodes to skip from the front
        # @return [void]
        def paginate_traversal_nodes(result, limit, offset)
          nodes = result[:nodes]
          return unless nodes.is_a?(Hash)

          total = nodes.size
          return if offset.zero? && total <= limit

          result[:nodes] = nodes.to_a.drop(offset).take(limit).to_h
          result[:nodes_total] = total if offset.positive? || total > limit
          result[:nodes_truncated] = true if total > offset + limit
          result[:nodes_offset] = offset if offset.positive?
        end

        # The published units +owner+ names, of +type+ when one is given:
        # the candidates a member identifier can belong to.
        def lookup_member_owners(reader, owner, type)
          return [reader.find_unit(owner, type: type)].compact if type

          units = reader.identifier_types(owner).filter_map { |shared| reader.find_unit(owner, type: shared) }
          units.empty? ? [reader.find_unit(owner)].compact : units
        end

        def define_lookup_tool(server, reader, respond, respond_err, renderer)
          coerce = method(:coerce_array)
          member_owners = method(:lookup_member_owners)
          coerce_int = method(:coerce_integer)
          ref_label = method(:indexed_ref_label)
          server.define_tool(
            name: 'lookup',
            description: 'Look up a code unit by its exact identifier. Returns full source code, metadata, ' \
                         'dependencies, and dependents. Use include_source: false to omit source_code. ' \
                         'Use sections to select specific keys ' \
                         '(type, identifier, file_path, namespace are always included). ' \
                         '`name` is accepted as an alias for `identifier` for discoverability. ' \
                         'A full answer longer than the page limit comes in pages: nothing is dropped, and each ' \
                         'page says which `page` and `answer_id` to ask for next. In the JSON format each ' \
                         'page is a JSON object holding part of the unit; merging the pages gives the unit. ' \
                         'An identifier `Owner#method` (instance) or `Owner.method` (class method) that is not ' \
                         'itself a unit answers with the method Owner responds to (its own, inherited from a ' \
                         'published superclass, or from a concern): its file and lines and its source, stated as ' \
                         'a member of Owner, not a unit. Where the index cannot tell which definition Ruby calls, ' \
                         'the answer lists the candidates or a caveat and says so.',
            input_schema: {
              properties: {
                identifier: { type: 'string',
                              description: 'Exact unit identifier ' \
                                           '(e.g. "Post", "PostsController", "Api::V1::HealthController"), ' \
                                           'or a member of one ("PostsController#create", "Post.recent")' },
                name: { type: 'string', description: 'Alias for `identifier`. Either one works.' },
                type: { type: 'string',
                        description: 'Optional actual published unit type, to disambiguate shared identifiers.' },
                evidence: { type: 'string', enum: %w[full compact outline],
                            description: 'Published evidence mode (default full).' },
                query: { type: 'string',
                         description: 'Optional relevance query for compact evidence; absent means API orientation. ' \
                                      'Refused with evidence: full (the default).' },
                budget: { type: 'integer', minimum: 1,
                          description: 'Compact/outline token estimate budget (default 2000). ' \
                                       'Refused with evidence: full (the default), which is never cut to a budget; ' \
                                       'page a long full lookup with max_chars and page.' },
                source_sha256: { type: 'string',
                                 description: 'Require the published source SHA256 from an earlier excerpt; ' \
                                              'refuses changed source.' },
                include_source: { type: 'boolean', description: 'Include source_code in response (default: true)' },
                sections: {
                  type: 'array', items: { type: 'string' },
                  description: 'Select specific keys to return (e.g. ["metadata", "dependencies"]). ' \
                               'Always includes type, identifier, file_path, namespace.'
                },
                page: { type: 'integer',
                        description: 'Page of a full lookup too long for one answer (default 1). The answer says ' \
                                     'how many pages there are and which to ask for next.' },
                answer_id: { type: 'string',
                             description: 'With page 2 or later: the answer_id the previous page gave. The page ' \
                                          'is refused if the unit has changed since, so pages of two versions ' \
                                          'are never mixed.' },
                max_chars: { type: 'integer',
                             description: 'Characters per page of a full lookup, counting the whole page text ' \
                                          "sent (default: #{LookupPages::DEFAULT_MAX_CHARS}, or " \
                                          "#{LookupPages::ENV_NAME}; at least #{LookupPages::MIN_MAX_CHARS})." }
              }
              # NOTE: 'identifier' is not listed as required — `name` is an
              # accepted alias. The handler validates that one of the two
              # was provided.
            }
          ) do |server_context:, identifier: nil, name: nil, include_source: nil, sections: nil, type: nil,
                evidence: 'full', query: nil, budget: nil, source_sha256: nil,
                page: nil, max_chars: nil, answer_id: nil|
            identifier ||= name
            if identifier.nil? || identifier.empty?
              next respond_err.call(
                'lookup requires `identifier` (or its alias `name`).',
                code: :unsupported_argument,
                tool: 'lookup',
                argument: 'identifier',
                hint: 'Pass identifier: "PostsController" (or name: "PostsController").'
              )
            end
            sections = coerce.call(sections)
            begin
              Retrieval::SourceEvidence.validate_mode!(evidence)
              if evidence != 'full' && (include_source == false || sections&.any?)
                raise ArgumentError,
                      'compact/outline evidence cannot be combined with include_source: false or sections'
              end
              if evidence == 'full' && (!query.nil? || !budget.nil?)
                raise ArgumentError,
                      'query and budget apply only to compact/outline evidence. ' \
                      'Add evidence: "compact" (or "outline") to use them, ' \
                      'or drop them and page a full lookup with max_chars and page.'
              end
              if evidence != 'full' && (!page.nil? || !max_chars.nil? || !answer_id.nil?)
                raise ArgumentError, 'page, max_chars and answer_id apply only to full evidence; ' \
                                     'compact/outline take budget'
              end
            rescue ArgumentError => e
              next respond_err.call(e.message, code: :unsupported_argument, tool: 'lookup', argument: 'evidence',
                                               hint: LOOKUP_EVIDENCE_HINT)
            end
            if type && !reader.lookup_type?(type)
              # Same contract as search: an unknown type is a bad argument, not
              # a missing unit, so the not_found hint ("use search") cannot
              # send an agent in a circle.
              next respond_err.call(
                "unknown lookup type: #{type}",
                code: :invalid_params, tool: 'lookup', argument: 'type',
                accepted_types: reader.lookup_types,
                hint: 'Pass the actual published type that search returned (e.g. "model", "graphql_mutation") ' \
                      'or a family alias ("graphql", "rails_source").'
              )
            end
            unit = type ? reader.find_unit(identifier, type: type) : reader.find_unit(identifier)
            if unit
              # A controller's routed actions that nothing answers, from this
              # generation's graph analysis (never stored on the unit).
              unit = RoutesWithoutAction.annotate_from(unit, reader)
              # An untyped lookup of an identifier published under several
              # types returns one unit (the type directory that sorts last);
              # say so rather than let the caller mistake it for the only one.
              lookup_meta = nil
              if type.nil?
                shared = reader.identifier_types(identifier)
                lookup_meta = { ambiguous_types: shared } if shared.size > 1
              end
              if source_sha256 && Digest::SHA256.hexdigest(unit['source_code'].to_s) != source_sha256
                next respond_err.call('Published source changed since the excerpt; ' \
                                      'retrieve fresh evidence before verification.',
                                      code: :stale_index, tool: 'lookup', argument: 'source_sha256')
              end
              if evidence != 'full'
                selected = Retrieval::SourceEvidence.new(unit: unit, query: query,
                                                         generation: reader.loaded_generation,
                                                         indexed_ref: ref_label.call(reader))
                                                    .render(mode: evidence, budget: budget || 2000,
                                                            counter: ->(text) { (text.length / 4.0).ceil })
                # The text states each span, so the data beside it does not repeat them.
                evidence_data = Retrieval::SourceEvidence.beside_text(selected.provenance)
                next ::MCP::Tool::Response.new([{ type: 'text', text: selected.text }],
                                               structured_content: { text: selected.text,
                                                                     data: { evidence: evidence_data } },
                                               meta: lookup_meta)
              end
              always_include = %w[type identifier file_path namespace]
              filtered = unit
              filtered = filtered.except('source_code') if include_source == false
              if sections&.any?
                allowed = (always_include + sections).to_set
                filtered = filtered.slice(*allowed)
              end
              text = renderer.render(:lookup, filtered, indexed_ref: ref_label.call(reader))
              page_limit = LookupPages.limit(coerce_int.call(max_chars))
              page_number = coerce_int.call(page) || 1
              # Short enough for one answer, and the first page was asked for.
              if page_number == 1 && (page_limit.nil? || text.length <= page_limit)
                next respond.call(text, meta: lookup_meta)
              end

              # A later page belongs to the answer its first page came from.
              # The unit is rendered afresh on every call and the index can
              # be republished in between, so the caller names that answer
              # and a different one is refused, never sliced.
              if page_number > 1
                current = LookupPages.answer_id(text, page_limit || text.length)
                if answer_id.nil?
                  next respond_err.call(
                    "lookup page #{page_number} needs the answer_id the previous page gave, so pages of two " \
                    'versions of the unit are never mixed. Start again from page 1 if you no longer have it.',
                    code: :invalid_params, tool: 'lookup', argument: 'answer_id'
                  )
                end
                unless answer_id == current
                  next respond_err.call(
                    "#{identifier} changed since the page that gave answer_id #{answer_id} (the index was " \
                    'republished, or max_chars differs). The pages already read belong to the earlier ' \
                    'answer; start again from page 1.',
                    code: :stale_index, tool: 'lookup', argument: 'answer_id', answer_id: current
                  )
                end
              end

              # In the JSON format the unit itself is paged, so every page
              # is a readable part of it that parses; the other formats cut
              # the rendered text at line ends.
              limit = page_limit || text.length
              # The limit bounds each page as sent, position lines and JSON
              # envelope included, so a page smaller than those is refused,
              # as is one too small for a list item the JSON format cannot cut.
              json_unit = filtered if renderer.is_a?(Renderers::JsonRenderer)
              begin
                if limit < LookupPages::MIN_MAX_CHARS
                  raise LookupPages::PageTooSmall, LookupPages.smallest_max_chars(text, unit: json_unit)
                end

                unit_pages = LookupPages.json_pages(json_unit, limit, total_chars: text.length) if json_unit
                pages = unit_pages ? unit_pages.size : LookupPages.text_pieces(text, limit).size
              rescue LookupPages::PageTooSmall => e
                next respond_err.call(
                  "lookup of #{identifier} cannot be cut into pages of #{limit} characters; " \
                  "#{LookupPages.refusal(e.required)}",
                  code: :invalid_params, tool: 'lookup', argument: 'max_chars', required_max_chars: e.required
                )
              end
              unless page_number.between?(1, pages)
                next respond_err.call("lookup of #{identifier} has #{pages} page#{'s' unless pages == 1}; " \
                                      "page #{page_number} does not exist.",
                                      code: :invalid_params, tool: 'lookup', argument: 'page', pages: pages)
              end
              if unit_pages
                position = LookupPages::Page.new(number: page_number, pages: pages, total_chars: text.length,
                                                 answer_id: LookupPages.answer_id(text, limit))
                body = LookupPages.render_json(position, unit_pages[page_number - 1])
                data = JSON.parse(body)
                where = position.to_h.except(:first_char, :last_char)
              else
                selected = LookupPages.page(text, max_chars: limit, number: page_number)
                body = LookupPages.render(selected)
                where = selected.to_h
                data = { lookup_page: where }
              end
              ::MCP::Tool::Response.new([{ type: 'text', text: body }],
                                        structured_content: { text: body, data: data },
                                        meta: (lookup_meta || {}).merge(lookup_page: where))
            else
              # `Owner#method` / `Owner.method` that names no unit: the owner's
              # unit narrowed to that method.
              reference = LookupMember.parse(identifier)
              owners = reference ? member_owners.call(reader, reference.owner, type) : []
              concern_file = ->(concern) { reader.find_unit(concern, type: 'concern')&.fetch('file_path', nil) }
              # A superclass, by its `:inheritance` edge's type when there is one: then only a unit of that
              # type, never another type's unit published under the same identifier.
              ancestor = lambda do |name, kind|
                return reader.find_unit(name) unless kind

                typed = reader.find_unit(name, type: kind)
                next typed if typed

                untyped = reader.find_unit(name)
                untyped if untyped && untyped['type'] == kind
              end
              answer = nil
              owner = owners.find do |candidate|
                answer = LookupMember.answer(candidate, reference, concern_file: concern_file, find_unit: ancestor)
              end
              if answer
                member_of = { identifier: owner['identifier'], type: owner['type'] }
                if evidence != 'full' || sections&.any? || (coerce_int.call(page) || 1) > 1
                  next respond_err.call(
                    "#{identifier} is a member of #{owner['identifier']}; its answer is that one method, in " \
                    'full and on one page. Drop evidence, sections and page, or look up ' \
                    "#{owner['identifier']} to use them on the whole unit.",
                    code: :unsupported_argument, tool: 'lookup', member_of: member_of
                  )
                end
                if source_sha256 && Digest::SHA256.hexdigest(owner['source_code'].to_s) != source_sha256
                  next respond_err.call('Published source changed since the excerpt; ' \
                                        'retrieve fresh evidence before verification.',
                                        code: :stale_index, tool: 'lookup', argument: 'source_sha256')
                end
                answer = LookupMember.without_source(answer) if include_source == false
                next respond.call(renderer.render(:lookup_member, answer, indexed_ref: ref_label.call(reader)),
                                  meta: { member_of: member_of })
              end

              message = "Unit not found: #{identifier}#{" (type #{type})" if type}"
              owner = owners.first
              message = "#{message}. #{LookupMember.missing_sentence(reference, owner, find_unit: ancestor)}" if owner
              suggestions = reader.suggest_identifiers(identifier)
              extra = owner ? { member_of: { identifier: owner['identifier'], type: owner['type'] } } : {}
              respond_err.call(
                IdentifierSuggestions.append(message, suggestions),
                code: :not_found,
                identifier: identifier,
                tool: 'lookup',
                suggestions: suggestions,
                hint: 'Use `search` to find identifiers by pattern, then `lookup` on the exact match.',
                **extra
              )
            end
          end
        end

        def define_search_tool(server, reader, respond, respond_err, renderer)
          coerce = method(:coerce_array)
          coerce_int = method(:coerce_integer)
          server.define_tool(
            name: 'search',
            description: 'Find code units whose identifiers (or source/metadata) match a regex. ' \
                         'Example: search("Worker|Job") finds workers and jobs; search("^Post") ' \
                         'returns units starting with "Post". ' \
                         'Returns [{identifier, type, match_field}] plus completeness. ' \
                         'Check completeness before treating discovery as exhaustive; a limit is only a page size. ' \
                         'Use `lookup` for exact identifiers, `dependencies`/`dependents` for graph traversal. ' \
                         'Gotchas: query is a Ruby regex — literal pipe needs escaping as \\|; ' \
                         'types restricts which index directories are scanned (e.g. ["mailer"] scans only ' \
                         'the mailers dir); invalid regex falls back to literal match. ' \
                         'For plain prefix/suffix matching on namespaces, prefer exact_prefix / exact_suffix ' \
                         '(literal, case-insensitive) over escaping regex anchors.',
            input_schema: {
              properties: {
                query: { type: 'string',
                         description: 'Case-insensitive Ruby regex pattern ' \
                                      '(e.g. "Worker|Job", "^Post", ".*Service$")' },
                types: {
                  type: 'array', items: { type: 'string' },
                  description: 'Restrict scan to these unit types: model, controller, service, job, mailer, etc.'
                },
                packages: { type: 'array', items: { type: 'string' },
                            description: 'Exact published package owners, OR within the list; ' \
                                         'AND with source_paths and types.' },
                source_paths: { type: 'array', items: { type: 'string' },
                                description: 'Application-relative directory prefixes; segment-aware, ' \
                                             'OR within the list. Applied before limits.' },
                fields: {
                  type: 'array', items: { type: 'string', enum: %w[identifier metadata source_code] },
                  description: 'Fields to search: identifier (default), source_code, metadata'
                },
                limit: { type: 'integer', description: 'Maximum results (default: 20)' },
                offset: { type: 'integer', description: 'Skip this many ranked matches (default: 0)' },
                exact_prefix: {
                  type: 'string',
                  description: 'Literal (non-regex) case-insensitive identifier prefix filter. ' \
                               'Use for namespace scoping like "Reports::Settings::" ' \
                               'without escaping regex metacharacters.'
                },
                exact_suffix: {
                  type: 'string',
                  description: 'Literal (non-regex) case-insensitive identifier suffix filter. ' \
                               'Use for suffix matching like "Controller" without escaping regex metacharacters.'
                }
              }
            }
          ) do |server_context:, query: nil, types: nil, fields: nil, limit: nil, offset: nil,
                exact_prefix: nil, exact_suffix: nil, packages: nil, source_paths: nil|
            if (query.nil? || query.empty?) &&
               (exact_prefix.nil? || exact_prefix.empty?) &&
               (exact_suffix.nil? || exact_suffix.empty?)
              next respond_err.call(
                'search requires `query` or at least one of `exact_prefix` / `exact_suffix`.',
                code: :unsupported_argument,
                tool: 'search',
                argument: 'query',
                hint: 'Pass query: "Worker|Job" for regex matching, ' \
                      'or exact_prefix: "Reports::Settings::" for literal prefix scoping.'
              )
            end
            types = coerce.call(types)
            fields = coerce.call(fields)
            limit = coerce_int.call(limit)
            offset = coerce_int.call(offset)
            search_result, skipped_files_count = reader.with_pinned_generation do
              result = reader.search(
                query,
                types: types,
                fields: fields || %w[identifier],
                limit: limit || 20,
                offset: offset || 0,
                exact_prefix: exact_prefix,
                exact_suffix: exact_suffix,
                packages: packages, source_paths: source_paths
              )
              skipped = if result[:results].empty? && result.dig(:completeness, :status) == 'complete'
                          reader.skipped_files_count
                        else
                          0
                        end
              [result, skipped]
            end
            results = search_result[:results]
            payload = {
              query: query,
              result_count: results.size,
              offset: search_result[:offset],
              limit: search_result[:limit],
              total_matches: search_result[:total_matches],
              results: results,
              completeness: search_result[:completeness]
            }
            payload[:applied_scope] = search_result[:applied_scope] if search_result[:applied_scope]
            payload[:scan] = search_result[:scan] if search_result[:scan]
            payload[:note] = search_result[:note] if search_result[:note]
            payload[:partial] = true if search_result[:partial]
            payload[:hint] = search_result[:hint] if search_result[:hint]
            payload[:skipped_files_count] = skipped_files_count if skipped_files_count.positive?
            respond.call(renderer.render(:search, payload))
          rescue Retrieval::Scope::InvalidScopeError => e
            respond_err.call(e.message, code: :unsupported_argument, tool: 'search', argument: 'scope')
          rescue ArgumentError => e
            respond_err.call(e.message, code: :invalid_params, tool: 'search', argument: 'types')
          rescue IOError, SystemCallError, JSON::ParserError, EncodingError
            respond_err.call(
              'Search completeness: unknown (unreadable_or_corrupt_source). ' \
              'An Index artifact is unavailable or malformed; inspect woods_status and run woods:validate.',
              code: :corrupt_artifact, tool: 'search', completeness: SearchResults.unavailable
            )
          end
        end

        def define_traversal_tool(server, reader, respond, respond_err, renderer, name:, description:, reader_method:,
                                  render_key:)
          coerce = method(:coerce_array)
          coerce_int = method(:coerce_integer)
          paginate_nodes = method(:paginate_traversal_nodes)
          properties = traversal_properties
          properties[:families] = dependents_families_property if render_key == :dependents
          server.define_tool(
            name: name,
            description: description,
            input_schema: { properties: properties, required: ['identifier'] }
          ) do |identifier:, server_context:, depth: nil, types: nil, via: nil, limit: nil, offset: nil, max_nodes: nil,
                max_edges: nil, explain: nil, families: nil|
            types = coerce.call(types)
            via = coerce.call(via)
            depth = coerce_int.call(depth)
            limit = coerce_int.call(limit)
            offset = coerce_int.call(offset)
            selector = nil
            unless families.nil?
              unless render_key == :dependents
                next respond_err.call("#{name} does not take families; it applies to dependents only.",
                                      code: :unsupported_argument, tool: name, argument: 'families')
              end

              begin
                selector = DependentFamilies.resolve_selector(families)
              rescue ArgumentError => e
                next respond_err.call(e.message, code: :invalid_params, tool: name, argument: 'families',
                                                 accepted: DependentFamilies::SELECTOR_VALUES)
              end
            end
            selection = nil
            # The walk, the family annotation and the selection read one
            # generation: the mapped-test check reads edges again, and must
            # not see a newer graph.
            result = reader.with_pinned_generation do
              effective_depth = depth || 2
              walked = reader.send(reader_method, identifier, depth: effective_depth, types: types, via: via,
                                                              max_nodes: coerce_int.call(max_nodes) || 1000,
                                                              max_edges: coerce_int.call(max_edges) || 10_000,
                                                              explain: explain || false)
              if walked[:found] == false
                # Not an empty answer: nothing was traversed. Say so, and name
                # the units the caller most likely meant.
                walked[:suggestions] = reader.suggest_identifiers(identifier)
                walked[:message] = IdentifierSuggestions.append(
                  "Identifier '#{identifier}' not found in the index, so no #{name} were traversed. " \
                  "Use 'search' to find valid identifiers.", walked[:suggestions]
                )
              end
              TraversalResponse.annotate(walked)
              # Families and counts cover the whole walk, so they are taken
              # before paging. So is the selection: it filters the rows the
              # finished walk reached, and pages cut the selected rows.
              if render_key == :dependents
                DependentFamilies.annotate(walked, vias: ->(source, target) { reader.recorded_vias(source, target) },
                                                   paths: ->(row) { reader.published_paths(row) })
                selection = DependentSelection.apply(walked, selector) if selector
                mentions = ZeroDependentMentions.check(reader: reader, identifier: identifier, walked: walked,
                                                       filtered: !types.nil? || !via.nil? || !selector.nil?,
                                                       depth: effective_depth)
                walked[:source_mentions] = mentions if mentions
              end
              walked
            end
            paginate_nodes.call(result, limit || DEFAULT_TRAVERSAL_LIMIT, offset || 0)
            TraversalEvidencePage.apply(result)
            selection&.mark_witnesses
            # An identifier the index lacks is an error for the caller, as it
            # is for `lookup`: a non-error answer with no rows reads as "nothing
            # depends on this". The payload still says `found: false`.
            missing = result[:found] == false
            meta = if missing
                     { error_code: :not_found, tool: name, identifier: identifier, suggestions: result[:suggestions] }
                   end
            respond.call(renderer.render(render_key, result), data: result, meta: meta, error: missing)
          end
        end

        # Input properties both traversal tools take.
        #
        # @return [Hash]
        def traversal_properties
          {
            identifier: { type: 'string', description: 'Unit identifier to start from' },
            depth: { type: 'integer', description: 'Maximum traversal depth (default: 2)' },
            explain: { type: 'boolean',
                       description: 'Include recorded relationship evidence, each edge with how Woods knows ' \
                                    'it (evidence: reflected, verified, static or unknown), ' \
                                    'and shared shortest witnesses (default: false)' },
            types: {
              type: 'array', items: { type: 'string' },
              description: 'Filter to these types'
            },
            via: {
              anyOf: [
                { type: 'string' },
                { type: 'array', items: { type: 'string' } }
              ],
              description: 'Filter by relationship type. Accepts either a single string ' \
                           "(e.g. 'code_reference') or an array " \
                           "(e.g. ['code_reference','render']); both forms are coerced to an array internally. " \
                           'Known values: link_to, redirect_to, form_action, render, code_reference, ' \
                           'belongs_to, has_many, has_one, has_and_belongs_to_many, polymorphic_interface, ' \
                           'published_by, subscribed_by.'
            },
            limit: { type: 'integer',
                     description: "Maximum nodes to return (default: #{DEFAULT_TRAVERSAL_LIMIT})" },
            offset: { type: 'integer', description: 'Skip this many nodes (default: 0)' },
            max_nodes: { type: 'integer', minimum: 1, maximum: 10_000,
                         description: 'Visited-node budget including root (default: 1000; maximum: 10000)' },
            max_edges: { type: 'integer', minimum: 1, maximum: 100_000,
                         description: 'Edge-check budget before filters, including reverse via checks ' \
                                      '(default: 10000; maximum: 100000)' }
          }
        end

        # The `dependents` `families:` selector.
        #
        # @return [Hash]
        def dependents_families_property
          {
            type: 'array', items: { type: 'string', enum: DependentFamilies::SELECTOR_VALUES },
            description: 'List only rows in these families or categories, chosen after the walk. Unlike types, ' \
                         'it never prunes the traversal: a selected row reached through an unselected one is still ' \
                         'listed. Families: code, tests, schema, docs, other. Categories: application_code, ' \
                         'rake_tasks, test_files, factories, schema_objects, migrations, documentation, ' \
                         'agent_instructions, other. Applied before limit/offset; dependent_counts still cover ' \
                         'every traversed row, selection.counts the selected ones.'
          }
        end

        def define_path_tool(server, reader, respond, respond_err, renderer)
          coerce_int = method(:coerce_integer)
          server.define_tool(
            name: 'path',
            description: PathTool::DESCRIPTION,
            input_schema: PathTool.schema
          ) do |from:, to:, server_context:, from_type: nil, to_type: nil, max_depth: nil, max_nodes: nil,
                direction: nil|
            # Both endpoints and the walk read one generation.
            result = reader.with_pinned_generation do
              PathTool.call(reader, from: from, to: to, from_type: from_type, to_type: to_type,
                                    max_depth: coerce_int.call(max_depth), max_nodes: coerce_int.call(max_nodes),
                                    direction: direction)
            end
            # No path is an answer, not an error: the text and `exhaustive`
            # say whether a bound stopped the search.
            respond.call(renderer.render(:path, result), data: result)
          rescue PathTool::Refusal => e
            respond_err.call(e.message, code: e.code, tool: PathTool::NAME, **e.meta)
          rescue ArgumentError => e
            respond_err.call(e.message, code: :invalid_params, tool: PathTool::NAME)
          rescue StandardError => e
            raise unless ToolContract.artifact_error?(e)

            respond_err.call('path could not read a required Index artifact.', code: :corrupt_artifact,
                                                                               tool: PathTool::NAME)
          end
        end

        def define_structure_tool(server, reader, respond, renderer)
          server.define_tool(
            name: 'structure',
            description: 'Get codebase structure overview. ' \
                         'Returns manifest (counts, versions, git info) and optionally the full summary.',
            input_schema: {
              properties: {
                detail: {
                  type: 'string', enum: %w[summary full],
                  description: '"summary" for manifest only, "full" to include SUMMARY.md. Default: summary'
                }
              }
            }
          ) do |server_context:, detail: nil|
            result = { manifest: reader.manifest, template_engines: reader.template_engines }
            result[:summary] = reader.summary if (detail || 'summary') == 'full'
            respond.call(renderer.render(:structure, result))
          end
        end

        def define_graph_analysis_tool(server, reader, respond, renderer)
          paginate = method(:paginate_section)
          coerce_int = method(:coerce_integer)
          server.define_tool(
            name: 'graph_analysis',
            description: 'Get structural analysis of the dependency graph: ' \
                         'orphans, dead ends, hubs, cycles, bridges, ' \
                         'cross_database_edges (associations and foreign keys across databases), ' \
                         'volatile_dependencies (edges into units that change far more often than the dependent), ' \
                         'undeclared_package_edges (edges that cross a package boundary the source package ' \
                         'never declared), and unresolvable_routes (routes whose controller has no unit or whose ' \
                         'action the controller does not have).',
            input_schema: {
              properties: {
                analysis: {
                  type: 'string',
                  enum: ToolResponseRenderer::GRAPH_ANALYSIS_SECTIONS + %w[all],
                  description: 'Which analysis to return. Default: all'
                },
                limit: { type: 'integer',
                         description: "Limit results per section (default: #{DEFAULT_GRAPH_ANALYSIS_LIMIT})" },
                offset: { type: 'integer', description: 'Skip this many results per section (default: 0)' }
              }
            }
          ) do |server_context:, analysis: nil, limit: nil, offset: nil|
            limit = coerce_int.call(limit) || DEFAULT_GRAPH_ANALYSIS_LIMIT
            offset = coerce_int.call(offset)
            data = reader.graph_analysis
            section = analysis || 'all'
            effective_offset = offset || 0

            result = section == 'all' ? data.dup : { section => data[section] || [], 'stats' => data['stats'] }
            sections = section == 'all' ? ToolResponseRenderer::GRAPH_ANALYSIS_SECTIONS : [section]
            sections.each { |key| paginate.call(result, key, limit, effective_offset) }

            respond.call(renderer.render(:graph_analysis, result))
          end
        end

        def define_domain_clusters_tool(server, reader, respond, renderer)
          coerce = method(:coerce_array)
          coerce_int = method(:coerce_integer)
          cap_members = method(:cap_cluster_members)
          default_limit = method(:domain_clusters_default_limit)
          default_member_limit = method(:domain_clusters_default_member_limit)
          server.define_tool(
            name: 'domain_clusters',
            description: 'Group code units into semantic domains by namespace and graph connectivity. ' \
                         'Returns clusters with hub nodes, entry points, boundary edges, and type breakdowns. ' \
                         'Clusters come largest first and are paged: `limit` clusters per call ' \
                         "(default: #{domain_clusters_default_limit}), `offset` to continue, " \
                         'and each cluster lists at most ' \
                         '`member_limit` members, entry points and boundary edges ' \
                         "(default: #{domain_clusters_default_member_limit}) " \
                         'with `members_omitted`, `entry_points_omitted` and ' \
                         '`boundary_edges_omitted` counting the rest. ' \
                         'Check `completeness.has_more` before treating the answer as every domain. ' \
                         'Useful for understanding architectural domains and blast radius.',
            input_schema: {
              properties: {
                min_size: {
                  type: 'integer',
                  description: 'Minimum units per cluster before merging into neighbors (default: 3)'
                },
                types: {
                  type: 'array', items: { type: 'string' },
                  description: 'Filter to these unit types (default: all). Example: ["model", "service", "job"]'
                },
                limit: {
                  type: 'integer',
                  description: "Maximum clusters to return (default: #{domain_clusters_default_limit})"
                },
                offset: { type: 'integer', description: 'Skip this many clusters (default: 0)' },
                member_limit: {
                  type: 'integer',
                  description: 'Maximum members, entry points and boundary edges listed per cluster ' \
                               "(default: #{domain_clusters_default_member_limit}). " \
                               'Raise it to read the rest of a large cluster.'
                }
              }
            }
          ) do |server_context:, min_size: nil, types: nil, limit: nil, offset: nil, member_limit: nil|
            min_size = coerce_int.call(min_size) || 3
            types = coerce.call(types)
            limit = coerce_int.call(limit) || default_limit.call
            offset = coerce_int.call(offset) || 0
            member_limit = coerce_int.call(member_limit) || default_member_limit.call

            all = reader.domain_clusters(min_size: min_size, types: types)
            page = all.drop(offset).first(limit).map do |cluster|
              cap_members.call(cluster, member_limit)
            end

            respond.call(
              renderer.render(
                :domain_clusters,
                { clusters: page, total: all.size, offset: offset, limit: limit,
                  completeness: SearchResults.page(total: all.size, offset: offset, returned: page.size) }
              )
            )
          end
        end

        def domain_clusters_default_limit
          positive_env_integer('WOODS_DOMAIN_CLUSTERS_LIMIT', DEFAULT_DOMAIN_CLUSTERS_LIMIT)
        end

        def domain_clusters_default_member_limit
          positive_env_integer('WOODS_DOMAIN_CLUSTERS_MEMBER_LIMIT', DEFAULT_DOMAIN_CLUSTERS_MEMBER_LIMIT)
        end

        def positive_env_integer(name, default)
          value = ENV.fetch(name, '').to_s.strip.to_i
          value.positive? ? value : default
        end

        CLUSTER_CAPPED_LISTS = %i[members entry_points boundary_edges].freeze
        private_constant :CLUSTER_CAPPED_LISTS

        # A copy of the cluster listing at most +member_limit+ members, entry
        # points and boundary edges. Each cut list gets a +<list>_omitted+
        # count; lists that fit carry no marker.
        def cap_cluster_members(cluster, member_limit)
          CLUSTER_CAPPED_LISTS.reduce(cluster) do |capped, key|
            list = capped[key]
            next capped if list.nil? || list.size <= member_limit

            capped.merge(key => list.first(member_limit), "#{key}_omitted": list.size - member_limit)
          end
        end

        def define_pagerank_tool(server, reader, respond, renderer)
          coerce = method(:coerce_array)
          coerce_int = method(:coerce_integer)
          server.define_tool(
            name: 'pagerank',
            description: 'Get PageRank importance scores for code units. ' \
                         'Higher scores indicate more structurally important nodes.',
            input_schema: {
              properties: {
                limit: { type: 'integer', description: 'Maximum results to return (default: 20)' },
                types: {
                  type: 'array', items: { type: 'string' },
                  description: 'Filter to these types'
                }
              }
            }
          ) do |server_context:, limit: nil, types: nil|
            types = coerce.call(types)
            limit = coerce_int.call(limit)
            scores = reader.dependency_graph.pagerank
            graph_data = reader.raw_graph_data
            nodes = graph_data['nodes'] || {}

            type_set = types&.to_set

            ranked = scores
                     .sort_by { |_id, score| -score }
                     .filter_map do |id, score|
                       node_type = nodes.dig(id, 'type')
                       next if type_set && !type_set.include?(node_type)

                       { identifier: id, type: node_type, score: score.round(6) }
                     end

            effective_limit = limit || 20
            result = {
              # Documentation units score 0.0 without being ranked.
              total_nodes: reader.dependency_graph.structural_node_count,
              results: ranked.first(effective_limit)
            }
            result[:filtered_total] = ranked.size if type_set
            respond.call(renderer.render(:pagerank, result))
          end
        end

        def define_framework_tool(server, reader, respond, renderer)
          coerce_int = method(:coerce_integer)
          server.define_tool(
            name: 'framework',
            description: 'Search Rails framework source units by concept keyword. Matches against identifier, ' \
                         'source_code, and metadata of rails_source type units extracted from installed gems.',
            input_schema: {
              properties: {
                keyword: { type: 'string',
                           description: 'Concept keyword to search for (e.g. "ActiveRecord", "routing", "callbacks")' },
                limit: { type: 'integer', description: 'Maximum results (default: 20)' }
              },
              required: ['keyword']
            }
          ) do |keyword:, server_context:, limit: nil|
            limit = coerce_int.call(limit)
            results = reader.framework_sources(keyword, limit: limit || 20)
            respond.call(renderer.render(:framework, {
                                           keyword: keyword,
                                           result_count: results.size,
                                           results: results
                                         }))
          end
        end

        def define_recent_changes_tool(server, reader, respond, renderer)
          coerce = method(:coerce_array)
          coerce_int = method(:coerce_integer)
          server.define_tool(
            name: 'recent_changes',
            description: 'List recently modified code units sorted by git last_modified timestamp. ' \
                         'Returns the most recently changed units first.',
            input_schema: {
              properties: {
                limit: { type: 'integer', description: 'Maximum results (default: 10)' },
                types: {
                  type: 'array', items: { type: 'string' },
                  description: 'Filter to these types: model, controller, service, job, mailer, etc.'
                }
              }
            }
          ) do |server_context:, limit: nil, types: nil|
            types = coerce.call(types)
            limit = coerce_int.call(limit)
            results = reader.recent_changes(limit: limit || 10, types: types)
            payload = { result_count: results.size, results: results }
            # Without Git facts the list is short or empty for a reason that
            # has nothing to do with what changed; say so in the answer.
            git = Woods::GitEnrichmentSummary.from_manifest(reader.manifest)
            if %w[unavailable degraded].include?(git['state'])
              payload[:notice] = "Git facts are #{git['state']} for this index" \
                                 "#{" (#{git['reason']})" if git['reason']}: units without recorded history are " \
                                 'not listed, so a short or empty list does not mean nothing changed. ' \
                                 'woods_status reports index.git_enrichment.'
            end
            respond.call(renderer.render(:recent_changes, payload))
          end
        end

        def define_reload_tool(server, reader, respond, respond_err, retriever_reloader, bootstrap_state)
          server.define_tool(
            name: 'reload',
            description: 'Reload extraction data from disk. Use after re-running extraction or woods:embed to pick ' \
                         'up changes without restarting the server. Refreshes the JSON index (manifest, dependency ' \
                         'graph, unit cache) AND re-hydrates the retriever\'s in-memory vector/metadata/graph ' \
                         'stores from the latest dumps. The refresh is transactional (build-then-swap): candidate ' \
                         'stores are built off-side, and on any failure nothing is swapped — the previous ' \
                         'generation keeps being served and a degraded_index error names it. Durable backends ' \
                         '(pgvector, Qdrant) are auto-refreshed externally — their counts in the response reflect ' \
                         'the read-through state.',
            input_schema: { type: 'object', properties: {} }
          ) do |server_context:|
            # An awaiting server judges the generation the reload adopted
            # before the answer describes it (see IndexWait).
            index_wait = server.instance_variable_get(:@woods_index_wait)
            if retriever_reloader
              counts = begin
                retriever_reloader.call(reader)
              rescue Woods::MCP::ReloadDegraded => e
                reason = Woods::IndexFile.failure_summary(e)
                bootstrap_state&.record_reload_failure(generation: e.generation, stores: e.stores, reason: reason)
                next respond_err.call(
                  "Reload failed; nothing was swapped. Generation #{e.generation} is still being served: " \
                  "#{reason} Fix the underlying store or index issue, then invoke reload again.",
                  code: :degraded_index,
                  tool: 'reload',
                  degraded: true,
                  phase: 'reload',
                  generation: e.generation,
                  stores: e.stores,
                  reason: reason
                )
              rescue StandardError => e
                # A foreign error from a custom reloader leaves the reader and
                # stores untouched too (the transaction is all-or-nothing), so
                # it maps to the same reload-phase degraded shape with best-
                # effort fields.
                generation = reader.loaded_generation || 0
                reason = Woods::IndexFile.failure_summary(e)
                bootstrap_state&.record_reload_failure(generation: generation,
                                                       stores: %w[vector metadata graph], reason: reason)
                next respond_err.call(
                  "Reload failed; nothing was swapped. Generation #{generation} is still being served: " \
                  "#{reason} Fix the underlying store or index issue, then invoke reload again.",
                  code: :degraded_index,
                  tool: 'reload',
                  degraded: true,
                  phase: 'reload',
                  generation: generation,
                  stores: %w[vector metadata graph],
                  reason: reason
                )
              end

              # Pinned, so the generation judged is the one the answer describes.
              reader.with_pinned_generation do
                manifest = reader.manifest
                refusal = index_wait&.mismatch_in(reader, manifest)
                next index_wait.mismatch_tool_response('reload', refusal) if refusal

                payload = {
                  reloaded: true,
                  extracted_at: manifest['extracted_at'],
                  total_units: manifest['total_units'],
                  counts: manifest['counts'],
                  retriever: counts
                }
                respond.call(JSON.pretty_generate(payload))
              end
            else
              reader.with_exclusive_reload do |manifest|
                refusal = index_wait&.mismatch_in(reader, manifest)
                next index_wait.mismatch_tool_response('reload', refusal) if refusal

                payload = {
                  reloaded: true,
                  extracted_at: manifest['extracted_at'],
                  total_units: manifest['total_units'],
                  counts: manifest['counts']
                }
                respond.call(JSON.pretty_generate(payload))
              end
            end
          end
        end

        def define_retrieve_tool(server, retriever, respond, respond_err, bootstrap_state = nil, hydration = nil)
          coerce_int = method(:coerce_integer)
          coerce = method(:coerce_array)
          stale_check = method(:stale_index_result?)
          build_retrieve = method(:build_retrieve_response)
          degraded_response = method(:degraded_retrieval_response)
          corpus_status = method(:retriever_corpus_status)
          warming_response = method(:hydration_warming_response)
          retrieval_mode = retriever.respond_to?(:mode) ? retriever.mode : :semantic
          server.define_tool(
            name: 'codebase_retrieve',
            description: 'Ranked retrieval: relevant code units for a natural-language question. ' \
                         'Example: codebase_retrieve("how does billing work?") returns ranked source context. ' \
                         'Returns a token-budgeted context string ready to paste into a prompt. ' \
                         'Use `search` for exact name/pattern matching; use this for conceptual questions. ' \
                         'Uses configured embeddings (default semantic or WOODS_RETRIEVAL_MODE=hybrid_ltr), ' \
                         'or explicit WOODS_RETRIEVAL_MODE=lexical over extraction units. ' \
                         'By default excludes test_mapping (~33% of a typical index) and test_support units so ' \
                         'spec and helper filenames do not dominate semantic rank; pass ' \
                         'types: ["test_mapping", "test_support"] to opt back in. ' \
                         'Documentation units (type doc, chunked by heading section) are included unless ' \
                         'retrieve_documentation is off; pass types: ["doc"] to ask for them alone. ' \
                         'Parameter: use `budget` for the token budget (not `limit` — that means result count ' \
                         'on sibling tools, and mapping it here would silently produce a near-empty response). ' \
                         'While the startup cache warm-up outlasts its wait, lexical mode answers a non-error ' \
                         '`warming` result (data.status, retryable) with no sources: retry it.',
            input_schema: {
              properties: {
                query: { type: 'string',
                         description: 'Natural language question (e.g. "How does user authentication work?")' },
                budget: { type: 'integer',
                          description: 'Token budget for context assembly ' \
                                       '(configured max_context_tokens; otherwise 3800 in hybrid_ltr mode or 8000).' },
                evidence: { type: 'string', enum: %w[full compact outline],
                            description: 'Explicit complete spans or API outline within each ranked unit; ' \
                                         'default full retains existing output.' },
                types: {
                  type: 'array', items: { type: 'string' },
                  description: 'Restrict results to these unit types (model, controller, service, job, mailer, ' \
                               'rails_source, test_mapping, test_support, etc.). Overrides the default ' \
                               'test_mapping and test_support exclusion. ' \
                               'Lexical mode and explicit package/path scopes filter before limits ' \
                               'and omit the global rank table. ' \
                               'In semantic mode, when the unfiltered top-K has no requested type, the retriever ' \
                               'falls back to rank-within-type over the available vectors. ' \
                               'The response appends a "Type rank ' \
                               'context" table with per-type: source, rank in unfiltered top-K, global_k, ' \
                               'total_of_type (retrieval metadata records, not structural or embedded units). ' \
                               'Read source to tell the cases apart: in_top_k (strong match), ' \
                               'within_type_fallback (weak match surfaced by the fallback), outside_top_k ' \
                               '(retrieval metadata has this type but other requested types filled the result), ' \
                               'absent ' \
                               '(zero retrieval metadata records of this type; structural units may still exist).'
                },
                packages: { type: 'array', items: { type: 'string' },
                            description: 'Exact published nearest package owners. OR within the list; ' \
                                         'AND with paths and type eligibility.' },
                source_paths: { type: 'array', items: { type: 'string' },
                                description: 'Application-relative directory prefixes. Scope applies before ' \
                                             'candidate limits; graph expansion stays inside it.' },
                exclude_types: {
                  type: 'array', items: { type: 'string' },
                  description: 'Additional types to exclude on top of the default test_mapping and ' \
                               'test_support exclusion.'
                }
              },
              required: ['query']
            }
          ) do |query:, server_context:, budget: nil, limit: nil, types: nil, exclude_types: nil,
                packages: nil, source_paths: nil, evidence: 'full'|
            # `limit` isn't declared in the schema but clients still send it
            # because sibling tools (search, recent_changes, pagerank) use
            # `limit` as a result count. Mapping it to `budget` here would
            # silently produce a near-empty response (limit: 10 → 10-token
            # budget). Surface a helpful typed error instead.
            unless limit.nil?
              next respond_err.call(
                'codebase_retrieve uses `budget` (token budget, configured default), not `limit`. ' \
                '`limit` is the result-count parameter on sibling tools (search, recent_changes, pagerank). ' \
                "Pass `budget: #{coerce_int.call(limit)}` if you meant a #{coerce_int.call(limit)}-token context, " \
                'or drop the kwarg entirely for the configured default.',
                code: :unsupported_argument,
                tool: 'codebase_retrieve',
                argument: 'limit',
                hint: 'Use `budget:` for tokens. Retrieval does not cap by result count — the token budget ' \
                      'governs how many ranked units fit in the returned context.'
              )
            end

            begin
              Retrieval::SourceEvidence.validate_mode!(evidence)
            rescue ArgumentError => e
              next respond_err.call(e.message, code: :unsupported_argument, tool: 'codebase_retrieve',
                                               argument: 'evidence')
            end
            budget = coerce_int.call(budget)
            types = coerce.call(types)
            exclude_types = coerce.call(exclude_types)
            # M6: a hydration failure at boot left the in-memory stores
            # empty. Every query would come back as a clean empty result —
            # indistinguishable from "no matches" — so surface the degraded
            # state as typed metadata instead of answering with nothing.
            if bootstrap_state&.hydration_failed?
              failures = bootstrap_state.hydration_failures
              next degraded_response.call(
                respond_err,
                reason: failures.values.map { |e| Woods::IndexFile.reported_failure(e) }.join('; '),
                stores: failures.keys.map(&:to_s),
                phase: 'boot'
              )
            end
            if retriever
              corpus = corpus_status.call(retriever, include_types: false)
              if corpus && corpus[:state] == 'empty'
                next respond_err.call(
                  'Semantic retrieval has no vectors or retrieval metadata. The structural index may still be ready. ' \
                  'Run `woods:embed` in the application environment and reload the index, or use ' \
                  'explicit `WOODS_RETRIEVAL_MODE=lexical` and restart for retrieval without embeddings. ' \
                  'Use `search` and `lookup` for structural discovery.',
                  code: :empty_index, tool: 'codebase_retrieve', corpus: corpus
                )
              end
              begin
                scope_options = if Retrieval::Scope.requested?(packages: packages, source_paths: source_paths)
                                  { packages: packages, source_paths: source_paths }
                                else
                                  {}
                                end
                scope_options[:evidence] = evidence unless evidence == 'full'
                result = retriever.retrieve(
                  query,
                  budget: budget || (retriever.respond_to?(:default_budget) ? retriever.default_budget : 8000),
                  types: types,
                  exclude_types: exclude_types, **scope_options
                )
                bootstrap_state&.recover_provider!
              rescue Woods::MCP::Hydration::Warming
                next warming_response.call(hydration, 'codebase_retrieve')
              rescue Retrieval::Scope::InvalidScopeError => e
                next respond_err.call(e.message, code: :unsupported_argument, tool: 'codebase_retrieve',
                                                 argument: 'scope')
              rescue Woods::InvalidQueryError => e
                next respond_err.call(e.message, code: :unsupported_argument, tool: 'codebase_retrieve',
                                                 argument: 'query')
              rescue Woods::Retriever::StoreError => e
                # M8: a metadata-store failure mid-query must not surface as
                # a raw raise through the tool boundary (or as the misleading
                # :absent / empty answers the retriever used to produce).
                next degraded_response.call(
                  respond_err,
                  reason: e.message,
                  stores: [e.store],
                  phase: 'query', mode: retrieval_mode
                )
              end
              if stale_check.call(result)
                next respond_err.call(
                  'The vector index appears stale: matches were found but their source data is ' \
                  'missing (likely a deleted or renamed unit). Re-run `woods:embed` (or ' \
                  '`woods:embed_incremental`) to refresh the index, then retry.',
                  code: :stale_index,
                  tool: 'codebase_retrieve'
                )
              end
              build_retrieve.call(result, evidence, respond)
            else
              respond_err.call(
                'Semantic search is disabled — no embedding provider is configured. ' \
                'To enable: set OPENAI_API_KEY, or run Ollama locally ' \
                '(brew install ollama && ollama serve && ollama pull nomic-embed-text). ' \
                'For ranked discovery with no embeddings, set WOODS_RETRIEVAL_MODE=lexical in the MCP process ' \
                'environment and restart the server. See docs/RETRIEVAL_GUIDE.md#embedding-free-lexical-retrieval. ' \
                'Use the `search` tool for pattern-based matching in the meantime.',
                code: :not_configured,
                config_key: 'embedding_provider',
                doc_link: 'docs/RETRIEVAL_GUIDE.md#configuring-retrieval',
                tool: 'codebase_retrieve'
              )
            end
          end
        end

        # The answer to a call past the hydration wait cap whose cache is
        # still being built by the warm-up (see {Hydration}). Deliberately not
        # an error: nothing failed and nothing is degraded; the answer is not
        # ready yet. It carries no sources, so it can never pass for an empty
        # match, and says so in its text for clients that read only text.
        #
        # @param hydration [Hydration, nil]
        # @param tool [String]
        # @return [MCP::Tool::Response]
        def hydration_warming_response(hydration, tool)
          status = hydration&.to_h || { state: 'warming' }
          message = 'Not answered yet: Woods is still warming its retrieval corpus after startup. ' \
                    'This is not an empty result and nothing failed. Retry this call; the retry waits for ' \
                    'the warm-up again. search, lookup and the structural tools answer now; ' \
                    'woods_status reports hydration.state.'
          data = { status: 'warming', retryable: true, retry_after_seconds: HYDRATION_RETRY_AFTER_SECONDS,
                   tool: tool, hydration: status }
          ::MCP::Tool::Response.new(
            [{ type: 'text', text: message }],
            structured_content: { text: message, data: data },
            meta: { hydration: 'warming', retryable: true, retry_after_seconds: HYDRATION_RETRY_AFTER_SECONDS }
          )
        end

        # Detect a stale vector index: candidates matched the query but every
        # one of them pointed at a unit the metadata store no longer has
        # (deleted/renamed since the last embed). Distinguishes that case
        # from a genuine "no matches" so the tool can say what happened
        # instead of returning near-empty context as clean success.
        #
        # @param result [Woods::Retriever::RetrievalResult] (or a test double
        #   with the same shape — +trace+ may be absent/nil on older doubles)
        # @return [Boolean]
        def stale_index_result?(result)
          trace = result.respond_to?(:trace) ? result.trace : nil
          return false unless trace

          trace.ranked_count.to_i.positive? &&
            trace.skipped_missing_metadata.to_i.positive? &&
            Array(result.sources).empty?
        end

        def build_retrieve_response(result, evidence, respond)
          stale_skipped = partial_stale_candidates(result)
          applied_scope = result.respond_to?(:applied_scope) ? result.applied_scope : nil
          return respond.call(result.context) if evidence == 'full' && !applied_scope && stale_skipped.zero?

          data = { applied_scope: applied_scope, sources: result.sources }
          meta = { applied_scope: applied_scope }
          if stale_skipped.positive?
            data[:stale_candidates_skipped] = stale_skipped
            meta[:stale_candidates_skipped] = stale_skipped
          end
          ::MCP::Tool::Response.new(
            [{ type: 'text', text: result.context }],
            structured_content: { text: result.context, data: data },
            meta: meta
          )
        end

        def partial_stale_candidates(result)
          trace = result.respond_to?(:trace) ? result.trace : nil
          return 0 unless trace

          trace.skipped_missing_metadata.to_i
        end

        # Typed degraded-metadata response for codebase_retrieve (M6/M8). A
        # degraded retriever must never answer with a clean empty result: the
        # response is a tool error carrying the machine-readable degraded
        # marker, which stores are affected, and the underlying reason.
        #
        # @param respond_err [Method] the tool error-response builder
        # @param reason [String] human-readable failure summary
        # @param stores [Array<String>] affected store component names
        # @param phase [String] 'boot' (hydration failure) or 'query'
        #   (store failure at query time)
        # @return [MCP::Tool::Response]
        def degraded_retrieval_response(respond_err, reason:, stores:, phase:, mode: :semantic)
          if mode == :lexical
            return respond_err.call(
              "Lexical retrieval is degraded: #{reason}. No partial lexical snapshot was served. " \
              'Inspect woods_status and repair or re-extract the published index, then retry.',
              code: :degraded_index, tool: 'codebase_retrieve', degraded: true,
              phase: phase, stores: stores, reason: reason, mode: 'lexical'
            )
          end

          respond_err.call(
            "Semantic search is degraded: #{reason}. The affected store(s) return no data, so " \
            'queries would come back empty — this is NOT "no results". ' \
            'Run `woods_status` for the bootstrap report, re-run `woods:embed` if the index is stale, ' \
            'and restart the server once the store is loadable.',
            code: :degraded_index,
            tool: 'codebase_retrieve',
            degraded: true,
            phase: phase,
            stores: stores,
            reason: reason
          )
        end

        def define_trace_flow_tool(server, reader, respond, respond_err, renderer)
          require_relative '../flow_assembler'
          require_relative '../flow_document'
          require_relative '../dependency_graph'
          coerce_int = method(:coerce_integer)
          load_precomputed = method(:load_precomputed_flow)
          ref_label = method(:indexed_ref_label)

          server.define_tool(
            name: 'trace_flow',
            description: 'Trace a source-derived flow from an exact indexed unit, optionally scoped by #method. ' \
                         'Receiverless local calls may remain unexpanded; this is not proof of runtime execution.',
            input_schema: {
              properties: {
                entry_point: {
                  type: 'string',
                  description: 'Exact UnitIdentifier, optionally followed by #method (e.g., UsersController#create ' \
                               'or CheckoutService#order), or a model callback event: Post@create, ' \
                               'Post@after_commit(create) or Post@after_commit. Bare names identify units, including ' \
                               'factories; a bare method name does not locate its owning class. ' \
                               'Use search and lookup first.'
                },
                depth: {
                  type: 'integer',
                  description: 'Maximum call depth to trace (default: 3)'
                }
              },
              required: ['entry_point']
            }
          ) do |entry_point:, server_context:, depth: nil|
            requested_depth = coerce_int.call(depth)
            max_depth = requested_depth || 3
            entry_unit = Woods::FlowAssembler.model_event(entry_point)&.first || entry_point.split('#', 2).first
            unless reader.find_unit(entry_unit)
              suggestions = reader.suggest_identifiers(entry_unit)
              next respond_err.call(
                IdentifierSuggestions.append('Flow entry unit not found; ' \
                                             'use search and lookup to select an indexed unit.',
                                             suggestions),
                code: :not_found, tool: 'trace_flow', entry_point: entry_point, suggestions: suggestions
              )
            end

            # Prefer the precomputed flow JSON written by FlowPrecomputer during
            # extraction (gated on `config.precompute_flows`) when no explicit
            # depth override was requested or it matches the requested depth —
            # avoiding re-parsing source on every request while honoring
            # explicit depth overrides.
            precomputed = load_precomputed.call(reader.payload_dir, entry_point)
            flow_doc = precomputed if precomputed && (requested_depth.nil? || precomputed.max_depth == requested_depth)
            flow_doc ||= begin
              graph = reader.dependency_graph
              assembler = Woods::FlowAssembler.new(graph: graph, extracted_dir: reader.payload_dir.to_s)
              assembler.assemble(entry_point, max_depth: max_depth)
            end

            respond.call(renderer.render(:trace_flow, flow_doc.to_h, indexed_ref: ref_label.call(reader)))
          rescue StandardError => e
            # Emit an MCP error so clients can detect the failure and
            # surface it, rather than wrapping the error payload in a
            # successful response — consistent with session_trace and
            # codebase_retrieve.
            if ToolContract.artifact_error?(e)
              next respond_err.call(
                'trace_flow could not read a required Index artifact.',
                code: :corrupt_artifact,
                tool: 'trace_flow'
              )
            end

            respond_err.call(
              "trace_flow failed: #{Woods::IndexFile.failure_detail(e)}",
              code: :internal_error,
              data: { entry_point: entry_point, exception: e.class.name }
            )
          end
        end

        def define_session_trace_tool(server, reader, respond, respond_err)
          coerce_int = method(:coerce_integer)
          server.define_tool(
            name: 'session_trace',
            description: 'Assemble context from a browser session trace (requires session tracer middleware)',
            input_schema: {
              properties: {
                session_id: { type: 'string', description: 'Session ID to trace' },
                budget: { type: 'integer', description: 'Max token budget (default: 8000)' },
                depth: { type: 'integer', description: 'Dependency resolution depth (default: 1)' }
              },
              required: ['session_id']
            }
          ) do |session_id:, server_context:, budget: nil, depth: nil|
            budget = coerce_int.call(budget)
            depth = coerce_int.call(depth)
            store = Woods.configuration.session_store
            unless store
              next respond_err.call(
                'Session tracer is not configured. ' \
                'Assign `session_store` (FileStore, RedisStore, or SolidCacheStore) ' \
                'and set `session_tracer_enabled = true` in Woods.configure.',
                code: :not_configured,
                config_key: 'session_store',
                doc_link: 'docs/MCP_TOOL_COOKBOOK.md#conditional-tools--wiring',
                tool: 'session_trace'
              )
            end

            require_relative '../session_tracer/session_flow_assembler'

            assembler = Woods::SessionTracer::SessionFlowAssembler.new(
              store: store, reader: reader
            )
            doc = assembler.assemble(session_id, budget: budget || 8000, depth: depth || 1)
            respond.call(doc.to_markdown)
          rescue Woods::SessionTracer::AmbiguousUnitError => e
            respond_err.call(e.message, code: :ambiguous_identity, tool: 'session_trace',
                                        identifier: e.identifier, types: e.types)
          rescue StandardError => e
            respond_err.call(
              "Session trace failed: #{Woods::IndexFile.failure_detail(e)}",
              code: :internal_error,
              tool: 'session_trace',
              session_id: session_id
            )
          end
        end

        # @param index_dir [String] the served index directory: the pipeline
        #   tools lock it and write into it
        def define_operator_tools(server, operator, respond, respond_err, op_missing, task_store, index_dir)
          define_pipeline_extract_tool(server, operator, respond, respond_err, op_missing, task_store, index_dir)
          define_pipeline_embed_tool(server, operator, respond, respond_err, op_missing, task_store, index_dir)
          define_pipeline_status_tool(server, operator, respond, respond_err, op_missing)
          define_pipeline_diagnose_tool(server, operator, respond, respond_err, op_missing)
          define_pipeline_repair_tool(server, operator, respond, respond_err, op_missing)
        end

        def define_feedback_tools(server, feedback_store, respond, _respond_err, fb_missing)
          define_retrieval_rate_tool(server, feedback_store, respond, fb_missing)
          define_retrieval_report_gap_tool(server, feedback_store, respond, fb_missing)
          define_retrieval_explain_tool(server, feedback_store, respond, fb_missing)
          define_retrieval_suggest_tool(server, feedback_store, respond, fb_missing)
        end

        def define_pipeline_extract_tool(server, operator, respond, respond_err, op_missing, task_store, index_dir)
          cooldown = method(:cooldown_error)
          server.define_tool(
            name: 'pipeline_extract',
            description: 'Trigger a codebase extraction pipeline run. Checks rate limits before proceeding.',
            input_schema: {
              properties: {
                incremental: { type: 'boolean', description: 'Run incremental extraction (default: false)' },
                changed_files: {
                  type: 'array',
                  items: { type: 'string' },
                  description: 'Required when incremental is true: repo-relative paths of changed files ' \
                               '(the MCP server has no git context to compute them itself).'
                }
              }
            }
          ) do |server_context:, incremental: nil, changed_files: nil|
            next op_missing.call('pipeline_extract') unless operator

            # Incremental extraction re-extracts only the units affected by
            # the given files. The MCP server has no git-diff context (unlike
            # the rake task, which derives them from CHANGED_FILES / CI env),
            # so an empty list would re-extract nothing while still bumping
            # the manifest timestamp — a silent no-op reporting success.
            # Require the caller to supply the changed files explicitly.
            files = Array(changed_files).map(&:to_s).reject(&:empty?)
            if incremental && files.empty?
              next respond_err.call(
                'Incremental extraction requires a non-empty changed_files list. ' \
                'Pass the changed paths, or run `rake woods:incremental` which derives them from git.',
                code: :invalid_params,
                tool: 'pipeline_extract'
              )
            end

            guard = operator[:pipeline_guard]
            if (blocked = cooldown.call(guard, :extraction, 'pipeline_extract'))
              next blocked
            end

            build_extraction_runner = lambda do |output_dir|
              lambda do
                # exe/woods-mcp deliberately loads no extraction machinery, so
                # Woods::Extractor is not defined in a standalone index-server
                # process. Resolve it here, the same lazy require Woods.extract!
                # uses — otherwise every pipeline_extract run dies in the
                # background with NameError.
                require_relative '../extractor' unless defined?(Woods::Extractor)
                extractor = Woods::Extractor.new(output_dir: output_dir)
                incremental ? extractor.extract_changed(files) : extractor.extract_all
                extractor.raise_on_publication_failure!
              end
            end

            next Woods::MCP::Server.send(
              :start_pipeline_run,
              kind: :extraction, tool: 'pipeline_extract', index_dir: index_dir,
              task_store: task_store, respond: respond, respond_err: respond_err,
              runner_builder: build_extraction_runner,
              started: -> { guard&.record!(:extraction) },
              started_message: 'Extraction pipeline started in background thread'
            )
          end
        end

        # The same lock every other writer against this index uses
        # ({Woods::Coordination::PipelineLock.for_index}; see CLAUDE.md,
        # "writers serialize on PipelineLock").
        #
        # @param output_dir [String, Pathname] index directory
        # @return [Woods::Coordination::PipelineLock]
        def build_extraction_lock(output_dir)
          require_relative '../coordination/pipeline_lock'
          require_relative '../coordination/lock_heartbeat'

          Woods::Coordination::PipelineLock.for_index(output_dir)
        end

        # Poll for the lock until {PIPELINE_LOCK_WAIT} elapses. Monotonic, so
        # a clock adjustment mid-wait cannot stretch or shrink the window.
        #
        # @param lock [Woods::Coordination::PipelineLock]
        # @return [Boolean] whether the lock was acquired
        def acquire_lock_briefly(lock)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + PIPELINE_LOCK_WAIT
          acquired = lock.acquire(guard_wait: Woods::Coordination::PipelineLock.guard_wait_until(deadline))
          until acquired || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            sleep 0.1
            acquired = lock.acquire(guard_wait: Woods::Coordination::PipelineLock.guard_wait_until(deadline))
          end
          acquired
        end

        # Build the cooldown-gate error for pipeline_extract/pipeline_embed,
        # or nil when the operation may proceed.
        #
        # `PipelineGuard#allow?` fails closed on state it cannot verify
        # (corrupt or permission-denied), which reads identically to a
        # genuine, elapsing cooldown from the boolean alone. Reporting
        # `:rate_limited, retry_after_seconds: 300` for state that will
        # never resolve on its own is the inaccurate public metadata this
        # closes — `PipelineGuard#state_status` distinguishes why, and the
        # tool error now says so.
        #
        # @param guard [Woods::Operator::PipelineGuard, nil]
        # @param operation [Symbol] :extraction or :embedding
        # @param tool [String] tool name, for the error payload
        # @return [MCP::Tool::Response, nil]
        def cooldown_error(guard, operation, tool)
          return nil unless guard
          return nil if guard.allow?(operation)

          case guard.state_status(operation)
          when :corrupt
            error_response(cooldown_corrupt_message(guard), code: :cooldown_state_corrupt, tool: tool)
          when :state_dir_refused
            error_response(COOLDOWN_STATE_DIR_REFUSED, code: :cooldown_state_dir_refused, tool: tool)
          when :permission_denied
            error_response(
              'Pipeline cooldown state is unreadable (permission denied), so the cooldown cannot be verified. ' \
              'Check the operator state directory permissions.',
              code: :cooldown_state_unreadable, tool: tool
            )
          else
            error_response(
              "#{operation == :extraction ? 'Extraction' : 'Embedding'} is rate-limited. Try again later.",
              code: :rate_limited, tool: tool, retry_after_seconds: 300
            )
          end
        end

        # A guard whose state directory is a link (or not a directory) can be
        # neither read nor repaired: Woods never writes through it.
        COOLDOWN_STATE_DIR_REFUSED = 'Pipeline cooldown state directory is a link or not a directory, so Woods ' \
                                     'will not read or write it. Give the pipeline guard a real directory as its ' \
                                     'state_dir, or replace the link with the directory it points to.'
        private_constant :COOLDOWN_STATE_DIR_REFUSED

        # `pipeline_repair`'s `reset_cooldowns` action deletes state by key: it
        # clears one operation's unparseable timestamp, but cannot act on a
        # file it cannot parse, which has to be replaced or removed directly.
        def cooldown_corrupt_message(guard)
          if guard.state_status == :corrupt
            'Pipeline cooldown state is corrupt, so the cooldown cannot be verified. ' \
              'Inspect and replace (or remove) pipeline_guard.json in the operator state directory.'
          else
            'Pipeline cooldown state for this operation is unreadable, so the cooldown cannot be verified. ' \
              "Run pipeline_repair's reset_cooldowns action to clear it."
          end
        end

        def define_pipeline_embed_tool(server, operator, respond, respond_err, op_missing, task_store, index_dir)
          cooldown = method(:cooldown_error)
          server.define_tool(
            name: 'pipeline_embed',
            description: 'Trigger embedding generation for extracted units. Checks rate limits before proceeding.',
            input_schema: {
              properties: {
                incremental: { type: 'boolean', description: 'Embed only new/changed units (default: false)' }
              }
            }
          ) do |server_context:, incremental: nil|
            next op_missing.call('pipeline_embed') unless operator

            guard = operator[:pipeline_guard]
            if (blocked = cooldown.call(guard, :embedding, 'pipeline_embed'))
              next blocked
            end

            build_embed_runner = lambda do |output_dir|
              lambda do
                # Share the rake-task wiring so the MCP path picks up the
                # provider-tuned TextPreparer + token-aware chunker. Without
                # this, MCP-triggered embedding still hit Ollama's "input
                # length exceeds context length" error after the rake path
                # was fixed in PR #70.
                indexer = Woods::Tasks.build_embed_indexer(output_dir: output_dir)
                incremental ? indexer.index_incremental : indexer.index_all
              end
            end

            next Woods::MCP::Server.send(
              :start_pipeline_run,
              kind: :embedding, tool: 'pipeline_embed', index_dir: index_dir,
              task_store: task_store, respond: respond, respond_err: respond_err,
              runner_builder: build_embed_runner,
              started: -> { guard&.record!(:embedding) },
              started_message: 'Embedding pipeline started in background thread'
            )
          end
        end

        # Claim the in-process pipeline slot, take the cross-process writer
        # lock, and hand the run off to a background thread.
        #
        # Owns the entire window between {pipeline_start} and the hand-off.
        # Before this existed, ANY raise inside that window skipped
        # {pipeline_finish} for the life of the process, so every later call
        # answered `already_running` and only a restart cleared it (MCP-3).
        # `PipelineLock#acquire` rescues only `Errno::EEXIST` and opens/creates
        # files, so an index directory this process cannot write — the
        # documented Docker deployment mounts the index into a host-side
        # server — raises `SystemCallError` out of {acquire_lock_briefly}
        # rather than returning false. That escaping error also reached
        # {ToolContract} as a nested SystemCallError and came back as
        # `corrupt_artifact` ("An Index artifact is unavailable or malformed"),
        # a misdiagnosis of a permissions failure. Both are closed here, with
        # the same handoff-flag shape {run_pipeline_in_background} uses one
        # layer down (L6).
        #
        # Cross-PROCESS serialization (#170): {pipeline_start} only guards this
        # process; the rake writers and the watch daemon serialize on the
        # on-disk PipelineLock, and an unlocked MCP run was free to rewrite the
        # index under any of them with the loser's work silently discarded. The
        # wait is short and the failure explicit — an MCP tool must not sit on
        # a lock queue for minutes the way `woods:extract` does.
        #
        # The lock domain and the write target are one directory: the index
        # this server serves. Locking `config.output_dir` instead let a server
        # started on another index take a lock no writer of the served index
        # contends with, while its runner wrote wherever the configuration
        # pointed. Both now come from +index_dir+.
        #
        # @param kind [Symbol] :extraction or :embedding
        # @param tool [String] tool name, for the error payloads
        # @param index_dir [String, Pathname] the served index directory
        # @param runner_builder [Proc] called with that directory; returns the
        #   runner lambda {run_pipeline_in_background} executes
        # @return [Hash, MCP::Tool::Response]
        def start_pipeline_run(kind:, tool:, index_dir:, task_store:, respond:, respond_err:, runner_builder:,
                               started:, started_message:)
          # Claim the slot BEFORE recording to the guard. Otherwise a refused
          # "already running" request still resets the cooldown clock and
          # blocks the next legitimate attempt for the full window.
          unless pipeline_start(kind)
            return respond_err.call(
              "#{PIPELINE_LABELS.fetch(kind)} pipeline is already running. Wait for it to complete.",
              code: :already_running,
              tool: tool
            )
          end

          handed_off = false
          held_lock = nil
          begin
            output_dir = index_dir.to_s
            lock = build_extraction_lock(output_dir)
            unless acquire_lock_briefly(lock)
              return respond_err.call(
                'Another writer holds the extraction lock (a rake task or the watch daemon ' \
                'is writing this index). Try again shortly.',
                code: :locked,
                tool: tool
              )
            end

            held_lock = lock

            # Built before the flag flips: a runner_builder that raises must
            # still release the lock and the slot on the way out.
            runner = runner_builder.call(output_dir)

            # From here the background hand-off owns both the on-disk lock and
            # the in-process slot: run_pipeline_in_background releases them on
            # every one of its own paths.
            handed_off = true
            run_pipeline_in_background(
              kind: kind, tool: tool, lock: lock, task_store: task_store,
              respond: respond, respond_err: respond_err, runner: runner,
              started: started, started_message: started_message
            )
          rescue SystemCallError => e
            lock_file = "#{Woods::Coordination::PipelineLock::INDEX_WRITER_NAME}.lock"
            respond_err.call(
              'The index directory\'s writer lock could not be taken — this is a filesystem ' \
              "permissions problem, not a corrupt index (#{Woods::IndexFile.failure_summary(e, on: lock_file)}). " \
              'Make the index ' \
              'directory writable by this process, then invoke the tool again.',
              code: :lock_unwritable,
              tool: tool,
              exception: e.class.name
            )
          ensure
            unless handed_off
              held_lock&.release
              pipeline_finish(kind)
            end
          end
        end

        # Run a pipeline on a background thread and answer the caller.
        #
        # Both pipeline tools reached this point with the same shape: a lock
        # they may or may not hold, a runner lambda, and the need to answer
        # immediately because a full run takes minutes. What differs now is
        # *how* they answer.
        #
        # When the client declared the Tasks extension, the answer is a durable
        # `CreateTaskResult`. That is the whole point of the extension here: the
        # handle outlives this process, so a client that disconnects mid-run can
        # reconnect and still learn whether extraction succeeded — and if the
        # process dies, {Tasks::Store} resolves the orphaned record to `failed`
        # instead of leaving an agent polling a run that no longer exists.
        #
        # When it did not, the answer is exactly what it always was. The spec is
        # explicit that a task must never go to a client that did not opt in:
        # such a client would read the handle as the final result and report a
        # completed run that had not started.
        #
        # @param kind [Symbol] :extraction or :embedding, for the in-process lock
        # @param tool [String] tool name, for the task record and error text
        # @param lock [Woods::Coordination::PipelineLock, nil]
        # @param task_store [Tasks::Store, nil] nil disables the task path
        # @param respond [Method] the text-response builder
        # @param runner [Proc] the actual work
        # @param started_message [String] legacy fire-and-forget message
        # @return [Hash, MCP::Tool::Response]
        def run_pipeline_in_background(kind:, tool:, lock:, task_store:, respond:, respond_err:, runner:, started:,
                                       started_message:)
          # Ownership of the on-disk lock transfers to the background thread
          # the moment Thread.new succeeds — its ensure releases it when the
          # run finishes. Before that point (guard failures, started hook),
          # THIS method owns the lock and must release it on the way out
          # (L6): only SystemCallError/IOError are answered as a response, so a
          # guard bug raising anything else used to leak the on-disk lock
          # and block every later writer until the stale window expired.
          # Either way a task record minted before the handoff is failed.
          handoff = false
          begin
            task = create_pipeline_task(task_store, tool)
            started.call

            Thread.new do
              # Heartbeat, like the rake writers: a full run on a large host can
              # outlive the lock's stale window, and an untouched lock would be
              # retired by the next contender mid-run — recreating the two-writer
              # clobber.
              if lock
                Woods::Coordination::LockHeartbeat.run(lock) { runner.call }
              else
                runner.call
              end
              task_store&.complete!(task.id, result: pipeline_task_result(tool)) if task
            rescue StandardError, ScriptError => e
              # ScriptError (SyntaxError, LoadError) is not a StandardError, and
              # +runner.call+ can lazily +require_relative+ the extractor — a
              # half-typed file must degrade this background thread, not kill it
              # silently while the task record sits at "working" until pid-death
              # (see the "rescue ScriptError anywhere a reload can happen" rule).
              logger = defined?(Rails) ? Rails.logger : Logger.new($stderr)
              logger.error("[Woods] Pipeline #{kind} failed: #{Woods::IndexFile.reported_failure(e)}")
              # Recording the failure is the half that was missing: previously the
              # error reached a log the agent cannot read, and the tool had
              # already reported success.
              task_store&.fail!(task.id, message: Woods::IndexFile.failure_summary(e)) if task
            rescue Exception => e # rubocop:disable Lint/RescueException -- record the terminal state, then let the thread die with it
              # Neither a StandardError nor a ScriptError (NoMemoryError, a
              # custom Exception subclass): the thread is going to die with it
              # either way, but an opted-in task record used to stay "working"
              # with its slot and lock already released (F11).
              task_store&.fail!(task.id, message: Woods::IndexFile.failure_summary(e)) if task
              raise
            ensure
              lock&.release
              Woods::MCP::Server.send(:pipeline_finish, kind)
            end
            handoff = true

            return Tasks::Extension.create_task_result(task) if task

            respond.call(JSON.pretty_generate({ status: 'started', message: started_message }))
          rescue SystemCallError, IOError => e
            abandon_pipeline_task(task_store, task, e) unless handoff
            respond_err.call(
              'The task could not be durably recorded, so the pipeline was not started.',
              code: :task_store_unavailable,
              tool: tool,
              exception: e.class.name
            )
          rescue Exception => e # rubocop:disable Lint/RescueException -- record the terminal state, then re-raise unchanged
            # A record minted before the `started` hook (or Thread.new) raised
            # has no thread to finish it, and its producer is this live
            # process, so orphan detection would leave it `working` forever.
            abandon_pipeline_task(task_store, task, e) unless handoff
            raise
          ensure
            unless handoff
              lock&.release
              Woods::MCP::Server.send(:pipeline_finish, kind)
            end
          end
        end

        # Fail a task record that no background thread took ownership of.
        #
        # Best effort: a store that cannot record the failure must not replace
        # the exception that stopped the start, so its own error is only logged.
        #
        # @param task_store [Tasks::Store, nil]
        # @param task [Tasks::Store::Task, nil] nil when no record was minted
        # @param error [Exception] what stopped the pipeline from starting
        # @return [void]
        def abandon_pipeline_task(task_store, task, error)
          return unless task_store && task

          task_store.fail!(task.id, message: "The pipeline did not start: #{Woods::IndexFile.failure_summary(error)}")
        rescue StandardError => e
          logger = defined?(Rails) ? Rails.logger : Logger.new($stderr)
          logger.error("[Woods] Could not record task #{task.id} as failed: #{Woods::IndexFile.failure_summary(e)}")
        end

        # Mint a task record, or return nil to take the legacy path.
        #
        # Nil only when the client did not opt in. Once a client opts in, task
        # durability is part of the response contract; a write failure propagates
        # to {run_pipeline_in_background}, which fails closed before work starts.
        #
        # @return [Tasks::Store::Task, nil]
        def create_pipeline_task(task_store, tool)
          return nil unless task_store && Tasks::RequestCapture.tasks_requested?

          task_store.create!(tool: tool)
        end

        # What `tasks/get` hands back on success — shaped like the synchronous
        # tool result the caller would have received had it waited.
        def pipeline_task_result(tool)
          {
            'content' => [{ 'type' => 'text', 'text' => "#{tool} completed successfully." }],
            'isError' => false
          }
        end

        # Acquire a pipeline-kind lock atomically. Returns false when
        # another thread is already running that kind of pipeline (so the
        # caller can refuse the new request instead of racing the running
        # pipeline). Module-level state — a single MCP server process
        # serializes its own pipelines.
        def pipeline_start(kind)
          # @pipeline_mutex / @pipeline_in_flight are initialized eagerly in
          # the module body — no lazy `||=` here, which would race under the
          # concurrent HTTP transport.
          @pipeline_mutex.synchronize do
            return false if @pipeline_in_flight[kind]

            @pipeline_in_flight[kind] = true
            true
          end
        end

        def pipeline_finish(kind)
          @pipeline_mutex.synchronize { @pipeline_in_flight.delete(kind) }
        end

        def define_pipeline_status_tool(server, operator, respond, respond_err, op_missing)
          server.define_tool(
            name: 'pipeline_status',
            description: 'Get the current pipeline status: last extraction time, unit counts, staleness.',
            input_schema: { type: 'object', properties: {} }
          ) do |server_context:|
            next op_missing.call('pipeline_status') unless operator

            reporter = operator[:status_reporter]
            unless reporter
              next respond_err.call(
                'Status reporter is not configured.',
                code: :not_configured,
                config_key: 'operator.status_reporter',
                tool: 'pipeline_status'
              )
            end

            status = reporter.report
            respond.call(JSON.pretty_generate(status))
          end
        end

        def define_pipeline_diagnose_tool(server, operator, respond, respond_err, op_missing)
          server.define_tool(
            name: 'pipeline_diagnose',
            description: 'Classify a recent pipeline error and suggest remediation.',
            input_schema: {
              properties: {
                error_class: { type: 'string', description: 'Error class name (e.g. "Timeout::Error")' },
                error_message: { type: 'string', description: 'Error message' }
              },
              required: %w[error_class error_message]
            }
          ) do |error_class:, error_message:, server_context:|
            next op_missing.call('pipeline_diagnose') unless operator

            escalator = operator[:error_escalator]
            unless escalator
              next respond_err.call(
                'Error escalator is not configured.',
                code: :not_configured,
                config_key: 'operator.error_escalator',
                tool: 'pipeline_diagnose'
              )
            end

            # Pass the client-supplied class name so class-keyed patterns
            # (Timeout, Net::, Errno::ENOENT, …) match — a bare
            # StandardError would classify everything as :unknown.
            error = StandardError.new(error_message)
            result = escalator.classify(error, class_name: error_class)
            result[:original_class] = error_class
            respond.call(JSON.pretty_generate(result))
          end
        end

        def define_pipeline_repair_tool(server, operator, respond, respond_err, op_missing)
          server.define_tool(
            name: 'pipeline_repair',
            description: 'Attempt to repair pipeline state: clear stale locks, reset rate limits.',
            input_schema: {
              properties: {
                action: {
                  type: 'string',
                  enum: %w[clear_locks reset_cooldowns],
                  description: 'Repair action to perform'
                }
              },
              required: ['action']
            }
          ) do |action:, server_context:|
            next op_missing.call('pipeline_repair') unless operator

            case action
            when 'clear_locks'
              lock = operator[:pipeline_lock]
              if lock
                outcome = lock.retire_stale
                case outcome
                when :cleared
                  respond.call(JSON.pretty_generate({ repaired: true, action: 'clear_locks', outcome: 'cleared' }))
                when :missing
                  respond_err.call(
                    'No pipeline lock exists; nothing was repaired.',
                    code: :lock_missing, tool: 'pipeline_repair', action: action, repaired: false
                  )
                when :not_stale
                  respond_err.call(
                    'The pipeline lock is active and was not cleared.',
                    code: :lock_active, tool: 'pipeline_repair', action: action, repaired: false
                  )
                end
              else
                respond_err.call(
                  'Pipeline lock is not configured.',
                  code: :not_configured,
                  config_key: 'operator.pipeline_lock',
                  tool: 'pipeline_repair'
                )
              end
            when 'reset_cooldowns'
              guard = operator[:pipeline_guard]
              if guard.nil?
                respond_err.call(
                  'Pipeline guard is not configured.',
                  code: :not_configured,
                  config_key: 'operator.pipeline_guard',
                  tool: 'pipeline_repair'
                )
              elsif guard.state_status == :state_dir_refused
                respond_err.call(COOLDOWN_STATE_DIR_REFUSED, code: :cooldown_state_dir_refused,
                                                             tool: 'pipeline_repair', action: action, repaired: false)
              elsif guard.reset!(:all)
                respond.call(JSON.pretty_generate({ repaired: true, action: action, outcome: 'reset' }))
              else
                respond_err.call(
                  'No pipeline cooldown state exists; nothing was repaired.',
                  code: :cooldown_state_missing, tool: 'pipeline_repair', action: action, repaired: false
                )
              end
            else
              respond_err.call(
                "Unknown repair action: #{action}",
                code: :unsupported_argument,
                tool: 'pipeline_repair',
                argument: 'action',
                value: action,
                allowed: %w[clear_locks reset_cooldowns]
              )
            end
          end
        end

        def define_retrieval_rate_tool(server, feedback_store, respond, fb_missing)
          coerce_int = method(:coerce_integer)
          server.define_tool(
            name: 'retrieval_rate',
            description: 'Record a quality rating for a retrieval result (1-5 scale).',
            input_schema: {
              properties: {
                query: { type: 'string', description: 'The query that was used' },
                score: { type: 'integer', description: 'Rating 1-5' },
                comment: { type: 'string', description: 'Optional comment' }
              },
              required: %w[query score]
            }
          ) do |query:, score:, server_context:, comment: nil|
            next fb_missing.call('retrieval_rate') unless feedback_store

            score = coerce_int.call(score)
            feedback_store.record_rating(query: query, score: score, comment: comment)
            respond.call(JSON.pretty_generate({ recorded: true, type: 'rating', query: query, score: score }))
          end
        end

        def define_retrieval_report_gap_tool(server, feedback_store, respond, fb_missing)
          server.define_tool(
            name: 'retrieval_report_gap',
            description: 'Report a missing unit that should have appeared in retrieval results.',
            input_schema: {
              properties: {
                query: { type: 'string', description: 'The query that had poor results' },
                missing_unit: { type: 'string', description: 'Identifier of the expected unit' },
                unit_type: { type: 'string', description: 'Type of the missing unit (model, service, etc.)' }
              },
              required: %w[query missing_unit unit_type]
            }
          ) do |query:, missing_unit:, unit_type:, server_context:|
            next fb_missing.call('retrieval_report_gap') unless feedback_store

            feedback_store.record_gap(query: query, missing_unit: missing_unit, unit_type: unit_type)
            respond.call(JSON.pretty_generate({
                                                recorded: true,
                                                type: 'gap',
                                                missing_unit: missing_unit
                                              }))
          end
        end

        def define_retrieval_explain_tool(server, feedback_store, respond, fb_missing)
          server.define_tool(
            name: 'retrieval_explain',
            description: 'Get feedback statistics: average score, total ratings, gap count.',
            input_schema: { type: 'object', properties: {} }
          ) do |server_context:|
            next fb_missing.call('retrieval_explain') unless feedback_store

            ratings = feedback_store.ratings
            gaps = feedback_store.gaps
            respond.call(JSON.pretty_generate({
                                                total_ratings: ratings.size,
                                                average_score: feedback_store.average_score,
                                                total_gaps: gaps.size,
                                                recent_ratings: ratings.last(5),
                                                recent_gaps: gaps.last(5)
                                              }))
          end
        end

        def define_retrieval_suggest_tool(server, feedback_store, respond, fb_missing)
          server.define_tool(
            name: 'retrieval_suggest',
            description: 'Analyze feedback to suggest improvements: detect patterns in low scores and missing units.',
            input_schema: { type: 'object', properties: {} }
          ) do |server_context:|
            next fb_missing.call('retrieval_suggest') unless feedback_store

            require_relative '../feedback/gap_detector'
            detector = Woods::Feedback::GapDetector.new(feedback_store: feedback_store)
            issues = detector.detect
            respond.call(JSON.pretty_generate({
                                                issues_found: issues.size,
                                                issues: issues
                                              }))
          end
        end

        # Always registered: Mermaid for one unit from the published index (woods#826).
        def define_diagram_tool(server, reader, router, respond, respond_err)
          server.define_tool(
            name: 'diagram',
            description: DiagramTool::DESCRIPTION,
            input_schema: DiagramTool.schema
          ) do |server_context:, **arguments|
            result = DiagramTool.call(reader, router.current_index_dir, **arguments)
            data = DiagramTool.data(result)
            next respond.call(result.text, data: data) if result.drawn?

            respond_err.call(DiagramTool.refusal_message(result), code: :over_budget, tool: DiagramTool::NAME, **data)
          rescue Woods::Diagrams::InvalidRequest => e
            respond_err.call(e.message, code: :invalid_params, tool: DiagramTool::NAME)
          rescue Woods::Diagrams::UnitNotFound => e
            suggestions = reader.suggest_identifiers(arguments[:identifier])
            respond_err.call(
              IdentifierSuggestions.append("#{e.message}; use search and lookup to select an indexed unit.",
                                           suggestions),
              code: :not_found, tool: DiagramTool::NAME, suggestions: suggestions
            )
          rescue StandardError => e
            raise unless ToolContract.artifact_error?(e)

            respond_err.call('diagram could not read a required Index artifact.', code: :corrupt_artifact,
                                                                                  tool: DiagramTool::NAME)
          end
        end

        def define_change_impact_tool(server, index_dir, respond, respond_err)
          server.define_tool(
            name: 'change_impact',
            description: 'Compare retained generations or plan exact typed focus roots. ' \
                         'Uses bounded published evidence, ' \
                         'with explicit unknowns; never proves complete impact or safety. ' \
                         'Returns shared Markdown, JSON ' \
                         'or Mermaid plus the complete versioned report. Does not save or share reports.',
            input_schema: ChangeImpact.schema
          ) do |server_context:, **arguments|
            text, data = ChangeImpact.call(index_dir, **arguments)
            respond.call(text, data: data)
          rescue ArgumentError => e
            respond_err.call(e.message, code: :invalid_params, tool: 'change_impact')
          end
        end

        def define_snapshot_tools(server, snapshot_store, respond, respond_err, snap_missing)
          define_list_snapshots_tool(server, snapshot_store, respond, snap_missing)
          define_snapshot_diff_tool(server, snapshot_store, respond, respond_err, snap_missing)
          define_unit_history_tool(server, snapshot_store, respond, snap_missing)
          define_snapshot_detail_tool(server, snapshot_store, respond, respond_err, snap_missing)
        end

        def define_list_snapshots_tool(server, snapshot_store, respond, snap_missing)
          coerce_int = method(:coerce_integer)
          server.define_tool(
            name: 'list_snapshots',
            description: 'List temporal snapshots of past extraction runs, optionally filtered by branch.',
            input_schema: {
              properties: {
                limit: { type: 'integer', description: 'Maximum results (default: 20)' },
                branch: { type: 'string', description: 'Filter to this branch name' }
              }
            }
          ) do |server_context:, limit: nil, branch: nil|
            next snap_missing.call('list_snapshots') unless snapshot_store

            limit = coerce_int.call(limit)
            results = snapshot_store.list(limit: limit || 20, branch: branch)
            respond.call(JSON.pretty_generate({ snapshot_count: results.size, snapshots: results }))
          end
        end

        def define_snapshot_diff_tool(server, snapshot_store, respond, respond_err, snap_missing)
          server.define_tool(
            name: 'snapshot_diff',
            description: 'Compare two extraction snapshots by git SHA. ' \
                         'Returns lists of added, modified, and deleted units.',
            input_schema: {
              properties: {
                sha_a: { type: 'string', description: 'Git SHA of the "before" snapshot' },
                sha_b: { type: 'string', description: 'Git SHA of the "after" snapshot' }
              },
              required: %w[sha_a sha_b]
            }
          ) do |sha_a:, sha_b:, server_context:|
            next snap_missing.call('snapshot_diff') unless snapshot_store

            unless [sha_a, sha_b].all? { |sha| sha.match?(/\A[0-9a-f]+\z/i) }
              next respond_err.call('Snapshot SHAs must be hexadecimal identifiers from list_snapshots.',
                                    code: :invalid_params, tool: 'snapshot_diff')
            end
            sha_a = sha_a.downcase
            sha_b = sha_b.downcase
            unless snapshot_store.find(sha_a) && snapshot_store.find(sha_b)
              next respond_err.call('One or both snapshots were not found; use list_snapshots for available SHAs.',
                                    code: :not_found, tool: 'snapshot_diff')
            end

            result = snapshot_store.diff(sha_a, sha_b)
            respond.call(JSON.pretty_generate({
                                                sha_a: sha_a, sha_b: sha_b,
                                                added: result[:added].size,
                                                modified: result[:modified].size,
                                                deleted: result[:deleted].size,
                                                details: result
                                              }))
          end
        end

        def define_unit_history_tool(server, snapshot_store, respond, snap_missing)
          coerce_int = method(:coerce_integer)
          server.define_tool(
            name: 'unit_history',
            description: 'Show the history of a single unit across extraction snapshots. Tracks when source changed.',
            input_schema: {
              properties: {
                identifier: { type: 'string', description: 'Unit identifier (e.g. "User", "PostsController")' },
                limit: { type: 'integer', description: 'Maximum entries (default: 20)' }
              },
              required: ['identifier']
            }
          ) do |identifier:, server_context:, limit: nil|
            next snap_missing.call('unit_history') unless snapshot_store

            limit = coerce_int.call(limit)
            entries = snapshot_store.unit_history(identifier, limit: limit || 20)
            respond.call(JSON.pretty_generate({
                                                identifier: identifier,
                                                versions: entries.size,
                                                history: entries
                                              }))
          end
        end

        def define_snapshot_detail_tool(server, snapshot_store, respond, respond_err, snap_missing)
          server.define_tool(
            name: 'snapshot_detail',
            description: 'Get full metadata for a specific extraction snapshot by git SHA.',
            input_schema: {
              properties: {
                git_sha: { type: 'string', description: 'Git SHA of the snapshot' }
              },
              required: ['git_sha']
            }
          ) do |git_sha:, server_context:|
            next snap_missing.call('snapshot_detail') unless snapshot_store

            git_sha = git_sha.downcase
            snapshot = snapshot_store.find(git_sha)
            if snapshot
              respond.call(JSON.pretty_generate(snapshot))
            else
              respond_err.call(
                "Snapshot not found for git SHA: #{git_sha}",
                code: :not_found,
                tool: 'snapshot_detail',
                git_sha: git_sha,
                hint: 'Use `list_snapshots` to see available SHAs.'
              )
            end
          end
        end

        def define_notion_sync_tool(server, reader, index_dir, respond, respond_err)
          server.define_tool(
            name: 'notion_sync',
            description: 'Deprecated: use the Markdown export (woods:markdown). ' \
                         'Sync extracted codebase data (Data Models + Columns) to Notion databases. ' \
                         'Requires notion_api_token and notion_database_ids to be configured.',
            input_schema: {
              type: 'object',
              properties: {}
            }
          ) do |server_context:|
            Woods::Deprecation.warn_once(
              :notion_sync_tool,
              'The notion_sync MCP tool is deprecated and will be removed in Woods 3.0. ' \
              'Use the Markdown export instead: woods:markdown (see docs/MARKDOWN_EXPORT.md).'
            )
            config = Woods.configuration
            # Mirror notion_wired? (which gates registration) and the
            # Exporter via the shared resolver: a non-blank NOTION_API_TOKEN
            # env var satisfies the token requirement (reading config alone
            # rejected ENV-only hosts even though the tool was registered for
            # them), while a blank env var is treated as absent.
            if Woods.resolve_notion_token(config).nil?
              next respond_err.call(
                'notion_api_token is not configured. Set it in Woods.configure or via the NOTION_API_TOKEN env var.',
                code: :not_configured,
                config_key: 'notion_api_token',
                doc_link: 'docs/NOTION_INTEGRATION.md',
                tool: 'notion_sync'
              )
            end

            if (config.notion_database_ids || {}).empty?
              next respond_err.call(
                'notion_database_ids is not configured. Set it in Woods.configure.',
                code: :not_configured,
                config_key: 'notion_database_ids',
                doc_link: 'docs/NOTION_INTEGRATION.md',
                tool: 'notion_sync'
              )
            end

            require_relative '../notion/exporter'
            exporter = Woods::Notion::Exporter.new(index_dir: index_dir, reader: reader)
            stats = exporter.sync_all

            errors = stats[:errors]
            listed = errors.first(10)
            landed = stats[:data_models].to_i + stats[:columns].to_i + stats[:skipped].to_i
            completeness = SearchResults.sync_outcome(
              error_count: stats[:error_count] || errors.size, listed: listed.size, landed: landed
            )
            result = {
              synced: completeness[:reason] != 'nothing_synced',
              data_models: stats[:data_models],
              columns: stats[:columns],
              completeness: completeness,
              errors: listed
            }
            if completeness[:status] != 'complete'
              result[:partial] = true
              result[:hint] = 'Fix the listed errors and re-run notion_sync; pages that synced are kept.'
            end

            respond.call(JSON.pretty_generate(result))
          rescue StandardError => e
            respond_err.call(
              "Notion sync failed: #{Woods::IndexFile.failure_detail(e)}",
              code: :api_error,
              tool: 'notion_sync'
            )
          end
        end

        def build_resource_templates
          [
            ::MCP::ResourceTemplate.new(
              uri_template: 'codebase://unit/{identifier}',
              name: 'unit',
              description: 'Look up a single code unit by identifier',
              mime_type: 'application/json'
            ),
            ::MCP::ResourceTemplate.new(
              uri_template: 'codebase://type/{type}',
              name: 'units-by-type',
              description: 'List all code units of a given type (e.g. model, controller, service)',
              mime_type: 'application/json'
            )
          ]
        end

        def build_resources
          [
            ::MCP::Resource.new(
              uri: 'codebase://manifest',
              name: 'manifest',
              description: 'Extraction manifest with version info, unit counts, and git metadata',
              mime_type: 'application/json'
            ),
            ::MCP::Resource.new(
              uri: 'codebase://graph',
              name: 'dependency-graph',
              description: 'Full dependency graph with nodes, edges, and type index',
              mime_type: 'application/json'
            )
          ]
        end

        def define_woods_status_tool(server, reader, retriever, router, bootstrap_state, hydration, respond,
                                     index_wait = nil)
          served_identities = index_wait&.served_identities ||
                              ServedIdentity::LaunchSnapshot.new(index_dir: router.current_index_dir)
          server.define_tool(
            name: 'woods_status',
            description: 'Diagnose whether the Woods index and server are healthy. Leads with identity: the ' \
                         "index's checkout root, branch, generation and writer build, client_matches (whether that " \
                         "is the client's checkout), identity.warnings and any build mismatch with this server. " \
                         'Before the first index is published (--await-index) index.state is awaiting_index and ' \
                         'every other tool answers a retryable building result. ' \
                         'Returns extraction metadata ' \
                         '(last run, unit counts, git SHA, staleness in seconds), retriever/embedding configuration, ' \
                         'bootstrap state (hydrated / degraded / not_configured + reason), cache hydration ' \
                         '(hydration.state: warming / ready / failed + error), and feature flags. ' \
                         'Top-level `ready` describes structural index availability. ' \
                         'index.git_enrichment says whether Git facts are trustworthy: state (available, degraded, ' \
                         'unavailable, unknown), a stable reason, ' \
                         'coverage by unit and refreshed versus retained facts. ' \
                         'Semantic corpus diagnostics report local vector/metadata record counts separately; ' \
                         'unknown counts are null, and nonempty counts do not prove complete embedding coverage. ' \
                         'Includes source-content freshness; ' \
                         'quick scans have a 250ms budget, explicit deep scans have 5s. ' \
                         'Incomplete evidence is unknown. Call this first on cold connect. ' \
                         '`worktrees` counts the other linked checkouts by state; ' \
                         'pass worktrees: "list" for each entry.',
            input_schema: { type: 'object', properties: {
              source_check: { type: 'string', enum: %w[quick deep], default: 'quick',
                              description: 'Bounded source content verification: quick (250ms) or deep (5s).' },
              worktrees: { type: 'string', enum: WORKTREES_MODES, default: 'summary',
                           description: 'Linked checkouts: summary (counts by state of those other than the ' \
                                        'served one), list (one entry per checkout, served one included), or none.' }
            } }
          ) do |server_context:, source_check: 'quick', worktrees: 'summary'|
            _ = server_context
            route = Thread.current[WorktreeRouting::THREAD_KEY]
            wait = index_wait if index_wait && (route.nil? || index_wait.launch_reader?(route.reader))
            status = if wait&.phase == :building
                       Woods::MCP::Server.awaiting_status(wait, retriever, router.current_index_dir, bootstrap_state,
                                                          served_identities)
                     else
                       Woods::MCP::Server.build_status(
                         reader: reader, retriever: retriever, index_dir: router.current_index_dir,
                         bootstrap_state: bootstrap_state, source_check: source_check,
                         served_identities: served_identities
                       )
                     end
            Woods::MCP::Server.add_wait_findings(status, wait, router.current_reader) if wait
            section = Woods::MCP::Server.worktrees_section(router, worktrees)
            status[:worktrees] = section if section
            status[:hydration] = hydration.to_h
            respond.call(JSON.pretty_generate(status))
          end
        end

        public

        # Values of woods_status's `worktrees` argument.
        WORKTREES_MODES = %w[summary list none].freeze

        # Every `state` {#worktree_status_entry} produces. The summary always
        # carries each one (zero when absent) so its shape is fixed.
        WORKTREE_STATES = %w[indexed unextracted missing unreadable].freeze

        # The `worktrees` section of woods_status for +mode+, or nil to omit it.
        #
        # - `summary` (default): `{ scope:, count:, by_state: }` over the linked
        #   checkouts other than the one this call describes (the launch index,
        #   or the `root` the call named), which the rest of the report already
        #   covers. Its size does not grow with the number of checkouts.
        # - `list`: {#worktrees_status}, every checkout including the served one.
        # - `none`: omitted.
        #
        # @param router [Woods::MCP::WorktreeRouting::Router]
        # @param mode [String] one of {WORKTREES_MODES}
        # @return [Hash, Array<Hash>, nil]
        def worktrees_section(router, mode)
          case mode.to_s
          when 'none' then nil
          when 'list' then worktrees_status(router)
          else worktrees_summary(router)
          end
        end

        # Counts of the linked checkouts other than the served one, by state.
        # Nil when the server cannot route, as {#worktrees_status} is.
        #
        # @param router [Woods::MCP::WorktreeRouting::Router]
        # @return [Hash, nil]
        def worktrees_summary(router)
          entries = router.entries
          return nil if entries.empty?

          others = entries.reject { |entry| router.served?(entry) }
          states = others.map { |entry| worktree_status_entry(router, entry)[:state] }
          by_state = WORKTREE_STATES.to_h { |state| [state.to_sym, 0] }
          states.each { |state| by_state[state.to_sym] = by_state.fetch(state.to_sym, 0) + 1 }
          { scope: 'other_checkouts', count: others.size, by_state: by_state }
        end

        # The linked worktrees `root` may name, each with the state of its
        # index, so an agent can see what it can route to before it calls.
        # Omitted (nil) when the server cannot route, so a server outside a
        # repository reports exactly what it always did.
        #
        # @param router [Woods::MCP::WorktreeRouting::Router]
        # @return [Array<Hash>, nil]
        def worktrees_status(router)
          entries = router.entries
          return nil if entries.empty?

          entries.map { |entry| worktree_status_entry(router, entry) }
        end

        # Build the woods_status payload. Exposed at module level so specs (and future
        # entry points) can assemble the same shape without
        # reaching through the MCP::Server internals.
        #
        # +features.embedding_model+ / +features.embedding_provider+ /
        # +features.vector_store+ prefer the ResolvedConfig captured at embed time
        # (+bootstrap_state.resolved_config+, which is read back from +woods.json+)
        # over +Woods.configuration+, whose defaults can contradict the actual
        # provider in use. Without this, operators debugging "wrong provider" see
        # status claiming +embedding_model: "text-embedding-3-small"+ next to
        # +embedding_provider: "ollama"+ and reasonably distrust every field.
        def build_status(reader:, retriever:, index_dir:, bootstrap_state: nil, source_check: 'quick',
                         served_identities: nil)
          # Pin the generation across the whole payload. Without this the
          # manifest can be read at generation N and `generation_fields` then
          # report N+1 — a status report that describes counts from one index
          # while announcing the number of another, which is precisely the
          # confusion this tool exists to resolve.
          unless reader.respond_to?(:with_pinned_generation)
            return build_status_payload(reader, retriever, index_dir, bootstrap_state, source_check, served_identities)
          end

          reader.with_pinned_generation do
            build_status_payload(reader, retriever, index_dir, bootstrap_state, source_check, served_identities)
          end
        rescue Woods::Generation::InvalidMarker => e
          degraded_status(e, retriever, index_dir, bootstrap_state, served_identities)
        end

        # The bounded report for a published generation marker that cannot
        # identify a generation. Nothing is read from the index (no payload is
        # guessed from directory order), so every other tool keeps refusing
        # while this one says what to do.
        def degraded_status(error, retriever, index_dir, bootstrap_state, served_identities = nil)
          {
            identity: identity_section(index_dir, nil, nil, served_identities),
            ready: false,
            server: { name: 'woods', version: Woods::VERSION, index_dir: index_dir.to_s,
                      update: Woods::UpdateCheck.status_hash(background: true) },
            index: {
              state: 'unusable_publication',
              error_code: 'corrupt_artifact',
              diagnostic: "#{error.message}. Run woods:validate, then restore or rebuild the index.",
              counts: {},
              history: { state: 'unknown', reason: 'publication_unusable' },
              git_enrichment: { state: 'unknown', reason: 'publication_unusable' },
              incremental: { ready: false, status: 'needs full extraction (published generation marker is unusable)' }
            },
            retriever: { configured: !retriever.nil?, class: retriever&.class&.name },
            bootstrap: bootstrap_state&.to_h
          }
        end

        # The report of a server waiting for its first index (see
        # {IndexWait}): nothing is read from the index directory but the
        # launcher's bootstrap file, so a half-written first generation reads
        # as still building, never as a damaged publication.
        #
        # @return [Hash]
        def awaiting_status(index_wait, retriever, index_dir, bootstrap_state, served_identities = nil)
          {
            identity: identity_section(index_dir, nil, nil, served_identities),
            ready: false,
            server: { name: 'woods', version: Woods::VERSION, index_dir: index_dir.to_s,
                      update: Woods::UpdateCheck.status_hash(background: true) },
            index: index_wait.status,
            retriever: { configured: !retriever.nil?, class: retriever&.class&.name },
            bootstrap: bootstrap_state&.to_h
          }
        end

        # What an awaiting server adds to any `woods_status` report: the
        # refusal of a generation another checkout recorded, and the
        # capabilities only a restart adds.
        #
        # @param status [Hash]
        # @param index_wait [IndexWait]
        # @param reader [IndexReader] the launch reader, pinned by the caller
        # @return [Hash] +status+
        def add_wait_findings(status, index_wait, reader)
          refusal = begin
            index_wait.mismatch_for(reader) if index_wait.ready?
          rescue Woods::Generation::InvalidMarker
            nil
          end
          if refusal
            status[:ready] = false
            status[:refusal] = { error_code: 'index_checkout_mismatch', retryable: false, message: refusal }
          end
          restart = index_wait.restart_recommended
          status[:restart_recommended] = restart unless restart.empty?
          status
        end

        def build_status_payload(reader, retriever, index_dir, bootstrap_state, source_check, served_identities = nil)
          manifest = safe_manifest(reader)
          extracted_at = manifest && manifest['extracted_at']
          staleness = staleness_seconds(extracted_at)
          # Tolerate a nil Woods.configuration — specs that reset it between
          # runs can leave a transient nil window, and build_status should
          # still produce a readable payload during that window.
          config = Woods.configuration || Woods::Configuration.new
          resolved = bootstrap_state&.resolved_config

          {
            identity: identity_section(index_dir, manifest, reader, served_identities),
            ready: manifest && !manifest['counts'].to_h.empty?,
            server: {
              name: 'woods',
              version: Woods::VERSION,
              index_dir: index_dir.to_s,
              update: Woods::UpdateCheck.status_hash(background: true)
            },
            index: index_section(manifest, extracted_at, staleness, index_dir, reader, source_check),
            watch: watch_section(index_dir),
            supervision: index_dir ? Woods::Watch::SupervisionStatus.read(index_dir.to_s) : { records: [] },
            retriever: {
              configured: !retriever.nil?,
              class: retriever&.class&.name,
              **retriever_status_fields(retriever)
            },
            bootstrap: bootstrap_state&.to_h,
            features: retrieval_features(config, resolved, retriever)
          }
        end

        # Which checkout, branch, generation and build the report describes,
        # and whether that checkout is the client's: the launch's client
        # ({ServedIdentity.launch_client}), or the worktree a routed call
        # named as `root`.
        #
        # With a pinned +reader+, the generation comes from the reader's loaded
        # marker beside the +manifest+ it read, so a publication landing after
        # the pin cannot pair the new generation number with the old manifest.
        #
        # @return [Hash, nil]
        def identity_section(index_dir, manifest, reader = nil, served_identities = nil)
          return unless index_dir

          route = Thread.current[WorktreeRouting::THREAD_KEY]
          cwd = route.respond_to?(:root) ? route.root.to_s : nil
          snapshot = served_identities unless cwd
          if reader.respond_to?(:loaded_marker)
            ServedIdentity.pinned(
              index_dir,
              reader: reader, manifest: manifest, cwd: cwd, served_identities: snapshot
            ).to_h
          else
            ServedIdentity.read(index_dir, cwd: cwd, served_identities: snapshot).to_h
          end
        rescue StandardError => e
          { error: e.class.name }
        end

        private

        def worktree_status_entry(router, entry)
          base = { root: entry.root, index_dir: entry.index_dir, default: router.default?(entry) }
          reader = router.reader_if_indexed(entry)
          watch = worktree_watch_owner(entry.index_dir)
          unless reader
            state = File.directory?(entry.index_dir) ? 'unextracted' : 'missing'
            return base.merge(state: state, generation: nil, watch: watch)
          end

          manifest = safe_manifest(reader) || {}
          number = Woods::Generation.new(output_dir: entry.index_dir).current.number
          base.merge(state: 'indexed', generation: number.zero? ? nil : number,
                     git_branch: manifest['git_branch'], git_sha: manifest['git_sha'],
                     extracted_at: manifest['extracted_at'], watch: watch)
        rescue StandardError => e
          base.merge(state: 'unreadable', generation: nil, error: e.class.name)
        end

        # Who maintains a worktree's index: the watch daemon's pid and host
        # when it is alive.
        def worktree_watch_owner(index_dir)
          path = File.join(index_dir.to_s, Woods::Watch::Status::FILENAME)
          return { state: 'absent' } unless File.exist?(path)

          record = Woods::Watch::Status.new(output_dir: index_dir).report
          { state: record['state'], recorded_state: record['recorded_state'], alive: record['alive'],
            pid: record['pid'], host: record['host'] }
        rescue StandardError
          { state: 'absent' }
        end

        def retriever_status_fields(retriever)
          return { mode: 'lexical' } if retriever.respond_to?(:mode) && retriever.mode == :lexical

          fields = {}
          fields[:mode] = 'hybrid_ltr' if retriever.respond_to?(:mode) && retriever.mode == :hybrid_ltr
          corpus = retriever_corpus_status(retriever)
          fields[:corpus] = corpus if corpus
          fields
        end

        def retriever_corpus_status(retriever, include_types: true)
          return if retriever.respond_to?(:mode) && retriever.mode == :lexical

          retriever.corpus_status(include_types: include_types) if retriever.respond_to?(:corpus_status)
        end

        # Assemble the +index+ sub-hash of woods_status, including a staleness
        # gate that compares +manifest.git_sha+ against the current HEAD. The
        # manifest captures +git_sha+ / +gemfile_lock_sha+ / +schema_sha+ at
        # extraction time; until this change nothing compared them against the
        # live working tree, so an agent asking questions after 40 uncommitted
        # changes and an MCP restart silently got pre-change answers.
        #
        # +git_sha_matches_head+ is a tri-state:
        #   - true      — manifest.git_sha == current HEAD
        #   - false     — mismatch (stale)
        #   - nil       — couldn't resolve (not a git repo, git unavailable,
        #                 or manifest has no git_sha)
        #
        # When stale, +head_git_sha+ carries the live HEAD so operators can
        # diff directly. This is an observability signal, not a hard gate —
        # hard-refusing responses would be much more disruptive than a loudly-
        # visible staleness flag that agents can branch on.
        def index_section(manifest, extracted_at, staleness, index_dir, reader = nil, source_check = 'quick')
          base = {
            extracted_at: extracted_at,
            staleness_seconds: staleness,
            woods_version: manifest && manifest['woods_version'],
            rails_version: manifest && manifest['rails_version'],
            ruby_version: manifest && manifest['ruby_version'],
            total_units: manifest && manifest['total_units'],
            counts: (manifest && manifest['counts']) || {},
            git_sha: manifest && manifest['git_sha'],
            git_branch: manifest && manifest['git_branch'],
            gemfile_lock_sha: manifest && manifest['gemfile_lock_sha'],
            schema_sha: manifest && manifest['schema_sha']
          }

          base[:source_freshness] = if reader.respond_to?(:source_freshness)
                                      reader.source_freshness(mode: source_check)
                                    else
                                      { 'state' => 'unknown', 'reasons' => ['source_reader_unavailable'],
                                        'complete' => false }
                                    end
          base.merge!(generation_fields(index_dir, reader))
          base.merge!(retention_pin_fields(index_dir))
          base.merge!(working_tree_fields(index_dir))

          manifest_sha = manifest && manifest['git_sha']
          root = recorded_source_root(base[:source_freshness])
          head_sha = manifest_sha ? resolve_head_sha(root) : nil
          base[:history] = history_fields(manifest_sha, head_sha, root)
          base[:git_enrichment] = Woods::GitEnrichmentSummary.from_manifest(manifest)
          base[:incremental] = incremental_fields(index_dir, reader)
          return base unless head_sha

          base[:head_git_sha] = head_sha
          base[:git_sha_matches_head] = (manifest_sha == head_sha)
          base
        end

        # Whether the published index can take an incremental run, separately
        # from whether it is readable: an older index still serves every tool
        # while `woods:incremental` would refuse it. Omitted without an index
        # directory.
        #
        # @return [Hash, nil] `{ready:, status:}`, status being `ready` or
        #   `needs full extraction (<reason>)`
        def incremental_fields(index_dir, reader = nil)
          return unless index_dir

          result = if reader.respond_to?(:incremental_readiness)
                     reader.incremental_readiness
                   else
                     Woods::Resilience::IncrementalReadiness.new(index_dir: index_dir).call
                   end
          fields = { ready: result.ready?, status: result.to_s }
          fields[:cause] = result.cause if result.respond_to?(:cause) && result.cause
          fields
        end

        # Whether the Git-derived facts in the published index describe the
        # live HEAD. A HEAD move with no working-tree change leaves
        # +source_freshness+ current while history (blame, churn, recent
        # commits) is behind, so this is reported on its own.
        #
        # +state+ is +current+, +stale+ or +unknown+. Unknown is never stale:
        # a manifest without a usable sha, or a directory Git cannot resolve,
        # cannot be compared.
        #
        # @return [Hash]
        def history_fields(published_sha, head_sha, root)
          if published_sha.nil? || published_sha.to_s.empty?
            return { state: 'unknown', reason: 'published_sha_missing' }
          end
          if published_sha == Woods::GitProvenance::UNKNOWN
            return { state: 'unknown', reason: 'published_sha_unknown', published_sha: published_sha }
          end
          return { state: 'unknown', reason: unresolved_reason(root), published_sha: published_sha } unless head_sha
          return { state: 'current', published_sha: published_sha, head_sha: head_sha } if published_sha == head_sha

          { state: 'stale', reason: 'head_moved', published_sha: published_sha, head_sha: head_sha }
        end

        # The generation the index is published at.
        #
        # Every extraction mode that writes the *unit* index bumps this as its
        # last write, so it answers "has the index moved?" without comparing
        # timestamps — which `staleness_seconds` can't, since it measures
        # wall-clock age rather than whether anything changed.
        #
        # One carve-out: `woods:extract_framework` writes only `rails_source/`
        # and does not bump, so a framework re-extraction leaves this number
        # where it was. That is deliberate — framework sources are pinned by the
        # `Gemfile.lock`, reported separately above, and treating them as an
        # index generation would invalidate every reader's cache for data that
        # changes when dependencies do, not when the app does.
        #
        # @return [Hash]
        def generation_fields(index_dir, reader = nil)
          return {} unless index_dir

          marker = Woods::Generation.new(output_dir: index_dir).current
          return { generation: nil } if marker.number.zero?

          fields = { generation: marker.number,
                     generation_updated_at: marker.updated_at,
                     generation_reason: marker.reason }
          fields.merge(served_generation_fields(marker, reader))
        rescue StandardError
          {}
        end

        # Persistent retention pins (`woods:pin[N]`, #761), the generations
        # retention keeps beyond `WOODS_PAYLOAD_RETENTION` until released.
        #
        # Unreadable or malformed pin state is reported as unknown (`nil` with
        # the reason), never as an empty list: an empty list would claim no
        # review base is protected while retention itself fails closed.
        #
        # @param index_dir [String, Pathname, nil]
        # @return [Hash] `{retention_pins: [Integer]}`, or `{retention_pins: nil,
        #   retention_pins_error: String}`; empty without an index directory
        def retention_pin_fields(index_dir)
          return {} unless index_dir

          { retention_pins: Woods::GenerationPins.new(index_dir).pins }
        rescue StandardError => e
          { retention_pins: nil, retention_pins_error: Woods::IndexFile.failure_detail(e) }
        end

        # What the *reader* is actually serving, which is not always what is
        # published.
        #
        # `build_status` pins the reader so the manifest and counts above come
        # from one generation, but this method reads `generation.json` from
        # disk — so a publish landing mid-call would otherwise report a
        # generation number beside counts from the previous one, the exact
        # mismatch the pin is there to remove. When they differ, say so instead
        # of quietly picking one.
        def served_generation_fields(marker, reader)
          return {} unless reader.respond_to?(:loaded_generation)

          served = reader.loaded_generation
          return {} if served.nil? || served == marker.number

          { served_generation: served, generation_lag: marker.number - served }
        rescue StandardError
          {}
        end

        # Whether the working tree has uncommitted changes, and a fingerprint
        # of them.
        #
        # `git_sha_matches_head` only sees *committed* HEAD, so an agent
        # working through forty uncommitted edits could be told the index
        # matches HEAD while every answer described the tree before those
        # edits. `working_tree_dirty` is the fix for that.
        #
        # The fingerprint is a digest of `git status --porcelain` *as of this
        # call*. Nothing records the digest the index was built at, so it does
        # not answer "is this the same dirty state the index describes" — it
        # gives a caller a stable identity for the current dirty state, so two
        # of its own calls can be compared to detect the tree moving underneath
        # it. Pair it with `generation` to tell "tree changed, index followed"
        # from "tree changed, index has not caught up".
        #
        # @return [Hash]
        def working_tree_fields(index_dir)
          porcelain = resolve_working_tree_status(index_dir)
          return {} if porcelain.nil?

          { working_tree_dirty: !porcelain.empty?,
            working_tree_fingerprint: Digest::SHA256.hexdigest(porcelain)[0, 16] }
        end

        # `git status --porcelain` for the repo containing +index_dir+, or nil
        # when that can't be answered.
        #
        # capture3, not capture2e: stderr still must not reach the stdio
        # transport, but folding it into stdout makes any warning git emits on a
        # successful run — a stale index.lock notice, a detached-HEAD advisory,
        # `core.fsmonitor` chatter — part of the "porcelain" output. A clean tree
        # then reports dirty, and the fingerprint changes with the warning rather
        # than with the code.
        def resolve_working_tree_status(index_dir)
          return nil unless index_dir

          dir = index_dir.to_s
          return nil unless File.directory?(dir)

          output, _stderr, status = Open3.capture3(
            Woods::GitCommand::CHILD_ENV,
            'git', *Woods::GitCommand::SAFE_CONFIG_ARGS, '-C', dir, 'status', '--porcelain'
          )
          status.success? ? output : nil
        rescue StandardError
          nil
        end

        # The watch daemon's state, so an agent can branch on whether anything
        # is keeping this index current.
        #
        # Three states matter and they are not interchangeable: `running`
        # (current, or current within a debounce window), `degraded` (alive but
        # unable to update — the reason says why, and the index is frozen at a
        # known generation), and `stopped`/`absent` (nothing is maintaining
        # this index; fall back to whatever the last explicit run left). Two
        # more are derived at read time, since a dead daemon cannot amend its
        # own record: `stale` (older than `stale_after_seconds`) and `dead`
        # (same-host pid gone) and `unverified` (fresh foreign-host record this reader is not
        # opted in to trust). See {Woods::Watch::Status#report}.
        #
        # @return [Hash]
        def watch_section(index_dir)
          return { state: 'absent' } unless index_dir

          # `recorded_state` is whatever the daemon last wrote, and a `kill -9`'d
          # daemon leaves `running` behind forever. `state` is derived from the
          # liveness verdict at read time (`stale`, `dead`) so a reader that
          # branches on it alone cannot take a dead daemon for a live one;
          # `alive` and `recorded_state` keep both answers visible.
          # Parse first so an unreadable or refused file stays `absent`
          # (Status#read would soften it to a synthetic `stopped`). IndexFile
          # reads UTF-8 whatever the locale (the daemon's reasons contain em
          # dashes) and never through a symlink.
          status_name = Woods::Watch::Status::FILENAME
          Woods::IndexFile.parse_json(Woods::IndexFile.read(index_dir, status_name), status_name, expect: Hash)
          record = Woods::Watch::Status.new(output_dir: index_dir).report
          section = { state: record['state'], recorded_state: record['recorded_state'],
                      reason: record['reason'], generation: record['generation'],
                      pid: record['pid'], updated_at: record['updated_at'],
                      alive: record['alive'], stale_after_seconds: Woods::Watch::Status::STALE_AFTER,
                      last_action: record['last_action'], last_duration_ms: record['last_duration_ms'] }
          section.merge(watch_cycle_fields(record, index_dir))
        rescue StandardError
          { state: 'absent' }
        end

        # The extractor publishes generation.json before the daemon writes a
        # cycle's outcome. Name the published generation, whether the
        # record is behind it, and the cycle the daemon says is running, so a
        # reader never takes the previous cycle's record for the current one.
        #
        # @return [Hash]
        def watch_cycle_fields(record, index_dir)
          fields = {}
          fields[:cycle] = record['cycle'] if record['cycle']
          fields[:cycle_started_at] = record['cycle_started_at'] if record['cycle_started_at']
          published = Woods::Generation.new(output_dir: index_dir).current.number
          if published.positive? && record['generation'].is_a?(Integer)
            fields[:published_generation] = published
            fields[:status_behind] = record['generation'] < published
          end
          fields
        end

        # The application root the generation recorded when it captured source
        # inputs. It is the only root whose repository describes the index: the
        # index directory may sit inside an unrelated checkout.
        #
        # @return [String, nil]
        def recorded_source_root(freshness)
          root = freshness.is_a?(Hash) ? freshness['recorded_root'] : nil
          root.is_a?(String) && !root.empty? ? root : nil
        end

        def unresolved_reason(root)
          return 'root_not_recorded' unless root

          File.directory?(root) ? 'head_unresolved' : 'root_unreachable'
        end

        # Resolve the live HEAD SHA of the repository at the recorded
        # application +root+, through {Woods::GitProvenance} so a linked
        # worktree and +WOODS_GIT_DIR+ resolve as they do for extraction.
        # Returns nil when no root was recorded, it is not reachable from this
        # process, or git cannot resolve it; callers treat nil as "can't
        # compare" rather than "mismatch".
        #
        # GitProvenance captures stderr separately, so a warning on an
        # otherwise successful +rev-parse+ never lands in the value compared
        # against the manifest, and never reaches the MCP stdio transport.
        def resolve_head_sha(root)
          return nil unless root && File.directory?(root)

          Woods::GitProvenance.new(root: root).head_sha
        end

        # Assemble the +features+ sub-hash of woods_status, preferring the
        # ResolvedConfig captured at embed time over live {Woods::Configuration}.
        #
        # Fields that read from resolved+config (when present): embedding_model,
        # embedding_provider, vector_store. Everything else is host-process
        # state (snapshots_enabled, notion_configured, session_tracer_enabled)
        # and comes from the running config.
        def retrieval_features(config, resolved, retriever)
          features = features_from(config, resolved)
          return features unless retriever.respond_to?(:mode)

          case retriever.mode
          when :lexical
            features.merge(retrieval_mode: 'lexical', embedding_model: nil, embedding_provider: nil, vector_store: nil)
          when :hybrid_ltr
            features.merge(retrieval_mode: 'hybrid_ltr')
          else
            features
          end
        end

        def features_from(config, resolved)
          provider_hash = resolved&.embedding_provider || {}
          resolved_provider = resolved_provider_symbol(provider_hash[:class])
          resolved_model = provider_hash[:model]
          resolved_vector = resolved&.stores&.dig(:vector_store)

          {
            embedding_model: resolved_model || (config.respond_to?(:embedding_model) ? config.embedding_model : nil),
            embedding_provider: presence(resolved_provider ||
              (config.respond_to?(:embedding_provider) ? config.embedding_provider : nil)),
            vector_store: presence(resolved_vector ||
              (config.respond_to?(:vector_store) ? config.vector_store : nil)),
            session_tracer_enabled: config.respond_to?(:session_tracer_enabled) ? config.session_tracer_enabled : false,
            snapshots_enabled: config.respond_to?(:enable_snapshots) ? config.enable_snapshots : false,
            notion_configured: config.respond_to?(:notion_api_token) && !presence(config.notion_api_token).nil?,
            # Read per query by `dependents`; reported so a client can tell what its headline counts.
            reverse_includes_tests: DependentFamilies.include_tests?
          }
        end

        # Convert a fully-qualified provider class name (as serialised in
        # woods.json — e.g. +"Woods::Embedding::Provider::Ollama"+) into the
        # short symbol form used by +Woods.configuration.embedding_provider+
        # (+:ollama+, +:openai+). Returns nil when +class_name+ is unknown or
        # absent so callers fall back to the live config value.
        def resolved_provider_symbol(class_name)
          return nil if class_name.nil? || class_name.empty?

          case class_name
          when /Ollama\z/ then :ollama
          when /OpenAI\z/ then :openai
          end
        end

        # Return a Hash of manifest content, or nil if unreadable.
        def safe_manifest(reader)
          reader.manifest
        rescue StandardError
          nil
        end

        # Compact `branch@short_sha` label from the active manifest, or nil
        # when git metadata is absent or `'unknown'`.
        def indexed_ref_label(reader)
          manifest = safe_manifest(reader)
          return nil unless manifest.is_a?(Hash)

          branch = presence(manifest['git_branch'])
          branch = nil if branch == 'unknown'
          sha = presence(manifest['git_sha'])
          sha = nil if sha == 'unknown'
          short_sha = sha ? sha[0, 8] : nil
          return "#{branch}@#{short_sha}" if branch && short_sha

          branch || short_sha
        end

        # Seconds since extraction. Returns nil if timestamp is missing or unparsable.
        def staleness_seconds(iso8601)
          return nil if iso8601.nil? || iso8601.empty?

          (Time.now - Time.parse(iso8601)).to_i
        rescue ArgumentError
          nil
        end

        def presence(value)
          return nil if value.nil?
          return nil if value.respond_to?(:empty?) && value.empty?

          value.to_s
        end

        def register_resource_handler(server, reader)
          server.resources_read_handler do |params|
            uri = params[:uri]
            kind, target = parse_resource_uri(uri)
            raise ::MCP::Server::ResourceNotFoundError.new(uri, params) unless kind

            payload = resource_payload(reader, kind, target)
            raise ::MCP::Server::ResourceNotFoundError.new(uri, params) if payload.nil?

            [{ uri: uri, mimeType: 'application/json', text: JSON.pretty_generate(payload) }]
          rescue ::MCP::Server::ResourceNotFoundError
            raise
          rescue JSON::ParserError, SystemCallError, IOError, TypeError => e
            raise corrupt_resource_error(uri, params, Woods::IndexFile.failure_cause(e)),
                  cause: Woods::IndexFile.failure_cause(e)
          end
        end

        def parse_resource_uri(uri)
          return [:manifest, nil] if uri == 'codebase://manifest'
          return [:graph, nil] if uri == 'codebase://graph'
          return unless uri.is_a?(String)

          parsed = URI.parse(uri)
          return unless parsed.scheme == 'codebase'
          return unless %w[unit type].include?(parsed.host)
          return if parsed.userinfo || parsed.port || parsed.query || parsed.fragment || parsed.opaque

          raw_target = parsed.path.to_s.delete_prefix('/')
          return if raw_target.empty? || raw_target.include?('/')

          target = URI::DEFAULT_PARSER.unescape(raw_target).force_encoding(Encoding::UTF_8)
          return unless target.valid_encoding?
          return if target.match?(/[%\\\x00-\x1f\x7f]/) || target.start_with?('/')
          return if target.split('/').any? { |part| %w[. ..].include?(part) }
          return if parsed.host == 'type' && target.include?('/')

          [parsed.host.to_sym, target]
        rescue URI::InvalidURIError
          nil
        end

        def resource_payload(reader, kind, target)
          case kind
          when :manifest
            reader.manifest.tap { |value| raise TypeError unless value.is_a?(Hash) }
          when :graph
            reader.raw_graph_data.tap do |value|
              raise TypeError unless value.is_a?(Hash) && value['nodes'].is_a?(Hash) && value['edges'].is_a?(Hash)
            end
          when :unit
            reader.find_unit(target).tap do |value|
              raise TypeError if value && (!value.is_a?(Hash) || value['identifier'] != target)
            end
          when :type
            # The same type meaning as search and lookup (#969): `route`
            # lists route units only; `graphql` and `rails_source` list
            # their whole directory.
            return nil if reader.unit_types_for(target).empty?

            reader.list_units(type: target).tap do |value|
              raise TypeError unless value.is_a?(Array) && value.all?(Hash)
            end
          end
        end

        def corrupt_resource_error(uri, params, original_error)
          ::MCP::Server::RequestHandlerError.new(
            'Resource artifact is unavailable or malformed.',
            params,
            error_type: :internal_error,
            original_error: original_error,
            error_code: ::JsonRpcHandler::ErrorCode::INTERNAL_ERROR,
            error_data: { uri: uri, error_code: 'corrupt_artifact' }
          )
        end
      end
    end
  end
end
