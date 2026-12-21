# frozen_string_literal: true

require 'active_support/core_ext/object/blank'
require 'active_support/core_ext/string/inflections'
require 'digest'
require 'json'
require 'pathname'
require 'set'

require_relative '../atomic_file'
require_relative '../build_identity'
require_relative '../generation'
require_relative '../graph_analyzer'
require_relative '../source_inputs/status'
require_relative '../unit_file_read'
require_relative '../resilience/incremental_readiness'
require_relative 'identifier_suggestions'
require_relative 'search_query'
require_relative 'search_results'
require_relative 'served_identity'
require_relative '../retrieval/scope'
require_relative '../retrieval/scope_corpus'
require_relative 'traversal_evidence'

module Woods
  module MCP
    # Reads extraction output from disk for the MCP server.
    #
    # Lazy-loads unit JSON files on demand with an LRU-ish cache cap.
    # Builds an identifier index from _index.json files for fast lookups.
    #
    # @example
    #   reader = IndexReader.new("/path/to/woods")
    #   reader.find_unit("Post")      # => Hash (full unit data)
    #   reader.list_units(type: "model") # => Array<Hash>
    #
    class IndexReader
      # Directories that correspond to extractor types in the output.
      # Must stay in sync with Extractor::EXTRACTORS keys.
      TYPE_DIRS = %w[
        models controllers graphql components view_components
        services jobs mailers serializers managers policies validators
        concerns routes middleware i18n pundit_policies configurations
        engines view_templates migrations action_cable_channels
        scheduled_jobs rake_tasks state_machines events decorators
        database_views database_tables external_consumers caching factories test_mappings test_support rails_source
        poros libs packages graphql_operations config_files js_modules docs
        ruby_classes ruby_modules ruby_methods ruby_files
      ].freeze

      # Singular type name for each directory (used in search filtering).
      # Derived from TYPE_DIRS via ActiveSupport singularize — no manual sync needed.
      DIR_TO_TYPE = TYPE_DIRS.to_h { |dir| [dir, dir.singularize] }.freeze

      TYPE_TO_DIR = DIR_TO_TYPE.invert.freeze

      # Most output directories contain one unit type. RailsSourceExtractor
      # emits gem_source units in rails_source/, RouteExtractor emits route_file
      # units in routes/, while GraphQL publishes four subtypes in graphql/. Search accepts directory-family aliases and
      # concrete types, and returns each unit's actual public type.
      UNIT_TYPES_BY_DIR = DIR_TO_TYPE.transform_values { |type| [type].freeze }
                                     .merge('rails_source' => %w[rails_source gem_source].freeze,
                                            'routes' => %w[route route_file].freeze,
                                            'graphql' => %w[graphql_type graphql_mutation graphql_resolver
                                                            graphql_query].freeze)
                                     .freeze
      UNIT_TYPE_TO_DIR = UNIT_TYPES_BY_DIR.each_with_object({}) do |(directory, types), result|
        types.each { |type| result[type] = directory }
      end.freeze

      # The directory names that stand for every type their directory holds:
      # the documented `graphql` and `rails_source` family aliases. Any other
      # name, including `route` (whose `routes/` directory also holds
      # `route_file` units), means its own unit type only. UNIT_TYPES_BY_DIR
      # still says which types a directory may hold; this says which names
      # select a whole directory.
      DIRECTORY_FAMILY_ALIASES = %w[graphql rails_source].freeze

      # Maximum number of loaded unit files to cache in memory.
      MAX_UNIT_CACHE = 50

      # @param index_dir [String] Path to extraction output directory
      # @param auto_refresh [Boolean] re-read the index when its published
      #   generation moves. On by default; specs that assert caching behaviour
      #   turn it off.
      # @param require_index [Boolean] refuse a directory that holds no
      #   published index. False for a server awaiting its first index: the
      #   reader then adopts the first generation through {#ensure_fresh!}.
      # @raise [ArgumentError] if directory doesn't exist or no published index
      #   resolves, unless +require_index+ is false
      def initialize(index_dir, auto_refresh: true, require_index: true)
        @index_dir = Pathname.new(index_dir)
        raise ArgumentError, "Index directory does not exist: #{index_dir}" if require_index && !@index_dir.directory?
        if require_index && !manifest_present?
          raise ArgumentError, "Could not resolve a published Woods index in: #{@index_dir.expand_path}\n" \
                               'Expected generation.json pointing to a payload manifest.json, ' \
                               'or a legacy flat manifest.json. ' \
                               'Point IndexReader at an existing index root. ' \
                               'If no index exists, run `bundle exec rake woods:extract` in your Rails app.'
        end

        @unit_cache = {}
        @domain_clusters_cache = {}
        @unit_cache_signatures = {}
        @index_cache = {}
        @index_identifier_sets = {}
        @unit_filenames = {}
        @memo_cache = {}
        @cache_epoch = 0
        @auto_refresh = auto_refresh
        @pin_depth = 0
        @pin_owners = Hash.new(0)
        @exclusive_waiters = 0
        @exclusive_owner = nil
        # Pins waiting for the held pins to drain so a moved generation can be
        # adopted (MCP-5). Gates NEW pin entries exactly as @exclusive_waiters
        # does, so sustained overlapping traffic cannot pin the reader on a
        # retired generation indefinitely.
        @refresh_waiters = 0
        @freshness_mutex = Mutex.new
        @freshness_condition = ConditionVariable.new
        # Separate from @freshness_mutex: the LRU bookkeeping must not
        # serialize behind a generation check, and a reader that took the
        # freshness lock must be able to touch the caches without deadlocking.
        @cache_mutex = Mutex.new
        # A first recent_changes read may populate a bucket while other HTTP
        # requests are pinned to the same generation.
        @recent_changes_mutex = Mutex.new
        @recent_changes_cache = {}
        @generation = Woods::Generation.new(output_dir: @index_dir)
        @loaded_generation = nil
        @loaded_token = nil
        @loaded_marker = nil
        @generation_signature = nil
        @payload_retention_pin = nil
        # The directory the loaded generation's payload lives in. nil until a
        # generation naming a payload is loaded; {#payload_dir} then falls back
        # to the index root, which is every flat/pre-pointer index.
        @payload_dir = nil
      end

      # The generation this reader's caches were populated from.
      #
      # @return [Integer, nil] nil until something has been read
      attr_reader :loaded_generation

      # The marker of the generation this reader's caches were populated
      # from: what a pinned caller reports beside the manifest it read, so the
      # two describe one snapshot without reading `generation.json` again.
      #
      # @return [Woods::Generation::Marker, nil] nil until a published
      #   generation has been loaded (and for a flat index without one)
      attr_reader :loaded_marker

      # Cache identity includes the publish token: overlapping writers can
      # legitimately publish the same number with a different immutable payload.
      def generation_identity
        ensure_fresh!
        @cache_mutex.synchronize { current_generation_identity }
      end

      # Drop caches if the index has been rewritten since they were populated.
      #
      # This is what makes the MCP `reload` tool an optimization rather than a
      # correctness requirement. A long-lived server used to hold whatever it
      # read at boot until someone thought to call `reload` — so an agent
      # working alongside a running extraction got answers describing the tree
      # as of the last time the server happened to start.
      #
      # Called at the top of every public read. The cost is one `File.stat` of
      # a ~100-byte file; the file is only parsed when its mtime or size moved,
      # and the caches are only dropped when the generation number actually
      # advanced. An index with no generation file (written before generations
      # existed, or by a third party) never refreshes — same behaviour as
      # before.
      #
      # The check-and-reload is a mutex-guarded critical section. The stdio
      # transport serializes tool calls, but `woods-mcp-http` runs handlers on
      # its Rack server's request threads — and unguarded, two concurrent reads
      # race the signature bookkeeping: duplicate `reload!`s, or one request's
      # freshly populated caches dropped mid-sequence by the other's refresh.
      #
      # @return [Integer, nil] the generation now loaded, or nil when the
      #   caches were already current
      def ensure_fresh!
        return nil unless @auto_refresh

        thread = Thread.current
        @freshness_mutex.synchronize do
          wait_for_generation_access(thread)
          refresh_if_stale
        end
      end

      # Suppress cache invalidation for the duration of a block.
      #
      # {#ensure_fresh!} runs per read, which bounds staleness but does not
      # make a *sequence* of reads consistent: a caller that reads the manifest
      # and then a unit can straddle two generations if a write lands between
      # them. Both halves describe a real state of the tree, but not the same
      # one.
      #
      # Wrapping a multi-read operation checks freshness once, up front, and
      # then holds it — so nothing already cached is dropped and re-read at a
      # newer generation partway through.
      #
      # **What this does not do on a flat index:** an artifact that has never
      # been read is loaded from whatever is on disk when the block reaches it.
      # Guaranteeing more would mean materializing the whole index on entry,
      # which is what {#warmup!} costs, per request. When the loaded generation
      # names an immutable payload directory (its {Woods::Generation} carries a
      # +payload+ pointer), that gap is closed for free: every read in the
      # block resolves through {#payload_dir}, which is fixed at pin entry and
      # names one immutable snapshot, so a never-read artifact still comes from
      # the pinned generation even as a newer payload is published. A flat
      # index carries no pointer and keeps the old behaviour — see
      # docs/WATCH_DAEMON.md.
      #
      # Pins are *refcounted*, not a boolean. Under a threaded transport two
      # requests can hold pins at once, and with a boolean the first to finish
      # unpinned the reader while the second still relied on it — its remaining
      # reads could then be invalidated mid-sequence, the exact tear this
      # method exists to prevent. Freshness is checked when the depth goes
      # 0 → 1; nested pins and the reads of a pin already held ride the
      # generation it entered on, and invalidation resumes when the last pin
      # releases.
      #
      # **Bounded staleness under sustained overlap (MCP-5).** Refresh used to
      # be attempted ONLY at depth 0 → 1, so on a threaded transport with
      # enough concurrent traffic — several agents against one shared
      # `woods-mcp-http`, the deployment stateless mode exists for — the depth
      # never reached 0 and a retired generation was served indefinitely, with
      # nothing in the response saying so. A pin that arrives after the
      # generation signature moved while pins are held now registers as a
      # refresh waiter: like {#with_exclusive_reload}'s waiters it gates NEW
      # pin entries, waits for the held pins to drain, refreshes, and admits
      # the queue. Nested pins and existing holders are exempt, so the drain
      # can always complete. The cost is one drain per published generation.
      #
      # The Index MCP server applies this around reader-backed handlers. Direct
      # IndexReader callers remain responsible for pinning any multi-read
      # operation that must not refresh between accessors.
      #
      # @example
      #   reader.with_pinned_generation { [reader.manifest, reader.find_unit("Post")] }
      #
      # @yield the block to run against a single generation
      # @return [Object] the block's value
      def with_pinned_generation
        thread = Thread.current
        exclusive_owner = false
        @freshness_mutex.synchronize do
          if @exclusive_owner.equal?(thread)
            exclusive_owner = true
          else
            wait_for_generation_access(thread)
            drain_for_pending_refresh(thread)
            refresh_if_stale if @auto_refresh && @pin_depth.zero?
            acquire_payload_retention_pin if @pin_depth.zero?
            @pin_depth += 1
            @pin_owners[thread] += 1
          end
        end

        begin
          yield
        ensure
          release_generation_pin(thread) unless exclusive_owner
        end
      end

      # Reload all cached index state while excluding pinned readers.
      #
      # Existing pins may finish and nest normally. Once an exclusive reload is
      # waiting, new pins wait until the reload block has assembled its result.
      #
      # @yieldparam manifest [Hash] the manifest loaded after caches are cleared
      # @return [Object] the block's value
      # @raise [ThreadError] when upgrading a pin or nesting an exclusive reload
      def with_exclusive_reload
        with_exclusive_generation do
          reload!
          yield manifest
        end
      end

      # Hold the exclusive generation lock WITHOUT refreshing anything.
      #
      # This is the swap lock the reload transaction (M7) acquires after its
      # candidate stores are built off-side. Inside the block the caller
      # rechecks the generation and then swaps atomically; the reader's own
      # caches are reloaded by the caller ONLY after the recheck passes, so a
      # failed recheck leaves the previous fully aligned generation untouched.
      # {#with_exclusive_reload} is this lock plus the unconditional reload.
      #
      # Waiters follow the same rules as {#with_exclusive_reload}: in-flight
      # pins finish before the block runs, and new pins wait while it is held.
      #
      # @yield no arguments
      # @return [Object] the block's value
      # @raise [ThreadError] when upgrading a pin or nesting an exclusive lock
      def with_exclusive_generation
        thread = Thread.current
        acquire_exclusive_generation(thread)

        begin
          yield
        ensure
          release_exclusive_generation(thread)
        end
      end

      # Raised at a {#yield_point!} inside {#yielding_to_drains} when another
      # thread is waiting for the held generation pins to drain. Unwinding
      # releases this thread's pins (and any lock taken inside them), and
      # {#yielding_to_drains} runs its block again once the waiter is through.
      class PinYielded < StandardError; end

      YIELDING_KEY = :woods_index_reader_yielding
      private_constant :YIELDING_KEY

      # Run work that holds generation pins for a long time but may give them
      # up and start over: the background cache warm-up the server runs after answering `initialize`.
      #
      # An ordinary pin holder is never interrupted; an exclusive reload or a
      # refresh drain (MCP-5) waits for it, and while it waits every NEW pin
      # waits behind it. For a request-sized pin that is the point. For the
      # warm-up, which pins for the whole corpus read (seconds on a large
      # index), it would turn one `reload`, or one publish, into a stall of
      # every tool call until the warm-up ends, past any wait cap. Inside this
      # block {#yield_point!} unwinds instead, and the block is retried: its
      # next pin waits for the reload or refresh like any new pin, then warms
      # the generation that is now current. A warm-up yields only to a waiter,
      # never to plain traffic, so it always finishes once waiters stop.
      #
      # @yield the work to run; must be safe to run again from the start
      # @return [Object] the block's value
      def yielding_to_drains
        previous = Thread.current[YIELDING_KEY]
        Thread.current[YIELDING_KEY] = self
        begin
          yield
        rescue PinYielded
          retry
        ensure
          Thread.current[YIELDING_KEY] = previous
        end
      end

      # A safe point in long pinned work: inside {#yielding_to_drains}, raise
      # {PinYielded} when a pin drain is being waited for; anywhere else, a
      # no-op. Nothing built since the last safe point may be published
      # before it, so callers place it before work, not after.
      #
      # @return [void]
      # @raise [PinYielded]
      def yield_point!
        return unless Thread.current[YIELDING_KEY].equal?(self)

        raise PinYielded, 'yielding generation pins to a waiting reload or refresh' if drain_requested?
      end

      # @return [Boolean] true while an exclusive reload or a refresh drain is
      #   waiting for the held pins to be released
      def drain_requested?
        @freshness_mutex.synchronize { @exclusive_waiters.positive? || @refresh_waiters.positive? }
      end

      # Pre-populate cached state so the first MCP tool call doesn't pay
      # for disk reads + JSON parsing.
      #
      # Touches every lazy accessor: manifest, summary, dependency_graph,
      # graph_analysis, and the identifier_map (which reads all _index.json
      # files). Each step is individually rescued so a missing optional
      # artefact (e.g. graph_analysis.json) never blocks the rest.
      #
      # Safe to call multiple times — lazy accessors short-circuit on the
      # memoized value.
      #
      # @return [Hash] Per-step outcome: `{step => true | Exception}`
      def warmup!
        with_pinned_generation { warmup_steps }
      end

      # Clear all cached state so the next access re-reads from disk.
      #
      # @return [void]
      def reload!
        @cache_mutex.synchronize { reset_caches_locked! }
        @recent_changes_mutex.synchronize { @recent_changes_cache = {} }
      end

      # The directory the current read resolves payload artifacts against —
      # manifest, summary, graph, per-type indexes, unit files and precomputed
      # flows. It is the immutable payload directory the loaded generation
      # names, or the index root for a flat/pre-pointer index.
      #
      # Fixed for the life of a pin (only {#refresh_if_stale} moves it, and
      # pins suppress refresh), so every artifact of a pinned read resolves
      # through one generation. Public because callers that read payload files
      # without going through this reader — the flow assembler, the
      # precomputed-flow loader — have to resolve to the same generation this
      # reader is serving, not to whatever is published when they look.
      #
      # @return [Pathname]
      def payload_dir
        ensure_fresh!
        current_payload_dir
      end

      # Environment variable naming the source root to verify against,
      # overriding both the recorded root and the re-resolved one.
      SOURCE_ROOT_ENV = 'WOODS_SOURCE_ROOT'

      # Verify the immutable payload this reader is actually serving. Do not
      # cache source results: an edit can occur without an index generation move.
      #
      # The source root is +WOODS_SOURCE_ROOT+ when set. Otherwise it is the
      # root the index recorded, or, when that path is not reachable here (a
      # checkout served under another path), the application that owns the
      # served index directory ({ServedIdentity.app_root}). A re-resolved root
      # counts only on an identity tie ({SourceInputs::RelocatedRoot}).
      def source_freshness(mode: 'quick')
        explicit = ENV.fetch(SOURCE_ROOT_ENV, '').to_s
        explicit = nil if explicit.strip.empty?
        with_pinned_generation do
          SourceInputs::Status.new(output_dir: @index_dir, payload_dir: current_payload_dir,
                                   generation: @payload_dir ? @loaded_generation : 0, mode: mode, root: explicit,
                                   relocated_root: explicit ? nil : ServedIdentity.app_root(@index_dir.to_s)).call
        end
      end

      # Whether the served generation can take an incremental run. Memoized
      # with the other per-generation reads: the cache check parses a file of
      # up to 64 MiB, and {#reload!} drops the result when the generation moves.
      #
      # @return [Woods::Resilience::IncrementalReadiness::Result]
      def incremental_readiness
        ensure_fresh!
        fetch_cached(:incremental_readiness) { Resilience::IncrementalReadiness.new(index_dir: @index_dir).call }
      end

      # @return [Hash] Parsed manifest.json
      def manifest
        ensure_fresh!
        fetch_cached(:manifest) { parse_json('manifest.json') }
      end

      # Template engines the extraction pipeline currently understands.
      # Delegates to {ViewTemplateExtractor.supported_template_engines} so
      # the list stays honest as engines are added or removed. Surfaced by
      # the MCP `structure` tool (#86).
      #
      # @return [Array<Symbol>]
      def template_engines
        require_relative '../extractors/view_template_extractor'
        Woods::Extractors::ViewTemplateExtractor.supported_template_engines.dup
      end

      # @return [String, nil] SUMMARY.md content, or nil if not present
      def summary
        ensure_fresh!
        fetch_cached(:summary) { IndexFile.read_if_present(current_payload_dir, 'SUMMARY.md') }
      end

      # @return [Woods::DependencyGraph] Graph loaded from disk
      def dependency_graph
        ensure_fresh!
        fetch_cached(:dependency_graph) { Woods::DependencyGraph.from_h(raw_graph_data) }
      end

      # Domain clusters for the pinned generation, computed once per exact
      # +min_size+ and +types+. Paging parameters are applied by the caller.
      #
      # @param min_size [Integer]
      # @param types [Array<String>, nil]
      # @return [Array<Hash>] clusters, largest first
      def domain_clusters(min_size:, types: nil)
        ensure_fresh!
        key = nil
        epoch = nil
        cached = @cache_mutex.synchronize do
          key = [current_generation_identity, min_size, types&.map(&:to_s)]
          epoch = @cache_epoch
          @domain_clusters_cache[key]
        end
        return cached if cached

        clusters = Woods::GraphAnalyzer.new(dependency_graph)
                                       .domain_clusters(min_size: min_size, types: types, boundary_edge_limit: nil)
        @cache_mutex.synchronize do
          return clusters unless @cache_epoch == epoch
          return @domain_clusters_cache[key] if @domain_clusters_cache.key?(key)

          @domain_clusters_cache.shift while @domain_clusters_cache.size >= DOMAIN_CLUSTERS_CACHE_SIZE
          @domain_clusters_cache[key] = clusters
        end
      end

      # @return [Hash] Parsed graph_analysis.json
      def graph_analysis
        ensure_fresh!
        fetch_cached(:graph_analysis) { parse_json('graph_analysis.json') }
      end

      # The request flows a best-effort extraction could not assemble (W-14,
      # #764), from +skipped_files.json+ of the pinned payload: each with
      # +entry_point+, +controller+, +action+, +reason+ and +error+. Empty
      # when none failed, when flows were precomputed fail closed or not at
      # all, or when the generation predates the report.
      #
      # @return [Array<Hash>]
      def flow_failures
        ensure_fresh!
        fetch_cached(:flow_failures) do
          text = IndexFile.read_if_present(current_payload_dir, 'skipped_files.json')
          report = text ? Woods::IndexFile.parse_json(text, 'skipped_files.json', expect: Hash) : {}
          Array(report['flow_failures']).grep(Hash)
        end
      end

      # Total count of files skipped during extraction from `skipped_files.json`.
      #
      # Returns `0` when no files were skipped, the report is absent, or the
      # report cannot be parsed.
      #
      # @return [Integer]
      def skipped_files_count
        ensure_fresh!
        fetch_cached(:skipped_files_count) do
          text = IndexFile.read_if_present(current_payload_dir, 'skipped_files.json')
          report = text ? Woods::IndexFile.parse_json(text, 'skipped_files.json', expect: Hash) : {}
          report['total'].to_i
        rescue StandardError
          0
        end
      end

      # Find a single unit by identifier.
      #
      # With +type:+ the read is guarded (symlinked directory or file refused,
      # the index entry and the unit body must both name +identifier+, bytes
      # decoded as UTF-8 regardless of locale) and reads the one type
      # directory, so an identifier shared across types cannot be shadowed.
      # +type+ is an actual unit type, or the `graphql` family alias, which
      # matches every GraphQL subtype. `rails_source` is both a family and a
      # unit type and resolves to the unit type here (a `gem_source` unit is
      # found only as `gem_source`); {Woods::PublishedIndex#unit} expands the
      # family through {#unit_types_for}. This is the one typed-read path:
      # {Woods::PublishedIndex#unit} delegates here (F7).
      #
      # @param identifier [String] Unit identifier (e.g. "Post", "Api::V1::HealthController")
      # @param type [String, nil] actual unit type or directory-family alias
      # @return [Hash, nil] Full unit data or nil if not found
      # @raise [IOError] on a typed read of a payload that fails a guard, or of a
      #   listed unit file that is missing, cannot be opened or will not parse
      def find_unit(identifier, type: nil)
        if type
          return with_pinned_generation do
            dir = UNIT_TYPE_TO_DIR[type] || TYPE_TO_DIR[type]
            next nil unless dir

            unit = typed_unit(dir, identifier)
            unit if unit && (unit['type'] == type || !UNIT_TYPE_TO_DIR.key?(type))
          end
        end
        ensure_fresh!
        location = identifier_map[identifier]
        return nil unless location

        unit = load_unit(location[:type_dir], location[:filename])
        unless unit.is_a?(Hash) && unit['identifier'] == identifier
          raise IOError, build_gap_message || "unit identity mismatch: #{location[:type_dir]}/"
        end

        unit
      end

      # The unit +identifier+ names in a directory family, whatever its member
      # type: a `gem_source` unit under `rails_source`, any GraphQL subtype
      # under `graphql`. Same guards as a typed {#find_unit}; one read. This is
      # the family-alias meaning {Woods::PublishedIndex} documents, kept apart
      # from {#find_unit}, where `rails_source` names the unit type.
      #
      # +family+ is read as a directory name, not checked against
      # {DIRECTORY_FAMILY_ALIASES}: {Woods::PublishedIndex} also uses it to
      # learn the type of an older `routes/` index entry that carries none.
      #
      # @param identifier [String]
      # @param family [String] directory name in singular form (`graphql`,
      #   `rails_source`, `route`)
      # @return [Hash, nil] nil when +family+ is not a directory or does not
      #   list +identifier+
      # @raise [IOError] when the read fails a payload guard
      def find_family_unit(identifier, family)
        with_pinned_generation do
          dir = TYPE_TO_DIR[family]
          next nil unless dir

          typed_unit(dir, identifier)
        end
      end

      # Types `lookup`'s +type:+ accepts: every actual published unit type plus
      # the `graphql` directory-family alias. `rails_source` is accepted as the
      # unit type it also names; the family read is {#find_family_unit}.
      #
      # @return [Array<String>] sorted
      def lookup_types
        (TYPE_TO_DIR.keys | UNIT_TYPE_TO_DIR.keys).sort
      end

      # @param type [String]
      # @return [Boolean] whether {#find_unit} can resolve +type:+ at all
      def lookup_type?(type)
        TYPE_TO_DIR.key?(type) || UNIT_TYPE_TO_DIR.key?(type)
      end

      # The actual unit types a +type:+ argument stands for: itself for a unit
      # type (`model`, `gem_source`, `route`), every member of the directory for
      # a {DIRECTORY_FAMILY_ALIASES} name (`graphql`, and `rails_source`, which
      # is also a member and comes first), nothing for an unknown type.
      # `route` is not an alias: it never selects the `route_file` units that
      # share `routes/`. `search`, {#recent_changes} and
      # {Woods::PublishedIndex#unit}/{Woods::PublishedIndex#units} all read
      # their type filter through this.
      #
      # @param type [String]
      # @return [Array<String>]
      def unit_types_for(type)
        return UNIT_TYPES_BY_DIR.fetch(TYPE_TO_DIR.fetch(type)) if DIRECTORY_FAMILY_ALIASES.include?(type)

        UNIT_TYPE_TO_DIR.key?(type) ? [type] : []
      end

      # Every published type an identifier is indexed under, read from the
      # per-type index files, so an untyped lookup can disclose a shared
      # identifier instead of silently returning whichever type directory
      # sorts last in {TYPE_DIRS}.
      #
      # @param identifier [String]
      # @return [Array<String>] sorted actual unit types; empty when unknown
      def identifier_types(identifier)
        ensure_fresh!
        TYPE_DIRS.flat_map do |dir|
          read_index(dir).filter_map do |entry|
            next unless entry.is_a?(Hash) && entry['identifier'] == identifier

            entry['scope_type'] || entry['type'] || single_type_for(dir)
          end
        end.uniq.sort
      end

      # Near matches for an identifier this generation does not hold: the
      # same name under a namespace or another type, the owner of a
      # `Class#method`, the units of a file path, a misspelling. Read from the
      # per-type index entries; no unit file is opened.
      #
      # @param identifier [String]
      # @param limit [Integer]
      # @return [Array<Hash>] `{ identifier:, type: }`, best match first
      def suggest_identifiers(identifier, limit: IdentifierSuggestions::LIMIT)
        ensure_fresh!
        entries = TYPE_DIRS.flat_map do |dir|
          read_index(dir).filter_map do |entry|
            next unless entry.is_a?(Hash)

            entry.merge('type' => entry['scope_type'] || entry['type'] || single_type_for(dir))
          end
        end
        IdentifierSuggestions.for(identifier, entries, limit: limit)
      end

      # List index entries, optionally filtered by type or by type directory.
      #
      # +type:+ follows {#unit_types_for}: a unit type lists that type only
      # (`route` never lists the `route_file` units that share `routes/`), a
      # family alias lists its whole directory, and an unknown type lists
      # nothing. An entry of a shared directory that names no type of its own
      # (an older index) is typed by reading its unit. +directory:+ lists one
      # type directory whole, whatever types it holds.
      #
      # @param type [String, nil] unit type or family alias (e.g. "model", "graphql")
      # @param directory [String, nil] type directory (e.g. "routes")
      # @return [Array<Hash>] Index entries for matching units
      # @raise [ArgumentError] when both +type:+ and +directory:+ are given
      # @raise [IOError] when typing an older entry fails a payload guard
      def list_units(type: nil, directory: nil)
        raise ArgumentError, 'list_units takes type: or directory:, not both' if type && directory

        return list_units_of_type(type) if type

        ensure_fresh!
        dirs = if directory
                 TYPE_DIRS.include?(directory) ? [directory] : []
               else
                 TYPE_DIRS
               end
        dirs.flat_map { |dir| read_index(dir) }
      end

      def list_units_of_type(type)
        expanded = unit_types_for(type)
        return [] if expanded.empty?

        dir = UNIT_TYPE_TO_DIR.fetch(expanded.first)
        members = UNIT_TYPES_BY_DIR.fetch(dir)
        with_pinned_generation do
          entries = read_index(dir)
          next entries if (members - expanded).empty?

          entries.select do |entry|
            actual = if members.include?(entry['type'])
                       entry['type']
                     else
                       typed_unit(dir,
                                  entry['identifier'])&.fetch('type')
                     end
            expanded.include?(actual)
          end
        end
      end
      private :list_units_of_type

      # Enumerate complete typed published units, holding one generation pin.
      # Bulk consumers must fail closed on a corrupt/missing entry instead of
      # silently constructing a partial retrieval index. Bare-name lookup cannot
      # do this because multiple types can legitimately share an identifier.
      #
      # @param decode [#call, nil] turns a unit file's checked UTF-8 bytes
      #   into its data; nil parses them. Every result is still validated as
      #   the typed unit its entry names. A bulk consumer reading two
      #   generations can share one parse between equivalent files.
      # @param reuse [#fetch, #store, nil] a consumer's table of decoded units
      #   by file identity (see {#read_published_unit}): `fetch(key, identity)`
      #   answers the decoded data of an unchanged file, or nil, and
      #   `store(key, identity, data)` is told each file decoded. A payload
      #   seeded from the generation before keeps every unchanged unit file as
      #   a hard link of the earlier one, so a consumer reading generation
      #   after generation decodes only what changed.
      # @yieldparam unit [Hash]
      # @raise [IOError] when a listed unit file is missing, cannot be opened,
      #   will not parse or fails a guard
      def each_unit(decode: nil, reuse: nil)
        return enum_for(__method__, decode: decode, reuse: reuse) unless block_given?

        with_pinned_generation do
          TYPE_DIRS.each do |dir|
            directory = current_payload_dir.join(dir)
            raise IOError, "symlink unit directory: #{dir}" if directory.symlink?

            entries = published_unit_entries(dir)
            seen = Set.new
            entries.each do |entry|
              id = entry.is_a?(Hash) && entry['identifier']
              unless id.is_a?(String) && !id.empty? && seen.add?(id)
                raise IOError, "invalid or duplicate unit identifier in #{dir}/_index.json"
              end

              yield read_published_unit(dir, id, decode: decode, reuse: reuse)
            end
          end
        end
      end

      # Default phase-2 (metadata/source_code) budget. With no explicit unit
      # count, search reads every candidate unit body the published index
      # lists, stopping early only past this many bytes of unit JSON or this
      # many seconds of wall time. Measured on ~10k-unit indexes (75-95 MB of
      # unit JSON), a full source_code scan takes 0.3-0.8s warm and 1.3-4.6s
      # from a cold page cache; these caps cover roughly 2.5x such an index
      # and bound a cold worst case. WOODS_SEARCH_MAX_SCAN (or +max_scan:+)
      # replaces both caps with an exact unit count.
      DEFAULT_SEARCH_MAX_SCAN_BYTES = 256 * 1024 * 1024
      DEFAULT_SEARCH_MAX_SCAN_SECONDS = 10
      DOMAIN_CLUSTERS_CACHE_SIZE = 8

      # Wall-clock budget for a single match against the user-supplied search
      # pattern (audit P5). The query is compiled as a raw Ruby regex; a
      # pattern with catastrophic backtracking would otherwise stall the
      # dispatch thread indefinitely. Ruby 3.2+ can enforce a per-match limit
      # at the engine level (Regexp.new(timeout:)); on older Rubies the
      # pattern compiles without one and this constant is unused.
      SEARCH_PATTERN_TIMEOUT = 0.1
      # Maximum pattern length compiled as a raw regex on Ruby < 3.2 (which
      # lacks Regexp.new(timeout:)). Longer or backtracking-prone patterns fall
      # back to an escaped literal match.
      LEGACY_REGEX_MAX_LENGTH = 256
      LEGACY_UNSAFE_REGEX = /[+*?{]|\\[1-9]|\\k</

      # Search units by case-insensitive pattern.
      #
      # Phase 1: match identifiers from index files (cheap).
      # Phase 2: lazy-load unit files for metadata/source_code matching.
      #
      # The query is compiled as a raw Ruby regex with IGNORECASE. If the pattern
      # is invalid, it falls back to an escaped literal match.
      #
      # A "broad" pattern is one that matches more than 50% of the entries in a
      # type directory. Broad patterns still run but the result includes a :note.
      #
      # Phase-2 scan reads every candidate unit by default, bounded by
      # {DEFAULT_SEARCH_MAX_SCAN_BYTES} and {DEFAULT_SEARCH_MAX_SCAN_SECONDS}.
      # WOODS_SEARCH_MAX_SCAN, or +max_scan+ for one call, replaces both caps
      # with a unit count. When a cap stops the scan the result includes
      # :partial => true and a hint that names the unread remainder; an empty
      # partial result is not evidence of absence. A deep search's +:scan+
      # names how many candidate bodies it read (+scanned_units+, +scanned_bytes+)
      # of how many it had queued (+candidate_units+), how many units the
      # searched types hold (+total_units+), the +budget+ applied and, when it
      # stopped early, which cap it hit (+limit_hit+: units, bytes or seconds).
      #
      # Identifier matches rank by match quality, independent of directory
      # and summary order: the exact identifier, then an exact short name
      # (the last +::+ segment, a table's name after +table:+, a path
      # segment; a route ranks by its path, not its verb), then prefixes,
      # then any other match; shorter names first within a rank. Deep-field
      # matches follow them in scan order.
      #
      # The optional +exact_prefix+ / +exact_suffix+ filters restrict results to
      # identifiers whose start/end matches the given string literally (case-
      # insensitive). They are ANDed with the +query+ regex and are safer than
      # hand-escaping regex anchors — metacharacters like +::+ are treated as
      # literal text.
      #
      # @param query [String, nil] Search pattern (case-insensitive regex). Optional when
      #   +exact_prefix+ or +exact_suffix+ is provided; otherwise required.
      # @param types [Array<String>, nil] Filter to these singular type names
      # @param fields [Array<String>] Fields to search: "identifier", "metadata", "source_code"
      # @param limit [Integer] Maximum results to return
      # @param limit [Integer] Maximum results to return (default: 20)
      # @param offset [Integer] Number of ranked matches to skip (default: 0)
      # @param exact_prefix [String, nil] Literal identifier prefix filter (case-insensitive)
      # @param exact_suffix [String, nil] Literal identifier suffix filter (case-insensitive)
      # @param max_scan [Integer, nil] deep-field scan budget for this call, in
      #   unit bodies; nil keeps WOODS_SEARCH_MAX_SCAN or the default byte and
      #   time caps. An in-process caller can size it to the index.
      # @return [Hash] results, pagination metadata, optional note/partial, and explicit completeness evidence
      # @raise [ArgumentError] when all of query, exact_prefix, and exact_suffix are blank,
      #   +offset+ is negative/non-integer, or +max_scan+ is not a positive Integer
      def search(query = nil, types: nil, fields: %w[identifier], limit: 20, offset: 0,
                 exact_prefix: nil, exact_suffix: nil, packages: nil, source_paths: nil, max_scan: nil)
        # Keep summaries, typed deep reads and lookahead on one generation,
        # including when publication advances after the result page fills.
        with_pinned_generation do
          search_within_pin(query, types: types, fields: fields, limit: limit, offset: offset,
                                   exact_prefix: exact_prefix, exact_suffix: exact_suffix,
                                   packages: packages, source_paths: source_paths, max_scan: max_scan)
        end
      end

      # @api private
      def search_within_pin(query = nil, types: nil, fields: %w[identifier], limit: 20, offset: 0,
                            exact_prefix: nil, exact_suffix: nil, packages: nil, source_paths: nil, max_scan: nil)
        validate_search_bounds!(offset, max_scan)

        types = normalize_search_types(types)
        scope = search_scope(packages, source_paths, types)
        prefix = exact_prefix.blank? ? nil : exact_prefix.downcase
        suffix = exact_suffix.blank? ? nil : exact_suffix.downcase
        if query.blank? && !prefix && !suffix
          raise ArgumentError, 'search requires a query or exact_prefix/exact_suffix filter'
        end

        # When only prefix/suffix are provided, the regex acts as a match-all
        # wildcard so the existing phase-1/phase-2 pipeline still works.
        raw_query = query.to_s.empty? ? '.*' : query
        legacy_literal_fallback = raw_query != '.*' && unsafe_legacy_regex?(raw_query)
        pattern = compile_search_pattern(raw_query)
        budget = search_scan_budget(max_scan)
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        parsed_query = SearchQuery.new(query, prefix: prefix)
        in_degrees = search_in_degree_map
        deep_fields = fields.include?('metadata') || fields.include?('source_code')

        results = SearchResults.new(limit: limit, offset: offset)
        notes = []
        if legacy_literal_fallback
          notes << 'pattern fell back to literal match on Ruby < 3.2 ' \
                   '(quantifiers/backreferences disabled without Regexp timeout)'
        end
        phase2_scanned = 0
        phase2_bytes = 0
        phase2_candidates = 0
        total_units = 0
        limit_hit = nil
        identifier_matches = []
        phase1_checked = 0

        begin
          dirs = types ? types.map { |type| UNIT_TYPE_TO_DIR.fetch(type) }.uniq : TYPE_DIRS
          # Identifier matches retain priority. Deep candidates are interleaved
          # across types so an early large directory cannot consume their budget.
          phase2_queues = {}
          catch(:search_done) do
            dirs.each do |dir|
              entries = search_index_entries(dir)
              entries = if scope
                          scoped_search_entries(entries, dir, scope)
                        elsif types
                          typed_search_entries(entries, dir, types, results)
                        else
                          entries
                        end
              total_units += entries.size
              matching_count = 0
              search_identifier = fields.include?('identifier')
              phase1_limit = budget[:seconds] || DEFAULT_SEARCH_MAX_SCAN_SECONDS

              entries.each do |entry|
                phase1_checked += 1
                if phase1_checked.nobits?(0xff) &&
                   Process.clock_gettime(Process::CLOCK_MONOTONIC) - started >= phase1_limit
                  limit_hit = 'seconds'
                  add_ranked_identifier_matches(identifier_matches, results, exact_total: false)
                  results.stop('scan_budget')
                  throw :search_done
                end

                id = entry['identifier']
                next unless identifier_passes_prefix_suffix?(id, prefix, suffix)

                if search_identifier
                  matched = parsed_query.match_entry(id, entry['file_path'], pattern: pattern,
                                                                             in_degree: in_degrees.fetch(id, 0))
                  if matched
                    matching_count += 1 if matched[1] == 'identifier'
                    identifier_matches << [matched[0], dir, entry, matched[1]]
                    next
                  end
                elsif entries.size > 1 && pattern.match?(id)
                  matching_count += 1
                end
                next unless deep_fields

                (phase2_queues[dir] ||= []) << [entry, dir]
                phase2_candidates += 1
              end

              if entries.size > 1 && matching_count > entries.size / 2.0
                notes << "broad pattern matched #{matching_count}/#{entries.size} entries in #{dir}"
              end
            end

            add_ranked_identifier_matches(identifier_matches, results, exact_total: !deep_fields)
            throw :search_done if results.result_limit_reached?

            queues = phase2_queues.values
            loop do
              progressed = false
              queues.each do |queue|
                next if queue.empty?

                limit_hit = search_scan_limit_hit(budget, phase2_scanned, phase2_bytes, started)
                if limit_hit
                  results.stop('scan_budget')
                  throw :search_done
                end
                entry, dir = queue.shift
                id = entry['identifier']
                progressed = true
                phase2_scanned += 1
                type_name = search_entry_type(entry, dir, results)
                next unless type_name

                # Scoped and unscoped deep matching read the candidate body the
                # same bounded way; the scope decided eligibility by key and
                # holds no bodies (F6 step 2).
                size = 0
                unit = readable_search_unit(type_name, id, results) { |bytes| size = bytes }
                next unless unit

                phase2_bytes += size
                type_name = unit['type']
                field = if fields.include?('source_code') && unit['source_code'] && pattern.match?(unit['source_code'])
                          'source_code'
                        elsif fields.include?('metadata') && unit['metadata'] &&
                              pattern.match?(unit['metadata'].to_json)
                          'metadata'
                        end
                next unless field

                results.add(identifier: id, type: type_name, match_field: field)
                throw :search_done if results.result_limit_reached?
              end
              break unless progressed
            end
          end
        rescue StandardError => e
          raise unless regexp_timeout_error?(e)

          notes << "search aborted: the pattern exceeded the #{SEARCH_PATTERN_TIMEOUT}s per-match limit"
          # Identifier matches already found are kept, ranked, before stopping.
          add_ranked_identifier_matches(identifier_matches, results, exact_total: false)
          results.stop('regex_timeout')
        end

        response = results.finish.response(note: notes.join('; '))
        if deep_fields
          response[:scan] = { scanned_units: phase2_scanned, candidate_units: phase2_candidates,
                              total_units: total_units, scanned_bytes: phase2_bytes, budget: budget }
          response[:scan][:limit_hit] = limit_hit if limit_hit
          if limit_hit
            response[:hint] = SearchResults.scan_budget_hint(
              scanned: phase2_scanned, candidates: phase2_candidates, matched: response[:results].size,
              limit_hit: limit_hit, knob: max_scan ? 'max_scan' : 'WOODS_SEARCH_MAX_SCAN'
            )
          end
        end
        response[:applied_scope] = scope.summary if scope
        response
      end

      def validate_search_bounds!(offset, max_scan)
        raise ArgumentError, 'search offset must be a non-negative Integer' unless offset.is_a?(Integer) && offset >= 0
        return if max_scan.nil? || (max_scan.is_a?(Integer) && max_scan.positive?)

        raise ArgumentError, 'search max_scan must be a positive Integer'
      end
      private :validate_search_bounds!

      # Add identifier/path matches best first, recording the exact total when
      # every matched entry's type is known in memory without extra disk reads.
      def add_ranked_identifier_matches(matches, results, exact_total: false)
        matches.sort_by! { |rank, dir, entry, _match_field| [rank, entry['identifier'], dir] }
        results.exact_total = count_distinct_typed_matches(matches) if exact_total && in_memory_typed_matches?(matches)
        matches.each do |_rank, dir, entry, match_field|
          type_name = search_entry_type(entry, dir, results)
          next unless type_name

          results.add(identifier: entry['identifier'], type: type_name, match_field: match_field)
          break if results.result_limit_reached?
        end
        matches.clear
      end
      private :add_ranked_identifier_matches

      def in_memory_typed_matches?(matches)
        matches.all? do |_rank, dir, entry, _match_field|
          entry['scope_type'] || entry['type'] || UNIT_TYPES_BY_DIR.fetch(dir).one?
        end
      end
      private :in_memory_typed_matches?

      def count_distinct_typed_matches(matches)
        seen = Set.new
        matches.each do |_rank, dir, entry, _match_field|
          type_name = entry['scope_type'] || entry['type'] || UNIT_TYPES_BY_DIR.fetch(dir).first
          seen.add([type_name, entry['identifier']]) if UNIT_TYPES_BY_DIR.fetch(dir).include?(type_name)
        end
        seen.size
      end
      private :count_distinct_typed_matches

      # In-degree (reverse edge count) per identifier from dependency_graph.json
      # for search tie-breaking. Missing or unreadable graph degrades cleanly to
      # empty counts so search never fails when only _index.json is present.
      def search_in_degree_map
        fetch_cached(:search_in_degree_map) do
          graph = raw_graph_data
          reverse = graph.is_a?(Hash) ? graph['reverse'] : nil
          if reverse.is_a?(Hash)
            reverse.transform_values { |deps| deps.is_a?(Array) ? deps.size : 0 }.freeze
          else
            {}.freeze
          end
        rescue JSON::ParserError, IOError, SystemCallError
          {}.freeze
        end
      end
      private :search_in_degree_map

      # The deep-field budget for one search: a per-call +max_scan+ caps unit
      # count while keeping the default byte and wall-time safety caps;
      # WOODS_SEARCH_MAX_SCAN replaces the default byte and time caps with a
      # unit count; otherwise the byte and wall-time caps govern.
      #
      # @param max_scan [Integer, nil] per-call unit count
      # @return [Hash{Symbol => Numeric, nil}] +units+, +bytes+, +seconds+; nil is unbounded
      def search_scan_budget(max_scan)
        if max_scan
          return { units: max_scan, bytes: DEFAULT_SEARCH_MAX_SCAN_BYTES, seconds: DEFAULT_SEARCH_MAX_SCAN_SECONDS }
        end

        env = ENV.fetch('WOODS_SEARCH_MAX_SCAN', '').to_s.strip.to_i
        return { units: env, bytes: nil, seconds: nil } if env.positive?

        { units: nil, bytes: DEFAULT_SEARCH_MAX_SCAN_BYTES, seconds: DEFAULT_SEARCH_MAX_SCAN_SECONDS }
      end
      private :search_scan_budget

      # The cap that forbids reading one more candidate, if any.
      #
      # @return [String, nil] "units", "bytes" or "seconds"
      def search_scan_limit_hit(budget, scanned, bytes, started)
        return 'units' if budget[:units] && scanned >= budget[:units]
        return 'bytes' if budget[:bytes] && bytes >= budget[:bytes]

        seconds = budget[:seconds]
        'seconds' if seconds && Process.clock_gettime(Process::CLOCK_MONOTONIC) - started >= seconds
      end
      private :search_scan_limit_hit

      # Scope preparation resolves from the scope facts of the complete pinned
      # unit snapshot, read once per loaded generation (F6 step 2) rather than
      # on every scoped search. Search's deep-field scan budget still governs
      # matching work after this read.
      def search_scope(packages, source_paths, types)
        return unless Retrieval::Scope.requested?(packages: packages, source_paths: source_paths)

        Retrieval::Scope.new(corpus: scope_corpus, packages: packages, source_paths: source_paths, types: types)
      end
      private :search_scope

      # The scope facts of every published unit of the loaded generation:
      # facts only, since search decides eligibility by key and never reads a
      # record through the scope. Populated inside the caller's generation pin
      # and dropped with the other caches in {#reload!}.
      def scope_corpus
        fetch_cached(:scope_corpus) do
          pairs = []
          each_unit { |unit| pairs << [StorageIdentity.key(unit.fetch('identifier'), unit.fetch('type')), unit] }
          Retrieval::ScopeCorpus.new(pairs, records: :none)
        end
      end
      private :scope_corpus

      def normalize_search_types(types)
        return nil if types.nil? || types == []
        unless types.is_a?(Array) && types.all?(String)
          raise ArgumentError, 'search types must be an array of type names'
        end

        types.flat_map do |type|
          unit_types_for(type).tap do |expanded|
            raise ArgumentError, "unknown search type: #{type}" if expanded.empty?
          end
        end.uniq
      end
      private :normalize_search_types

      # Modern summaries carry their public type. Resolve legacy family types
      # only when a type filter or matching candidate needs that identity.
      def search_entry_type(entry, dir, results)
        actual = entry['scope_type'] || entry['type']
        possible = UNIT_TYPES_BY_DIR.fetch(dir)
        actual ||= if possible.one?
                     possible.first
                   else
                     readable_search_unit(DIR_TO_TYPE.fetch(dir), entry['identifier'],
                                          results)&.fetch('type')
                   end
        return actual if possible.include?(actual)

        results.stop('unreadable_or_corrupt_source')
        nil
      end
      private :search_entry_type

      def readable_search_unit(type, identifier, results, &size)
        load_search_unit(type, identifier, &size)
      rescue JSON::ParserError, IOError, SystemCallError
        results.stop('unreadable_or_corrupt_source')
        nil
      end
      private :readable_search_unit

      def typed_search_entries(entries, dir, types, results)
        entries.filter_map do |entry|
          actual = search_entry_type(entry, dir, results)
          entry.merge('scope_type' => actual) if types.include?(actual)
        end
      end
      private :typed_search_entries

      def scoped_search_entries(entries, dir, scope)
        entries.flat_map do |entry|
          UNIT_TYPES_BY_DIR.fetch(dir).filter_map do |type|
            key = StorageIdentity.key(entry['identifier'], type)
            entry.merge('scope_type' => type) if scope.include?(key)
          end
        end
      end
      private :scoped_search_entries

      # BFS traversal of forward dependencies.
      #
      # @param identifier [String] Starting unit identifier
      # @param depth [Integer] Maximum traversal depth
      # @param types [Array<String>, nil] Filter to these singular type names
      # @param via [Array<String>, nil] Filter to these relationship types (e.g. ["link_to", "redirect_to"])
      # @param max_nodes [Integer] Distinct admitted nodes including root (default 1000; clamped to 1..10_000)
      # @param max_edges [Integer] Edge checks before filters, including reverse via checks
      #   (default 10_000; clamped to 1..100_000). Graph loading/cache preparation is not budgeted.
      # @return [Hash] { root:, found:, nodes: { id => { type:, depth:, deps: [] } } };
      #   incomplete walks add partial: true, partial_reason (node_budget or edge_budget),
      #   and traversal_budget (max_nodes, max_edges, visited_nodes, visited_edges).
      #   Already discovered rows remain; empty deps in a partial result need not mean a leaf.
      def traverse_dependencies(identifier, depth: 2, types: nil, via: nil, max_nodes: 1000, max_edges: 10_000,
                                explain: false)
        if explain
          return traverse_with_evidence(identifier, depth: depth, types: types, via: via, direction: :forward,
                                                    max_nodes: max_nodes, max_edges: max_edges)
        end

        traverse(identifier, depth: depth, types: types, via: via, direction: :forward, max_nodes: max_nodes,
                             max_edges: max_edges)
      end

      # BFS traversal of reverse dependencies (dependents).
      #
      # @param identifier [String] Starting unit identifier
      # @param depth [Integer] Maximum traversal depth
      # @param types [Array<String>, nil] Filter to these singular type names
      # @param via [Array<String>, nil] Filter to these relationship types (e.g. ["link_to", "redirect_to"])
      # @param max_nodes [Integer] Distinct admitted nodes including root (default 1000; clamped to 1..10_000)
      # @param max_edges [Integer] Edge checks before filters, including reverse via checks
      #   (default 10_000; clamped to 1..100_000). Graph loading/cache preparation is not budgeted.
      # @return [Hash] { root:, found:, nodes: { id => { type:, depth:, deps: [] } } };
      #   incomplete walks add partial: true, partial_reason (node_budget or edge_budget),
      #   and traversal_budget (max_nodes, max_edges, visited_nodes, visited_edges).
      #   Already discovered rows remain; empty deps in a partial result need not mean a leaf.
      def traverse_dependents(identifier, depth: 2, types: nil, via: nil, max_nodes: 1000, max_edges: 10_000,
                              explain: false)
        if explain
          return traverse_with_evidence(identifier, depth: depth, types: types, via: via, direction: :reverse,
                                                    max_nodes: max_nodes, max_edges: max_edges)
        end

        traverse(identifier, depth: depth, types: types, via: via, direction: :reverse, max_nodes: max_nodes,
                             max_edges: max_edges)
      end

      # Relationship labels recorded on the published edges from +source+ to
      # +target+, across every unit type the source identifier names.
      #
      # @param source [String] the edge's source identifier
      # @param target [String] the edge's target identifier
      # @return [Array<String>] distinct labels, empty when no such edge is recorded
      def recorded_vias(source, target)
        (normalized_graph_edges[source] || []).filter_map do |edge|
          edge['via'] if edge['target'] == target
        end.uniq
      end

      # The paths the published graph records for +identifier+: the
      # identifier itself and the node's `source_paths`, which for a document
      # include the paths that alias it through a symlink. A path is made
      # relative to the node's own root (its `file_path` less the identifier),
      # so an absolute record reads as the extractor's root-relative alias.
      #
      # @param identifier [String]
      # @return [Array<String>] distinct paths, the identifier first
      def published_paths(identifier)
        node = (raw_graph_data['nodes'] || {})[identifier]
        return [identifier] unless node.is_a?(Hash)

        file = node['file_path'].to_s
        base = file.end_with?(identifier) ? file.delete_suffix(identifier) : ''
        base = '' unless base.end_with?('/')
        paths = Array(node['source_paths']).grep(String).map do |path|
          base.empty? || !path.start_with?(base) ? path : path.delete_prefix(base)
        end
        [identifier, *paths].uniq
      end

      # Search rails_source units by concept keyword.
      #
      # Matches the keyword (case-insensitive) against identifier, source_code,
      # and metadata fields of rails_source type units.
      #
      # @param keyword [String] Concept keyword to match (e.g. "ActiveRecord", "routing", "persistence")
      # @param limit [Integer] Maximum results to return
      # @return [Array<Hash>] Matching rails_source unit summaries
      def framework_sources(keyword, limit: 20)
        with_pinned_generation { framework_sources_within_pin(keyword, limit: limit) }
      end

      # @api private
      def framework_sources_within_pin(keyword, limit: 20)
        # Multi-word keywords ("ActiveRecord callbacks") are split on
        # whitespace and ANDed. Single-word queries behave as before.
        tokens = keyword.to_s.strip.split(/\s+/)
        return [] if tokens.empty?

        patterns = tokens.map { |t| Regexp.new(Regexp.escape(t), Regexp::IGNORECASE) }
        results = []

        entries = read_index('rails_source')
        entries.each do |entry|
          break if results.size >= limit

          id = entry['identifier']
          unit = load_search_unit('rails_source', id)
          next unless unit

          metadata_json = unit['metadata']&.to_json
          matched = patterns.all? do |pat|
            pat.match?(id) ||
              (unit['source_code'] && pat.match?(unit['source_code'])) ||
              (metadata_json && pat.match?(metadata_json))
          end

          next unless matched

          results << {
            identifier: id,
            type: 'rails_source',
            file_path: unit['file_path'],
            metadata: unit['metadata']
          }
        end

        results
      end

      # Return units sorted by most recent git modification.
      #
      # Reads all units that have metadata.git.last_modified and returns
      # them sorted descending by that timestamp.
      #
      # @param limit [Integer] Maximum results to return
      # @param types [Array<String>, nil] Filter to these singular type names
      # @return [Array<Hash>] Units sorted by last_modified descending
      def recent_changes(limit: 10, types: nil)
        with_pinned_generation { recent_changes_within_pin(limit: limit, types: types) }
      end

      # @api private
      def recent_changes_within_pin(limit: 10, types: nil)
        units_with_dates = if types
                             # An unknown type selects nothing; a family alias
                             # selects its whole directory; any other type
                             # selects its own rows of a shared directory.
                             # Overlapping selectors (`rails_source` with
                             # `gem_source`) select each row once.
                             selected = types.flat_map { |requested| unit_types_for(requested) }.uniq
                             selected.group_by { |type| UNIT_TYPE_TO_DIR.fetch(type) }.flat_map do |dir, dir_types|
                               recent_changes_for_directory(dir).select { |row| dir_types.include?(row[:type]) }
                             end
                           else
                             TYPE_DIRS.flat_map { |dir| recent_changes_for_directory(dir) }
                           end
        result = units_with_dates.sort_by { |u| u[:last_modified] }.reverse.first(limit)
        return result if current_payload_dir == @index_dir

        # The caller can mutate returned fields without changing the summary,
        # another request's response, or the reader's cached index entries.
        result.map { |row| copy_recent_changes_value(row) }
      end

      # Lazily retain only response fields, never full unit payloads. Cache by
      # directory rather than query: the order of the caller's type filters
      # still determines the order of equal timestamps. A flat
      # index can be rewritten in place, even if it has a generation marker,
      # so it must continue reading units on every request.
      def recent_changes_for_directory(dir)
        return read_recent_changes_directory(dir) if current_payload_dir == @index_dir

        @recent_changes_mutex.synchronize do
          @recent_changes_cache[dir] ||= read_recent_changes_directory(dir).map do |row|
            copy_recent_changes_value(row)
          end
        end
      end
      private :recent_changes_for_directory

      def read_recent_changes_directory(dir)
        read_index(dir).filter_map do |entry|
          id = entry['identifier']
          unit = load_search_unit(DIR_TO_TYPE.fetch(dir), id)
          next unless unit

          last_modified = unit.dig('metadata', 'git', 'last_modified')
          next unless last_modified

          # The unit's own type: a shared directory's name is not the type of
          # every unit in it (`routes/` also holds `route_file` units).
          { identifier: id, type: unit['type'], file_path: unit['file_path'],
            last_modified: last_modified, author: unit.dig('metadata', 'git', 'last_author') }
        end
      end
      private :read_recent_changes_directory

      # Published fields are normally strings, but preserve the JSON values an
      # older or third-party index supplied while detaching mutable containers.
      def copy_recent_changes_value(value)
        case value
        when String then value.dup
        when Array then value.map { |item| copy_recent_changes_value(item) }
        when Hash
          value.each_with_object({}) do |(key, item), copy|
            copy[copy_recent_changes_value(key)] = copy_recent_changes_value(item)
          end
        else value
        end
      end
      private :copy_recent_changes_value

      # @return [Hash] Raw dependency graph data from JSON
      #
      # The single parse point for dependency_graph.json per generation
      # (audit P6): {#dependency_graph} builds the typed graph from this
      # same hash (DependencyGraph.from_h does not mutate its input), so a
      # generation that touches both accessors holds one parsed copy.
      #
      # The parsed structure is deep-frozen before the memo publishes it.
      # It is shared state for the whole generation — the typed graph, the
      # memoized edge normalization, traversal, and the server graph tools
      # all read from it — so a caller mutation of a nested edge or node
      # would reach the internal copy and corrupt every later read. Frozen
      # at parse time, not lazily, so even the first accessor's returned
      # value is immutable.
      def raw_graph_data
        ensure_fresh!
        fetch_cached(:raw_graph_data) { deep_freeze_json(parse_json('dependency_graph.json')) }
      end

      # Active namespace holder files (`{ namespace => relative_path }`) published
      # on `dependency_graph.json`, or `{}` when absent.
      #
      # @return [Hash{String => String}]
      def namespace_files
        files = raw_graph_data['namespace_files']
        files.is_a?(Hash) ? files : {}
      end

      private

      def wait_for_generation_access(thread)
        @freshness_condition.wait(@freshness_mutex) while generation_access_blocked?(thread)
      end

      def generation_access_blocked?(thread)
        return false if @exclusive_owner.equal?(thread) || @pin_owners.key?(thread)

        !@exclusive_owner.nil? || @exclusive_waiters.positive? || @refresh_waiters.positive?
      end

      # Wait for held pins to drain when the generation moved while they were
      # held, so the pin about to be taken adopts the new generation instead
      # of riding the retired one (MCP-5).
      #
      # Exemptions keep the drain from deadlocking against itself:
      #   - a thread that already holds a pin (a NESTED pin) never waits — the
      #     drain it would wait for can only happen after that thread returns,
      #     and its nested read must stay on its owner's generation anyway;
      #   - the reads of an existing pin go through {#ensure_fresh!}, not
      #     here, and stay pinned as before.
      #
      # Registering as a waiter blocks other new pins ({#generation_access_blocked?})
      # for the same reason an exclusive reload does: without it, a steady
      # arrival rate keeps the depth off zero forever. The waiter itself holds
      # no pin, so it never blocks the drain it is waiting on.
      #
      # Callers hold `@freshness_mutex`.
      #
      # @param thread [Thread] the thread taking the pin
      # @return [void]
      def drain_for_pending_refresh(thread)
        return unless @auto_refresh
        return if @pin_depth.zero?
        return if @pin_owners.key?(thread)
        return unless generation_moved?

        @refresh_waiters += 1
        begin
          @freshness_condition.wait(@freshness_mutex) until @pin_depth.zero? && @exclusive_owner.nil?
        ensure
          @refresh_waiters -= 1
          @freshness_condition.broadcast
        end
      end

      # Has the published generation moved since the caches were populated?
      # Signature-only (one `File.stat`) — the same cheap probe
      # {#refresh_if_stale} guards its parse with, without consuming it.
      #
      # @return [Boolean]
      def generation_moved?
        signature = generation_signature
        !signature.nil? && signature != @generation_signature
      end

      def release_generation_pin(thread)
        @freshness_mutex.synchronize do
          @pin_depth -= 1
          @pin_owners[thread] -= 1
          @pin_owners.delete(thread) if @pin_owners[thread].zero?
          if @pin_depth.zero?
            release_payload_retention_pin
            @freshness_condition.broadcast
          end
        end
      end

      # Keep the immutable payload backing a pinned read on disk across
      # processes. The in-memory pin counters above coordinate threads that
      # share this reader, but a writer in another process cannot see them and
      # retention could otherwise remove the loaded generation before a later
      # artifact in the same request was opened.
      #
      # The reader opens the generation's existing manifest read-only and
      # takes a shared advisory lock. PayloadStore takes an exclusive,
      # non-blocking lock on the same inode before pruning. Re-reading the
      # generation after acquiring closes both races around the lock: if a
      # publish landed first we adopt it and retry, and if pruning landed first
      # the manifest open (or the directory check) fails and we retry from the
      # new published pointer.
      #
      # The retry is bounded (CORE-4). A payload directory that exists without
      # its `manifest.json` — only reachable by tampering, since every
      # published payload carries one — leaves the pointer unchanged, so every
      # iteration would take the identical path with no sleep and no cap: a
      # 100%-CPU hang of the request thread instead of a degraded read. A
      # second consecutive ENOENT against the SAME expected directory means
      # retrying cannot help, so the read proceeds unpinned, exactly as it
      # does for a flat index.
      #
      # @return [void]
      def acquire_payload_retention_pin
        missing_manifest_dir = nil
        saw_missing_manifest = false
        loop do
          expected_dir = current_payload_dir
          return if expected_dir == @index_dir

          # Intentionally outlives this method; the last overlapping pin
          # closes it in #release_payload_retention_pin.
          file = IndexFile.open_file(expected_dir.join('manifest.json'), File::RDONLY)
          file.flock(File::LOCK_SH)
          marker = published_marker
          resolved = resolve_payload_dir(marker)
          marker_still_matches = marker.number.zero? || (same_generation?(marker) && resolved == expected_dir)
          if marker_still_matches && expected_dir.directory?
            @payload_retention_pin = file
            return
          end

          file.flock(File::LOCK_UN)
          file.close
          load_generation(marker) unless marker.number.zero?
        rescue Errno::ELOOP
          file&.close unless file&.closed?
          raise IOError, "symlink index artifact: #{expected_dir.join('manifest.json')}"
        rescue Woods::Generation::InvalidMarker
          file&.close unless file&.closed?
          raise
        rescue Errno::ENOENT
          file&.close unless file&.closed?
          return if saw_missing_manifest && missing_manifest_dir == expected_dir

          saw_missing_manifest = true
          missing_manifest_dir = expected_dir
          marker = published_marker
          load_generation(marker) unless marker.number.zero?
        end
      end

      # @return [void]
      def release_payload_retention_pin
        @payload_retention_pin&.flock(File::LOCK_UN)
        @payload_retention_pin&.close
        @payload_retention_pin = nil
      rescue IOError, SystemCallError
        @payload_retention_pin = nil
      end

      def acquire_exclusive_generation(thread)
        @freshness_mutex.synchronize do
          raise ThreadError, 'Cannot start an exclusive reload from a pinned generation' if @pin_owners.key?(thread)
          raise ThreadError, 'This thread already owns an exclusive reload' if @exclusive_owner.equal?(thread)

          @exclusive_waiters += 1
          begin
            @freshness_condition.wait(@freshness_mutex) until @pin_depth.zero? && @exclusive_owner.nil?
            @exclusive_owner = thread
          ensure
            @exclusive_waiters -= 1
            @freshness_condition.broadcast
          end
        end
      end

      def release_exclusive_generation(thread)
        @freshness_mutex.synchronize do
          @exclusive_owner = nil if @exclusive_owner.equal?(thread)
          @freshness_condition.broadcast
        end
      end

      # The body of {#ensure_fresh!}. Callers must hold `@freshness_mutex`; it
      # is split out so {#with_pinned_generation} can run it inside the same
      # critical section that increments the pin depth.
      #
      # @return [Integer, nil] the generation now loaded, or nil when the
      #   caches were already current
      def refresh_if_stale
        return nil if @pin_depth.positive?

        signature = generation_signature
        if signature.nil?
          published_marker if @loaded_generation
          return nil
        end
        return nil if signature == @generation_signature

        marker = published_marker
        resolve_payload_dir(marker)
        load_generation(marker) unless marker.number.zero? || same_generation?(marker)
        @generation_signature = signature
        @loaded_generation
      end

      def published_marker
        marker = @generation.current!
        if marker.number.zero? && @loaded_generation&.positive? && current_payload_dir != @index_dir
          raise Woods::Generation::InvalidMarker, 'Published generation marker is missing'
        end

        marker
      end

      # Adopt one already-read marker as the reader's loaded generation.
      # Callers hold @freshness_mutex.
      #
      # @param marker [Woods::Generation::Marker]
      # @return [void]
      def load_generation(marker)
        directory = resolve_payload_dir(marker)
        @cache_mutex.synchronize do
          @payload_dir = directory
          @loaded_token = marker.token
          @loaded_generation = marker.number
          @loaded_marker = marker
          reset_caches_locked!
        end
        @recent_changes_mutex.synchronize { @recent_changes_cache = {} }
      end

      def current_generation_identity
        [@loaded_generation, @loaded_token, current_payload_dir.to_s].freeze
      end

      def reset_caches_locked!
        @cache_epoch += 1
        @unit_cache = {}
        @unit_cache_signatures = {}
        @domain_clusters_cache = {}
        @index_cache = {}
        @index_identifier_sets = {}
        @memo_cache = {}
      end

      # Is there an index here at all?
      #
      # A flat index answers with the manifest at the root. An index that
      # publishes per-generation payloads has no manifest there — every payload
      # artifact lives in the directory the published generation names — so the
      # pointer is followed before concluding the directory is not an index.
      #
      # @return [Boolean]
      def manifest_present?
        return true if @index_dir.join('manifest.json').file?

        marker = Woods::Generation.new(output_dir: @index_dir).current
        resolve_payload_dir(marker).join('manifest.json').file?
      rescue TypeError, NoMethodError, Woods::Generation::InvalidMarker
        # Match Bootstrapper's startup preflight for malformed marker shapes.
        # Keep this local: errors during later generation refresh still surface.
        false
      end
      public :manifest_present?

      # The loaded generation's payload directory, without a freshness check.
      #
      # Internal reads call this rather than {#payload_dir}: they are already
      # inside a public read that checked freshness once, and re-checking per
      # artifact would take the freshness mutex and stat generation.json for
      # every unit file a request touches.
      #
      # @return [Pathname]
      def current_payload_dir
        @payload_dir || @index_dir
      end

      # Resolve a generation's payload pointer to an on-disk directory.
      #
      # Delegates to {Woods::Generation#payload_dir} so every reader of a
      # payload artifact — the exporters, the validator, the daemon and this
      # reader — follows the pointer by exactly the same rules.
      #
      # @param marker [Woods::Generation::Marker]
      # @return [Pathname]
      def resolve_payload_dir(marker)
        directory = Woods::Generation.new(output_dir: @index_dir).payload_dir(marker)
        if marker.payload && !marker.payload.empty? && directory == @index_dir
          raise Woods::Generation::InvalidMarker, 'Published generation payload is unavailable or outside the index'
        end

        directory
      end

      # Compare the *token*, not the number.
      #
      # `bump!` is a read-modify-write, so two writers that overlap can both
      # publish the same number — which the design permits, since a manual rake
      # run proceeds after waiting for the lock. A reader already loaded at N+1
      # would then see `published == loaded`, conclude it was current, and hold
      # caches describing the *other* writer's N+1 indefinitely: a stale index
      # that believes it is fresh, which is the one failure generations exist to
      # prevent.
      #
      # The token is a fresh random value per publish, so it distinguishes two
      # collapsed bumps that the counter cannot. Falls back to the number for
      # generation files written before tokens existed.
      def same_generation?(marker)
        return @loaded_generation == marker.number if marker.token.nil?

        @loaded_token == marker.token
      end

      # Touch every lazy accessor, recording rather than raising per-step
      # failures so a missing optional artefact (graph_analysis.json on an index
      # written before it existed) never blocks the rest.
      #
      # @return [Hash] `{step => true | Exception}`
      def warmup_steps
        steps = {
          manifest: -> { manifest },
          summary: -> { summary },
          dependency_graph: -> { dependency_graph },
          graph_analysis: -> { graph_analysis },
          identifier_map: -> { identifier_map }
        }
        steps.each_with_object({}) do |(step, runner), result|
          # Outside the per-step rescue, which would swallow the unwind.
          yield_point!
          result[step] = warmup_step(runner)
        end
      end

      # @return [true, StandardError]
      def warmup_step(runner)
        runner.call
        true
      rescue StandardError => e
        e
      end

      # Compile a case-insensitive regex from a query string.
      #
      # Treats the query as a raw Ruby regex pattern. Falls back to an escaped
      # literal match (with a :note field added by callers) when the pattern is
      # invalid.
      #
      # The compiled pattern carries the {SEARCH_PATTERN_TIMEOUT} per-match
      # wall-clock limit on Ruby 3.2+: a pattern with catastrophic
      # backtracking raises Regexp::TimeoutError on its first overrun instead
      # of stalling the dispatch thread indefinitely, which {#search_within_pin}
      # converts into a partial response.
      #
      # @param query [String] Raw regex pattern
      # @return [Regexp] Compiled case-insensitive pattern
      def compile_search_pattern(query)
        source = unsafe_legacy_regex?(query) ? Regexp.escape(query) : query
        compile_case_insensitive_pattern(source)
      rescue RegexpError
        compile_case_insensitive_pattern(Regexp.escape(query))
      end

      def unsafe_legacy_regex?(query)
        return false if Gem::Version.new(RUBY_VERSION) >= Gem::Version.new('3.2')

        str = query.to_s
        return false if str == '.*'

        str.bytesize > LEGACY_REGEX_MAX_LENGTH || str.match?(LEGACY_UNSAFE_REGEX)
      end

      # @param pattern [String] Regex source (already escaped when falling back)
      # @return [Regexp]
      def compile_case_insensitive_pattern(pattern)
        if Gem::Version.new(RUBY_VERSION) >= Gem::Version.new('3.2')
          Regexp.new(pattern, Regexp::IGNORECASE, timeout: SEARCH_PATTERN_TIMEOUT)
        else
          Regexp.new(pattern, Regexp::IGNORECASE)
        end
      end

      # Is this the engine-level per-match timeout, Regexp::TimeoutError?
      #
      # The constant does not exist before Ruby 3.2, and Ruby resolves
      # rescue-class expressions lazily, when an exception occurs — naming
      # the constant in a rescue clause turned any *other* in-block failure
      # into `NameError: uninitialized constant Regexp::TimeoutError` on
      # Ruby 3.0/3.1, masking the original error. Rescue StandardError and
      # recognize the timeout through a defined? check instead; everything
      # else is re-raised unchanged.
      #
      # @param error [StandardError]
      # @return [Boolean]
      def regexp_timeout_error?(error)
        defined?(Regexp::TimeoutError) && error.is_a?(Regexp::TimeoutError)
      end

      # A cheap stand-in for "has the generation file been rewritten?", so the
      # common case costs one `File.stat` of a ~100-byte file instead of a parse.
      #
      # The inode is load-bearing, not belt-and-braces. `[mtime, size]` alone
      # misses a bump whenever two writes land in the same mtime tick with the
      # same payload length — and equal length is the daemon's *steady state*:
      # reason `"incremental"` every cycle, fixed-width number and timestamp.
      # Coarse mtime granularity is not exotic either; it includes the
      # volume-mounted Docker deployment the Index Server is documented for. The
      # reader would then serve a stale index indefinitely, which is the exact
      # silent staleness generations exist to end.
      #
      # {AtomicFile} renames a fresh Tempfile over the target on every write, so
      # a new inode is guaranteed per publish and this costs nothing extra.
      #
      # @return [Array, nil] opaque signature, or nil when there is no
      #   generation file
      def generation_signature
        stat = File.stat(@generation.path)
        [stat.mtime.to_f, stat.ctime.to_f, stat.size, stat.ino]
      rescue Errno::ENOENT
        nil
      rescue SystemCallError
        raise Woods::Generation::InvalidMarker, 'Published generation marker is unavailable'
      end

      # Case-insensitive literal prefix/suffix check on an identifier.
      # Nil filters are treated as "no restriction".
      def identifier_passes_prefix_suffix?(identifier, prefix, suffix)
        return false unless identifier

        downcased = identifier.downcase
        return false if prefix && !downcased.start_with?(prefix)
        return false if suffix && !downcased.end_with?(suffix)

        true
      end

      # Combined regex + prefix/suffix check used only by broad-match detection,
      # which reports how many identifiers would actually surface.
      def identifier_passes_filters?(identifier, pattern, prefix, suffix)
        return false unless identifier_passes_prefix_suffix?(identifier, prefix, suffix)

        pattern.match?(identifier)
      end

      # Memoized normalized edges — converts bare strings (old format) to hashes once.
      # Cleared by reload! alongside raw_graph_data.
      #
      # `edges` holds one type's edges per identifier. Where an identifier
      # names units of several types the rest live in `variants`, and a
      # traversal that read only the primary would report a unit as having no
      # dependencies at all. They are unioned here so traversal follows the
      # identifier's whole out-edge set.
      def normalized_graph_edges
        fetch_cached(:normalized_graph_edges) do
          edges = normalize_all_edges(raw_graph_data['edges'] || {})
          variant_records.each do |record|
            identifier = record['identifier']
            next unless identifier

            extra = normalize_all_edges(identifier => Array(record['edges']))
            edges[identifier] = ((edges[identifier] || []) + extra[identifier]).uniq
          end
          edges.transform_values(&:freeze).freeze
        end
      end

      # Every unit type registered under each identifier, sorted.
      #
      # One entry for all but the handful of identifiers a codebase reuses
      # across types; those get one per coexisting unit.
      #
      # @return [Hash{String => Array<String>}]
      def graph_node_types
        fetch_cached(:graph_node_types) do
          types = (raw_graph_data['nodes'] || {}).transform_values { |node| [node['type']].compact }
          variant_records.each do |record|
            identifier = record['identifier']
            next unless identifier && record['type']

            (types[identifier] ||= []) << record['type']
          end
          types.transform_values { |list| list.uniq.sort.freeze }.freeze
        end
      end

      # Does the graph span more than one database?
      #
      # Nodes carry `database` only from Rails 6.1 on, and only for models, so
      # an app with one database (or none recorded) answers false and the
      # traversal shape is unchanged for it.
      #
      # @return [Boolean]
      def multi_database_graph?
        fetch_cached(:multi_database_graph) do
          databases = (raw_graph_data['nodes'] || {}).each_value.filter_map { |node| node['database'] }
          databases.uniq.size > 1
        end
      end

      # @return [Array<Hash>] the graph's `variants` section, empty when the
      #   graph has no identifier shared across types (and for every graph
      #   written before the section existed)
      def variant_records
        records = raw_graph_data['variants']
        records.is_a?(Array) ? records.grep(Hash) : []
      end

      # Build identifier → { type_dir, filename } map from all _index.json files.
      def identifier_map
        fetch_cached(:identifier_map) { build_identifier_map }
      end

      def build_identifier_map
        map = {}
        TYPE_DIRS.each do |dir|
          entries = read_index(dir)
          entries.each do |entry|
            id = entry['identifier']
            map[id] = { type_dir: dir, filename: unit_filename(id) }
          end
        end
        map
      end

      # Read the selected type bucket, never the identifier-only lookup map.
      # Keep the existing per-file signature checks and LRU cache for deep reads.
      def load_search_unit(type, identifier, &size)
        directory = TYPE_TO_DIR[type] || UNIT_TYPE_TO_DIR.fetch(type)
        data = load_unit(directory, unit_filename(identifier), &size)
        unless valid_published_unit?(data, directory, identifier)
          raise IOError, build_gap_message || "typed unit identity mismatch: #{type}:#{identifier}"
        end

        data
      end

      # The unit file name for an identifier: a pure function of the
      # identifier, memoized for the reader's life, since a corpus scan
      # derives one per unit and a resident reader scans every generation.
      def unit_filename(identifier)
        cached = @cache_mutex.synchronize { @unit_filenames[identifier] }
        return cached if cached

        base = identifier.gsub('::', '__').gsub(/[^a-zA-Z0-9_-]/, '_')
        name = "#{base}_#{Digest::SHA256.hexdigest(identifier)[0, 8]}.json".freeze
        @cache_mutex.synchronize { @unit_filenames[identifier] ||= name }
      end

      # The duplicate scan is linear in the directory, and typed reads need it
      # plus a membership test once per unit; a PublishedIndex consumer walking
      # a directory would pay both n times over. The validated identifier set
      # is memoized on the same lifecycle as the cached index it validates
      # (+@index_cache+, cleared by {#reload!}); the cheap manifest-count and
      # symlink checks in {#published_unit_entries} still run on every read.
      def search_index_entries(dir)
        entries = published_unit_entries(dir)
        index_identifier_set(dir, entries)
        entries
      end

      # The validated identifier set of one directory, bound to the exact
      # entries snapshot it validates so a retained pre-reload snapshot can
      # never satisfy lookups against newer entries. Only the currently cached
      # +@index_cache[dir]+ snapshot is memoized (one entry per directory,
      # cleared by {#reload!}), holding a strong reference to +entries+ so
      # pointer-identity reuse is O(1) and safe from object_id reuse after GC.
      def index_identifier_set(dir, entries = published_unit_entries(dir))
        epoch = nil
        @cache_mutex.synchronize do
          cached = @index_identifier_sets[dir]
          return cached[1] if cached && cached[0].equal?(entries)

          epoch = @cache_epoch
        end

        seen = validate_index_identifiers(dir, entries)

        @cache_mutex.synchronize do
          return seen unless @cache_epoch == epoch

          cached = @index_identifier_sets[dir]
          return cached[1] if cached && cached[0].equal?(entries)

          @index_identifier_sets[dir] = [entries, seen].freeze if @index_cache[dir].equal?(entries)
          seen
        end
      end

      def validate_index_identifiers(dir, entries)
        seen = Set.new
        entries.each do |entry|
          id = entry.is_a?(Hash) && entry['identifier']
          unless id.is_a?(String) && !id.empty? && seen.add?(id)
            raise IOError, "invalid or duplicate unit identifier in #{dir}/_index.json"
          end
        end
        seen.freeze
      end

      # One guarded typed read: the directory must not be a symlink, the
      # validated index must list +identifier+, and the unit body must name it
      # (see {#read_published_unit}). Callers hold the generation pin.
      def typed_unit(dir, identifier)
        raise IOError, "symlink unit directory: #{dir}" if current_payload_dir.join(dir).symlink?
        return nil unless index_identifier_set(dir).include?(identifier)

        read_published_unit(dir, identifier)
      end

      def published_unit_entries(dir)
        index_path = current_payload_dir.join(dir, '_index.json')
        raise IOError, "symlink unit index: #{dir}" if index_path.symlink?

        expected = manifest.dig('counts', dir)
        raise IOError, "missing unit index: #{dir}/_index.json" if !index_path.file? && expected.to_i.positive?

        entries = read_index(dir)
        raise IOError, "invalid unit index: #{dir}" unless entries.is_a?(Array)
        if expected.is_a?(Integer) && entries.size != expected
          raise IOError, "unit count mismatch in #{dir}: expected #{expected}, found #{entries.size}"
        end

        entries
      end

      # A unit file's identity for {#each_unit}'s +reuse+: the device, inode,
      # size and modification time of the regular file at its path. Woods
      # writes a unit file whole and renames it into place, so a changed unit
      # is a new inode, and an unchanged one seeded into the next payload is
      # a hard link with the same identity. A file whose bytes changed under
      # an identical identity is not a file this code writes.
      #
      # @param stat [File::Stat]
      # @return [Array<Integer>] frozen
      def unit_file_identity(stat)
        [stat.dev, stat.ino, stat.size, stat.mtime.to_i, stat.mtime.nsec].freeze
      end

      def read_published_unit(dir, identifier, decode: nil, reuse: nil)
        filename = unit_filename(identifier)
        # A String path and one lstat: this runs once per unit of a corpus
        # scan, where Pathname#join was a third of the scan's allocations and
        # the separate symlink? and lstat calls two of its four syscalls.
        path = File.join(current_payload_dir.to_s, dir, filename)
        stat = UnitFileRead.guard(dir, filename) { File.lstat(path) }
        raise IOError, "symlink unit file: #{dir}/" if stat.symlink?

        raise IOError, "non-regular unit file: #{dir}/" unless stat.file?

        if reuse
          identity = unit_file_identity(stat)
          reused = reuse.fetch([dir, filename], identity)
          return reused if reused
        end

        data = UnitFileRead.guard(dir, filename) do
          File.open(path, UnitFileRead::OPEN_FLAGS) do |file|
            raise IOError, "non-regular unit file: #{dir}/" unless file.stat.file?

            content = UnitFileRead.content(file, dir, filename)
            decode ? decode.call(content) : Woods::IndexFile.parse_json(content, "#{dir}/#{filename}", expect: Hash)
          end
        end
        unless valid_published_unit?(data, dir, identifier)
          raise IOError, build_gap_message || "typed unit identity mismatch: #{dir}/"
        end

        reuse&.store([dir, filename], identity, data)
        data
      end

      # A unit another Woods build wrote can fail this build's identity
      # guard; that is a version gap, not corruption. Checked before the
      # guard's own message is raised.
      #
      # @return [String, nil]
      def build_gap_message
        comparison = BuildIdentity.compare(manifest)
        comparison.message if comparison.mismatch?
      rescue StandardError
        nil
      end

      def valid_published_unit?(data, dir, identifier)
        data.is_a?(Hash) && data['identifier'] == identifier && UNIT_TYPES_BY_DIR.fetch(dir).include?(data['type'])
      end

      # The one public type a directory publishes, or the family name when a
      # legacy entry under a multi-type directory carries no type of its own.
      def single_type_for(dir)
        types = UNIT_TYPES_BY_DIR.fetch(dir)
        types.size == 1 ? types.first : dir
      end

      # Read and cache an _index.json file for a type directory. Read through
      # {IndexFile}, so a symlinked type directory or index file, or one that
      # is not a regular file, raises instead of being listed.
      def read_index(dir)
        fetch_keyed_cache(:@index_cache, dir) do
          text = IndexFile.read_if_present(current_payload_dir, File.join(dir, '_index.json'))
          text ? Woods::IndexFile.parse_json(text, File.join(dir, '_index.json'), expect: Array) : []
        rescue IndexFile::Refused => e
          raise IOError, "symlink unit directory: #{dir}", cause: nil if e.reason == :symlink && e.relative == dir

          raise
        end
      end

      # Memoize one generation-scoped value under {@cache_mutex}. Computation
      # runs outside the lock so nested cached lookups never deadlock and
      # concurrent readers do not serialize disk I/O; {@cache_epoch} ensures
      # an in-flight computation from before {#reload!} never repopulates the
      # post-reload cache.
      def fetch_cached(key, &block)
        fetch_keyed_cache(:@memo_cache, key, &block)
      end

      # Memoize one generation-scoped bucket inside a keyed Hash cache under
      # {@cache_mutex}, with the same lock-free compute and epoch guard as
      # {#fetch_cached}.
      def fetch_keyed_cache(store_ivar, key)
        epoch = nil
        @cache_mutex.synchronize do
          store = instance_variable_get(store_ivar)
          return store[key] if store.key?(key)

          epoch = @cache_epoch
        end

        value = yield

        @cache_mutex.synchronize do
          return value unless @cache_epoch == epoch

          store = instance_variable_get(store_ivar)
          store[key] = value unless store.key?(key)
          store[key]
        end
      end

      # Load a unit JSON file with LRU cache eviction.
      #
      # The bookkeeping runs under {@cache_mutex}; the file read deliberately
      # does not, so concurrent readers still parse different units in
      # parallel. `woods-mcp-http` executes tool handlers on its Rack server's
      # request threads, and unsynchronized bookkeeping drifts: two threads
      # can both observe `size >= MAX_UNIT_CACHE` and both evict, or both push
      # the same key so the order array accumulates a duplicate. A duplicate
      # for a key never read again is never cleaned up (only a cache *hit*
      # dedupes it), so `shift` starts evicting keys that are no longer in the
      # cache and the cache creeps past its cap — a slow leak rather than a
      # wrong answer, but a leak.
      #
      # Values are unaffected either way: both threads parse the same file.
      #
      # The file is opened once without following a symlink and judged by
      # its own descriptor, so the cache never answers for a path that is now
      # a symlink, and the guards match {#read_published_unit}'s.
      #
      # @raise [IOError] when the type directory or unit file is a symlink, the
      #   file is not a regular file, or it is missing, unreadable, not UTF-8
      #   or will not parse
      def load_unit(type_dir, filename, &block)
        raise IOError, "symlink unit directory: #{type_dir}" if current_payload_dir.join(type_dir).symlink?

        UnitFileRead.guard(type_dir, filename) { load_unit_file(type_dir, filename, &block) }
      end

      def load_unit_file(type_dir, filename)
        cache_key = "#{type_dir}/#{filename}"
        epoch, payload_dir = @cache_mutex.synchronize { [@cache_epoch, current_payload_dir] }
        path = payload_dir.join(type_dir, filename)
        open_unit(path.to_s) do |file|
          stat = file.stat
          raise IOError, "non-regular unit file: #{type_dir}/" unless stat.file?

          yield stat.size if block_given?
          signature = unit_file_signature(stat)
          cached = @cache_mutex.synchronize do
            next nil unless @cache_epoch == epoch

            if @unit_cache.key?(cache_key) && @unit_cache_signatures[cache_key] == signature
              # Move to end (most recently used) in O(1) using Ruby Hash insertion order
              value = @unit_cache.delete(cache_key)
              @unit_cache[cache_key] = value
            elsif @unit_cache.key?(cache_key)
              @unit_cache.delete(cache_key)
              @unit_cache_signatures.delete(cache_key)
              nil
            end
          end
          return cached if cached

          data = Woods::IndexFile.parse_json(UnitFileRead.content(file, type_dir, filename), "#{type_dir}/#{filename}",
                                             expect: Hash)

          @cache_mutex.synchronize do
            return data unless @cache_epoch == epoch

            @unit_cache.delete(cache_key)
            if @unit_cache.size >= MAX_UNIT_CACHE
              oldest, = @unit_cache.shift
              @unit_cache_signatures.delete(oldest)
            end

            @unit_cache[cache_key] = data
            @unit_cache_signatures[cache_key] = signature
          end
          data
        end
      end

      def unit_file_signature(stat)
        [stat.dev, stat.ino, stat.size, stat.mtime.to_r, stat.ctime.to_r]
      end

      def open_unit(path, &block)
        File.open(path, UnitFileRead::OPEN_FLAGS, &block)
      end

      # Parse a JSON payload file (manifest, graph, analysis) resolved through
      # the loaded generation's {#payload_dir}, read through {IndexFile} (as
      # UTF-8 whatever the host locale, never through a symlink).
      def parse_json(filename)
        Woods::IndexFile.parse_json(IndexFile.read(current_payload_dir, filename), filename, expect: Hash)
      end

      # Deep-freeze a parsed JSON structure (hashes, arrays, and the strings
      # and primitives inside them) so a shared parse result cannot be
      # mutated through any reference.
      #
      # JSON.parse(..., freeze: true) would do this natively, but that
      # keyword needs json >= 2.7.0 while the supported floor (Ruby 3.0)
      # bundles json 2.5 — a host app on the floor would get ArgumentError
      # from this path. A small recursive walk is version-independent.
      #
      # @param value [Object]
      # @return [Object] the same structure, frozen
      def deep_freeze_json(value)
        case value
        when Hash then value.each do |key, item|
          deep_freeze_json(key)
          deep_freeze_json(item)
        end.freeze
        when Array then value.each { |item| deep_freeze_json(item) }.freeze
        else value.freeze
        end
      end

      # Ownership/type preparation is cached once per retained generation, like
      # graph_node_types. It never flattens adjacency; the per-query walker charges
      # every candidate edge, including legacy reverse evidence recovery.
      def traverse_with_evidence(identifier, **options)
        with_pinned_generation do
          index = fetch_cached(:traversal_evidence_index) { TraversalEvidenceIndex.new(raw_graph_data) }
          TraversalEvidence.new(index).call(identifier, **options)
        end
      end

      # BFS traversal in either direction.
      #
      # Edges may be stored as bare strings (old format) or as
      # +{"target" => "...", "via" => "..."}+ hashes (new format).
      # This method handles both transparently.
      #
      # @param identifier [String] Starting unit identifier
      # @param depth [Integer] Maximum traversal depth
      # @param types [Array<String>, nil] Filter to these unit type names
      # @param via [Array<String>, nil] Filter to these relationship types
      # @param direction [:forward, :reverse] Traversal direction
      # @return [Hash]
      def traverse(identifier, depth:, types:, via:, direction:, max_nodes:, max_edges:)
        graph_data = raw_graph_data
        nodes_data = graph_data['nodes'] || {}
        return { root: identifier, found: false, nodes: {} } unless nodes_data.key?(identifier)

        budget = {
          max_nodes: max_nodes.to_i.clamp(1, 10_000),
          max_edges: max_edges.to_i.clamp(1, 100_000),
          visited_nodes: 1, visited_edges: 0
        }
        type_set = types&.to_set
        via_set = via&.to_set
        visited = Set.new([identifier])
        queue = [[identifier, 0]]
        result_nodes = {}
        cursor = 0
        partial_reason = nil

        while cursor < queue.size
          current, current_depth = queue[cursor]
          cursor += 1
          node_meta = nodes_data[current]
          entry = { type: node_meta&.dig('type'), depth: current_depth, deps: [] }
          node_types = graph_node_types[current] || []
          entry[:types] = node_types if node_types.size > 1
          entry[:database] = node_meta&.dig('database') if multi_database_graph?
          result_nodes[current] = entry
          next if partial_reason || current_depth >= depth

          # Keep every discovered row, even after expansion stops. No dangling
          # deps are introduced by the budget, and paging stays independent.
          partial_reason = catch(:traversal_budget) do
            each_traversal_neighbor(graph_data, current, direction, via_set, budget) do |neighbor|
              next if type_set && !graph_node_types[neighbor]&.any? { |type| type_set.include?(type) }

              unless visited.include?(neighbor)
                throw :traversal_budget, 'node_budget' if visited.size >= budget[:max_nodes]

                visited.add(neighbor)
                budget[:visited_nodes] += 1
                queue << [neighbor, current_depth + 1]
              end
              entry[:deps] << neighbor
            end
            nil
          end
        end

        result = { root: identifier, found: true, nodes: result_nodes }
        result.merge!(partial: true, partial_reason: partial_reason, traversal_budget: budget) if partial_reason
        result
      end

      # Walk stored adjacency order lazily. In reverse traversal a via filter
      # must inspect forward edges too; those checks consume the same budget.
      # Whole-generation JSON loading is deliberately outside the walk budget.
      def each_traversal_neighbor(graph_data, identifier, direction, via_set, budget)
        edges = normalized_graph_edges
        if direction == :forward
          (edges[identifier] || []).each do |edge|
            consume_traversal_edge(budget)
            edge = { 'target' => edge } unless edge.is_a?(Hash)
            yield edge['target'] unless via_set && !via_set.include?(edge['via'])
          end
        else
          ((graph_data['reverse'] || {})[identifier] || []).each do |dependent|
            consume_traversal_edge(budget)
            if via_set
              matches = (edges[dependent] || []).any? do |edge|
                consume_traversal_edge(budget)
                edge.is_a?(Hash) && edge['target'] == identifier && via_set.include?(edge['via'])
              end
              next unless matches
            end
            yield dependent
          end
        end
      end

      def consume_traversal_edge(budget)
        throw :traversal_budget, 'edge_budget' if budget[:visited_edges] >= budget[:max_edges]

        budget[:visited_edges] += 1
      end

      # Normalize all edge arrays once, converting bare strings to hashes.
      #
      # NOTE: This uses string keys ('target', 'via') because IndexReader
      # operates on parsed JSON. DependencyGraph.normalize_edges uses symbol
      # keys (:target, :via) for in-memory Ruby objects. The two normalizers
      # are intentionally separate — do not merge them.
      #
      # @param raw_edges [Hash] Raw edges from graph JSON
      # @return [Hash] Edges with all entries as { 'target' => ..., 'via' => ... } hashes
      def normalize_all_edges(raw_edges)
        raw_edges.transform_values do |entries|
          entries.map { |e| e.is_a?(Hash) ? e : { 'target' => e } }
        end
      end
    end
  end
end
