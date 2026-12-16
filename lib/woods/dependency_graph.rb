# frozen_string_literal: true

require 'set'
require 'json'
require_relative 'source_contributors'
require_relative 'shortest_path'

module Woods
  # DependencyGraph tracks relationships between code units for:
  # 1. Understanding what depends on what
  # 2. Computing "blast radius" for incremental re-indexing
  # 3. Enabling graph-based retrieval queries
  #
  # The graph is bidirectional - we track both what a unit depends on
  # and what depends on that unit (reverse edges).
  #
  # @example Building and querying the graph
  #   graph = DependencyGraph.new
  #   graph.register(user_model_unit)
  #   graph.register(user_service_unit)
  #
  #   # Find everything affected by a change to user.rb
  #   affected = graph.affected_by(["app/models/user.rb"])
  #
  class DependencyGraph
    # Optional node keys beyond type, file_path, and namespace. Each is
    # omitted when the unit carries no value, so a graph with no such facts
    # serializes byte-for-byte as it always has. Values are normalized to
    # strings (or Integer/Array/Boolean where noted) so a full and an
    # incremental run write identical JSON.
    #
    # database, table, foreign_key_tables: model units (Task 3)
    # package: any app-owned unit under a Packwerk package (Task 8)
    # enforce_dependencies: package units (Task 7)
    # commit_count, change_frequency: git enrichment (Task 5)
    # actions, inherited_gem_actions, action_missing: controller units (the
    # second holds routed actions whose body is gem code; the third is present,
    # and true, only when the controller defines `action_missing`);
    # route_action: route units that dispatch to a controller action.
    # Together they let the analyzer report routes that
    # do not resolve without re-running the route extractor on controller edits.
    # container: the kind of {ContainerAttribution}'s `metadata[:container]` (W-9).
    # lines, loc: {SourceSize}'s count of an application unit's own file (#810).
    # unresolved_render_count, fact_actions: how many renders the unit's
    # `metadata.unresolved_renders` lists, and the actions its
    # `metadata.action_facts` covers (#837), so a reader opens only the units
    # that have something to report.
    # git_sources: how many of a multi-source unit's files have Git facts. Such
    # a unit keeps its facts per source, so `commit_count` stays unset on the
    # node and this is what coverage reads.
    NODE_ATTRIBUTE_KEYS = %i[
      database table foreign_key_tables package enforce_dependencies commit_count change_frequency kind source_paths
      actions inherited_gem_actions action_missing route_action container lines loc unresolved_render_count
      fact_actions git_sources
    ].freeze

    # The node summaries this writer publishes for every unit (#837), listed
    # in the graph as `node_facts`, so a reader can tell "none" from "not
    # summarised by this writer".
    NODE_FACTS = %w[fact_actions unresolved_render_count].freeze

    # These extractors describe a whole source file rather than one constant.
    # Other types remain unclassified: a path-like identifier is not evidence
    # that a unit is a profile, and an unmarked unit need not name a constant.
    FILE_PROFILE_TYPES = %i[caching configuration test_mapping test_support rails_source gem_source].freeze

    # Unit types that describe the database rather than application code.
    # Every migration and model points at a table, so ranking these would
    # reorder the code the rankings describe. They score zero in {#pagerank}
    # and stay out of {GraphAnalyzer}'s hub, orphan and dead-end lists.
    SCHEMA_UNIT_TYPES = %i[database_table external_consumer].freeze

    # Unit types that describe the code instead of being part of it. Their
    # edges are published, so a unit lists the documents that mention it, but
    # they take no part in PageRank, the blast radius or structural analysis:
    # see {#structural_graph}.
    DOCUMENTATION_UNIT_TYPES = %i[doc].freeze

    # Optional edge keys beyond target and via. `through` is the through
    # association name; `through_db` is the through model's resolved
    # database, emitted only when present; `disable_joins` is emitted only
    # when true.
    EDGE_ATTRIBUTE_KEYS = %i[through through_db disable_joins].freeze

    def initialize
      @nodes = {}      # identifier => { type => { type:, file_path:, namespace: } }
      @edges = {}      # identifier => { type => [{ target:, via: }] }
      @reverse = {}    # identifier => Set of dependent identifiers
      @reverse_via = {} # [target, via] => Set of dependent identifiers
      @file_map = {}   # file_path => Set of identifiers (one file can define many units)
      @type_index = {} # type => Set of identifiers
      @to_h = nil
      @analysis_snapshot = nil
      @suffix_groups = nil
      @pagerank = nil
      @preserved_structural_pagerank = nil
      @structural_graph = nil
    end

    # Register a unit in the graph.
    #
    # Re-registering the same (identifier, type) — incremental extraction
    # registers into a graph loaded from disk — first removes that
    # registration's reverse edges, file-map entry, and type-index entry;
    # otherwise stale dependents accumulate across incremental runs and get
    # persisted back to dependency_graph.json.
    #
    # Re-registering the same identifier under a *different* type does not
    # displace the first unit (#225). A Scenic view `reports` and a factory
    # `reports` are two units, the index writes them to two files
    # (`database_view/reports.json`, `factory/reports.json`), and the graph
    # holds them as two nodes under one identifier.
    #
    # @param unit [ExtractedUnit] The unit to register
    def register(unit)
      normalized_edges = self.class.normalize_edges(unit.dependencies, strict: true)
      existing = @nodes[unit.identifier]&.key?(unit.type)
      preserve_rank = existing && same_edge_multiplicity?(unit.identifier, unit.type, normalized_edges)
      kept_pagerank = @pagerank if preserve_rank
      kept_structural_pagerank = @structural_graph&.pagerank_memo || @preserved_structural_pagerank if preserve_rank

      invalidate_derived

      unregister(unit.identifier, type: unit.type) if existing

      (@nodes[unit.identifier] ||= {})[unit.type] = {
        type: unit.type,
        file_path: unit.file_path,
        namespace: unit.namespace
      }.merge(node_attributes_from(unit))

      (@edges[unit.identifier] ||= {})[unit.type] = normalized_edges
      node_paths(@nodes[unit.identifier][unit.type]).each do |path|
        (@file_map[path] ||= Set.new).add(unit.identifier)
      end

      # Type index for filtering (Set-based for O(1) insert)
      (@type_index[unit.type] ||= Set.new).add(unit.identifier)

      # Build reverse edges (Set-based for O(1) insert)
      @edges[unit.identifier][unit.type].each do |dep|
        (@reverse[dep[:target]] ||= Set.new).add(unit.identifier)
        (@reverse_via[[dep[:target], dep[:via]]] ||= Set.new).add(unit.identifier)
      end

      return unless preserve_rank

      @pagerank = kept_pagerank
      @preserved_structural_pagerank = kept_structural_pagerank
    end

    # Remove a registration's side effects: its contribution to the reverse
    # indexes (derived from its recorded forward edges), its file-map entry,
    # and its type-index entry. Forward node/edge data is overwritten by the
    # caller (register), so it is not cleared here.
    #
    # Scoped to one type when `type:` is given, so re-registering a Scenic
    # view `reports` leaves a factory `reports` untouched. Without it, every
    # type registered under the identifier is stripped — which is what a
    # caller deleting the identifier outright wants.
    #
    # The reverse indexes are keyed on the *target* identifier and hold source
    # identifiers, not (identifier, type) pairs: a dependency names a target
    # by identifier alone, so there is no type to key on. A source's
    # contribution is therefore only withdrawn once its **last** remaining
    # type stops pointing at that target.
    #
    # @param identifier [String] Previously-registered unit identifier
    # @param type [Symbol, nil] Restrict to one registered type
    # @return [void]
    def unregister(identifier, type: nil)
      invalidate_derived
      withdrawing = registered_types(identifier, type).to_set

      withdrawing.each do |t|
        withdraw_reverse_edges(identifier, t, withdrawing)

        old_node = @nodes[identifier]&.[](t)
        next unless old_node

        node_paths(old_node).each { |path| drop_from_file_map(identifier, path, withdrawing) }
        drop_from_type_index(identifier, old_node[:type])
      end
    end

    # Retract one registration's forward edges from the reverse indexes,
    # keeping any contribution the identifier's *other* types still make to
    # the same target.
    #
    # @param identifier [String]
    # @param type [Symbol, nil]
    # @param withdrawing [Set<Symbol>] every type being withdrawn in this call
    # @return [void]
    def withdraw_reverse_edges(identifier, type, withdrawing)
      surviving = surviving_edges(identifier, withdrawing)
      surviving_targets = surviving.to_set(&:first)

      Array(@edges[identifier]&.[](type)).each do |edge|
        if !surviving_targets.include?(edge[:target]) && (set = @reverse[edge[:target]])
          set.delete(identifier)
          @reverse.delete(edge[:target]) if set.empty?
        end

        via_key = [edge[:target], edge[:via]]
        next if surviving.include?(via_key)
        next unless (set = @reverse_via[via_key])

        set.delete(identifier)
        @reverse_via.delete(via_key) if set.empty?
      end
    end
    private :withdraw_reverse_edges

    # `[target, via]` pairs the identifier's *other* types still record, which
    # must keep their reverse entries when one type is withdrawn.
    #
    # @param identifier [String]
    # @param withdrawing [Set<Symbol>] the types being withdrawn
    # @return [Set<Array>] surviving `[target, via]` pairs
    def surviving_edges(identifier, withdrawing)
      (@edges[identifier] || {}).each_with_object(Set.new) do |(other_type, edges), set|
        next if withdrawing.include?(other_type)

        edges.each { |edge| set.add([edge[:target], edge[:via]]) }
      end
    end
    private :surviving_edges

    # Drop an identifier from a path's file-map entry, unless another of its
    # types still claims that path.
    #
    # @param identifier [String]
    # @param path [String, nil]
    # @param withdrawing [Set<Symbol>] types being withdrawn, which do not count
    #   as claimants — the node is still in `@nodes` at this point, since
    #   `register` overwrites it only after `unregister` returns
    # @return [void]
    def drop_from_file_map(identifier, path, withdrawing)
      return unless path

      return if (@nodes[identifier] || {}).any? do |type, node|
        !withdrawing.include?(type) && node_paths(node).include?(path)
      end

      return unless (ids = @file_map[path])

      ids.delete(identifier)
      @file_map.delete(path) if ids.empty?
    end
    private :drop_from_file_map

    # Drop an identifier from a type bucket.
    #
    # @param identifier [String]
    # @param type [Symbol, nil]
    # @return [void]
    def drop_from_type_index(identifier, type)
      return unless (type_ids = @type_index[type])

      type_ids.delete(identifier)
      # Drop the key when the last unit of a type goes away — a full
      # extraction never emits an empty type bucket, and a stale empty one
      # would show up in to_h[:type_index] and stats[:types] as a phantom.
      @type_index.delete(type) if type_ids.empty?
    end
    private :drop_from_type_index

    # Types registered under an identifier, or the one requested.
    #
    # Reads from `@edges` as well as `@nodes`: a graph restored by {.from_h}
    # from a hash carrying edges for an identifier it has no node for still
    # has to be able to withdraw them.
    #
    # @param identifier [String]
    # @param type [Symbol, nil] restrict to this one when given
    # @return [Array<Symbol, nil>]
    def registered_types(identifier, type = nil)
      return [type] if type

      ((@nodes[identifier]&.keys || []) | (@edges[identifier]&.keys || []))
    end
    private :registered_types

    # Drop every value derived from the graph. Every public mutator calls
    # this and nothing else clears a memo, so a new mutator cannot forget
    # one: {#to_h}, {#suffix_groups}, {#pagerank} and {#structural_graph}.
    #
    # A change to node attributes alone ({#annotate}) moves no node and no
    # edge, so it keeps the ranking, the suffix index and the structural view
    # (which shares the attribute hashes) and drops only serializations.
    #
    # @param structure [Boolean] false when only node attributes changed
    # @return [void]
    def invalidate_derived(structure: true)
      @to_h = nil
      @analysis_snapshot = nil
      unless structure
        @structural_graph&.forget_serialization
        return
      end

      @suffix_groups = nil
      @pagerank = nil
      @preserved_structural_pagerank = nil
      @structural_graph = nil
    end
    private :invalidate_derived

    # Whether re-registering +(identifier, type)+ with +new_edges+ leaves its
    # outgoing target multiplicities identical, so PageRank scores are unchanged.
    def same_edge_multiplicity?(identifier, type, new_edges)
      old_edges = @edges.dig(identifier, type)
      return false unless old_edges
      return true if old_edges == new_edges

      old_counts = Hash.new(0)
      old_edges.each { |edge| old_counts[edge[:target]] += 1 }
      new_counts = Hash.new(0)
      new_edges.each { |edge| new_counts[edge[:target]] += 1 }
      old_counts == new_counts
    end
    private :same_edge_multiplicity?

    # Fully remove a unit from the graph — node, forward edges, reverse-edge
    # contributions, file-map entry, and type-index entry.
    #
    # Distinct from {#unregister}, which strips only the *side effects* of a
    # registration so the same identifier can be re-registered on top; this
    # is the deletion path used when a source file disappears. Reverse
    # entries keyed *on* the removed identifier are intentionally left alone:
    # they are derived from other units' forward edges, which are unchanged,
    # and a full extraction records them the same way (a dependency target
    # need not be a registered node).
    #
    # @param identifier [String] Unit identifier to remove
    # @param type [Symbol, nil] Remove only this type's node; without it every
    #   node registered under the identifier goes. A caller pruning a deleted
    #   source file must pass the type, or it deletes the same-named unit of
    #   another type along with it (#225).
    # @return [Hash, nil] the removed node, or nil if it was not registered
    def remove(identifier, type: nil)
      nodes = @nodes[identifier]
      return nil unless nodes&.any?
      return nil if type && !nodes.key?(type)

      invalidate_derived
      unregister(identifier, type: type)

      return remove_all(identifier, nodes) unless type

      remaining_edges = @edges[identifier]
      remaining_edges&.delete(type)
      @edges.delete(identifier) if remaining_edges && remaining_edges.empty?
      removed = nodes.delete(type)
      @nodes.delete(identifier) if nodes.empty?
      removed
    end

    # @param identifier [String]
    # @param nodes [Hash{Symbol => Hash}] every node under the identifier
    # @return [Hash, nil] the primary node, matching the pre-#225 return value
    def remove_all(identifier, nodes)
      primary = primary_of(nodes)
      @edges.delete(identifier)
      @nodes.delete(identifier)
      primary
    end
    private :remove_all

    # Set or clear optional attributes on an existing node.
    #
    # Used after registration for facts that arrive later than the unit's
    # metadata: git enrichment runs after every unit is registered, and an
    # incremental run patches git data into unit JSON well after
    # {#register}. A nil value removes the key, so a node whose fact went
    # away serializes without it, exactly as a fresh registration would.
    #
    # @param identifier [String]
    # @param type [Symbol] the registered type to annotate
    # @param attributes [Hash{Symbol => Object}] keys from {NODE_ATTRIBUTE_KEYS}
    # @return [Hash, nil] the node, or nil when (identifier, type) is unknown
    # @raise [ArgumentError] on a key outside {NODE_ATTRIBUTE_KEYS}
    def annotate(identifier, type:, **attributes)
      node = @nodes.dig(identifier, type)
      return nil unless node

      invalidate_derived(structure: false)
      attributes.each do |key, value|
        raise ArgumentError, "Unknown node attribute #{key.inspect}" unless NODE_ATTRIBUTE_KEYS.include?(key)

        if value.nil?
          node.delete(key)
        else
          node[key] = self.class.normalize_node_attribute(key, value)
        end
      end
      node
    end

    # Forward edge records with their attributes, as copies.
    #
    # {#dependencies_of} answers with targets only; the analyzer reports that
    # read `through` and `disable_joins` need the whole record.
    #
    # @param identifier [String]
    # @param type [Symbol, nil] one registered type, or every one when nil
    # @return [Array<Hash>] `{ target:, via:, through?, disable_joins? }`
    def edge_records(identifier, type: nil)
      edges_for(identifier, type).map(&:dup)
    end

    # Identifiers defined by a given file path.
    #
    # A single file can define several units (a `.rake` file with multiple
    # tasks, an i18n YAML file, a lib file holding several classes), so this
    # returns a list rather than a single identifier.
    #
    # @param file_path [String] Absolute file path as registered
    # @return [Array<String>] Identifiers defined by that file (possibly empty)
    def identifiers_for_path(file_path)
      (@file_map[file_path] || []).to_a
    end

    # Every file path currently registered in the graph.
    #
    # @return [Array<String>]
    def registered_paths
      @file_map.keys
    end

    # Find all units affected by changes to given files
    # Uses BFS to find transitive dependents
    #
    # With +structural_vias+ the walk is bounded by edge kind instead of by
    # depth (#946): it follows those edges to any depth, then takes one hop
    # along any other edge from every unit that walk reached, and stops.
    # +max_depth+ is ignored then.
    #
    # @param changed_files [Array<String>] List of changed file paths
    # @param max_depth [Integer] Maximum traversal depth (nil for unlimited)
    # @param structural_vias [Enumerable<String, Symbol>, nil] edge kinds a
    #   change travels without limit
    # @return [Array<String>] List of affected unit identifiers
    def affected_by(changed_files, max_depth: nil, structural_vias: nil)
      directly_changed = changed_files.flat_map { |f| (@file_map[f] || []).to_a }.uniq
      return structural_closure(directly_changed, structural_vias) if structural_vias

      affected = Set.new(directly_changed)
      queue = directly_changed.map { |id| [id, 0] } # [identifier, depth]

      while queue.any?
        current, depth = queue.shift
        next if max_depth && depth >= max_depth

        dependents = @reverse[current] || []

        dependents.each do |dep|
          # A document's content never depends on the code it mentions.
          next if affected.include?(dep) || documentation_only?(dep)

          affected.add(dep)
          queue.push([dep, depth + 1])
        end
      end

      affected.to_a
    end

    # {#affected_by}'s edge-kind walk: the closure over +vias+ from +seeds+,
    # then every dependent of that closure one hop along any other edge.
    #
    # @param seeds [Array<String>] the changed files' own units
    # @param vias [Enumerable<String, Symbol>]
    # @return [Array<String>]
    def structural_closure(seeds, vias)
      structural = vias.to_set(&:to_s)
      reached = Set.new(seeds)
      queue = seeds.dup
      while (current = queue.shift)
        (@reverse[current] || []).each do |dependent|
          next if reached.include?(dependent) || documentation_only?(dependent)
          next unless edge_vias(dependent, current).intersect?(structural)

          reached.add(dependent)
          queue.push(dependent)
        end
      end

      affected = reached.dup
      reached.each do |unit|
        (@reverse[unit] || []).each { |dependent| affected.add(dependent) unless documentation_only?(dependent) }
      end
      affected.to_a
    end

    # Every +via+ on +source+'s edges to +target+, across its typed nodes.
    # An edge loaded from JSON carries its +via+ as a String, a registered one
    # as a Symbol.
    #
    # @return [Set<String>]
    def edge_vias(source, target)
      (@edges[source] || {}).each_value.with_object(Set.new) do |edges, vias|
        edges.each { |edge| vias.add(edge[:via].to_s) if edge[:target] == target }
      end
    end
    private :structural_closure, :edge_vias

    # The graph without {DOCUMENTATION_UNIT_TYPES}: what PageRank and
    # {GraphAnalyzer} measure. A document that mentions thirty units would
    # otherwise raise each one's rank and dependent count, and every document
    # nothing links to would read as dead code.
    #
    # Node and reverse-edge order are preserved, so scores over the view equal
    # scores over a graph the documents were never registered in.
    #
    # The view is kept until the next {#register}, {#unregister} or {#remove}. Writing the
    # graph ranks it and analysing it ranks it again; when each call built
    # its own view, the second ranked and serialized a copy the first had
    # already paid for. {#annotate} changes node attributes, which the view
    # shares, so it drops only the view's serialization. Treat the view as
    # read-only: it is this graph's, not the caller's.
    #
    # @return [DependencyGraph] self when no documentation is registered
    def structural_graph
      return self if DOCUMENTATION_UNIT_TYPES.none? { |type| @type_index[type]&.any? }

      @structural_graph ||= begin
        excluded = @nodes.keys.select { |identifier| documentation_only?(identifier) }.to_set
        self.class.new.tap do |graph|
          graph.adopt_structure(*structural_state(excluded), pagerank: @preserved_structural_pagerank)
        end
      end
    end

    # Ensure every recorded node path and file_map key is absolute under +root+,
    # matching the representation {.from_h} produces on reload from disk.
    # Preserves memoized PageRank scores because path normalization changes no
    # nodes or edges.
    #
    # @param root [String, nil]
    # @return [self]
    def absolutize_paths!(root = self.class.graph_root)
      return self if root.nil?
      return self if @file_map.each_key.all? { |path| path.start_with?(File::SEPARATOR) }

      absolutize_registered_nodes!(root)
      @file_map = self.class.absolutize_file_map(@file_map, root)
      if @structural_graph
        @preserved_structural_pagerank ||= @structural_graph.pagerank_memo
        @structural_graph = nil
      end
      @to_h = nil
      @analysis_snapshot = nil
      self
    end

    def absolutize_registered_nodes!(root)
      @nodes.each_value do |by_type|
        by_type.each_value do |node|
          node[:file_path] = self.class.absolutize(node[:file_path], root) if node[:file_path]
          next unless node[:source_paths]

          node[:source_paths] = node[:source_paths].map { |path| self.class.absolutize(path, root) }
        end
      end
    end
    private :absolutize_registered_nodes!

    # Fetch a node's metadata without materializing the whole graph.
    #
    # {#to_h} is memoized but rebuilds on every register/remove, so reaching
    # for `to_h[:nodes][id]` inside a loop is quadratic. Use this instead.
    #
    # Without `type:` this answers with the **primary** node — the one whose
    # type sorts first. It is deterministic on purpose: picking by
    # registration order would let a full and an incremental extraction of one
    # tree disagree about which of two colliding units is "the" node, and the
    # graph's published artifacts have to be a pure function of its content.
    # A caller that must not guess should use {#nodes_for} or {#node_types}.
    #
    # @param identifier [String] Unit identifier
    # @param type [Symbol, nil] Exact type to look up
    # @return [Hash, nil] `{ type:, file_path:, namespace: }` or nil
    def node(identifier, type: nil)
      nodes = @nodes[identifier]
      return nil unless nodes

      type ? nodes[type] : primary_of(nodes)
    end

    # Every node, in no particular order.
    #
    # @yieldparam identifier [String]
    # @yieldparam node [Hash] the live node; callers must not mutate it
    # @return [void]
    def each_node
      @nodes.each { |identifier, by_type| by_type.each_value { |node| yield identifier, node } }
    end

    # Every node registered under an identifier, sorted by type.
    #
    # One entry for all but the handful of identifiers a codebase reuses
    # across unit types (a Scenic view and a factory both called `reports`).
    #
    # @param identifier [String] Unit identifier
    # @return [Array<Hash>] `{ type:, file_path:, namespace: }` entries
    def nodes_for(identifier)
      sorted_nodes(@nodes[identifier] || {}).map(&:last)
    end

    # Types registered under an identifier, sorted.
    #
    # @param identifier [String] Unit identifier
    # @return [Array<Symbol>]
    def node_types(identifier)
      sorted_nodes(@nodes[identifier] || {}).map(&:first)
    end

    # The (identifier, type) pairs a file defines.
    #
    # {#identifiers_for_path} answers with identifiers alone, which is
    # ambiguous for a colliding identifier — a caller deleting the units of a
    # vanished file needs to know *which* node that path registered, or it
    # deletes the same-named unit of another type too.
    #
    # An identifier whose nodes name no matching `file_path` still yields every
    # one of its types. The file map is the authority on which identifiers a
    # path defines — a persisted graph can carry a file-map key that does not
    # match its node's recorded path, and dropping the identifier there would
    # make this see *less* than {#identifiers_for_path} does.
    #
    # @param file_path [String] Absolute file path as registered
    # @return [Array<Array(String, Symbol)>] `[identifier, type]` pairs
    def units_for_path(file_path)
      (@file_map[file_path] || []).flat_map do |identifier|
        nodes = sorted_nodes(@nodes[identifier] || {})
        at_path = nodes.select { |_, node| node_paths(node).include?(file_path) }
        legacy = at_path.empty? && nodes.none? { |_, node| node.key?(:source_paths) }
        (legacy ? nodes : at_path).map { |type, _| [identifier, type] }
      end
    end

    # @param nodes [Hash{Symbol => Hash}]
    # @return [Array<Array(Symbol, Hash)>] sorted by type name; a nil type
    #   (an edges-only entry restored from a hash with no matching node) sorts
    #   first, since it cannot be compared against a Symbol
    def sorted_nodes(nodes)
      return nodes.to_a if nodes.size <= 1

      nodes.sort_by { |type, _| [type ? 1 : 0, type.to_s] }
    end
    private :sorted_nodes

    # @param nodes [Hash{Symbol => Hash}]
    # @return [Hash, nil]
    def primary_of(nodes)
      return nodes.values.first if nodes.size == 1

      sorted_nodes(nodes).first&.last
    end
    private :primary_of

    # Check if a node exists in the graph by exact identifier.
    #
    # @param identifier [String] Unit identifier to check
    # @return [Boolean] true if the node exists
    def node_exists?(identifier)
      @nodes.key?(identifier)
    end

    # Whether the graph holds no nodes at all — an incremental run's
    # "do I have a baseline?" check ({Woods::Extractor}).
    #
    # @return [Boolean]
    def empty?
      @nodes.empty?
    end

    # Find a node by suffix matching (e.g., "Update" matches "Order::Update").
    #
    # When multiple nodes share the same suffix, the first match wins.
    # Suffix matching requires a "::" separator — bare identifiers (no namespace)
    # are not matched by this method; use {#node_exists?} for exact lookups.
    #
    # @param suffix [String] The suffix to match against
    # @return [String, nil] The first matching identifier, or nil
    # Find a namespaced node by its unqualified short name.
    #
    # Backed by a memoized index rather than a scan. This is called once per
    # operation while assembling an execution flow, so on a host with tens of
    # thousands of nodes a single flow paid a linear pass over all of them for
    # every call target it encountered.
    #
    # The index also makes the answer deterministic where several namespaced
    # identifiers share a short name: the first in sorted order wins, whereas
    # the scan returned whichever was registered first — so the same flow could
    # resolve differently after an incremental run than after a full one.
    #
    # @param suffix [String] unqualified name, e.g. "Payment"
    # @return [String, nil] the full identifier, e.g. "Billing::Payment"
    def find_node_by_suffix(suffix)
      suffix_groups[suffix]&.first
    end

    # Every namespaced identifier sharing +suffix+ as its unqualified short
    # name — the full multiplicity {#find_node_by_suffix} collapses to its
    # first (sorted) match.
    #
    # {#find_node_by_suffix}'s single-result contract stays exactly as it
    # was for existing callers; this is additive, for a caller (the flow
    # assembler) that needs to know whether a suffix resolution was
    # ambiguous — several namespaces sharing one short name — instead of
    # trusting whichever candidate the single-result method happened to
    # pick.
    #
    # @param suffix [String] unqualified name, e.g. "Update"
    # @return [Array<String>] every matching full identifier, sorted; empty
    #   when nothing matches
    def find_all_by_suffix(suffix)
      suffix_groups.fetch(suffix, []).dup
    end

    # Every unqualified short name some namespaced identifier ends in: the
    # keys {#find_all_by_suffix} answers for.
    #
    # @return [Array<String>] sorted
    def suffix_names
      suffix_groups.keys.sort
    end

    # Get direct dependencies of a unit
    #
    # Without `type:` this is the **union** across every type registered under
    # the identifier. The caller is blast-radius computation, where a superset
    # is safe and a subset silently under-extracts; for the identifiers that
    # are not shared across types — all but a handful in any real index — the
    # union is the same single list it always was.
    #
    # @param identifier [String] Unit identifier
    # @param via [Symbol, Array<Symbol>, nil] Filter by relationship type(s)
    # @param type [Symbol, nil] Restrict to one registered unit type
    # @return [Array<String>] List of dependency identifiers
    def dependencies_of(identifier, via: nil, type: nil)
      edges = edges_for(identifier, type)
      if via
        via_set = Array(via)
        edges = edges.select { |e| via_set.include?(e[:via]) }
      end
      edges.map { |e| e[:target] }
    end

    # Fast zero-allocation check for whether +identifier+ has any outgoing edge.
    #
    # @param identifier [String]
    # @return [Boolean]
    def dependencies?(identifier)
      by_type = @edges[identifier]
      return false unless by_type

      by_type.each_value.any? { |edges| !edges.empty? }
    end

    # @param identifier [String]
    # @param type [Symbol, nil] one registered type, or every one when nil
    # @return [Array<Hash>] `{ target:, via: }` edges, in type-sorted order
    def edges_for(identifier, type = nil)
      by_type = @edges[identifier]
      return [] unless by_type
      return Array(by_type[type]) if type
      return Array(by_type.values.first) if by_type.size == 1

      by_type.sort_by { |t, _| [t ? 1 : 0, t.to_s] }.flat_map { |_, edges| edges }
    end
    private :edges_for

    # Get direct dependents of a unit (what depends on it)
    #
    # @param identifier [String] Unit identifier
    # @param via [Symbol, Array<Symbol>, nil] Filter by relationship type(s)
    # @return [Array<String>] List of dependent identifiers
    def dependents_of(identifier, via: nil)
      return @reverse.fetch(identifier, Set.new).to_a unless via

      Array(via).each_with_object(Set.new) do |v, result|
        @reverse_via.fetch([identifier, v], Set.new).each { |dep| result.add(dep) }
      end.to_a
    end

    # Dependents of a unit in the shape {Extractor#resolve_dependents} writes
    # into unit JSON: `{ type:, identifier:, via: }` per *edge*, not per source.
    #
    # Multiplicity is preserved deliberately — a source that references the
    # same target twice (say once as `:belongs_to` and once as
    # `:code_reference`) contributes two entries in a full extraction, so
    # reconstructing this list incrementally has to do the same or the two
    # paths produce different unit JSON. Entries are sorted by identifier,
    # then type, then via, the order {ExtractedUnit#to_h} serializes a full
    # extraction's dependents in, so neither depends on registration order.
    #
    # @param identifier [String] Unit identifier
    # @return [Array<Hash>] `{ type: Symbol, identifier: String, via: Symbol, nil }` entries
    def dependents_detail(identifier)
      entries = (@reverse[identifier] || []).flat_map do |source|
        sorted_nodes(@nodes[source] || {}).flat_map do |type, node|
          Array(@edges[source]&.[](type)).filter_map do |edge|
            { type: node[:type], identifier: source, via: edge[:via] } if edge[:target] == identifier
          end
        end
      end
      entries.sort_by { |entry| [entry[:identifier], entry[:type].to_s, entry[:via].to_s] }
    end

    # A shortest chain of forward edges from one unit to another: how +from+
    # reaches +to+. See {ShortestPath} for the search, its ordering and its
    # bounds. Nothing is precomputed; the walk reads the graph as it stands.
    #
    # An identifier registered under several types resolves to its primary
    # node, as {#node} does, unless the type is named.
    #
    # @param from [String] identifier of the unit the path starts at
    # @param to [String] identifier of the unit the path ends at
    # @param from_type [Symbol, String, nil] the start's unit type
    # @param to_type [Symbol, String, nil] the target's unit type
    # @param max_depth [Integer] most hops a path may have
    # @param max_nodes [Integer] most units one search may reach
    # @param direction [String] `forward`, or `either` to also try +to+ reaching +from+
    # @return [Hash] see {ShortestPath#call}
    # @raise [ArgumentError] when an endpoint is not registered, or not under the type named
    def shortest_path(from, to, from_type: nil, to_type: nil, max_depth: ShortestPath::DEFAULT_MAX_DEPTH,
                      max_nodes: ShortestPath::DEFAULT_MAX_NODES, direction: 'forward')
      ShortestPath.new(self, max_depth: max_depth, max_nodes: max_nodes)
                  .call(typed_node(from, from_type), typed_node(to, to_type), direction: direction)
    end

    # @param identifier [String]
    # @param type [Symbol, String, nil] nil for the primary node
    # @return [Array(String, Symbol)] `[identifier, type]` of a registered node
    # @raise [ArgumentError] when there is none
    def typed_node(identifier, type)
      types = node_types(identifier)
      found = type ? types.find { |candidate| candidate.to_s == type.to_s } : types.first
      return [identifier, found] if type ? found : types.any?

      raise ArgumentError, "No unit registered as #{identifier}#{" (type #{type})" if type}"
    end
    private :typed_node

    # Get all units of a specific type
    #
    # @param type [Symbol] Unit type (:model, :controller, etc.)
    # @return [Array<String>] List of unit identifiers
    def units_of_type(type)
      @type_index.fetch(type, Set.new).to_a
    end

    # Every registered unit as a type and identifier, in the order {#to_h}'s
    # `type_index` lists them (types, then identifiers, sorted), without
    # serializing and copying the whole graph to read it.
    #
    # @return [Array<Array(Symbol, String)>]
    def typed_identifiers
      @type_index.sort_by { |type, _| type.to_s }.flat_map do |type, identifiers|
        identifiers.sort.map { |identifier| [type, identifier] }
      end
    end

    # Compute PageRank scores for all nodes
    #
    # Uses the reverse edges (dependents) as the link structure: a node
    # with many dependents gets a higher score. This matches Aider's insight
    # that structural importance correlates with retrieval relevance.
    #
    # Mass is conserved (#205): a source's out-degree counts only edges whose
    # target is a registered node, **with multiplicity**. Two edges to one
    # target (`:belongs_to` + `:code_reference` is documented normal — see
    # {#dependents_detail}) deliver twice the share, and edges to unregistered
    # targets (gem or framework constants) neither dilute the distribution nor
    # swallow the source's mass. A node whose every edge is unresolvable is
    # dangling, exactly like a node with no edges at all — its rank
    # redistributes uniformly instead of vanishing.
    #
    # Memoized per damping and iteration count until the next {#register},
    # {#unregister} or {#remove}: writing the graph and analysing it both rank it, and on a
    # large index each ranking costs a fraction of a second. Node attributes
    # ({#annotate}) take no part in it. Each call returns its own copy.
    #
    # @param damping [Float] Damping factor (default: 0.85)
    # @param iterations [Integer] Number of iterations (default: 20)
    # @return [Hash<String, Float>] Identifier => PageRank score
    def pagerank(damping: 0.85, iterations: 20)
      memo = (@pagerank ||= {})
      key = [damping, iterations]
      memo[key] ||= compute_pagerank(damping, iterations).freeze
      memo[key].dup
    end

    # @see #pagerank
    def compute_pagerank(damping, iterations)
      structural = structural_graph
      unless structural.equal?(self)
        documentation = @nodes.keys.reject { |identifier| structural.node_exists?(identifier) }
        return structural.pagerank(damping: damping, iterations: iterations)
                         .merge(documentation.to_h { |identifier| [identifier, 0.0] })
      end

      return {} if @nodes.empty?

      node_ids, unranked = @nodes.keys.partition { |id| ranked?(id) }
      incoming, dangling = pagerank_links(node_ids)
      ranks = Array.new(node_ids.size, node_ids.empty? ? 0.0 : 1.0 / node_ids.size)
      iterations.times { ranks = pagerank_step(ranks, incoming, dangling, damping) }
      scores = node_ids.zip(ranks).to_h

      unranked.each { |id| scores[id] = 0.0 }
      scores
    end
    private :compute_pagerank

    # How many identifiers PageRank ranks: every one except documentation.
    #
    # @return [Integer]
    def structural_node_count
      @nodes.count { |identifier, _| !documentation_only?(identifier) }
    end

    # Whether an identifier is a schema unit under every type it is
    # registered as. See {SCHEMA_UNIT_TYPES}.
    #
    # @param identifier [String]
    # @return [Boolean]
    def schema_unit?(identifier)
      types = @nodes[identifier]
      !types.nil? && types.each_key.all? { |type| SCHEMA_UNIT_TYPES.include?(type) }
    end

    protected

    # Drop the memoized {#to_h} of a view whose node attributes changed
    # through the graph it was taken from. See {#structural_graph}.
    def forget_serialization
      @to_h = nil
      @analysis_snapshot = nil
    end

    # @return [Hash, nil] memoized PageRank map, for preserving across edge-unchanged re-registrations
    def pagerank_memo
      @pagerank
    end

    # @see #structural_graph
    def adopt_structure(nodes, edges, reverse, reverse_via, file_map, type_index, pagerank: nil)
      @nodes = nodes
      @edges = edges
      @reverse = reverse
      @reverse_via = reverse_via
      @file_map = file_map
      @type_index = type_index
      @pagerank = pagerank
    end

    private

    # @param identifier [String]
    # @return [Boolean] whether every type registered under it is documentation
    def documentation_only?(identifier)
      types = @nodes[identifier]
      !types.nil? && !types.empty? && types.each_key.all? { |type| DOCUMENTATION_UNIT_TYPES.include?(type) }
    end

    # @param excluded [Set<String>] documentation-only identifiers
    # @return [Array<Hash>] the six indexes without them, in {#adopt_structure} order
    def structural_state(excluded)
      typed = ->(by_type) { by_type.except(*DOCUMENTATION_UNIT_TYPES) }
      sources = lambda do |index|
        index.each_with_object({}) do |(key, identifiers), kept|
          remaining = identifiers - excluded
          kept[key] = remaining unless remaining.empty?
        end
      end
      [@nodes.except(*excluded).transform_values(&typed),
       @edges.except(*excluded).transform_values(&typed),
       sources.call(@reverse.except(*excluded)),
       sources.call(@reverse_via.reject { |(target, _via), _| excluded.include?(target) }),
       sources.call(@file_map),
       @type_index.except(*DOCUMENTATION_UNIT_TYPES)]
    end

    # short name => every full identifier sharing it, for
    # {#find_node_by_suffix} and {#find_all_by_suffix}.
    #
    # Only namespaced identifiers contribute — an unnamespaced `User` is found
    # by {#node_exists?} before the suffix tier is reached. Each bucket is
    # sorted so a short name claimed by several namespaces resolves to the
    # same first candidate every time. Invalidated wherever `@to_h` is, since
    # both derive from `@nodes`.
    #
    # @return [Hash{String => Array<String>}]
    def suffix_groups
      return @suffix_groups if @suffix_groups

      groups = @nodes.keys.each_with_object({}) do |identifier, index|
        short = identifier.split('::').last
        next if short == identifier

        (index[short] ||= []) << identifier
      end
      groups.each_value(&:sort!)
      @suffix_groups = groups
    end

    # @param node [Hash] one typed graph node
    # @return [Array<String>] every registered physical source
    def node_paths(node)
      node[:source_paths] || Array(node[:file_path])
    end
    private :node_paths

    # Node attributes a unit's metadata supplies at registration time.
    #
    # `table` is taken only from model units and `enforce_dependencies` only
    # from package units, so an unrelated extractor that happens to use one
    # of those metadata keys cannot leak into the graph.
    #
    # @param unit [ExtractedUnit]
    # @return [Hash{Symbol => Object}] normalized, nil-free
    def node_attributes_from(unit)
      metadata = unit.respond_to?(:metadata) && unit.metadata.is_a?(Hash) ? unit.metadata : {}
      attrs = self.class.file_profile_attributes(unit.type)
      attrs[:database] = metadata[:database] unless metadata[:database].nil?
      attrs[:table] = metadata[:table_name] if unit.type == :model && !metadata[:table_name].nil?
      tables = Array(metadata[:foreign_keys]).filter_map { |fk| fk[:to_table] || fk['to_table'] if fk.is_a?(Hash) }
      attrs[:foreign_key_tables] = tables if tables.any?
      source_paths = source_paths_of(unit, metadata)
      attrs[:source_paths] = source_paths if source_paths
      attrs[:package] = metadata[:package] unless metadata[:package].nil?
      container = metadata[:container]
      attrs[:container] = container[:kind] if container.is_a?(Hash) && !container[:kind].nil?
      attrs.merge!(source_size_attributes(metadata[:source_size] || metadata['source_size']))
      attrs[:actions] = metadata[:actions] if unit.type == :controller && metadata[:actions].is_a?(Array)
      gem_actions = metadata[:inherited_gem_actions]
      if unit.type == :controller && gem_actions.is_a?(Hash) && gem_actions.any?
        attrs[:inherited_gem_actions] = gem_actions.keys
      end
      attrs[:action_missing] = true if unit.type == :controller && metadata[:action_missing] == true
      attrs[:route_action] = metadata[:action] if unit.type == :route && metadata[:controller] && metadata[:action]
      if unit.type == :package && !metadata[:enforce_dependencies].nil?
        attrs[:enforce_dependencies] = metadata[:enforce_dependencies]
      end
      attrs.merge!(render_and_fact_attributes(metadata))
      git = metadata[:git]
      if git.is_a?(Hash)
        attrs[:commit_count] = git[:commit_count] unless git[:commit_count].nil?
        attrs[:change_frequency] = git[:change_frequency] unless git[:change_frequency].nil?
      end
      attrs.to_h { |key, value| [key, self.class.normalize_node_attribute(key, value)] }
    end

    # @param metadata [Hash] the unit's metadata
    # @return [Hash] `unresolved_render_count` when renders went unresolved,
    #   `fact_actions` when the unit publishes action facts (#837)
    def render_and_fact_attributes(metadata)
      attrs = {}
      renders = metadata[:unresolved_renders] || metadata['unresolved_renders']
      attrs[:unresolved_render_count] = renders.size if renders.is_a?(Array) && renders.any?
      facts = metadata[:action_facts] || metadata['action_facts']
      attrs[:fact_actions] = facts.keys if facts.is_a?(Hash)
      attrs
    end

    # @param size [Hash, nil] {SourceSize}'s `{ lines:, loc: }`, symbol or string keys
    # @return [Hash{Symbol => Integer}] `lines` and `loc`, or empty
    def source_size_attributes(size)
      return {} unless size.is_a?(Hash)

      %i[lines loc].each_with_object({}) do |key, attrs|
        value = size.key?(key) ? size[key] : size[key.to_s]
        attrs[key] = value if value.is_a?(Integer)
      end
    end

    # Every physical source of a unit assembled from several files: a library
    # unit's contributors, each file that defines or enhances a rake task, or a
    # view component and its sidecar template. A rake task and a component name
    # their extra files in metadata and carry no byte ranges: the template text
    # is not part of the published component source, so a contributor record,
    # which must hash-match published bytes, cannot describe it.
    #
    # @param unit [ExtractedUnit]
    # @param metadata [Hash]
    # @return [Array<String>, nil] absolute paths, or nil for a unit with one source
    def source_paths_of(unit, metadata)
      paths = if SourceContributors.multiple?(unit)
                SourceContributors.paths(unit)
              elsif unit.type == :rake_task
                [unit.file_path, *metadata[:defined_in], *metadata[:enhanced_in]].compact
              elsif unit.type == :view_component
                [unit.file_path, metadata[:sidecar_template]].compact
              elsif unit.type == :doc
                document_paths(unit, metadata)
              else
                []
              end
      paths = paths.map { |path| self.class.absolutize(path, self.class.graph_root) }.uniq
      paths if paths.size > 1
    end
    private :source_paths_of

    # A document and the root-relative paths that alias it through a symlink,
    # anchored where the document's own path is.
    #
    # @return [Array<String>]
    def document_paths(unit, metadata)
      aliases = Array(metadata[:aliases] || metadata['aliases'])
      base = unit.file_path.to_s.delete_suffix(unit.identifier.to_s)
      [unit.file_path, *aliases.map { |path| "#{base}#{path}" }].compact
    end
    private :document_paths

    # A registered node that takes part in PageRank: anything but a schema unit.
    def ranked?(identifier)
      @nodes.key?(identifier) && !schema_unit?(identifier)
    end

    # One PageRank power iteration over precomputed resolvable-edge weights.
    #
    # Iteration order (node insertion order, reverse-Set insertion order) is
    # the same stable order the pre-#205 implementation used, so two runs
    # over the same graph produce identical floats.
    #
    # @param ranks [Array<Float>] ranks from the previous iteration, by node position
    # @param incoming [Array<Array>] per node, its rank-carrying links; see {#pagerank_links}
    # @param dangling [Array<Integer>] positions of the dangling nodes
    # @param damping [Float] Damping factor
    # @return [Array<Float>] Next iteration's ranks
    def pagerank_step(ranks, incoming, dangling, damping)
      n = ranks.size
      # Rank held by dangling nodes (no *resolvable* outgoing edge) is redistributed.
      # `sum` with no initial value: Ruby compensates a float sum only when
      # it starts from an Integer, and the published scores depend on it.
      dangling_share = dangling.sum { |index| ranks[index] } / n.to_f
      base = (1.0 - damping) / n

      incoming.map do |links|
        rank_sum = links.sum { |source, multiplicity, out_degree| ranks[source] * multiplicity / out_degree }
        base + (damping * (rank_sum + dangling_share))
      end
    end

    # The link structure {#pagerank_step} iterates over, by node position
    # rather than by identifier. Twenty iterations over a large graph spent
    # most of their time hashing identifier strings; positions are resolved
    # once here.
    #
    # A link is kept in the order {@reverse} holds its source, and only when
    # it carries rank: the source is ranked and has a resolvable edge to the
    # node. {.from_h} accepts (and {#registered_types} relies on) edges for an
    # identifier with no node; such a source holds no rank to give (EXTB-10).
    #
    # @param node_ids [Array<String>] the ranked identifiers
    # @return [Array(Array<Array<Array(Integer, Integer, Integer)>>, Array<Integer>)]
    #   per node, `[source position, edge multiplicity, source out-degree]`
    #   links; and the positions of the dangling nodes
    def pagerank_links(node_ids)
      weights = resolvable_edge_weights
      position = {}
      node_ids.each_with_index { |id, index| position[id] = index }
      incoming = node_ids.map do |id|
        (@reverse[id] || []).filter_map do |source|
          counts, out_degree = weights[source]
          multiplicity = counts ? counts[id] : 0
          [position.fetch(source), multiplicity, out_degree] if multiplicity.positive?
        end
      end
      [incoming, node_ids.each_index.reject { |index| weights.key?(node_ids[index]) }]
    end

    # Per-source PageRank link weights over **resolvable** edges only — edges
    # whose target is a registered node. Built once per {#pagerank} run in
    # O(edges), so the per-iteration loops stay O(nodes + reverse edges).
    #
    # Each entry is `[target => multiplicity, resolvable out-degree]`; the
    # out-degree is the multiplicity sum, so a duplicated edge weighs double
    # rather than leaking. Sources with zero resolvable edges are absent,
    # which is what marks them dangling in {#pagerank_step}.
    #
    # @return [Hash{String => Array(Hash{String => Integer}, Integer)}]
    def resolvable_edge_weights
      @edges.each_with_object({}) do |(src, by_type), weights|
        next unless ranked?(src)

        counts = nil
        by_type.each_value do |edges|
          edges.each do |edge|
            next unless ranked?(edge[:target])

            (counts ||= Hash.new(0))[edge[:target]] += 1
          end
        end

        weights[src] = [counts, counts.each_value.sum] if counts
      end
    end

    public

    # Serialize graph for persistence. Memoized until the next mutation.
    # Returns a dup so callers can't pollute the cached hash.
    #
    # ## Wire format and the `variants` key (#225)
    #
    # `nodes` and `edges` stay keyed on the bare identifier, holding the
    # **primary** node — the type that sorts first. Identifiers registered
    # under more than one type put their remaining nodes in `variants`, a flat
    # array that is **omitted entirely when empty**. A
    # `dependency_graph.json` written before this change loads through
    # {.from_h} unmodified: it simply carries no `variants`.
    #
    # `reverse`, `file_map` and `type_index` need no new shape. They are
    # already identifier-valued sets, so a Scenic view `reports` and a factory
    # `reports` each contribute to their own type bucket and their own path.
    # The additive `reverse_via` index preserves typed source identities and
    # complete relationship records without changing the legacy `reverse` map.
    #
    # @return [Hash] Complete graph data
    # @param detached [Boolean] true returns a deep copy the caller may
    #   change in place (the public contract, see {#detached_snapshot});
    #   false returns the memoized serialization itself, shared with this
    #   graph and with every other such caller. Only a caller that reads it
    #   and never writes into it may pass false: the serialization of a large
    #   application is copied in full otherwise, and a run serializes the
    #   graph several times (the published file, the analysis, the summary).
    # Lightweight summary counts without constructing the full serialized graph.
    #
    # @return [Hash] `{ node_count:, edge_count:, types: }`
    def stats
      return @to_h[:stats] if @to_h

      {
        node_count: @nodes.each_value.sum(&:size),
        edge_count: @edges.each_value.sum { |by_type| by_type.each_value.sum(&:size) },
        types: key_sorted(@type_index.transform_values(&:size))
      }
    end

    # Nodes and variants projection for {GraphAnalyzer}, avoiding the cost of
    # building `edges`, `reverse`, `reverse_via`, `file_map`, and `type_index`.
    #
    # @return [Hash] `{ nodes:, variants: }`
    def analysis_snapshot
      return @to_h if @to_h

      @analysis_snapshot ||= begin
        root = self.class.graph_root
        variants = self.class.relativize_variants(variant_records, root)
        base = { nodes: key_sorted(self.class.relativize_nodes(primary_nodes, root)) }
        variants.empty? ? base : base.merge(variants: variants)
      end
    end

    def to_h(detached: true)
      root = self.class.graph_root
      @to_h ||= begin
        snapshot = @analysis_snapshot
        nodes = snapshot ? snapshot[:nodes] : key_sorted(self.class.relativize_nodes(primary_nodes, root))
        variants = if snapshot
                     snapshot[:variants] || []
                   else
                     self.class.relativize_variants(variant_records, root)
                   end
        base = {
          nodes: nodes,
          edges: key_sorted(primary_edges),
          reverse: key_sorted(@reverse.transform_values { |ids| ids.to_a.sort }),
          reverse_via: published_reverse_via,
          node_facts: NODE_FACTS,
          file_map: key_sorted(self.class.relativize_file_map(@file_map, root)),
          type_index: key_sorted(@type_index.transform_values { |ids| ids.to_a.sort }),
          stats: {
            node_count: @nodes.each_value.sum(&:size),
            edge_count: @edges.each_value.sum { |by_type| by_type.each_value.sum(&:size) },
            types: key_sorted(@type_index.transform_values(&:size))
          }
        }
        variants.empty? ? base : base.merge(variants: variants)
      end
      detached ? detached_snapshot(@to_h) : @to_h
    end

    # A hash rebuilt in key order, so serialization is a function of the
    # graph's content and not of the order its units happened to register.
    #
    # @param hash [Hash] keyed by identifier, path, or unit type
    # @return [Hash] the same pairs, key-sorted
    def key_sorted(hash)
      hash.sort_by { |key, _| key.to_s }.to_h
    end
    private :key_sorted

    # Reverse buckets are derived from every typed forward registration, rather
    # than the bare-name in-memory filter index, which cannot preserve variants
    # or distinguish association attributes. Legacy nil relationships stay nil.
    SIMPLE_REVERSE_RECORD_KEYS = %i[source source_type type via].freeze
    # Bytes >= '#' (35) up to '~' (126), excluding '\\' (92): strictly greater
    # than '"' (34) and never JSON-escaped, so tuple order is provably identical
    # to JSON.generate byte order.
    SIMPLE_JSON_TOKEN = /\A[#-\[\]-~]+\z/
    private_constant :SIMPLE_REVERSE_RECORD_KEYS, :SIMPLE_JSON_TOKEN

    def published_reverse_via
      buckets = {}
      @edges.each do |source, by_type|
        by_type.each do |type, edges|
          edges.each do |edge|
            record = { source: source, source_type: type }
            edge.each { |k, v| record[k] = v unless k == :target }
            (buckets[edge[:target]] ||= []) << record
          end
        end
      end
      buckets.each_value do |records|
        next unless records.size > 1

        if fast_sortable_reverse_bucket?(records)
          records.sort_by! { |r| [r[:source], r[:source_type].to_s, r[:type].to_s, r[:via].to_s] }
        else
          records.sort_by! { |record| JSON.generate(record) }
        end
      end
      key_sorted(buckets)
    end
    private :published_reverse_via

    def fast_sortable_reverse_bucket?(records)
      records.all? do |r|
        r.size == 4 && r.keys == SIMPLE_REVERSE_RECORD_KEYS &&
          SIMPLE_JSON_TOKEN.match?(r[:source].to_s) &&
          SIMPLE_JSON_TOKEN.match?(r[:source_type].to_s) &&
          SIMPLE_JSON_TOKEN.match?(r[:type].to_s) &&
          SIMPLE_JSON_TOKEN.match?(r[:via].to_s)
      end
    end
    private :fast_sortable_reverse_bucket?

    # A copy that is the caller's alone: every container and every unfrozen
    # string in it is duplicated, so neither the live graph nor the memo can
    # be reached through a snapshot.
    #
    # `dup` copies only the top level, so `to_h[:edges][id]` used to be the
    # very Array `@edges` holds: appending to it polluted the live graph and
    # the memo, both silently (EXTB-11). Duplicating the edge hashes was not
    # enough either: their `:target`/`:through` strings were still the live
    # graph's, and nodes, reverse, file_map, type_index and stats were the
    # memo's own containers, so `to_h[:edges]['Post'][0][:target] << '_x'`
    # rewrote what {#dependencies_of} answered and every later `to_h` (F12).
    # Every string is copied, frozen or not: a returned string is the
    # caller's to change in place, which the reverse-record pin relies on.
    #
    # @param memo [Object] the memoized serialization, or a part of it
    # @return [Object]
    def detached_snapshot(memo)
      case memo
      when Hash then memo.transform_values { |value| detached_snapshot(value) }
      when Array then memo.map { |value| detached_snapshot(value) }
      when String then memo.dup
      else memo
      end
    end
    private :detached_snapshot

    # @return [Hash{String => Hash}] identifier => primary node
    def primary_nodes
      # Late enrichment and JSON loading can insert optional fields in a
      # different order. Canonicalize like variant_records so a graph's JSON
      # fingerprint is stable across full and incremental publication.
      @nodes.transform_values do |nodes|
        primary_of(nodes).slice(:type, :file_path, :namespace, *NODE_ATTRIBUTE_KEYS)
      end
    end
    private :primary_nodes

    # Edge arrays are copied element-wise: {#to_h}'s `dup` is shallow, so
    # handing back the live Arrays let a caller append straight into `@edges`
    # and change what {#dependencies_of} answers (EXTB-11).
    #
    # @return [Hash{String => Array<Hash>}] identifier => primary node's edges
    def primary_edges
      @edges.each_with_object({}) do |(identifier, by_type), edges|
        primary_type = primary_type_for(identifier, by_type)
        edges[identifier] = by_type.fetch(primary_type, []).map(&:dup)
      end
    end
    private :primary_edges

    # Every non-primary node, flattened for serialization. Each record carries
    # its own edges, so a variant round-trips whole.
    #
    # @return [Array<Hash>] sorted by identifier then type, so two extractions
    #   of one tree serialize identically
    def variant_records
      records = @nodes.flat_map do |identifier, nodes|
        sorted_nodes(nodes).drop(1).map do |type, node|
          {
            identifier: identifier,
            type: type,
            file_path: node[:file_path],
            namespace: node[:namespace]
          }.merge(node.slice(*NODE_ATTRIBUTE_KEYS)).merge(
            # Copied like {#primary_edges} — see EXTB-11.
            edges: (@edges[identifier]&.[](type) || []).map(&:dup)
          )
        end
      end
      records.sort_by { |record| [record[:identifier], record[:type].to_s] }
    end
    private :variant_records

    # The type whose node is primary for an identifier. Falls back to the
    # edges' own first type when there is no node — {.from_h} accepts a hash
    # carrying edges for an identifier it has no node for.
    #
    # @param identifier [String]
    # @param by_type [Hash{Symbol => Array<Hash>}] that identifier's edges
    # @return [Symbol, nil]
    def primary_type_for(identifier, by_type)
      nodes = @nodes[identifier]
      return sorted_nodes(nodes).first&.first if nodes&.any?

      by_type.keys.first
    end
    private :primary_type_for

    # ── Path portability (#166) ────────────────────────────────────────────
    #
    # The graph holds **absolute** paths in memory, because every consumer of
    # them resolves against the filesystem in the extracting process:
    # `re_extract_unit` and `incremental_git_data` both gate on `File.exist?`,
    # and `affected_by` / `identifiers_for_path` are handed absolute paths by
    # `ChangeSet`. Persisting them absolute made the artifact non-portable —
    # extraction in a container writes `/app/...` while a host reading the
    # volume mount sees `/Users/.../woods/...`, so a host-run `woods:incremental`
    # computed an empty blast radius and silently re-extracted nothing.
    #
    # So paths are relativized on the way out and absolutized on the way back.
    # Nothing on the read side is affected: no MCP tool, exporter or formatter
    # reads a graph node's `file_path` — they all read the per-unit JSON, which
    # has always been relative.
    #
    # Absolutizing is idempotent for a path that is already absolute, which is
    # what lets a graph persisted before this load without a re-index — the same
    # approach {normalize_edges} and {normalize_file_map} take for their own
    # legacy formats.

    # @return [String, nil] the extraction root, or nil outside a Rails process
    #   (a host-side reader), in which case paths pass through untouched
    def self.graph_root
      return nil unless defined?(Rails) && Rails.respond_to?(:root) && Rails.root

      Rails.root.to_s
    end

    # @return [String, nil] path relative to root, or unchanged when it is nil,
    #   root is unknown, or it lives outside the tree (a gem path)
    def self.relativize(path, root)
      return path if path.nil? || root.nil?

      prefix = root.end_with?(File::SEPARATOR) ? root : "#{root}#{File::SEPARATOR}"
      path.start_with?(prefix) ? path.delete_prefix(prefix) : path
    end

    # @return [String, nil] absolute path, or unchanged when it is nil, root is
    #   unknown, or it is already absolute (a pre-#166 graph, or a gem path)
    def self.absolutize(path, root)
      return path if path.nil? || root.nil?
      return path if path.start_with?(File::SEPARATOR)

      File.join(root, path)
    end

    def self.relocate_node_paths(node, &block)
      result = node.dup
      result[:file_path] = yield(node[:file_path]) if node[:file_path]
      result[:source_paths] = node[:source_paths].map(&block) if node[:source_paths]
      result
    end

    def self.relativize_nodes(nodes, root)
      return nodes if root.nil?

      nodes.transform_values do |node|
        relocate_node_paths(node) { |path| relativize(path, root) }
      end
    end

    def self.absolutize_nodes(nodes, root)
      return nodes if root.nil?

      nodes.transform_values do |node|
        relocate_node_paths(node) { |path| absolutize(path, root) }
      end
    end

    # Variant records carry a `file_path` like any other node, so they move
    # with the same rules — relative on the way out, absolute on the way back.
    def self.relativize_variants(variants, root)
      return variants if root.nil?

      variants.map do |record|
        relocate_node_paths(record) { |path| relativize(path, root) }
      end
    end

    # Serialization form: **sorted arrays**, matching what `to_h` has always
    # emitted, minus the insertion order.
    def self.relativize_file_map(file_map, root)
      relocate_file_map(file_map) { |path| relativize(path, root) }
        .transform_values { |ids| ids.to_a.sort }
    end

    # In-memory form: **Sets**, which is the `@file_map` contract every path
    # lookup depends on. Returning arrays here would break `#unregister`, which
    # calls `Set#delete` on the value.
    def self.absolutize_file_map(file_map, root)
      relocate_file_map(file_map) { |path| absolutize(path, root) }
    end

    # Rekey a file map, merging rather than overwriting: two keys can collapse
    # onto one after transformation — a path inside the root and its
    # already-relative twin from a pre-#166 graph — and the identifiers of both
    # belong to the survivor. Values come back as Sets; callers that need the
    # serialized shape convert.
    def self.relocate_file_map(file_map)
      file_map.each_with_object({}) do |(path, ids), moved|
        key = yield(path)
        (moved[key] ||= Set.new).merge(ids.is_a?(Set) ? ids : Array(ids))
      end
    end

    # Canonical value for a node attribute, applied on registration, on
    # {#annotate}, and on load, so both extraction paths and a JSON round
    # trip agree.
    #
    # @param key [Symbol] one of {NODE_ATTRIBUTE_KEYS}
    # @param value [Object]
    # @return [Object]
    def self.normalize_node_attribute(key, value)
      case key
      when :source_paths, :foreign_key_tables, :actions, :inherited_gem_actions, :fact_actions
        Array(value).map(&:to_s).uniq.sort
      when :commit_count, :lines, :loc, :unresolved_render_count, :git_sources then value.to_i
      when :enforce_dependencies then [true, false].include?(value) ? value : value.to_s
      when :action_missing then value == true
      else value.to_s
      end
    end

    # Node attributes present in a persisted node hash (string or symbol keys).
    #
    # @param node [Hash]
    # @return [Hash{Symbol => Object}]
    def self.persisted_node_attributes(node)
      attributes = NODE_ATTRIBUTE_KEYS.each_with_object({}) do |key, attrs|
        value = node.key?(key) ? node[key] : node[key.to_s]
        attrs[key] = normalize_node_attribute(key, value) unless value.nil?
      end
      attributes.merge(file_profile_attributes(node[:type] || node['type']))
    end

    # Backfill the additive marker when an older graph is republished, so
    # unchanged nodes in an incremental run agree with a fresh full graph.
    def self.file_profile_attributes(type)
      FILE_PROFILE_TYPES.include?(type&.to_sym) ? { kind: 'file_profile' } : {}
    end

    # Edge attributes present in a dependency or persisted edge hash.
    #
    # Driven off {EDGE_ATTRIBUTE_KEYS} so a new edge attribute needs adding to
    # only that list, not a second hand-written branch here.
    #
    # @param dep [Hash] string or symbol keys
    # @return [Hash{Symbol => Object}] empty when the edge carries none
    def self.edge_attributes(dep)
      EDGE_ATTRIBUTE_KEYS.each_with_object({}) do |key, attrs|
        value = dep.key?(key) ? dep[key] : dep[key.to_s]
        next if value.nil?

        if key == :disable_joins
          attrs[key] = true if value == true
        else
          attrs[key] = value.to_s unless value.to_s.empty?
        end
      end
    end

    # Load graph from persisted data
    #
    # After JSON round-trip all keys become strings. This method normalizes
    # them back to the expected types: node values use symbol keys (:type,
    # :file_path, :namespace), and type_index uses symbol keys for types.
    #
    # The root is resolved ambiently rather than accepted as a keyword. Adding a
    # `root:` kwarg here silently breaks every caller that passes a bare hash
    # literal — `from_h('nodes' => ..., 'file_map' => ...)` binds as *keywords*
    # once the method accepts any, so `data` arrives empty and the call raises
    # ArgumentError. The specs in this file call it exactly that way.
    #
    # @param data [Hash] Previously serialized graph data
    # @return [DependencyGraph] Restored graph
    def self.from_h(data)
      graph = new

      root = graph_root

      raw_nodes = data[:nodes] || data['nodes'] || {}
      raw_edges = data[:edges] || data['edges'] || {}
      refuse_nested_shape!(raw_nodes, raw_edges)
      flat_nodes = absolutize_nodes(raw_nodes.transform_values { |v| symbolize_node(v) }, root)
      nodes = flat_nodes.transform_values { |node| { node[:type] => node } }

      edges = raw_edges.each_with_object({}) do |(identifier, list), by_identifier|
        # A hash carrying edges for an identifier it has no node for keys them
        # under nil — the same type `symbolize_node` would have produced.
        type = nodes[identifier]&.keys&.first
        by_identifier[identifier] = { type => normalize_edges(list) }
      end

      merge_variants(data[:variants] || data['variants'], nodes, edges, root)

      graph.instance_variable_set(:@nodes, nodes)
      graph.instance_variable_set(:@edges, edges)

      raw_reverse = data[:reverse] || data['reverse'] || {}
      reverse = raw_reverse.each_with_object({}) do |(target, sources), index|
        (index[target.to_s] ||= Set.new).merge(sources)
      end
      graph.instance_variable_set(:@reverse, reverse)

      raw_file_map = data[:file_map] || data['file_map'] || {}
      graph.instance_variable_set(:@file_map, absolutize_file_map(normalize_file_map(raw_file_map), root))

      raw_type_index = data[:type_index] || data['type_index'] || {}
      graph.instance_variable_set(:@type_index, raw_type_index.transform_keys(&:to_sym).transform_values do |v|
        v.is_a?(Set) ? v : Set.new(v)
      end)

      # Rebuild reverse_via index from edges
      reverse_via = {}
      graph.instance_variable_get(:@edges).each do |source_id, by_type|
        by_type.each_value do |edge_list|
          edge_list.each do |edge|
            (reverse_via[[edge[:target], edge[:via]]] ||= Set.new).add(source_id)
          end
        end
      end
      graph.instance_variable_set(:@reverse_via, reverse_via)

      graph
    end

    # Fold the `variants` section back into the nested node/edge hashes.
    #
    # Absent (every graph written before #225, and every graph with no
    # identifier shared across types) this is a no-op, which is what makes the
    # format backward compatible without a migration.
    #
    # @param raw [Array<Hash>, nil] the persisted `variants` array
    # @param nodes [Hash] identifier => { type => node }, mutated in place
    # @param edges [Hash] identifier => { type => edges }, mutated in place
    # @param root [String, nil] extraction root for path absolutizing
    # @return [void]
    def self.merge_variants(raw, nodes, edges, root)
      return unless raw.is_a?(Array)

      raw.each do |record|
        next unless record.is_a?(Hash)

        identifier = record[:identifier] || record['identifier']
        type = (record[:type] || record['type'])&.to_sym
        next if identifier.nil? || type.nil?

        (nodes[identifier] ||= {})[type] = {
          type: type,
          file_path: absolutize(record[:file_path] || record['file_path'], root),
          namespace: record[:namespace] || record['namespace']
        }.merge(persisted_node_attributes(record))
        nodes[identifier][type] = relocate_node_paths(nodes[identifier][type]) { |path| absolutize(path, root) }
        (edges[identifier] ||= {})[type] = normalize_edges(record[:edges] || record['edges'])
      end
    end
    private_class_method :merge_variants

    # Normalize a persisted file map to `path => Set<identifier>`.
    #
    # Graphs written before the multi-valued migration stored a single
    # identifier per path (`{"app/models/user.rb" => "User"}`), which silently
    # lost every unit but the last for files defining several units (a `.rake`
    # file with multiple tasks, an i18n YAML, a lib file with several classes).
    # Old graphs load without conversion — the bare string is wrapped — so the
    # first incremental run after upgrading re-widens the map as it
    # re-registers units.
    #
    # @param raw [Hash] Persisted file_map (values are String, Array, or Set)
    # @return [Hash{String => Set<String>}]
    def self.normalize_file_map(raw)
      return {} unless raw.is_a?(Hash)

      raw.each_with_object({}) do |(path, ids), map|
        map[path] = case ids
                    when Set then ids
                    when Array then Set.new(ids)
                    when nil then Set.new
                    else Set.new([ids])
                    end
      end
    end

    # Normalize a node hash to use symbol keys
    #
    # @param node [Hash] Node data with string or symbol keys
    # @return [Hash] Node data with symbol keys
    # The nodes and edges of a persisted graph must be objects before any
    # method is called on them: an error about the wrong receiver can quote it.
    #
    # @raise [JSON::ParserError] naming the field, never its value
    def self.refuse_nested_shape!(raw_nodes, raw_edges)
      field = { 'nodes' => raw_nodes, 'edges' => raw_edges }.find { |_name, value| !value.is_a?(Hash) }&.first
      return unless field

      raise JSON::ParserError, "dependency_graph.json #{field} is not a JSON object (JSON::ParserError)", cause: nil
    end
    private_class_method :refuse_nested_shape!

    def self.symbolize_node(node)
      return node unless node.is_a?(Hash)

      {
        type: (node[:type] || node['type'])&.to_sym,
        file_path: node[:file_path] || node['file_path'],
        namespace: node[:namespace] || node['namespace']
      }.merge(persisted_node_attributes(node))
    end

    # Normalize fresh dependencies and persisted edges to the same identity:
    # string targets and symbol relationship labels. Extractors may emit
    # symbolic external targets (such as :http_api); retaining those symbols
    # after a JSON-loaded baseline splits reverse indexes on re-registration.
    # Unit dependency metadata stays unchanged; only graph records normalize.
    # Also accepts the old bare-string edge format.
    #
    # ROUND-TRIP INVARIANT (do not break when refactoring):
    #   DependencyGraph#to_h -> JSON.generate -> JSON.parse -> DependencyGraph.from_h
    # must always yield the same in-memory shape. The two normalizers that
    # sit at either end of this round trip are INTENTIONALLY SEPARATE — do
    # not merge them:
    #
    # - This method ({.normalize_edges}) runs on Ruby objects. It produces
    #   `{ target:, via: }` with SYMBOL keys because consumers
    #   ({DependencyGraph#dependencies_of}, {GraphAnalyzer}) key on symbols.
    # - {Woods::MCP::IndexReader.normalize_all_edges} runs on parsed JSON,
    #   producing `{ 'target' => ..., 'via' => ... }` with STRING keys,
    #   because the MCP tools serialize straight through to the client and
    #   symbol keys would become `:target` on the wire.
    #
    # This method also accepts OLD-format bare-string edges so graphs
    # serialized before the `{target, via}` migration still load without
    # explicit data conversion.
    #
    # A (target, via) pair with the same relationship attributes is one relationship however many times a unit
    # emits it (an extractor's guessed edge beside the verified reference
    # pass's edge, say). The first occurrence keeps its attributes, so the
    # reverse index and `dependents` never count a pair twice.
    #
    # @param edges [Array] Edge entries — either strings or hashes
    # @param strict [Boolean] require hashes for fresh units; legacy loads stay tolerant
    # @return [Array<Hash>] Normalized edges with :target and :via keys
    def self.normalize_edges(edges, strict: false)
      raise ArgumentError, 'Fresh graph dependencies must be an array' if strict && !edges.is_a?(Array)

      return [] unless edges.is_a?(Array)

      normalized = edges.map do |edge|
        raise ArgumentError, 'Fresh graph dependencies must be hashes' if strict && !edge.is_a?(Hash)

        if edge.is_a?(String)
          { target: edge, via: nil }
        elsif edge.is_a?(Hash)
          { target: (edge[:target] || edge['target'])&.to_s, via: (edge[:via] || edge['via'])&.to_sym }
            .merge(edge_attributes(edge))
        else
          { target: edge.to_s, via: nil }
        end
      end
      # `type` describes the target, not the relationship, so a guessed and a
      # verified edge to one target collapse; two associations that differ in
      # `through` (or any other relationship attribute) stay separate.
      normalized.uniq { |edge| edge.except(:type) }
    end
  end
end
