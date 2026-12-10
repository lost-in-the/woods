# frozen_string_literal: true

require 'active_support/core_ext/object/blank'
require 'active_support/core_ext/string/inflections'
require 'digest'
require 'json'
require_relative '../atomic_file'
require 'pathname'
require 'set'
require_relative '../index_file'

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
        database_views caching factories test_mappings rails_source
        poros libs
      ].freeze

      # Singular type name for each directory (used in search filtering).
      # Derived from TYPE_DIRS via ActiveSupport singularize — no manual sync needed.
      DIR_TO_TYPE = TYPE_DIRS.to_h { |dir| [dir, dir.singularize] }.freeze

      TYPE_TO_DIR = DIR_TO_TYPE.invert.freeze

      # Maximum number of loaded unit files to cache in memory.
      MAX_UNIT_CACHE = 50
      SEARCH_PATTERN_TIMEOUT = 0.1
      DEFAULT_SEARCH_MAX_SCAN_SECONDS = 10.0
      MAX_SEARCH_PATTERN_LENGTH = 500
      MAX_TRAVERSE_DEPTH = 10
      MAX_TRAVERSE_NODES = 10_000
      MAX_TRAVERSE_EDGES = 100_000
      LEGACY_UNSAFE_REGEX = /[+*?{]|\\[1-9]|\\k</
      private_constant :LEGACY_UNSAFE_REGEX

      # @param index_dir [String] Path to extraction output directory
      # @raise [ArgumentError] if directory doesn't exist or has no manifest.json
      def initialize(index_dir)
        @index_dir = Pathname.new(index_dir)
        raise ArgumentError, "Index directory does not exist: #{index_dir}" unless @index_dir.directory?
        raise ArgumentError, "No manifest.json found in: #{index_dir}" unless @index_dir.join('manifest.json').file?

        @cache_mutex = Mutex.new
        @unit_cache = {}
        @unit_cache_order = []
        @identifier_map = nil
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
        steps = {
          manifest: -> { manifest },
          summary: -> { summary },
          dependency_graph: -> { dependency_graph },
          graph_analysis: -> { graph_analysis },
          identifier_map: -> { identifier_map }
        }
        steps.each_with_object({}) do |(step, runner), result|
          runner.call
          result[step] = true
        rescue StandardError => e
          result[step] = e
        end
      end

      # Clear all cached state so the next access re-reads from disk.
      #
      # @return [void]
      def reload!
        @cache_mutex.synchronize do
          @unit_cache = {}
          @unit_cache_order = []
          @identifier_map = nil
          @index_cache = {}
          @manifest = nil
          @summary = nil
          @dependency_graph = nil
          @graph_analysis = nil
          @raw_graph_data = nil
          @normalized_graph_edges = nil
        end
      end

      # @return [Hash] Parsed manifest.json
      def manifest
        @manifest ||= parse_json('manifest.json')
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
      # @raise [Woods::IndexFile::Refused] when it is a symlink or not a regular file
      def summary
        @summary ||= Woods::IndexFile.read_if_present(@index_dir, 'SUMMARY.md')
      end

      # @return [Woods::DependencyGraph] Graph loaded from disk
      def dependency_graph
        @dependency_graph ||= begin
          data = parse_json('dependency_graph.json')
          Woods::DependencyGraph.from_h(data)
        end
      end

      # @return [Hash] Parsed graph_analysis.json
      def graph_analysis
        @graph_analysis ||= parse_json('graph_analysis.json')
      end

      # Find a single unit by identifier.
      #
      # @param identifier [String] Unit identifier (e.g. "Post", "Api::V1::HealthController")
      # @return [Hash, nil] Full unit data or nil if not found
      # @raise [IOError] when the unit file or its type directory is a symlink,
      #   the file is not a regular file, or its body names another identifier
      def find_unit(identifier)
        location = identifier_map[identifier]
        return nil unless location

        unit = load_unit(location[:type_dir], location[:filename])
        if unit && !(unit.is_a?(Hash) && unit['identifier'] == identifier)
          raise Woods::IndexFile::Refused.new(:identity, "#{location[:type_dir]}/#{location[:filename]}")
        end

        unit
      end

      # List units, optionally filtered by type.
      #
      # @param type [String, nil] Singular type name (e.g. "model", "controller")
      # @return [Array<Hash>] Index entries for matching units
      def list_units(type: nil)
        dirs = if type
                 dir = TYPE_TO_DIR[type]
                 dir ? [dir] : []
               else
                 TYPE_DIRS
               end

        dirs.flat_map { |dir| read_index(dir) }
      end

      # Default maximum number of unit files to load during phase-2 search.
      # Override with WOODS_SEARCH_MAX_SCAN env var.
      DEFAULT_SEARCH_MAX_SCAN = 500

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
      # Phase-2 scan is capped at WOODS_SEARCH_MAX_SCAN unit files (default 500).
      # When the cap is reached the result includes :partial => true.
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
      # @param exact_prefix [String, nil] Literal identifier prefix filter (case-insensitive)
      # @param exact_suffix [String, nil] Literal identifier suffix filter (case-insensitive)
      # @return [Hash] { results: Array<Hash>, note: String|nil, partial: Boolean }
      # @raise [ArgumentError] when all of query, exact_prefix, and exact_suffix are blank
      def search(query = nil, types: nil, fields: %w[identifier], limit: 20, exact_prefix: nil, exact_suffix: nil)
        prefix = exact_prefix.blank? ? nil : exact_prefix.downcase
        suffix = exact_suffix.blank? ? nil : exact_suffix.downcase
        if query.blank? && !prefix && !suffix
          raise ArgumentError, 'search requires a query or exact_prefix/exact_suffix filter'
        end

        # When only prefix/suffix are provided, the regex acts as a match-all
        # wildcard so the existing phase-1/phase-2 pipeline still works.
        raw_query = query.to_s.empty? ? '.*' : query.to_s
        pattern, literal_fallback = compile_search_pattern_with_mode(raw_query)
        max_scan_env = ENV.fetch('WOODS_SEARCH_MAX_SCAN', '').to_s.strip
        max_scan = max_scan_env.empty? ? DEFAULT_SEARCH_MAX_SCAN : max_scan_env.to_i
        max_scan = DEFAULT_SEARCH_MAX_SCAN if max_scan <= 0
        limit = limit.to_i.clamp(0, 10_000)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + DEFAULT_SEARCH_MAX_SCAN_SECONDS

        results = []
        notes = []
        if literal_fallback
          notes << 'Query matched as literal text on Ruby < 3.2 ' \
                   '(regex quantifiers/backreferences disabled for ReDoS safety)'
        end
        phase2_scanned = 0
        partial = false

        dirs = if types
                 types.filter_map { |t| TYPE_TO_DIR[t] }
               else
                 TYPE_DIRS
               end

        phase2_queues = {}

        dirs.each do |dir|
          if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
            partial = true
            break
          end

          type_name = DIR_TO_TYPE[dir]
          entries = read_index(dir)
          matching_count = 0

          entries.each do |entry|
            if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
              partial = true
              break
            end

            id = entry['identifier']
            next unless identifier_passes_prefix_suffix?(id, prefix, suffix)

            id_matched = safe_pattern_match?(pattern, id)
            matching_count += 1 if id_matched

            # Phase 1: identifier matching (still in-order per dir)
            if fields.include?('identifier') && id_matched
              next if results.size >= limit

              results << { identifier: id, type: type_name, match_field: 'identifier' }
              next
            end

            # Phase 2 is only reached when the caller opted into deeper fields.
            next unless fields.include?('metadata') || fields.include?('source_code')

            (phase2_queues[dir] ||= []) << [type_name, id]
          end

          if entries.size > 1 && matching_count > entries.size / 2.0
            notes << "broad pattern matched #{matching_count}/#{entries.size} entries in #{dir}"
          end
        end

        if results.size < limit && phase2_queues.any? && !partial
          queues = phase2_queues.values.map(&:dup)
          catch(:phase2_done) do
            loop do
              progressed = false
              queues.each do |queue|
                next if queue.empty?

                throw :phase2_done if results.size >= limit

                if phase2_scanned >= max_scan || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
                  partial = true
                  throw :phase2_done
                end

                type_name, id = queue.shift
                progressed = true

                unit = find_unit(id)
                next unless unit

                phase2_scanned += 1

                if fields.include?('source_code') && unit['source_code'] && safe_pattern_match?(pattern, unit['source_code'])
                  results << { identifier: id, type: type_name, match_field: 'source_code' }
                elsif fields.include?('metadata') && unit['metadata'] && safe_pattern_match?(pattern, unit['metadata'].to_json)
                  results << { identifier: id, type: type_name, match_field: 'metadata' }
                end
              end
              break unless progressed
            end
          end
        end

        response = { results: results.first(limit) }
        response[:note] = notes.join('; ') unless notes.empty?
        response[:partial] = true if partial
        response
      end

      # BFS traversal of forward dependencies.
      #
      # @param identifier [String] Starting unit identifier
      # @param depth [Integer] Maximum traversal depth
      # @param types [Array<String>, nil] Filter to these singular type names
      # @param via [Array<String>, nil] Filter to these relationship types (e.g. ["link_to", "redirect_to"])
      # @return [Hash] { root:, nodes: { id => { type:, depth:, deps: [] } } }
      def traverse_dependencies(identifier, depth: 2, types: nil, via: nil)
        traverse(identifier, depth: depth, types: types, via: via, direction: :forward)
      end

      # BFS traversal of reverse dependencies (dependents).
      #
      # @param identifier [String] Starting unit identifier
      # @param depth [Integer] Maximum traversal depth
      # @param types [Array<String>, nil] Filter to these singular type names
      # @param via [Array<String>, nil] Filter to these relationship types (e.g. ["link_to", "redirect_to"])
      # @return [Hash] { root:, nodes: { id => { type:, depth:, deps: [] } } }
      def traverse_dependents(identifier, depth: 2, types: nil, via: nil)
        traverse(identifier, depth: depth, types: types, via: via, direction: :reverse)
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
          unit = find_unit(id)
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
        dirs = if types
                 types.filter_map { |t| TYPE_TO_DIR[t] }
               else
                 TYPE_DIRS
               end

        units_with_dates = []

        dirs.each do |dir|
          entries = read_index(dir)
          entries.each do |entry|
            id = entry['identifier']
            unit = find_unit(id)
            next unless unit

            last_modified = unit.dig('metadata', 'git', 'last_modified')
            next unless last_modified

            units_with_dates << {
              identifier: id,
              type: DIR_TO_TYPE[dir],
              file_path: unit['file_path'],
              last_modified: last_modified,
              author: unit.dig('metadata', 'git', 'last_author')
            }
          end
        end

        units_with_dates
          .sort_by { |u| u[:last_modified] }
          .reverse
          .first(limit)
      end

      # @return [Hash] Raw dependency graph data from JSON
      def raw_graph_data
        @raw_graph_data ||= parse_json('dependency_graph.json')
      end

      private

      # Compile a case-insensitive regex from a query string.
      #
      # Treats the query as a raw Ruby regex pattern. Falls back to an escaped
      # literal match (with a :note field added by callers) when the pattern is
      # invalid.
      #
      # @param query [String] Raw regex pattern
      # @return [Regexp] Compiled case-insensitive pattern
      def compile_search_pattern(query)
        compile_search_pattern_with_mode(query).first
      end

      def compile_search_pattern_with_mode(query)
        raw = query.to_s
        if raw.length > MAX_SEARCH_PATTERN_LENGTH
          return [Regexp.new(Regexp.escape(raw[0, MAX_SEARCH_PATTERN_LENGTH]), Regexp::IGNORECASE), false]
        end

        if Regexp.respond_to?(:timeout=)
          [Regexp.new(raw, Regexp::IGNORECASE, timeout: SEARCH_PATTERN_TIMEOUT), false]
        elsif unsafe_legacy_regex?(raw)
          [Regexp.new(Regexp.escape(raw), Regexp::IGNORECASE), true]
        else
          [Regexp.new(raw, Regexp::IGNORECASE), false]
        end
      rescue RegexpError
        [Regexp.new(Regexp.escape(raw), Regexp::IGNORECASE), false]
      end

      def unsafe_legacy_regex?(raw)
        raw != '.*' && LEGACY_UNSAFE_REGEX.match?(raw)
      end

      def safe_pattern_match?(pattern, text)
        return false unless text

        pattern.match?(text)
      rescue StandardError => e
        raise unless defined?(Regexp::TimeoutError) && e.is_a?(Regexp::TimeoutError)

        false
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
      def normalized_graph_edges
        @normalized_graph_edges ||= normalize_all_edges(raw_graph_data['edges'] || {})
      end

      # Build identifier → { type_dir, filename } map from all _index.json files.
      def identifier_map
        @identifier_map ||= build_identifier_map
      end

      def build_identifier_map
        map = {}
        TYPE_DIRS.each do |dir|
          entries = read_index(dir)
          entries.each do |entry|
            id = entry['identifier']
            base = id.gsub('::', '__').gsub(/[^a-zA-Z0-9_-]/, '_')
            digest = Digest::SHA256.hexdigest(id)[0, 8]
            filename = "#{base}_#{digest}.json"
            map[id] = { type_dir: dir, filename: filename }
          end
        end
        map
      end

      # Read and cache an _index.json file for a type directory.
      def read_index(dir)
        @index_cache ||= {}
        @index_cache[dir] ||= begin
          text = Woods::IndexFile.read_if_present(@index_dir, File.join(dir, '_index.json'))
          text ? Woods::IndexFile.parse_json(text, File.join(dir, '_index.json'), expect: Array) : []
        end
      end

      # Load a unit JSON file with LRU cache eviction.
      def load_unit(type_dir, filename)
        cache_key = "#{type_dir}/#{filename}"

        cached = @cache_mutex.synchronize do
          if @unit_cache.key?(cache_key)
            @unit_cache_order.delete(cache_key)
            @unit_cache_order.push(cache_key)
            [:hit, @unit_cache[cache_key]]
          end
        end
        return cached[1] if cached

        text = read_unit_text(type_dir, filename)
        return nil unless text

        # find_unit refuses a body that is not this unit's object as an identity mismatch.
        data = Woods::IndexFile.parse_json(text, File.join(type_dir, filename), expect: nil)

        @cache_mutex.synchronize do
          if @unit_cache.size >= MAX_UNIT_CACHE && !@unit_cache.key?(cache_key)
            oldest = @unit_cache_order.shift
            @unit_cache.delete(oldest)
          end

          @unit_cache[cache_key] = data
          @unit_cache_order.delete(cache_key)
          @unit_cache_order.push(cache_key)
        end
        data
      end

      # A unit file's content, or nil when it is absent. Its file name is
      # built from an identifier in the type's _index.json, so a system error
      # reading it names that index, never the path.
      #
      # @raise [IOError] marked {Woods::IndexFile::OwnMessage}
      def read_unit_text(type_dir, filename)
        Woods::IndexFile.read_if_present(@index_dir, File.join(type_dir, filename))
      rescue SystemCallError => e
        error = IOError.new("#{type_dir}/_index.json lists a unit file that cannot be read (#{e.class})")
        raise error.extend(Woods::IndexFile::OwnMessage), cause: nil
      end

      # Parse a JSON file relative to the index directory.
      def parse_json(filename)
        Woods::IndexFile.parse_json(Woods::IndexFile.read(@index_dir, filename), filename, expect: Hash)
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
      def traverse(identifier, depth:, types:, via:, direction:,
                   max_nodes: MAX_TRAVERSE_NODES, max_edges: MAX_TRAVERSE_EDGES)
        graph_data = raw_graph_data
        nodes_data = graph_data['nodes'] || {}

        return { root: identifier, found: false, nodes: {} } unless nodes_data.key?(identifier)

        effective_depth = depth.to_i.clamp(0, MAX_TRAVERSE_DEPTH)
        node_limit = max_nodes.to_i.clamp(1, MAX_TRAVERSE_NODES)
        edge_limit = max_edges.to_i.clamp(1, MAX_TRAVERSE_EDGES)

        # Normalize edges once per graph load — memoized alongside raw_graph_data
        normalized_edges = normalized_graph_edges

        type_set = types&.to_set
        via_set = via&.to_set
        visited = Set.new([identifier])
        queue = [[identifier, 0]]
        cursor = 0
        edges_traversed = 0
        truncated = false
        result_nodes = {}

        while cursor < queue.length
          if result_nodes.size >= node_limit
            truncated = true
            break
          end

          current, current_depth = queue[cursor]
          cursor += 1

          neighbors = if direction == :forward
                        resolve_forward_neighbors(normalized_edges, current, via_set)
                      else
                        resolve_reverse_neighbors(graph_data, normalized_edges, current, via_set)
                      end

          # Filter by node type if requested
          filtered = if type_set
                       neighbors.select do |n|
                         node_meta = nodes_data[n]
                         node_meta && type_set.include?(node_meta['type'])
                       end
                     else
                       neighbors
                     end

          # At max depth, record the node with empty deps so the renderer
          # doesn't emit an extra level of unexpanded neighbors. The parent
          # node's deps list already shows this node as a child.
          will_expand = current_depth < effective_depth
          node_meta = nodes_data[current]
          result_nodes[current] = {
            type: node_meta&.dig('type'),
            depth: current_depth,
            deps: will_expand ? filtered : []
          }

          next unless will_expand

          filtered.each do |neighbor|
            edges_traversed += 1
            if edges_traversed > edge_limit
              truncated = true
              break
            end

            next if visited.include?(neighbor)

            if visited.size >= node_limit
              truncated = true
              next
            end
            visited.add(neighbor)
            queue.push([neighbor, current_depth + 1])
          end

          break if edges_traversed > edge_limit
        end

        result = { root: identifier, found: true, nodes: result_nodes }
        result[:truncated] = true if truncated
        result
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

      # Extract forward neighbor identifiers, optionally filtered by via type.
      # Expects pre-normalized edges (all entries are hashes).
      def resolve_forward_neighbors(normalized_edges, identifier, via_set)
        edges = normalized_edges[identifier] || []
        edges = edges.select { |e| via_set.include?(e['via']) } if via_set
        edges.map { |e| e['target'] }
      end

      # Extract reverse neighbor identifiers, optionally filtered by via type.
      # Reverse edges are stored as bare identifier arrays. When via filtering
      # is requested, checks each dependent's pre-normalized forward edges to
      # find those pointing at +identifier+ with a matching via type.
      def resolve_reverse_neighbors(graph_data, normalized_edges, identifier, via_set)
        dependents = (graph_data['reverse'] || {})[identifier] || []
        return dependents unless via_set

        dependents.select do |dep|
          forward = normalized_edges[dep] || []
          forward.any? { |e| e['target'] == identifier && via_set.include?(e['via']) }
        end
      end
    end
  end
end
