# frozen_string_literal: true

require 'json'

require_relative 'errors'
require_relative '../index_file'
require_relative 'bootstrap_state'
require_relative 'config_resolver'
require_relative 'provider_probe'
require_relative 'published_lexical_retriever'
require_relative '../index_artifact'
require_relative '../builder'
require_relative '../resolved_config'
require_relative '../generation'
require_relative '../chunking/contributor_chunks'
require_relative '../storage/snapshotter'
require_relative '../storage/inapplicable_backend'

module Woods
  module MCP
    # Shared setup logic for MCP server executables.
    #
    # Validates the index directory, checks for a manifest, and builds
    # an optional retriever for semantic search — all duplicated between
    # the stdio and HTTP server entry points.
    #
    module Bootstrapper
      # Resolve and validate the index directory from CLI args or environment.
      #
      # @param argv [Array<String>] Command-line arguments
      # @param await_index [Boolean] accept a directory that holds no
      #   published index yet, or does not exist ({IndexWait})
      # @return [String] Validated index directory path
      def self.resolve_index_dir(argv, await_index: false)
        if await_index && [argv[0], ENV.fetch('WOODS_DIR', nil), ENV.fetch('WOODS_OUTPUT', nil)].all?(&:nil?)
          warn 'Error: --await-index needs an index path: pass it as an argument, WOODS_DIR or WOODS_OUTPUT. ' \
               'woods-mcp-start --checkout serves the current checkout instead.'
          exit 1
        end
        dir = argv[0] || ENV['WOODS_DIR'] || ENV['WOODS_OUTPUT'] || Dir.pwd
        examined = dir.empty? ? '(empty path)' : File.expand_path(dir)
        if File.exist?(dir) && !File.directory?(dir)
          warn "Error: #{examined} is not a directory."
          warn index_path_remedy
          exit 1
        end
        return dir if await_index && !dir.empty?

        unless Dir.exist?(dir)
          warn "Error: Index directory does not exist: #{examined}"
          warn 'This process sees nothing at that path. A server run inside a container needs the container path ' \
               '(for example /app/tmp/woods); a server on the host needs the host path.'
          warn index_path_remedy
          exit 1
        end

        unless manifest_present?(dir)
          warn "Error: Could not resolve a published Woods index in: #{examined}"
          warn 'Expected generation.json pointing to a payload manifest.json, or a legacy flat manifest.json.'
          warn index_path_remedy
          exit 1
        end

        dir
      end

      # Is there a manifest this index would resolve one from?
      #
      # A flat index (pre-payload, or never bumped) answers with
      # +manifest.json+ directly under +dir+. A payload-born index (#164
      # payloads) has none there — every artifact lives under the directory
      # +generation.json+'s +payload+ pointer names — so the pointer is
      # followed before concluding there is no index at all. Mirrors
      # {Woods::MCP::IndexReader#manifest_present?} exactly; keep the two in
      # agreement.
      #
      # @param dir [String] candidate index directory
      # @return [Boolean]
      def self.manifest_present?(dir)
        return true if File.exist?(File.join(dir, 'manifest.json'))

        generation = Woods::Generation.new(output_dir: dir)
        generation.payload_dir(generation.current).join('manifest.json').file?
      rescue TypeError, NoMethodError
        # A malformed marker must remain a startup failure, with the same
        # selected-path guidance as a missing or unresolved payload.
        false
      end
      private_class_method :manifest_present?

      def self.index_path_remedy
        'Point at the existing index with an explicit path, WOODS_DIR, or WOODS_OUTPUT. ' \
          'If no index exists, run `bundle exec rake woods:extract` in your Rails app.'
      end
      private_class_method :index_path_remedy

      # Build a snapshot store for temporal tracking.
      #
      # Auto-enables when a SQLite database already exists in the index directory,
      # or when WOODS_SNAPSHOTS=true is set. The database is created and
      # migrated automatically. Falls back to JSON file store when SQLite is
      # unavailable or encounters errors.
      #
      # @param index_dir [String] Path to extraction output directory
      # @param await_index [Boolean] the index directory may not exist yet
      #   ({IndexWait}); no store is built then, so nothing creates it
      # @return [Woods::Temporal::SnapshotStore, Woods::Temporal::JsonSnapshotStore, nil]
      def self.build_snapshot_store(index_dir, await_index: false)
        return nil if await_index && !File.directory?(index_dir)

        db_path = File.join(index_dir, 'woods.sqlite3')
        enabled = ENV['WOODS_SNAPSHOTS'] == 'true' ||
                  Woods.configuration.enable_snapshots ||
                  File.exist?(db_path)

        return nil unless enabled

        begin
          refuse_unsafe_snapshot_database!(index_dir)
          require 'sqlite3'
          require_relative '../db/migrator'
          require_relative '../temporal/snapshot_store'

          db = SQLite3::Database.new(db_path)
          db.results_as_hash = true
          db.busy_timeout = Woods::Db::Migrator::DEFAULT_BUSY_TIMEOUT_MS
          db.extended_result_codes = true if db.respond_to?(:extended_result_codes=)

          Woods::Db::Migrator.new(connection: db).migrate!
          Woods::Temporal::SnapshotStore.new(connection: db)
        rescue Woods::IndexFile::Refused => e
          warn "[woods-mcp] snapshot tools are off: #{e.message}"
          nil
        rescue LoadError
          warn 'Note: sqlite3 gem not available, using JSON file-based snapshot store.'
          require_relative '../temporal/json_snapshot_store'
          Woods::Temporal::JsonSnapshotStore.new(dir: index_dir)
        rescue StandardError => e
          warn "Note: SQLite snapshot store failed (#{Woods::IndexFile.reported_failure(e)}), using JSON fallback."
          require_relative '../temporal/json_snapshot_store'
          Woods::Temporal::JsonSnapshotStore.new(dir: index_dir)
        end
      end

      # SQLite opens the database and its journal files by name and writes to
      # them, so each must be a regular file or absent: a symlink there would
      # put the schema, and every snapshot served, in a file outside the index.
      #
      # @param index_dir [String, Pathname]
      # @return [void]
      # @raise [Woods::IndexFile::Refused] when one is a symlink or not a regular file
      def self.refuse_unsafe_snapshot_database!(index_dir)
        require_relative '../temporal/snapshot_store'
        Woods::Temporal::SnapshotStore::DATABASE_FILES.each do |name|
          Woods::IndexFile.regular_file?(index_dir, name, writable: true)
        end
      end

      # Build a retriever for MCP semantic search.
      #
      # Flow:
      #   1. Wrap output_dir in an IndexArtifact (owns path semantics).
      #   2. If woods.json is present, resolve config from it; otherwise fall
      #      back to env-var auto-detect by default (pattern/structural mode when
      #      nothing is found). Set WOODS_REQUIRE_INDEX=1 to fail closed instead
      #      (raise MissingArtifact). See #138.
      #   3. Build provider + stores from config (no mutation of
      #      Woods.configuration — the host's initializer stays intact).
      #   4. Hydrate in-memory stores from dumps (stubs in PR 2; real in PR 3).
      #   5. Probe the provider. If reachable, state :hydrated. If unreachable,
      #      state :degraded — retriever is still returned, queries will
      #      retry on first use. With no provider at all the state is
      #      :not_configured (terminal, with a reason) and the retriever nil.
      #
      # Config-invalid failures raise typed BootstrapError subclasses;
      # exe/woods-mcp's top-level catches them and prints a one-line
      # operator message. Dependency-unreachable failures start degraded
      # and surface via woods_status.
      #
      # @param index_dir [String, nil] Path to the extraction output directory.
      #   When nil, uses Woods.configuration.output_dir.
      # @param await_index [Boolean] the index may not be published yet
      #   ({IndexWait}); a lexical retriever then reads it once it is
      # @return [Array(Woods::Retriever, Woods::MCP::BootstrapState)]
      # @raise [Woods::MCP::BootstrapError] on config-invalid (missing
      #   credentials, dimension mismatch, unsupported artifact, or a missing
      #   artifact under WOODS_REQUIRE_INDEX=1).
      def self.build_retriever(index_dir: nil, await_index: false)
        mode = ENV.fetch('WOODS_RETRIEVAL_MODE', Woods.configuration.retrieval_mode.to_s)
        unless %w[semantic lexical hybrid_ltr].include?(mode)
          raise BootstrapError, "WOODS_RETRIEVAL_MODE must be semantic, lexical, or hybrid_ltr, got #{mode.inspect}"
        end
        return build_lexical_retriever(index_dir, await_index: await_index) if mode == 'lexical'

        state = BootstrapState.new
        state.mark(:hydrating)

        artifact = build_artifact(index_dir)
        if static_source_map_without_embeddings?(artifact)
          refuse_static_map_under_require_index!(artifact)
          state.mark(:degraded, reason: Woods::Error.new('static source map has no embedding artifact'))
          return [nil, state]
        end
        config, _source = ConfigResolver.resolve(Woods.configuration,
                                                 artifact: artifact,
                                                 ollama_probe: method(:ollama_reachable?))
        unless config.embedding_provider
          # Terminal by design: the server serves pattern/structural tools
          # only. Leaving the state at :hydrating here made woods_status
          # report a boot that never finished (N-mcp-5).
          state.mark(:not_configured, reason: Woods::Error.new(
            'no embedding provider configured and no woods.json snapshot; semantic retrieval is not ' \
            'configured. Pattern and structural tools stay available; run woods:embed, or set ' \
            'WOODS_RETRIEVAL_MODE=lexical for ranked discovery without embeddings.'
          ))
          return [nil, state]
        end

        # Build the provider once so {ResolvedConfig.from_configuration} can
        # probe +provider.dimensions+ — without this, Ollama's runtime-only
        # dimension never makes it into +resolved+ and the downstream
        # Snapshotter.load_or_empty validation compares stored-vs-0.
        #
        # The probe is tolerant: if the provider is unreachable we still
        # need a non-nil +resolved+ so the MCP server can start degraded
        # (see the "provider unreachable" branch below). Snapshotter then
        # surfaces a DimensionMismatch only if there's actually a stored
        # artifact to validate against.
        resolved = build_resolved_config(config)
        state.resolved_config = resolved
        retriever = build_stores_or_fail(config, resolved, artifact, state, retrieval_mode: mode.to_sym)
        probe_and_mark_state(config, state)
        derive_state_from_store_health(state)
        corpus = retriever.corpus_status(include_types: false) if retriever.respond_to?(:corpus_status)
        corpus_note = corpus ? "; corpus: #{corpus[:state]}" : ''
        warn "[woods-mcp] #{mode} search: #{state.status} (#{config.embedding_provider})#{corpus_note}"

        [retriever, state]
      rescue Woods::IndexFile::Refused => e
        # The exes print a BootstrapError as one operator line; the refusal
        # names the index-relative path and drops the system error behind it.
        raise UnsupportedArtifact, "#{e.message} (Woods will not read a symbolic link or special file there; " \
                                   'replace it with the file woods:embed wrote, or run woods:embed again)',
              cause: nil
      end

      def self.build_lexical_retriever(index_dir, await_index: false)
        state = BootstrapState.new
        state.mark(:hydrating)
        dir = index_dir || Woods.configuration.output_dir
        reader = IndexReader.new(dir, require_index: false) if await_index
        retriever = PublishedLexicalRetriever.new(index_dir: dir, reader: reader,
                                                  default_budget: Woods.configuration.max_context_tokens)
        # Not warmed here: {Server.build} binds its own reader, which clears
        # any snapshot built against this one, and warms the retriever once
        # after binding. Warming twice cost a second corpus build on the
        # first codebase_retrieve (F17).
        state.mark(:hydrated)
        warn '[woods-mcp] lexical retrieval: hydrated (published extraction units; no embeddings)'
        [retriever, state]
      rescue StandardError => e
        raise BootstrapError, "lexical index could not be loaded: #{Woods::IndexFile.reported_failure(e)}",
              cause: Woods::IndexFile.failure_cause(e)
      end
      private_class_method :build_lexical_retriever

      # +WOODS_REQUIRE_INDEX=1+ demands a real embedding index. A static source
      # map (+woods:self_map+, {Woods::GemMapper}) never carries one, so strict
      # mode must refuse it here: the static-map early return in
      # {.build_retriever} sits above {ConfigResolver.resolve}, which is where
      # every other index is held to the flag (N-mcp-5).
      #
      # @param artifact [Woods::IndexArtifact]
      # @param env [Hash] environment to read +WOODS_REQUIRE_INDEX+ from
      # @return [void]
      # @raise [Woods::MCP::MissingArtifact] when strict mode is on
      def self.refuse_static_map_under_require_index!(artifact, env = ENV)
        return unless env['WOODS_REQUIRE_INDEX'] == '1'

        raise MissingArtifact.new(
          'WOODS_REQUIRE_INDEX=1 demands a real index, but this is a static source map with no ' \
          'embedding artifact (woods.json). Run `bundle exec rake woods:extract` then `woods:embed` in ' \
          'the host app, or unset WOODS_REQUIRE_INDEX to serve pattern/structural tools from the static map.',
          details: { output_dir: artifact.output_dir.to_s }
        )
      end
      private_class_method :refuse_static_map_under_require_index!

      def self.static_source_map_without_embeddings?(artifact)
        return false unless artifact

        generation = Woods::Generation.new(output_dir: artifact.output_dir)
        text = Woods::IndexFile.read_if_present(generation.payload_dir(generation.current), 'manifest.json')
        return false unless text

        provenance = Woods::IndexFile.parse_json(text, 'manifest.json', expect: Hash)['provenance'] || {}
        provenance['mode'] == 'woods_static_ruby_source' && provenance['embeddings'] == 'absent'
      rescue JSON::ParserError, SystemCallError, Woods::IndexFile::Refused
        false
      end
      private_class_method :static_source_map_without_embeddings?

      # Refresh a live retriever's in-memory stores from the latest dumps on
      # disk. Used by the MCP +reload+ tool so agents can pick up a fresh embed
      # run without restarting the process.
      #
      # The transaction is build-then-swap (M7) — the old +clear!+ +
      # +bulk_load+ on the LIVE stores left an empty or half-loaded window a
      # concurrent reader could observe:
      #
      #   1. Capture ONCE, before any candidate work: the served generation
      #      marker AND the promoted dump identity (+dumps/latest+). Every
      #      candidate then hydrates EXCLUSIVELY from those captured
      #      locations — config from the captured dump's embedded snapshot,
      #      vector/metadata from the captured dump directory, the graph from
      #      the captured marker's payload — never from whatever is on disk
      #      mid-build.
      #   2. If ANY candidate fails: the reader is not reloaded and no store
      #      is swapped — the previous fully aligned generation stays served,
      #      the old retriever keeps answering, and a DISTINCT reload-phase
      #      degraded condition is recorded on +state+ (never the boot
      #      degraded state, which describes the old stores). Raised as
      #      {Woods::MCP::ReloadDegraded}. The same fail-closed rule applies
      #      before any candidate work when the captured dump's embedded
      #      config names store types the refreshable live target cannot
      #      refresh (a re-embed switched stores): that divergence must never
      #      surface as an empty success (M2).
      #   3. Commit: acquire the SAME on-disk PipelineLock every writer uses
      #      (bounded poll; a reload must not queue behind a long extraction),
      #      THEN the reader's exclusive generation lock, THEN recheck BOTH
      #      identities. A generation movement raises
      #      {Woods::MCP::ReloadGenerationMoved}; a promoted-dump movement
      #      raises {Woods::MCP::ReloadDumpMoved} (an embed promotes without
      #      bumping the generation file, so the dump identity is rechecked
      #      separately). The writer lock is held through reader alignment and
      #      the single Pipeline assignment — no publication can interleave
      #      between recheck and swap — and released AFTER the reader lock.
      #   4. A successful reload clears the reload-failure condition.
      #
      # Deterministic-interleaving hooks (M7 specs): +hooks+ carries optional
      # callables — +after_vector_candidate:+ (post-vector, pre-metadata
      # hydration), +after_pipeline_lock:+ (writer lock held, reader lock not
      # yet taken), +before_swap:+ (both rechecks passed, Pipeline assignment
      # imminent), +after_swap:+ (bundle swapped). Production passes nil.
      #
      # A zero-count no-op when:
      #   - +retriever+ is nil (no embedding provider configured)
      #   - the live stores are durable (pgvector / Qdrant auto-refresh
      #     externally) — a partial all-or-nothing swap would mix backends
      #   - +woods.json+ is absent (Shape-1 deployments don't use Snapshotter)
      #   - no dump has ever been promoted (extraction ran, +woods:embed+
      #     never did) — boot hydrates that shape with +load_or_empty+, so
      #     reload must not fail closed over it (MCP-1)
      #
      # Every one of those returns still refreshes +reader+ first (MCP-2).
      # There is no store work to do, but the JSON index may still have moved,
      # and on a flat (pre-2.0) index the reader never self-refreshes — reload
      # is its only freshness path, so a store no-op must not become an index
      # no-op reported as +reloaded: true+ over the retired generation.
      #
      # @param retriever [Woods::Retriever, Cache::CachedRetriever, nil]
      # @param index_dir [String, Pathname]
      # @param reader [Woods::MCP::IndexReader, nil] when given, the commit
      #   phase runs under the reader's exclusive generation lock and the
      #   reader's caches are reloaded alongside the swap
      # @param state [Woods::MCP::BootstrapState, nil] records the reload
      #   -phase degraded condition and its recovery
      # @param hooks [Hash, nil] optional deterministic-interleaving hooks
      # @return [Hash] Stats — +{ vectors:, metadata:, graph: }+ record counts
      # @raise [Woods::MCP::ReloadDegraded] the transaction aborted; nothing
      #   was swapped and the generation named by the error is still served
      def self.reload_stores!(retriever, index_dir:, reader: nil, state: nil, hooks: nil)
        zero_counts = { vectors: 0, metadata: 0, graph: 0 }
        return refresh_reader_only(reader, zero_counts) unless retriever

        if retriever.is_a?(PublishedLexicalRetriever)
          return reload_lexical_stores!(retriever, index_dir, reader || retriever.reader, state, hooks)
        end

        target = swap_target(retriever)
        return refresh_reader_only(reader, zero_counts) unless target

        artifact = build_artifact(index_dir)
        return refresh_reader_only(reader, zero_counts) unless artifact

        generation = Woods::Generation.new(output_dir: artifact.output_dir)

        # CAPTURE ONCE — the identities every candidate and the commit recheck
        # are anchored to. Nothing downstream re-reads a live pointer until
        # the commit recheck itself.
        served = generation.current
        captured_dump = reload_dump_path(artifact, served)

        # Nothing has ever been promoted: extraction ran, `woods:embed` did
        # not. Boot hydrates this with `load_or_empty` and serves empty stores
        # happily, so reload has to agree — building candidates with
        # `required: true` against a nil dump raises MissingArtifact, degrades
        # the transaction, and sticks a reload_failure on `state` that only a
        # SUCCESSFUL reload clears, which is impossible until an embed runs
        # (MCP-1). A dump that IS promoted but incomplete stays fail-closed.
        return refresh_reader_only(reader, zero_counts) if captured_dump.nil?

        begin
          config, _source = ConfigResolver.resolve(
            Woods.configuration,
            artifact: artifact,
            ollama_probe: method(:ollama_reachable?),
            stored_config: captured_stored_config(artifact, captured_dump)
          )
        rescue StandardError => e
          raise ReloadDegraded.new(
            'reload could not resolve the index configuration; the previous generation is still ' \
            "being served: #{Woods::IndexFile.reported_failure(e)}",
            generation: served.number, stores: %w[vector metadata graph], error: Woods::IndexFile.failure_cause(e)
          ), cause: Woods::IndexFile.failure_cause(e)
        end
        resolved = build_resolved_config(config)

        unless refreshable_stores?(target)
          assert_no_snapshot_vector_reload!(target, served)
          return refresh_reader_only(reader, zero_counts)
        end

        # A captured dump whose embedded config names store types the
        # refreshable live target cannot refresh cannot be turned into
        # candidates at all — fail closed with the reload-phase degraded
        # condition instead of an empty success (M2).
        assert_dump_stores_refreshable!(target, config, served)

        # Phase 1: candidates off-side, exclusively from the captured locations.
        candidates = build_reload_candidates(config, resolved, artifact, served, captured_dump, hooks)
        return refresh_reader_only(reader, zero_counts) unless candidates

        # Phase 2: writer lock, reader lock, recheck both identities, swap.
        commit_reload!(target, candidates, artifact: artifact, generation: generation,
                                           served: served, captured_dump: captured_dump, reader: reader,
                                           retriever: retriever, state: state, hooks: hooks)
      rescue Woods::MCP::ReloadDegraded => e
        state&.record_reload_failure(generation: e.generation, stores: e.stores,
                                     reason: Woods::IndexFile.reported_failure(e))
        raise
      end

      # Refresh the reader's cached index state and answer the zero-count
      # no-op (MCP-2).
      #
      def self.reload_lexical_stores!(retriever, index_dir, reader, state, hooks)
        generation = Woods::Generation.new(output_dir: index_dir)
        captured = generation.current
        candidate = PublishedLexicalRetriever.new(index_dir: index_dir).warmup!
        run_hook(hooks, :after_candidates)
        lock = reload_extraction_lock(index_dir)
        unless acquire_writer_lock_briefly(lock)
          raise ReloadDegraded.new('lexical reload could not acquire the extraction writer lock',
                                   generation: reader.loaded_generation || 0, stores: ['metadata'])
        end

        begin
          reader.with_exclusive_generation do
            identity = candidate.snapshot.first
            expected = [captured.number, captured.token, generation.payload_dir(captured).to_s]
            unless same_generation_marker?(captured, generation.current) &&
                   [identity.first.to_i, *identity.drop(1)] == expected
              raise ReloadGenerationMoved.new('generation moved during lexical reload; nothing was swapped',
                                              generation: reader.loaded_generation || 0, stores: ['metadata'])
            end
            counts = { vectors: 0, metadata: candidate.metadata_store.count, graph: 0 }
            reader.reload!
            retriever.install_from!(candidate)
            state&.clear_reload_failure!
            counts
          end
        ensure
          lock.release
        end
      rescue ReloadDegraded
        raise
      rescue StandardError => e
        raise ReloadDegraded.new("lexical snapshot reload failed: #{Woods::IndexFile.reported_failure(e)}",
                                 generation: reader.loaded_generation || 0, stores: ['metadata'],
                                 error: Woods::IndexFile.failure_cause(e)),
              cause: Woods::IndexFile.failure_cause(e)
      end
      private_class_method :reload_lexical_stores!

      # A store no-op is not an index no-op: the caller invoked `reload`
      # because something on disk moved, and on a flat (pre-2.0) index
      # {IndexReader} never self-refreshes, so skipping this reports
      # +reloaded: true+ over the retired generation. Runs under the reader's
      # exclusive generation lock, the same gate the swap path uses, so pinned
      # readers drain before the caches are cleared.
      #
      # @param reader [Woods::MCP::IndexReader, nil]
      # @param zero_counts [Hash]
      # @return [Hash] +zero_counts+, unchanged
      def self.refresh_reader_only(reader, zero_counts)
        reader&.with_exclusive_reload { nil }
        zero_counts
      end
      private_class_method :refresh_reader_only

      # The stored config snapshot anchored at the CAPTURED dump (M7): the
      # embedded +woods.json+ inside that dump directory, falling back to the
      # root file for dumps that predate embedded configs — the same
      # preference order as {IndexArtifact#read_config}, but pinned to the
      # captured identity instead of re-reading the +latest+ pointer. Nil when
      # neither exists, which resolves the same way a missing snapshot does.
      def self.captured_stored_config(artifact, captured_dump)
        return nil unless captured_dump

        text = Woods::IndexFile.read_if_present(captured_dump, 'woods.json') ||
               Woods::IndexFile.read_if_present(artifact.output_dir, 'woods.json')
        text && ResolvedConfig.from_hash(Woods::IndexFile.parse_json(text, 'woods.json', expect: Hash))
      end
      private_class_method :captured_stored_config

      # Reach the swappable retriever inside a (possibly cache-wrapped)
      # retriever. {Cache::CachedRetriever} keeps the real one in +@retriever+
      # and nothing else wraps today; the guarded ivar probe degrades to nil
      # on an unknown shape rather than raising mid-reload. Same rationale as
      # the retired +extract_ranker+ helper this replaces.
      def self.swap_target(retriever)
        return retriever if retriever.respond_to?(:swap_stores!)

        inner = (retriever.instance_variable_get(:@retriever) if retriever.instance_variable_defined?(:@retriever))
        inner if inner.respond_to?(:swap_stores!)
      end
      private_class_method :swap_target

      # Can this retriever's vector AND metadata stores both be refreshed
      # here? In-memory stores expose +clear!+/+bulk_load+; durable backends
      # (pgvector, Qdrant) don't implement +clear!+ — they're refreshed
      # externally. The transaction is all-or-nothing, so a shape that can't
      # refresh both takes the no-op rather than a partial swap.
      def self.refreshable_stores?(target)
        vs = target.vector_store
        ms = target.metadata_store
        vs.respond_to?(:clear!) && vs.respond_to?(:bulk_load) &&
          ms.respond_to?(:clear!) && ms.respond_to?(:bulk_load)
      end
      private_class_method :refreshable_stores?

      # The local preset combines snapshot vectors with live SQLite metadata.
      # A reader-only reload leaves those vectors stale; report that limitation
      # explicitly until both stores can participate in an atomic replacement.
      def self.assert_no_snapshot_vector_reload!(target, served)
        return unless target.vector_store.respond_to?(:clear!) && target.vector_store.respond_to?(:bulk_load)

        raise ReloadDegraded.new(
          'reload cannot atomically refresh snapshot vectors with this metadata store; restart woods-mcp ' \
          'to load the latest vectors after woods:embed',
          generation: served.number, stores: %w[vector metadata]
        )
      end
      private_class_method :assert_no_snapshot_vector_reload!

      # The captured dump's embedded config and the refreshable live target
      # must agree on store types (M2). Each is valid alone: the live target
      # is refreshable (in-memory), and the dump is complete and valid. But
      # when a re-embed ran with a different store configuration and promoted
      # over the dump this process hydrated from, the reload-time resolver
      # adopts the dump's store types, every candidate builder returns nil,
      # and the transaction used to answer +reloaded: true+ with zero counts
      # while NOTHING was swapped and no degraded condition was recorded —
      # each component fine, the combination a misaligned-state success.
      # Zero counts with a genuine empty dump stays legitimate; store-type
      # divergence is a degraded reload: the reload-phase condition names
      # both sides of the mismatch and the honest state, nothing swaps, and
      # the previous generation keeps being served.
      def self.assert_dump_stores_refreshable!(target, config, served)
        divergent = {
          vector: config.vector_store,
          metadata: config.metadata_store
        }.reject { |_, dump_type| dump_type == :in_memory }
        return if divergent.empty?

        detail = divergent.map do |component, _dump_type|
          live_store = component == :vector ? target.vector_store : target.metadata_store
          "the promoted dump declares a #{component}_store other than in_memory, but the live retriever " \
            "serves a #{live_store.class} #{component} store"
        end.join('; ')

        raise ReloadDegraded.new(
          "reload aborted: #{detail}; nothing was swapped and the previous generation is still " \
          'being served — restart woods-mcp to adopt the dump\'s store configuration, or re-run ' \
          'woods:embed with the store configuration this server was started with',
          generation: served.number, stores: divergent.keys
        )
      end
      private_class_method :assert_dump_stores_refreshable!

      # Immutable candidate bundle built off-side. +graph_store+ is nil when
      # the index carries no +dependency_graph.json+ (the live graph is kept).
      ReloadCandidates = Struct.new(:vector_store, :metadata_store, :graph_store,
                                    :vector_count, :metadata_count, :graph_count,
                                    keyword_init: true)
      private_constant :ReloadCandidates

      # Build every candidate store against the CAPTURED identities. Any
      # failure raises {Woods::MCP::ReloadDegraded} naming the failing
      # component; nothing has been swapped at this point.
      #
      # Vector and metadata candidates must both exist (the transaction never
      # half-swaps); a nil graph candidate means "keep the live graph".
      def self.build_reload_candidates(config, resolved, artifact, served, captured_dump, hooks)
        vector = reload_vector_candidate(config, resolved, captured_dump, served)
        return nil unless vector

        run_hook(hooks, :after_vector_candidate)

        metadata = reload_metadata_candidate(config, resolved, captured_dump, served)
        return nil unless metadata

        graph = reload_graph_candidate(config, artifact, served)

        # Back-fill the candidate vector store's per-entry metadata from the
        # candidate metadata store, OFF-SIDE before the swap. The WVF1 dump
        # persists id + floats only — without this, every type-filtered
        # search returns nothing after a reload (the boot path back-fills;
        # reload must too). Same contract as the boot-path call in
        # {.build_retriever_from_config}.
        populate_vector_metadata(vector, metadata)

        ReloadCandidates.new(
          vector_store: vector, metadata_store: metadata, graph_store: graph,
          vector_count: vector.count, metadata_count: metadata.count,
          graph_count: graph ? 1 : 0
        )
      end
      private_class_method :build_reload_candidates

      def self.reload_vector_candidate(config, resolved, captured_dump, served)
        return nil unless config.vector_store == :in_memory

        Woods::Storage::Snapshotter::Vector.load_dump_dir(
          captured_dump, resolved_config: resolved, required: true
        )
      rescue StandardError => e
        raise ReloadDegraded.new(
          "vector store refresh failed: #{Woods::IndexFile.reported_failure(e)}",
          generation: served.number, stores: [:vector], error: Woods::IndexFile.failure_cause(e)
        ), cause: Woods::IndexFile.failure_cause(e)
      end
      private_class_method :reload_vector_candidate

      def self.reload_metadata_candidate(config, resolved, captured_dump, served)
        return nil unless config.metadata_store == :in_memory

        Woods::Storage::Snapshotter::Metadata.load_dump_dir(
          captured_dump, resolved_config: resolved, required: true
        )
      rescue StandardError => e
        raise ReloadDegraded.new(
          "metadata store refresh failed: #{Woods::IndexFile.reported_failure(e)}",
          generation: served.number, stores: [:metadata], error: Woods::IndexFile.failure_cause(e)
        ), cause: Woods::IndexFile.failure_cause(e)
      end
      private_class_method :reload_metadata_candidate

      def self.reload_graph_candidate(config, artifact, served)
        hydrated_graph_store(config, artifact, nil, strict: true, marker: served)
      rescue StandardError => e
        raise ReloadDegraded.new(
          "graph store refresh failed: #{Woods::IndexFile.reported_failure(e)}",
          generation: served.number, stores: [:graph], error: Woods::IndexFile.failure_cause(e)
        ), cause: Woods::IndexFile.failure_cause(e)
      end
      private_class_method :reload_graph_candidate

      # Commit phase: acquire the SAME on-disk PipelineLock every extraction /
      # embed writer uses (bounded poll — a reload must not queue behind a
      # long extraction), THEN the reader's exclusive generation lock, THEN
      # recheck BOTH captured identities. The writer lock is held through the
      # reader alignment and the one-assignment Pipeline swap and released
      # AFTER the reader lock, so no writer publication can interleave between
      # recheck and swap.
      def self.commit_reload!(target, candidates, artifact:, generation:, served:,
                              captured_dump:, reader:, retriever:, state:, hooks:)
        lock = reload_extraction_lock(artifact.output_dir)
        unless acquire_writer_lock_briefly(lock)
          raise ReloadDegraded.new(
            'reload could not acquire the extraction writer lock; a writer is actively ' \
            'publishing. Nothing was swapped and the previous generation is still being ' \
            'served — invoke reload again once the writer finishes.',
            generation: served.number, stores: %w[vector metadata graph]
          )
        end

        begin
          run_hook(hooks, :after_pipeline_lock)

          body = lambda do
            # Recheck BOTH captured identities under the writer lock. An embed
            # promotes without bumping the generation file, so the dump
            # identity needs its own check — the generation marker alone
            # would bless a bundle whose halves hydrate from two dumps.
            current = generation.current
            unless same_generation_marker?(served, current)
              raise ReloadGenerationMoved.new(
                "index generation moved during reload (captured #{served.number}, now #{current.number}); " \
                'nothing was swapped and the previous generation is still being served — invoke reload again',
                generation: served.number, stores: %w[vector metadata graph]
              )
            end
            current_dump = reload_dump_path(artifact, served)
            unless same_dump_identity?(captured_dump, current_dump)
              raise ReloadDumpMoved.new(
                "promoted dump changed during reload (captured #{captured_dump}, now #{current_dump}); " \
                'nothing was swapped and the previous generation is still being served — invoke reload again',
                generation: served.number, stores: %w[vector metadata graph]
              )
            end

            run_hook(hooks, :before_swap)

            target.swap_stores!(
              vector_store: candidates.vector_store,
              metadata_store: candidates.metadata_store,
              graph_store: candidates.graph_store || target.graph_store
            )

            # Align the reader caches with the swapped bundle — the retired
            # generation's unit caches, identifier map and graph must not leak
            # into responses describing the new one.
            reader&.reload!

            # Context-cache entries from the previous embed run no longer agree
            # with the refreshed stores. Drop them so the next codebase_retrieve
            # call goes through the full pipeline with the new data. Embedding
            # caches (query → vector) survive — that mapping is deterministic
            # for a given provider+model. The Ranker needs no memo invalidation:
            # the swapped pipeline carries a FRESH ranker with no memoized
            # PageRank from the retired graph.
            retriever.invalidate_context_cache! if retriever.respond_to?(:invalidate_context_cache!)

            # Successful recovery clears the reload-phase degraded condition,
            # and the boot hydration failures of every store it replaced.
            state&.clear_reload_failure!
            state&.clear_hydration_failures!(candidates.graph_store ? %i[vector metadata graph] : %i[vector metadata])

            run_hook(hooks, :after_swap)

            { vectors: candidates.vector_count, metadata: candidates.metadata_count,
              graph: candidates.graph_count }
          end

          reader ? reader.with_exclusive_generation(&body) : body.call
        ensure
          # Release order: the reader lock (the block above) first, then the
          # writer lock.
          lock.release
        end
      end
      private_class_method :commit_reload!

      # The promoted dump as a reload reads it. A pointer the index read
      # refuses ({IndexFile}) degrades the reload, as a dump that will not
      # hydrate does, instead of escaping it.
      #
      # @return [Pathname, nil]
      # @raise [ReloadDegraded] when the pointer or the directory it names is refused
      def self.reload_dump_path(artifact, served)
        artifact.latest_dump_path
      rescue Woods::IndexFile::Refused => e
        raise ReloadDegraded.new("promoted dump pointer refused: #{e.message}",
                                 generation: served.number, stores: %w[vector metadata])
      end
      private_class_method :reload_dump_path

      # The same lock every other writer against this index uses
      # ({Woods::Coordination::PipelineLock.for_index}).
      def self.reload_extraction_lock(output_dir)
        require 'woods/coordination/pipeline_lock'

        Woods::Coordination::PipelineLock.for_index(output_dir)
      end
      private_class_method :reload_extraction_lock

      # Poll for the writer lock briefly. Monotonic, so a clock adjustment
      # mid-wait cannot stretch or shrink the window. Bounded because a reload
      # must not queue behind a full extraction; a busy writer fails the
      # attempt with a typed retryable error instead.
      WRITER_LOCK_WAIT = 2.0 # seconds — mirrors Server::PIPELINE_LOCK_WAIT

      def self.acquire_writer_lock_briefly(lock)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + WRITER_LOCK_WAIT
        acquired = lock.acquire(guard_wait: Woods::Coordination::PipelineLock.guard_wait_until(deadline))
        until acquired || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          sleep 0.1
          acquired = lock.acquire(guard_wait: Woods::Coordination::PipelineLock.guard_wait_until(deadline))
        end
        acquired
      end
      private_class_method :acquire_writer_lock_briefly

      def self.run_hook(hooks, name)
        hooks&.fetch(name, nil)&.call
      end
      private_class_method :run_hook

      # Token comparison, number fallback — mirrors IndexReader's
      # same_generation? rule (two collapsed bumps share a number but not a
      # token; pre-token generation files are told apart by number only).
      def self.same_generation_marker?(captured, current)
        return captured.number == current.number if captured.token.nil? || current.token.nil?

        captured.token == current.token
      end
      private_class_method :same_generation_marker?

      # The promoted-dump identity: the resolved +dumps/latest+ path captured
      # before candidate construction, compared against a fresh pointer read.
      def self.same_dump_identity?(captured_dump, current_dump)
        captured_dump.to_s == current_dump.to_s
      end
      private_class_method :same_dump_identity?

      # Check whether Ollama is reachable at the configured base URL.
      #
      # Kept for backwards compatibility with existing specs. Delegates to
      # {Woods::MCP::ConfigResolver} and is passed as the +ollama_probe:+
      # callable in {.build_retriever} so that specs stubbing this method
      # continue to intercept Ollama checks in the autodetect path.
      #
      # New code should use {Woods::MCP::ProviderProbe.reachable!} via the
      # ResolvedConfig flow.
      #
      # @return [Boolean]
      def self.ollama_reachable?
        ConfigResolver.send(:ollama_reachable?)
      end

      # Build a ResolvedConfig from the live host config, probing the
      # provider for its dimension when possible. A provider that can't
      # be reached (Ollama down) falls back to the declared-only path so
      # the MCP server can still come up degraded.
      def self.build_resolved_config(config)
        provider = Woods::Builder.new(config).build_embedding_provider
        ResolvedConfig.from_configuration(config, provider: provider)
      rescue StandardError
        ResolvedConfig.from_configuration(config)
      end
      private_class_method :build_resolved_config

      # Resolve an IndexArtifact from the passed dir or Woods.configuration.
      def self.build_artifact(index_dir)
        dir = index_dir || Woods.configuration.output_dir
        IndexArtifact.new(dir) if dir
      end
      private_class_method :build_artifact

      UNKNOWN_STORE_MESSAGE = /\AUnknown (?:vector|metadata|graph)_store[:;]/

      # A store type the Builder cannot construct is a configuration fault (a
      # hand-edited woods.json, or a snapshot written before unset stores were
      # defaulted), not a programming bug: surface it as the one-line operator
      # message the exes print for BootstrapError instead of a backtrace. Every
      # other ArgumentError keeps propagating. A store the Builder cannot open
      # (pgvector schema setup against a database that refuses the
      # connection, a durable graph store) raises a {Woods::Error}, which gets
      # the same message.
      def self.build_stores_or_fail(config, resolved, artifact, state, retrieval_mode: nil)
        build_retriever_from_config(config, resolved, artifact, state, retrieval_mode: retrieval_mode)
      rescue BootstrapError, Woods::ConfigurationError
        raise
      rescue Woods::Error => e
        # One line: a PostgreSQL refusal carries a line per host it tried.
        raise BootstrapError.new(
          "index stores could not be opened: #{e.message.split("\n").map(&:strip).reject(&:empty?).join(' ')}",
          details: { stores: { vector_store: config.vector_store, metadata_store: config.metadata_store,
                               graph_store: config.graph_store } }
        ), cause: nil
      rescue ArgumentError => e
        raise unless e.message.match?(UNKNOWN_STORE_MESSAGE)

        raise BootstrapError.new(
          "#{DiagnosticRedaction.redact(e.message.strip)}: woods.json or the host configuration names a store " \
          'adapter this gem cannot build. Re-run woods:embed, or set vector_store, metadata_store and ' \
          'graph_store explicitly.',
          details: { stores: %w[vector_store metadata_store graph_store] }
        ), cause: nil
      end
      private_class_method :build_stores_or_fail

      def self.build_retriever_from_config(config, resolved, artifact, state = nil, retrieval_mode: nil)
        builder = Woods::Builder.new(config)
        vector_store = hydrated_vector_store(config, resolved, artifact, state)
        metadata_store = hydrated_metadata_store(config, resolved, artifact, state)
        metadata_store ||= builder.build_metadata_store if config.metadata_store == :sqlite
        graph_store = hydrated_graph_store(config, artifact, state)

        # Cross-populate the vector store's per-entry metadata cache from
        # the metadata store. The WVF1 binary format stores only id + float
        # blob (no per-vector hash) — it's numeric-only to keep dumps
        # mmap-friendly. The metadata lives in metadata.msgpack or the configured
        # SQLite store, which must be opened before this back-fill. The same
        # metadata instance is then handed to the retriever below, and
        # InMemory::VectorStore#search uses its per-entry metadata for
        # filter predicates. Without this back-fill, a type-filtered
        # search returns zero results after a dump/reload.
        populate_vector_metadata(vector_store, metadata_store) if vector_store && metadata_store

        builder.build_retriever(
          vector_store: vector_store, metadata_store: metadata_store,
          graph_store: graph_store, mode: retrieval_mode
        )
      end
      private_class_method :build_retriever_from_config

      # Hydrate an in-memory graph store from +dependency_graph.json+ on disk.
      #
      # The Indexer doesn't populate the graph store — it accepts the kwarg,
      # dumps it empty at end of run, and moves on. But +dependency_graph.json+
      # is already written at extraction time with the full graph. Loading it
      # here via {DependencyGraph.from_h} turns the retriever's +:hybrid+
      # strategy from a silent no-op (empty graph → no graph expansion) into
      # a working graph-expansion source.
      #
      # Contract: this path assumes an ephemeral store. A durable backend
      # (adapter reports +durable? => true+) owns its own persistence and
      # must be populated via the extraction/embed write path — rebuilding
      # it from +dependency_graph.json+ on every boot would stomp state the
      # durable store is supposed to preserve. When a future adapter declares
      # itself durable, this method raises {Woods::Storage::InapplicableBackend}
      # so the contributor adding the adapter sees the contract violation at
      # boot rather than shipping a store that silently disagrees with
      # +dependency_graph.json+. Mirrors the pattern +Snapshotter::Vector.dump+
      # uses for pgvector / Qdrant.
      #
      # Returns nil when the artifact or dependency graph file is absent so
      # Builder falls back to a fresh empty store — the pre-fix behaviour for
      # hosts that haven't run an extraction yet.
      #
      # Resolved through {Woods::Generation#payload_dir}, same as every other
      # payload artifact reader: a payload-born index (#164 payloads) keeps
      # +dependency_graph.json+ only under +payloads/gen-N/+, never at the
      # index root, so reading the root path unconditionally hydrated an
      # empty graph and silently no-op'd PageRank / graph expansion. Resolves
      # to the root itself for a flat (pre-payload) index, so this is a no-op
      # change for every index that predates payloads.
      #
      # @param config [Woods::Configuration]
      # @param artifact [Woods::IndexArtifact, nil]
      # @param strict [Boolean] when true (reload candidate path), a soft
      #   failure RAISES instead of degrading to an empty store — a reload
      #   must never swap a good live store for an empty candidate (M7)
      # @param marker [Woods::Generation::Marker, nil] resolve the payload
      #   through THIS generation marker instead of the currently published
      #   one (M7: the reload transaction reads the payload of the marker it
      #   captured, so a concurrent publish cannot mix a graph from another
      #   generation into the candidate bundle)
      # @return [Woods::Storage::GraphStore::Memory, nil]
      # @raise [Woods::Storage::InapplicableBackend] if the configured
      #   graph_store reports +durable? => true+
      def self.hydrated_graph_store(config, artifact, state = nil, strict: false, marker: nil)
        return nil unless artifact

        generation = Woods::Generation.new(output_dir: artifact.output_dir)
        payload_dir = generation.payload_dir(marker || generation.current)
        return nil unless Woods::IndexFile.present?(payload_dir, 'dependency_graph.json')

        require_relative '../dependency_graph'
        require_relative '../storage/graph_store'

        probe = Woods::Builder.new(config).build_graph_store
        if probe.durable?
          raise Woods::Storage::InapplicableBackend,
                'the configured graph_store reports durable? => true; ' \
                'boot rehydration from dependency_graph.json is only valid for ephemeral ' \
                'stores. Populate the durable backend via the extraction write path instead.'
        end

        # IndexFile reads UTF-8 whatever the locale (H1: under LANG=C a bare
        # read of a graph holding a non-ASCII identifier raised and became a
        # full retrieval outage), and never through a symlink.
        text = Woods::IndexFile.read(payload_dir, 'dependency_graph.json')
        graph = Woods::DependencyGraph.from_h(Woods::IndexFile.parse_json(text, 'dependency_graph.json', expect: Hash))
        Woods::Storage::GraphStore::Memory.new(graph)
      rescue Woods::Storage::InapplicableBackend
        raise
      rescue StandardError => e
        raise if strict

        warn "[woods-mcp] graph hydration failed (#{Woods::IndexFile.reported_failure(e)}); starting with empty store"
        state&.record_hydration_failure(:graph, e)
        nil
      end
      private_class_method :hydrated_graph_store

      # Suffix the Indexer appends when a single unit is split into
      # multiple embedding vectors — see
      # {Embedding::Indexer#collect_embed_items}. Vector rows are keyed
      # per-chunk (+Foo#chunk_0+) but metadata is keyed by the base
      # identifier (+Foo+), so hydration strips the suffix before the
      # lookup. Mirrors the pattern in {Retriever} and
      # {Retrieval::ContextAssembler}.
      CHUNK_SUFFIX_PATTERN = /#chunk_\d+\z/
      private_constant :CHUNK_SUFFIX_PATTERN

      # Back-fill the vector store's per-entry metadata hashes from the
      # metadata store. Only applies to in-memory vectors; metadata may be an
      # in-memory snapshot or the configured SQLite store. Durable vector
      # backends return nil from hydration and never reach this path.
      # Both callers hand over stores they built themselves —
      # boot's freshly hydrated pair and {.build_reload_candidates}'
      # off-side candidates (the M7 transaction retired the old in-place
      # variant that reached a LIVE store) — but the guard below still has
      # to hold: either store can turn out to be a durable adapter.
      def self.populate_vector_metadata(vector_store, metadata_store)
        return unless implements_own?(vector_store, :each_entry) && vector_store.respond_to?(:store)
        return unless metadata_store.respond_to?(:find)

        # Collect (id, vector) pairs in one pass; overwriting via #store
        # re-triggers the metadata update path without changing the
        # underlying flat buffer (store semantics: same id → overwrite
        # vector + metadata in place).
        entries = vector_store.each_entry.map { |id, vec, _meta| [id, vec] }
        entries.each do |id, vec|
          meta = metadata_store.find(id.to_s.sub(CHUNK_SUFFIX_PATTERN, ''))
          next if meta.nil? || (meta.respond_to?(:empty?) && meta.empty?)

          chunk_index = id.to_s[/#chunk_(\d+)\z/, 1].to_i
          chunk = Array(meta['embedding_chunks'])[chunk_index]
          facts = vector_filter_metadata(meta).merge(Chunking::ContributorChunks.vector_metadata(meta, chunk))
          vector_store.store(id, vec, facts)
        end
      end
      private_class_method :populate_vector_metadata

      # Does +object+ define +method_name+ itself, rather than merely
      # inheriting {Storage::VectorStore::Interface}'s default
      # {NotImplementedError} stub?
      #
      # Never test for this with a bare +respond_to?+ — the interface module
      # *defines* every method as a raising stub, so every adapter (including
      # pgvector/Qdrant, which implement +each_id+ but not +each_entry+)
      # answers +true+. That was B-108: {.populate_reloaded_vector_metadata}'s
      # guard used to be +respond_to?(:each_entry)+, which crashed the +reload+
      # tool the moment a durable backend was configured — +NotImplementedError+
      # is a +ScriptError+, which escapes every +rescue StandardError+ between
      # here and the stdio transport loop and killed the server. Mirrors
      # {Woods::Embedding::Indexer#implements_own?}.
      #
      # @param object [Object]
      # @param method_name [Symbol]
      # @return [Boolean]
      def self.implements_own?(object, method_name)
        return false unless object.respond_to?(method_name)
        return true unless defined?(Storage::VectorStore::Interface)

        object.method(method_name).owner != Storage::VectorStore::Interface
      end
      private_class_method :implements_own?

      # Reduce a metadata-store record to the SYMBOL-keyed subset the live
      # embed path writes per vector — see
      # {Embedding::Indexer#store_vectors}: +{ type:, identifier:, file_path: }+
      # — plus +namespace:+, which only the backfill can supply (the store
      # carries it per unit) and which namespace-filtered search after a
      # dump/reload depends on.
      #
      # The metadata store returns STRING-keyed records on every real
      # backend (SQLite round-trips through JSON.parse; InMemory stringifies
      # on store), while {Retrieval::SearchExecutor#build_vector_filters}
      # builds symbol-keyed filters and +VectorStore::InMemory#gather_candidates+
      # probes +meta[:type]+ directly. Back-filling the raw string-keyed
      # record therefore made every type-filtered +codebase_retrieve+ return
      # EMPTY on a dump-hydrated server (#150 item 5) — the live embed path
      # writes symbol keys, which is why in-process specs never saw it.
      # Nil fields are dropped rather than stored.
      #
      # @param meta [Hash] Metadata record (string- or symbol-keyed)
      # @return [Hash{Symbol => Object}] Symbol-keyed filter subset
      def self.vector_filter_metadata(meta)
        {
          type: meta['type'] || meta[:type],
          identifier: meta['identifier'] || meta[:identifier],
          file_path: meta['file_path'] || meta[:file_path],
          namespace: meta['namespace'] || meta[:namespace]
        }.compact
      end
      private_class_method :vector_filter_metadata

      # Return a hydrated InMemory vector store when Shape 2 applies
      # (in-memory configured + artifact on disk + resolved config) —
      # otherwise nil, which tells Builder to construct a fresh one.
      # Durable backends (pgvector, Qdrant) never match this path.
      #
      # A soft failure (transient I/O, corrupt dump) records the error on
      # +state+ so the boot status reflects store health instead of reporting
      # :hydrated over empty stores (M6). With +strict:+ (reload candidate
      # path) a soft failure raises instead — a reload must never swap a
      # good live store for an empty candidate (M7).
      def self.hydrated_vector_store(config, resolved, artifact, state = nil, strict: false)
        return nil unless artifact && resolved
        return nil unless config.vector_store == :in_memory

        Woods::Storage::Snapshotter::Vector.load_or_empty(artifact, resolved_config: resolved)
      rescue Woods::MCP::BootstrapError, ArgumentError
        # Config-invalid failures — ArgumentError signals a misconfigured
        # output_dir (dump_dir outside dumps_root) or a programming bug,
        # not a transient I/O issue. Operators must see these.
        raise
      rescue StandardError => e
        raise if strict

        warn "[woods-mcp] vector hydration failed (#{Woods::IndexFile.reported_failure(e)}); starting with empty store"
        state&.record_hydration_failure(:vector, e)
        nil
      end
      private_class_method :hydrated_vector_store

      def self.hydrated_metadata_store(config, resolved, artifact, state = nil, strict: false)
        return nil unless artifact && resolved
        return nil unless config.metadata_store == :in_memory

        Woods::Storage::Snapshotter::Metadata.load_or_empty(artifact, resolved_config: resolved)
      rescue Woods::MCP::BootstrapError, ArgumentError
        raise
      rescue StandardError => e
        raise if strict

        warn "[woods-mcp] metadata hydration failed (#{Woods::IndexFile.reported_failure(e)}); " \
             'starting with empty store'
        state&.record_hydration_failure(:metadata, e)
        nil
      end
      private_class_method :hydrated_metadata_store

      def self.probe_and_mark_state(config, state)
        provider = Woods::Builder.new(config).build_embedding_provider
        ProviderProbe.reachable!(provider)
        state.mark(:hydrated)
      rescue ProviderUnreachable => e
        state.mark(:degraded, reason: e)
        warn "[woods-mcp] provider unreachable at boot: #{e.url} (#{e.reason}); " \
             'starting degraded — will retry on first query'
      end
      private_class_method :probe_and_mark_state

      # Derive the final boot status from store health (M6). Reaching the
      # provider is not enough to claim :hydrated: a hydration soft-failure
      # left empty in-memory stores, and a "healthy" status on top of them
      # presents a server that answers everything with nothing as fully
      # operational. Provider-unreachable degradations keep their reason;
      # only a false :hydrated is corrected.
      def self.derive_state_from_store_health(state)
        return unless state.hydration_failed? && state.status == :hydrated

        state.mark(:degraded, reason: state.hydration_failures.values.first)
      end
      private_class_method :derive_state_from_store_health
    end
  end
end
