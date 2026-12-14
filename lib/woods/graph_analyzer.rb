# frozen_string_literal: true

require 'digest'
require 'set'
require 'active_support/inflector'
require_relative 'container_attribution'

module Woods
  # GraphAnalyzer computes structural properties of the dependency graph.
  #
  # Given a {DependencyGraph}, it identifies architectural patterns like orphaned
  # units, circular dependencies, hub nodes, and bridge nodes. These metrics help
  # surface dead code, architectural bottlenecks, and high-risk change targets.
  #
  # Inspired by FlowMapper's Comparator pattern — takes a graph, produces a
  # structural report without mutating anything.
  #
  # @example Basic usage
  #   graph = Woods::DependencyGraph.new
  #   # ... register units ...
  #   analyzer = Woods::GraphAnalyzer.new(graph)
  #   report = analyzer.analyze
  #   report[:cycles]  # => [["A", "B", "A"], ...]
  #   report[:hubs]    # => [{ identifier: "User", type: :model, ... }, ...]
  #
  class GraphAnalyzer
    # Types that are naturally root nodes and should not be flagged as orphans.
    # Framework and gem sources are consumed but never referenced by application code
    # in the dependency graph's reverse index. Package units (#280) declare
    # boundaries via metadata and `:package_dependency` edges to other
    # packages; nothing points back at a leaf package in the reverse index,
    # so it would otherwise be flagged as dead code it is not.
    EXCLUDED_ORPHAN_TYPES = %i[rails_source gem_source package].freeze

    # Entry-point unit types that feed into a domain cluster.
    ENTRY_POINT_TYPES = %w[controller graphql_resolver graphql_mutation graphql_query].to_set.freeze

    # How many rounds {#assign_orphaned_units} runs before it stops pulling
    # unnamespaced units into clusters through other unnamespaced units. The
    # loop already stops early on the first round that assigns nothing; this
    # bounds the pathological case (a long chain of unnamespaced units, where
    # each round advances the frontier by one) so clustering stays linear-ish
    # on large graphs.
    ORPHAN_ASSIGNMENT_ROUNDS = 10

    # Edge labels that come from an Active Record association reflection.
    # Only these can cross a database boundary through Rails itself.
    ASSOCIATION_VIAS = %w[belongs_to has_many has_one has_and_belongs_to_many].freeze

    # {ASSOCIATION_VIAS} in both spellings: a registered edge keeps the
    # symbol its extractor wrote, and a reverse-via lookup matches exactly.
    ASSOCIATION_VIA_KEYS = (ASSOCIATION_VIAS + ASSOCIATION_VIAS.map(&:to_sym)).freeze

    # Class name suffixes of the units Rails names after a resource
    # (`LedgersController`, `LedgerPolicy`). {#domain_clusters} strips one to
    # find the model a top-level unit belongs to.
    RESOURCE_SUFFIX = /(?<=[a-z0-9])(?:Controller|Policy|Serializer|Decorator|Presenter|Helper|Mailer|Job|Form|
                       Query|Component|Channel|Resource|Blueprint|Validator|Finder|Builder|Service)\z/x

    # How many other top-level models a top-level model must be connected to,
    # through {#domain_neighbors}, to seed a domain cluster with no resource
    # named after it.
    DOMAIN_ANCHOR_MIN_MODEL_NEIGHBORS = 3

    # The package Packwerk gives the application root. Every unit outside a
    # declared package carries it, so it is no domain boundary.
    ROOT_PACKAGE = '.'

    # A dependency must change at least this many times more often than
    # its dependent to be reported by {#volatile_dependencies}.
    DEFAULT_VOLATILE_RATIO = 3.0

    # A dependency with fewer commits in the last year than this is too
    # young to judge; POODR's rule is about things that keep changing, and
    # a class touched four times could be settling down.
    VOLATILE_MIN_COMMITS = 5

    # How many volatile-dependency entries {#analyze} keeps. Published as
    # `stats[:volatile_dependencies_limit]` so a reader of the array alone
    # can tell whether it was truncated (B-182).
    DEFAULT_VOLATILE_LIMIT = 20

    # How many distinct cycles {#detect_cycles} enumerates before it stops.
    # The DFS finds one cycle per back-edge, and a dense graph has tens of
    # thousands of them; nobody reads past the first few hundred, and the
    # per-cycle signature work is what made analysis the fixed floor of every
    # incremental run. `nil` means no cap.
    DEFAULT_CYCLE_LIMIT = 500

    # The longest cycle {#detect_cycles} will record, counted in distinct
    # nodes. A back-edge deep in a DFS closes a cycle as long as the path,
    # which on a large graph is thousands of nodes: unreadable as a report and
    # expensive to canonicalize. `nil` means no cap.
    DEFAULT_CYCLE_MAX_LENGTH = 50

    # @param dependency_graph [DependencyGraph] The graph to analyze
    # @param volatile_ratio [Numeric] see {#volatile_dependencies}
    # @param volatile_limit_per_target [Integer, nil] maximum edges per typed dependency, before the global limit
    # @param cycle_limit [Integer, nil] see {DEFAULT_CYCLE_LIMIT}
    # @param cycle_max_length [Integer, nil] see {DEFAULT_CYCLE_MAX_LENGTH}
    # @param controller_resolver [#call, nil] see {#unresolvable_routes}
    # @param application_source [#call, nil] called with a node's file path, true when the
    #   source is the application's own; see {#published_domain_clusters}. Nil counts every path.
    def initialize(dependency_graph, volatile_ratio: DEFAULT_VOLATILE_RATIO, volatile_limit_per_target: nil,
                   cycle_limit: DEFAULT_CYCLE_LIMIT, cycle_max_length: DEFAULT_CYCLE_MAX_LENGTH,
                   controller_resolver: nil, application_source: nil)
      # Documentation units are not structure: see DependencyGraph#structural_graph.
      @graph = dependency_graph.respond_to?(:structural_graph) ? dependency_graph.structural_graph : dependency_graph
      @controller_resolver = controller_resolver
      @application_source = application_source
      @volatile_ratio = volatile_ratio.to_f
      @volatile_limit_per_target = volatile_limit_per_target
      @cycle_limit = cycle_limit
      @cycle_max_length = cycle_max_length
      @cycle_limit_reached = false
    end

    # ══════════════════════════════════════════════════════════════════════
    # Public Analysis Methods
    # ══════════════════════════════════════════════════════════════════════

    # Units with no dependents (nothing references them).
    #
    # These are potential dead code or entry points. Framework and gem sources
    # are excluded since they are naturally unreferenced in the reverse index.
    #
    # @return [Array<String>] Identifiers of orphaned units
    def orphans
      @orphans ||= begin
        nodes = graph_nodes
        nodes.each_with_object([]) do |(identifier, meta), result|
          next if EXCLUDED_ORPHAN_TYPES.include?(meta[:type]) || @graph.schema_unit?(identifier)

          dependents = @graph.dependents_of(identifier)
          result << identifier if dependents.empty?
        end.sort
      end
    end

    # Units with no dependencies (leaf nodes).
    #
    # These are self-contained units that don't reference anything else —
    # typically utility classes, value objects, or standalone services.
    #
    # @return [Array<String>] Identifiers of dead-end units
    def dead_ends
      @dead_ends ||= begin
        nodes = graph_nodes
        fast = @graph.respond_to?(:dependencies?)
        nodes.each_with_object([]) do |(identifier, _meta), result|
          next if @graph.schema_unit?(identifier)

          has_deps = fast ? @graph.dependencies?(identifier) : !@graph.dependencies_of(identifier).empty?
          result << identifier unless has_deps
        end.sort
      end
    end

    # Units with the highest number of dependents (architectural hotspots).
    #
    # A high dependent count means many other units reference this one. Changes
    # to hub nodes have the widest blast radius.
    #
    # @param limit [Integer] Maximum number of hubs to return
    # @return [Array<Hash>] Sorted by dependent_count descending.
    #   Each hash contains :identifier, :type, :dependent_count, :dependents
    def hubs(limit: 20)
      nodes = graph_nodes

      candidates = nodes.filter_map do |identifier, meta|
        next if @graph.schema_unit?(identifier)

        dependents = @graph.dependents_of(identifier)
        [identifier, meta[:type], dependents]
      end
      # Tie-break on identifier. Without it, which of the (often many) nodes
      # sharing a dependent count land inside the top-N depends on graph
      # insertion order, so two extractions of the same tree could publish
      # different hub lists (#164) — incremental runs append new nodes at the
      # end where a full extraction interleaves them by extractor.
      # Select top-N before sorting each winner's dependents array.
      candidates
        .sort_by { |identifier, _type, dependents| [-dependents.size, identifier.to_s] }
        .first(limit)
        .map do |identifier, type, dependents|
          {
            identifier: identifier,
            type: type,
            dependent_count: dependents.size,
            # Sorted for the same reason the outer list tie-breaks on identifier:
            # `dependents_of` returns graph-registration order, so an incremental
            # run that appended a dependent would publish a different hub entry
            # for an identical graph.
            dependents: dependents.sort
          }
        end
    end

    # Detect circular dependency chains in the graph.
    #
    # Uses iterative DFS with a three-color marking scheme (white/gray/black).
    # When a gray (in-progress) node is revisited, a cycle has been found.
    # The cycle path is extracted from the recursion stack.
    #
    # @return [Array<Array<String>>] Each element is a cycle represented as
    #   an ordered array of identifiers, ending with the repeated node.
    #   For example: ["A", "B", "C", "A"]
    def cycles
      @cycles ||= detect_cycles
    end

    # Whether {#cycles} is a truncated view of the graph's cycles.
    #
    # True when either cap fired: the count cap stopped enumeration, or at
    # least one cycle was longer than the length cap and was skipped. A reader
    # of the array alone cannot tell, so this is published as
    # `stats[:cycle_limit_reached]` alongside it.
    #
    # @return [Boolean]
    def cycle_limit_reached?
      cycles
      @cycle_limit_reached
    end

    # Units that bridge different types in the graph.
    #
    # Computes a simplified betweenness centrality metric — for each unit, we
    # estimate how many shortest paths between sampled node pairs pass through
    # it. High-scoring nodes are architectural bottlenecks whose failure or
    # change would disrupt many cross-type communication paths.
    #
    # For performance, samples a subset of node pairs rather than computing
    # all-pairs shortest paths.
    #
    # @param limit [Integer] Maximum number of bridges to return
    # @param sample_size [Integer] Number of node pairs to sample for estimation
    # @return [Array<Hash>] Sorted by score descending.
    #   Each hash contains :identifier, :type, :score
    def bridges(limit: 20, sample_size: 200)
      nodes = graph_nodes
      return [] if nodes.size < 3

      # Sorted, not insertion-ordered: the seeded sample indexes into this
      # list, so leaving it in graph order would make the sampled pairs (and
      # therefore the bridge scores) depend on the order units happened to be
      # registered in rather than on the graph's content (#164).
      ids = sorted_node_ids
      scores = Hash.new(0)

      # Sample random pairs of nodes for shortest-path computation.
      # Use a deterministic seed so results are reproducible for the same graph.
      rng = Random.new(ids.size)
      pairs = generate_sample_index_pairs(ids.size, sample_size, rng)
      accumulate_bridge_scores(pairs, scores)

      scores
        .sort_by { |_idx, score| -score }
        .first(limit)
        .map do |idx, score|
          identifier = @indexed_ids[idx]
          meta = nodes[identifier] || {}
          {
            identifier: identifier,
            type: meta[:type],
            score: score
          }
        end
    end

    # Association and foreign-key edges whose two ends resolve to different
    # databases (#280).
    #
    # Reads only node attributes (`database`, `table`, `foreign_key_tables`)
    # and edge attributes (`through`, `through_db`, `disable_joins`), so an
    # incremental run that loaded the graph from disk computes exactly what
    # a full run does.
    #
    # Scoped to primary nodes: identifiers as registered in {#graph_nodes}.
    # A variant, the non-primary type registered under an identifier that
    # collides across types, is not walked separately. Association edges are
    # read with `type: :model`, so a variant sharing the identifier under a
    # different type cannot contribute a crossing that belongs to it alone.
    #
    # A foreign key never picks a target owner that lives in `from_db`, even
    # when another database also owns the table: an owner in the source
    # database means the key resolves locally, whatever else claims the same
    # table name. Only when every owner sits outside `from_db`, in more than
    # one other database, does the entry come back ambiguous.
    #
    # `kind`:
    # * `join_through_across_databases`: a `has_many :through` where
    #   `disable_joins` is false and `from_db`, `through_db`, and `to_db` are
    #   not all equal (a nil `through_db` falls back to comparing the two
    #   ends). Rails will try to JOIN across connections; this is the
    #   Uchitelle rule.
    # * `association_across_databases`: any other association edge across
    #   databases, including a through with `disable_joins`.
    # * `foreign_key_across_databases`: a database-level foreign key whose
    #   target table's owner (or every owner, when ambiguous) lives in
    #   another database.
    #
    # @return [Array<Hash>] sorted by from, to, via
    def cross_database_edges
      @cross_database_edges ||= begin
        nodes = graph_nodes
        owners = table_owners(nodes)
        entries = nodes.keys.sort.flat_map do |identifier|
          meta = nodes[identifier]
          from_db = meta[:database]
          next [] if from_db.nil? || @graph.schema_unit?(identifier)

          association_crossings(identifier, from_db, nodes) +
            foreign_key_crossings(identifier, from_db, meta, owners)
        end
        # Whole-hash dedup, not a `[from, to, via]` key: an ambiguous foreign
        # key entry carries `to: nil` regardless of which table it names, so
        # two distinct ambiguous foreign keys on the same model would
        # otherwise collapse into one.
        entries.uniq.sort_by { |e| [e[:from], e[:to], e[:via]] }
      end
    end

    # Edges that point at something changing much faster than the thing
    # that depends on it: "depend on things that change less often than
    # you do" (POODR ch. 3), made checkable because the graph now carries
    # commit counts (#280).
    #
    # Report only, never a gate: young classes produce false positives, so
    # dependencies with fewer than {VOLATILE_MIN_COMMITS} commits or a
    # `new` change frequency are skipped. Ranked by the dependency's
    # PageRank so the most-depended-on volatile unit comes first. `limit`
    # caps what this method hands back after the optional per-target cap; {#analyze}'s
    # `stats[:volatile_dependency_count]` reports the full qualifying count
    # regardless of `limit`, and `stats[:volatile_dependencies_limit]` reports
    # the global cap. An enabled per-target cap also publishes its setting
    # and the final reported count; the full qualifying count is unchanged.
    #
    # @param limit [Integer] maximum entries
    # @return [Array<Hash>] `{ from:, from_type:, to:, to_type:, via:, from_commits:, to_commits:, ratio:, pagerank: }`
    def volatile_dependencies(limit: DEFAULT_VOLATILE_LIMIT)
      capped_volatile_dependencies.first(limit)
    end

    # Edges that cross a Packwerk package boundary the source package never
    # declared (#280).
    #
    # Membership comes from the `package` node attribute (Task 8); a
    # declaration comes from a package unit's own `:package_dependency`
    # edges (Task 7). Both are graph-only, so a full and an incremental run
    # compute the same report. Enforcement stays with `packwerk check` /
    # `pks check`; this only makes the undeclared boundary visible.
    #
    # @return [Array<Hash>] `{ from:, from_type:, to:, to_type:, via:, from_package:, to_package: }`, sorted
    def undeclared_package_edges
      @undeclared_package_edges ||= compute_undeclared_package_edges
    end

    # Group units into semantic domains using namespace prefixes, packages and graph connectivity.
    #
    # Strategy:
    # 1. Seed clusters from top-level namespace prefixes (e.g., ShippingProfile::*, Order::*)
    # 2. Seed a cluster per Packwerk package from its unnamespaced units
    # 3. Seed top-level domains: an unnamespaced unit whose resource stem names a
    #    namespace joins it (`OrdersController` joins `Order::*`); a top-level model
    #    seeds a cluster with the resources named after it (`Ledger`,
    #    `LedgersController`, `LedgerPolicy`), or alone when it is central
    #    ({DOMAIN_ANCHOR_MIN_MODEL_NEIGHBORS})
    # 4. Assign the remaining unnamespaced units to their most-connected cluster
    # 5. Merge small clusters (< min_size) into their most-connected neighbor;
    #    package and top-level domain seeds are never merged away
    # 6. For each cluster, identify the hub (highest PageRank) and entry points
    # 7. Compute boundary edges between clusters
    #
    # A model connects to a cluster only through {#domain_neighbors}: its
    # associations and other models. A tooling namespace that references
    # every model, or a utility every model calls, does not absorb them.
    #
    # @param min_size [Integer] Minimum units per cluster before merging (default: 3)
    # @param types [Array<String>, nil] Filter to these unit types (default: all)
    # @param only [#call, nil] a further filter, called with each node's identifier and metadata
    # @return [Array<Hash>] Clusters sorted by member count descending.
    #   Each hash: { name:, hub:, members:, member_count:, entry_points:, boundary_edges:, types: }
    def domain_clusters(min_size: 3, types: nil, only: nil)
      nodes = graph_nodes
      return [] if nodes.empty?

      # Filter by types if specified
      filtered_ids = if types
                       type_set = types.map(&:to_s)
                       nodes.select { |_, meta| type_set.include?(meta[:type].to_s) }.keys
                     else
                       nodes.keys
                     end
      filtered_ids = filtered_ids.select { |id| only.call(id, nodes[id]) } if only

      return [] if filtered_ids.empty?

      clusters = seed_namespace_clusters(filtered_ids, nodes)
      # Owner of every unnamespaced unit a seed claims. Namespaced owners are
      # resolved lazily by {#cluster_owner}.
      membership = {}
      pending = filtered_ids.select { |id| cluster_prefix(id).nil? }.sort
      pending = seed_package_clusters(clusters, pending, nodes, membership)
      pending = seed_top_level_domains(clusters, pending, nodes, membership)
      assign_orphaned_units(clusters, pending, nodes, membership)
      merge_small_clusters(clusters, min_size, nodes)

      pagerank_scores = self.pagerank_scores
      enrich_clusters(clusters, nodes, pagerank_scores)

      # Sort by member count descending
      clusters.values
              .select { |c| c[:members].any? }
              .sort_by { |c| [-c[:member_count], c[:name].to_s] }
    end

    # Routes that dispatch to a controller or action the index does not have.
    #
    # Read from the graph, never from route metadata: route units are not
    # re-extracted when a controller changes, while controller nodes are, so
    # a verdict stored on the route would go stale. Each route node carrying
    # a `route_action` is checked against its `:route_dispatch` target:
    #
    # - `missing_controller`: no controller node exists for the target. A
    #   `controller_resolver` that answers true for the name (a controller
    #   defined by a gem or engine, which the index does not extract) skips
    #   the route instead.
    # - `missing_action`: the controller node's `actions` lack the action.
    #   A controller node with no recorded `actions` is not judged, and an
    #   action in the node's `inherited_gem_actions` (a routed action Rails
    #   dispatches to a gem-defined body) resolves. So does an action Rails
    #   serves by implicit render: a non-partial view template of that name,
    #   in any format or handler, owned (`view_render`) by the controller or
    #   by a controller it inherits from. A controller that defines
    #   `action_missing` serves every routed action, so none is reported.
    #   The graph does not say whether a controller renders implicitly at
    #   all (ActionController::API does not), so a template beside an API
    #   controller still resolves its action.
    #
    # Routes with no controller or action (mounts, redirects, Rack
    # endpoints) carry no `route_action` and are never reported.
    #
    # @return [Array<Hash>] `{ route:, controller:, action:, reason: }`,
    #   sorted by route identifier
    def unresolvable_routes
      @unresolvable_routes ||= @graph.units_of_type(:route).sort.filter_map do |identifier|
        unresolvable_route(identifier)
      end
    end

    # Tables no model reads: legacy tables, another application's tables,
    # join and backup tables. A reviewer's cue that the table is reached by
    # raw SQL or from outside this application.
    #
    # @return [Array<String>] table unit identifiers, sorted
    def unmodelled_tables
      @unmodelled_tables ||= @graph.units_of_type(:database_table).sort.select do |identifier|
        @graph.dependents_of(identifier, via: :table).empty?
      end
    end

    # Full analysis report combining all structural metrics.
    #
    # @return [Hash] Complete analysis with :orphans, :dead_ends, :hubs,
    #   :cycles, :bridges, and :stats
    def analyze
      computed_orphans = orphans
      computed_dead_ends = dead_ends
      computed_hubs = hubs
      computed_cycles = cycles
      computed_bridges = bridges(limit: 10)
      computed_cross_database = cross_database_edges
      computed_volatile = volatile_dependencies
      computed_undeclared = undeclared_package_edges
      computed_unresolvable = unresolvable_routes
      computed_unmodelled = unmodelled_tables
      computed_clusters = published_domain_clusters
      computed_sizes = package_sizes

      {
        orphans: computed_orphans,
        dead_ends: computed_dead_ends,
        hubs: computed_hubs,
        cycles: computed_cycles,
        bridges: computed_bridges,
        cross_database_edges: computed_cross_database,
        volatile_dependencies: computed_volatile,
        undeclared_package_edges: computed_undeclared,
        unresolvable_routes: computed_unresolvable,
        unmodelled_tables: computed_unmodelled,
        domain_clusters: computed_clusters,
        package_sizes: computed_sizes,
        stats: {
          orphan_count: computed_orphans.size,
          dead_end_count: computed_dead_ends.size,
          hub_count: computed_hubs.size,
          cycle_count: computed_cycles.size,
          cycle_limit_reached: cycle_limit_reached?,
          cross_database_edge_count: computed_cross_database.size,
          **volatile_dependency_stats(computed_volatile),
          undeclared_package_edge_count: computed_undeclared.size,
          unresolvable_route_count: computed_unresolvable.size,
          unmodelled_table_count: computed_unmodelled.size,
          domain_cluster_count: computed_clusters.size
        }
      }
    end

    # {#domain_clusters} over the application's own units, as
    # `graph_analysis.json` publishes it (woods#799): the types with a
    # container ({ContainerAttribution::APPLICATION_TYPES}) whose source is
    # inside the application. Framework sources, engines, tests,
    # configuration and the models a gem defines (`ActiveStorage::Blob`, with
    # an absolute gem path) would otherwise seed clusters of their own and pull
    # application units into them. Each cluster also lists
    # `typed_members`, the members with the type of their graph node, since an
    # identifier alone does not say which unit it names.
    #
    # @return [Array<Hash>]
    # The source size of each Packwerk package (#810): the `lines` and `loc`
    # of the distinct files its application units were read from, each file
    # counted once, with `loc` by unit type. A file read by units of several
    # types counts toward the type that sorts first. Empty when no node has a
    # package, so an application without Packwerk publishes `{}`.
    #
    # @return [Hash{String => Hash}] package => `{ files:, lines:, loc:, types: { type => loc } }`, key-sorted
    def package_sizes
      files = sized_files
      return {} unless files.any? { |_, file| file[:package] }

      sizes = files.each_value.with_object({}) do |file, by_package|
        next unless file[:package]

        size = by_package[file[:package]] ||= { files: 0, lines: 0, loc: 0, types: Hash.new(0) }
        size[:files] += 1
        size[:lines] += file[:lines]
        size[:loc] += file[:loc]
        size[:types][file[:type]] += file[:loc]
      end
      sizes.sort.to_h { |name, size| [name, size.merge(types: size[:types].sort.to_h)] }
    end

    def published_domain_clusters
      nodes = graph_nodes
      source = @application_source
      own = source && ->(_id, meta) { meta[:file_path].nil? || source.call(meta[:file_path].to_s) }
      domain_clusters(types: ContainerAttribution::APPLICATION_TYPES, only: own).map do |cluster|
        typed = cluster[:members].map { |id| { identifier: id, type: nodes.dig(id, :type).to_s } }
        cluster.merge(typed_members: typed)
      end
    end

    private

    # @return [Hash{String => Hash}] file path => `{ package:, type:, lines:, loc: }`
    #   for every node carrying a source size, primary nodes and variants alike;
    #   the first type in sort order claims a shared file
    def sized_files
      records = graph_nodes.map { |identifier, meta| meta.merge(identifier: identifier) } +
                Array(graph_data[:variants])
      sized = records.select { |record| record[:loc].is_a?(Integer) && record[:file_path] }
      sized.sort_by { |record| [record[:type].to_s, record[:identifier].to_s] }.each_with_object({}) do |record, files|
        files[record[:file_path].to_s] ||= { package: record[:package]&.to_s, type: record[:type].to_s,
                                             lines: record[:lines].to_i, loc: record[:loc] }
      end
    end

    # @param identifier [String] a route node
    # @return [Hash, nil] the report entry, or nil when the route resolves
    def unresolvable_route(identifier)
      action = @graph.node(identifier, type: :route)&.dig(:route_action)
      return nil unless action

      dispatch = @graph.edge_records(identifier, type: :route).find { |edge| edge[:via] == :route_dispatch }
      controller = dispatch&.dig(:target)
      return nil unless controller

      reason = unresolvable_reason(controller, action)
      reason && { route: identifier, controller: controller, action: action, reason: reason }
    end

    # @return [String, nil]
    def unresolvable_reason(controller, action)
      node = @graph.node(controller, type: :controller)
      if node.nil?
        return nil if @controller_resolver&.call(controller)

        return 'missing_controller'
      end

      actions = node[:actions]
      return nil unless actions.is_a?(Array)
      return nil if actions.include?(action) || Array(node[:inherited_gem_actions]).include?(action)
      return nil if node[:action_missing] == true || implicit_render_actions(controller).include?(action)

      'missing_action'
    end

    # Actions Rails can serve for +controller+ by rendering a template: the
    # stems of the non-partial templates owned by it or by any controller it
    # inherits from, mirroring the view prefixes Rails searches.
    #
    # @param controller [String]
    # @return [Set<String>]
    def implicit_render_actions(controller)
      (@implicit_render_actions ||= {})[controller] ||=
        controller_lineage(controller).each_with_object(Set.new) do |owner, actions|
          actions.merge(template_actions.fetch(owner, []))
        end
    end

    # @param controller [String]
    # @return [Array<String>] the controller and its ancestors along
    #   `inheritance` edges, each once (the graph can hold cycles)
    def controller_lineage(controller)
      lineage = []
      pending = [controller]
      while (current = pending.shift)
        next if lineage.include?(current)

        lineage << current
        @graph.edge_records(current, type: :controller).each do |edge|
          pending << edge[:target] if edge[:via] == :inheritance
        end
      end
      lineage
    end

    # @return [Hash{String => Set<String>}] owner => action names its
    #   templates render: `show` for `ledgers/show.html.erb` and for
    #   `ledgers/show.haml`, never a `_partial`
    def template_actions
      @template_actions ||= @graph.units_of_type(:view_template).each_with_object({}) do |identifier, owners|
        name = File.basename(identifier)
        next if name.start_with?('_')

        action = name.split('.', 2).first
        @graph.edge_records(identifier, type: :view_template).each do |edge|
          (owners[edge[:target]] ||= Set.new) << action if edge[:via] == :view_render
        end
      end
    end

    # ──────────────────────────────────────────────────────────────────────
    # Domain Cluster Helpers
    # ──────────────────────────────────────────────────────────────────────

    # Extract the top-level namespace prefix for clustering.
    # "ShippingProfile::Setting" => "ShippingProfile"
    # "Order::Transactions::Refund" => "Order"
    # "Account" => nil (no namespace)
    def cluster_prefix(identifier)
      parts = identifier.to_s.split('::')
      parts.size > 1 ? parts.first : nil
    end

    # Seed initial clusters from namespace prefixes.
    def seed_namespace_clusters(filtered_ids, _nodes)
      clusters = {}

      filtered_ids.each do |id|
        prefix = cluster_prefix(id)
        next unless prefix

        clusters[prefix] ||= { name: prefix, members: [], member_set: Set.new }
        clusters[prefix][:members] << id
        clusters[prefix][:member_set].add(id)
      end

      clusters
    end

    # Seed one cluster per declared Packwerk package, named after it, from
    # the unnamespaced units inside it. Namespaced units keep their
    # namespace cluster.
    #
    # @param clusters [Hash] cluster name => cluster, extended in place
    # @param pending [Array<String>] sorted unnamespaced identifiers
    # @param nodes [Hash] graph nodes
    # @param membership [Hash] identifier => owning cluster name, extended in place
    # @return [Array<String>] the identifiers no package claimed
    def seed_package_clusters(clusters, pending, nodes, membership)
      pending.reject do |id|
        package = nodes.dig(id, :package)&.to_s
        next false if package.nil? || package.empty? || package == ROOT_PACKAGE

        claim(clusters, package, id, membership)
      end
    end

    # Seed clusters for top-level domains, which idiomatic Rails apps leave
    # unnamespaced. Every unit is grouped under its {#resource_stem}; then,
    # stem by stem:
    #
    # - a stem naming an existing cluster joins the group to it;
    # - a stem naming a top-level model seeds a cluster named after the model
    #   when the group holds a resource besides the model, or when the model
    #   is central ({DOMAIN_ANCHOR_MIN_MODEL_NEIGHBORS});
    # - any other group stays pending for {#assign_orphaned_units}.
    #
    # @param clusters [Hash] cluster name => cluster, extended in place
    # @param pending [Array<String>] sorted unnamespaced identifiers
    # @param nodes [Hash] graph nodes
    # @param membership [Hash] identifier => owning cluster name, extended in place
    # @return [Array<String>] the identifiers no seed claimed
    def seed_top_level_domains(clusters, pending, nodes, membership)
      models = pending.select { |id| model_node?(id, nodes) }.to_set
      families = pending.group_by { |id| resource_stem(id, models, clusters) }

      claimed = families.keys.compact.sort.flat_map do |stem|
        family = families[stem]
        unless clusters.key?(stem)
          next [] unless models.include?(stem)
          next [] unless family.size > 1 || central_model?(stem, models, nodes)
        end
        family.each { |id| claim(clusters, stem, id, membership) }
      end
      pending - claimed
    end

    # The name of the domain an unnamespaced unit belongs to: the identifier
    # of a model or cluster in `anchors` or `clusters`, read from the unit's own
    # name (`Ledger`) or its name with one {RESOURCE_SUFFIX} removed, as written
    # or singularized (`LedgerPolicy`, `LedgersController`).
    #
    # @param identifier [String]
    # @param anchors [Set<String>] top-level model identifiers
    # @param clusters [Hash] cluster name => cluster
    # @return [String, nil]
    def resource_stem(identifier, anchors, clusters)
      base = identifier.sub(RESOURCE_SUFFIX, '')
      candidates = [identifier]
      candidates.push(base, ActiveSupport::Inflector.singularize(base)) unless base == identifier
      candidates.find { |candidate| anchors.include?(candidate) || clusters.key?(candidate) }
    end

    # Whether a top-level model is connected, through {#domain_neighbors},
    # to enough other top-level models to anchor a domain on its own.
    def central_model?(identifier, models, nodes)
      neighbors = domain_neighbors(identifier, nodes).uniq
      neighbors.count { |neighbor| neighbor != identifier && models.include?(neighbor) } >=
        DOMAIN_ANCHOR_MIN_MODEL_NEIGHBORS
    end

    # Add a unit to a cluster. A cluster this creates is a declared seed,
    # which {#merge_small_clusters} never merges away; an existing namespace
    # cluster it joins stays mergeable.
    #
    # @return [String] the identifier
    def claim(clusters, name, identifier, membership)
      cluster = clusters[name] ||= { name: name, members: [], member_set: Set.new, seeded: true }
      cluster[:members] << identifier
      cluster[:member_set].add(identifier)
      membership[identifier] = name
      identifier
    end

    # @return [Boolean] whether the graph node is an Active Record model
    def model_node?(identifier, nodes)
      nodes.dig(identifier, :type).to_s == 'model'
    end

    # The neighbors that pull a unit toward a cluster, with forward targets
    # repeated per edge and reverse neighbors once each.
    #
    # Every neighbor counts for most units. A model counts only its
    # associations, in either direction, and other models: the services that
    # read it and the utilities it calls say nothing about its domain, and
    # counting them lets a peripheral namespace absorb every model it touches.
    #
    # @param identifier [String]
    # @param nodes [Hash] graph nodes
    # @return [Array<String>]
    def domain_neighbors(identifier, nodes)
      return @graph.dependencies_of(identifier) + @graph.dependents_of(identifier) unless model_node?(identifier, nodes)

      forward = @graph.edge_records(identifier).filter_map do |edge|
        next if edge[:via].to_s == 'inheritance'

        target = edge[:target]
        target if ASSOCIATION_VIAS.include?(edge[:via].to_s) || model_node?(target, nodes)
      end
      associated = @graph.dependents_of(identifier, via: ASSOCIATION_VIA_KEYS).to_set
      reverse = @graph.dependents_of(identifier).select do |dep|
        next true if associated.include?(dep)
        next false unless model_node?(dep, nodes)

        @graph.edge_records(dep).any? { |edge| edge[:target] == identifier && edge[:via].to_s != 'inheritance' }
      end
      forward + reverse
    end

    # Assign units with no namespace prefix to their most-connected cluster.
    #
    # Order-free (EXTB-7). Each round scores *every* still-unassigned unit
    # against one membership snapshot taken before the round, then applies all
    # of that round's assignments at once. Assigning inside the scoring loop —
    # as this did — let a unit whose only connection is another unnamespaced
    # unit join a cluster or not depending on which of the two the graph
    # happened to enumerate first, i.e. on registration order, which differs
    # between a full and an incremental run.
    #
    # Rounds are bounded: each one either assigns at least one unit or ends the
    # loop, and {ORPHAN_ASSIGNMENT_ROUNDS} caps how far a chain of unnamespaced
    # units can pull its successors in. Units past that depth stay unassigned —
    # deterministically, which is the property that matters here.
    #
    # @param pending [Array<String>] sorted unnamespaced identifiers no seed claimed
    # @param membership [Hash] owners of seeded unnamespaced units, extended in place
    def assign_orphaned_units(clusters, pending, nodes, membership)
      return if clusters.empty?

      ORPHAN_ASSIGNMENT_ROUNDS.times do
        break if pending.empty?

        assignments = pending.filter_map do |id|
          best_cluster = find_most_connected_cluster(id, clusters, membership, nodes)
          [id, best_cluster] if best_cluster
        end
        break if assignments.empty?

        assignments.each do |id, name|
          clusters[name][:members] << id
          clusters[name][:member_set].add(id)
          membership[id] = name
        end
        pending -= assignments.map(&:first)
      end
    end

    # Find which cluster a unit has the most connections to.
    #
    # @param identifier [String]
    # @param clusters [Hash] clusters, unchanged while scoring a round
    # @param membership [Hash] cached neighbor owners, including nil misses;
    #   new root owners are applied only after scoring the complete round
    # @param nodes [Hash] graph nodes
    # @return [String, nil]
    def find_most_connected_cluster(identifier, clusters, membership, nodes)
      connections = Hash.new(0)

      # Preserve repeated forward targets and the graph's unique reverse
      # neighbors: each contribution counts, including reciprocal edges.
      domain_neighbors(identifier, nodes).each do |dep|
        name = cluster_owner(dep, clusters, membership)
        connections[name] += 1 if name
      end

      return nil if connections.empty?

      # Tie-break on cluster name. `max_by` alone returns whichever equal-count
      # cluster the hash happened to enumerate first, which is registration
      # order — the one determinism hole left in this class.
      connections.max_by { |name, count| [count, name] }.first
    end

    # Resolve only neighbors that scoring encounters, rather than walking all
    # seed members. A namespace prefix has one possible owner, but membership
    # must still be checked because type/custom filters can exclude that seed.
    def cluster_owner(identifier, clusters, membership)
      membership.fetch(identifier) do
        name = cluster_prefix(identifier)
        seed = clusters[name]
        membership[identifier] = seed && seed[:member_set].include?(identifier) ? name : nil
      end
    end

    # Merge clusters smaller than min_size into their most-connected neighbor.
    # Package and top-level domain seeds stay: their boundary is declared, and
    # merging one would hand its models to whichever namespace references them most.
    def merge_small_clusters(clusters, min_size, nodes)
      unmergeable = clusters.select { |_, cluster| cluster[:seeded] }.keys.to_set
      member_to_cluster = {}
      clusters.each do |name, cluster|
        cluster[:members].each { |id| member_to_cluster[id] = name }
      end

      loop do
        small = clusters.select { |n, c| c[:members].size < min_size && !unmergeable.include?(n) }
        break if small.empty?

        # Merge the smallest cluster first
        name, cluster = small.min_by { |cluster_name, c| [c[:members].size, cluster_name] }

        # Find which other cluster this one connects to most
        target = find_merge_target(cluster, member_to_cluster, name, nodes)

        unless target
          unmergeable << name
          next
        end

        clusters[target][:members].concat(cluster[:members])
        cluster[:members].each do |id|
          clusters[target][:member_set].add(id)
          member_to_cluster[id] = target
        end
        clusters.delete(name)
      end
    end

    # Find the best cluster to merge into (most cross-cluster edges).
    def find_merge_target(cluster, member_to_cluster, exclude_name, nodes)
      connections = Hash.new(0)

      cluster[:members].each do |id|
        domain_neighbors(id, nodes).each do |connected|
          owner = member_to_cluster[connected]
          connections[owner] += 1 if owner && owner != exclude_name
        end
      end

      return nil if connections.empty?

      # Tie-break on cluster name. `max_by` alone returns whichever equal-count
      # cluster the hash happened to enumerate first, which is registration
      # order — the one determinism hole left in this class.
      connections.max_by { |name, count| [count, name] }.first
    end

    # Enrich clusters with hub, entry points, boundary edges, and type breakdown.
    def enrich_clusters(clusters, nodes, pagerank_scores)
      clusters.each_value do |cluster|
        # Sorted, like orphans/dead_ends/hubs. Members accumulate in graph
        # registration order, and an incremental run appends where a full
        # extraction interleaves by extractor — so an unsorted list publishes
        # a different cluster for an identical graph. Everything derived below
        # (entry points, boundary edges) inherits this order too.
        members = cluster[:members].sort
        cluster[:members] = members
        member_set = cluster[:member_set]

        # Hub: highest PageRank within the cluster
        hub_id = members.max_by { |id| [pagerank_scores[id] || 0, id] }
        cluster[:hub] = hub_id

        # Entry points & boundary edges in a single pass over dependents per member
        entry_points = Set.new
        boundary = []
        seen_boundary = {}
        members.each do |id|
          @graph.dependencies_of(id).each do |dep|
            next if member_set.include?(dep) || !nodes.key?(dep)

            pair = [id, dep]
            next if seen_boundary[pair]

            seen_boundary[pair] = true
            boundary << { from: id, to: dep, via: 'dependency' }
          end

          @graph.dependents_of(id).each do |dep|
            meta = nodes[dep]
            next unless meta

            entry_points.add(dep) if ENTRY_POINT_TYPES.include?(meta[:type].to_s)
            next if member_set.include?(dep)

            pair = [dep, id]
            next if seen_boundary[pair]

            seen_boundary[pair] = true
            boundary << { from: dep, to: id, via: 'dependent' }
          end
        end
        cluster[:entry_points] = entry_points.to_a.sort
        cluster[:boundary_edges] = boundary.sort_by { |e| [e[:from].to_s, e[:to].to_s] }.first(20)

        # Type breakdown
        type_counts = members.each_with_object(Hash.new(0)) do |id, counts|
          meta = nodes[id]
          counts[meta[:type].to_s] += 1 if meta
        end
        cluster[:types] = type_counts

        # Final shape
        cluster[:member_count] = members.size
        cluster.delete(:member_set) # Internal tracking, not part of output
        cluster.delete(:seeded)
      end
    end

    # ──────────────────────────────────────────────────────────────────────
    # Graph Accessors
    # ──────────────────────────────────────────────────────────────────────

    # Cache the full graph serialization once, avoiding repeated to_h calls.
    #
    # @return [Hash] Full graph data
    def graph_data
      @graph_data ||= if @graph.respond_to?(:analysis_snapshot)
                        @graph.analysis_snapshot
                      else
                        @graph.to_h(detached: false)
                      end
    end

    # Access graph nodes from cached graph data.
    #
    # @return [Hash] identifier => { type:, file_path:, namespace: }
    def graph_nodes
      @graph_nodes ||= graph_data[:nodes]
    end

    # ──────────────────────────────────────────────────────────────────────
    # Cross-database helpers
    # ──────────────────────────────────────────────────────────────────────

    # table name => { database name => sorted identifiers of the model nodes
    # in that database owning it }. Sorted identifier iteration makes a
    # table owned by several nodes in one database resolve to the same
    # first identifier every run; nodes with no table or no database
    # contribute no ownership claim.
    #
    # @param nodes [Hash]
    # @return [Hash{String => Hash{String => Array<String>}}]
    def table_owners(nodes)
      nodes.keys.sort.each_with_object({}) do |identifier, owners|
        node = nodes[identifier]
        table = node[:table]
        database = node[:database]
        next unless table && database

        by_database = (owners[table] ||= {})
        (by_database[database] ||= []) << identifier
      end
    end

    # @return [Array<Hash>] association edges from `identifier` that land in another database
    def association_crossings(identifier, from_db, nodes)
      @graph.edge_records(identifier, type: :model).filter_map do |edge|
        via = edge[:via].to_s
        next unless ASSOCIATION_VIAS.include?(via)

        target = nodes[edge[:target]]
        to_db = target && target[:database]
        through_db = edge[:through] ? edge[:through_db] : nil
        databases = [from_db, to_db, through_db].compact.uniq
        next if databases.size < 2

        disable_joins = edge[:disable_joins] == true
        kind = edge[:through] && !disable_joins ? 'join_through_across_databases' : 'association_across_databases'
        {
          from: identifier, to: edge[:target], via: via, from_db: from_db, to_db: to_db,
          through: edge[:through], through_db: through_db, disable_joins: disable_joins, kind: kind
        }
      end
    end

    # @return [Array<Hash>] foreign keys from `identifier`'s table into a table owned by another database
    def foreign_key_crossings(identifier, from_db, meta, owners)
      Array(meta[:foreign_key_tables]).filter_map do |table|
        foreign_key_crossing(identifier, from_db, table, owners)
      end
    end

    # A single foreign key's crossing entry, or nil when an owner of `table`
    # lives in `from_db` (the key resolves locally regardless of what else
    # claims the table name) or when no node claims the table at all.
    #
    # @return [Hash, nil]
    def foreign_key_crossing(identifier, from_db, table, owners)
      by_database = owners[table]
      return nil if by_database.nil? || by_database.key?(from_db)

      base = {
        from: identifier, via: 'foreign_key', from_db: from_db,
        through: nil, through_db: nil, disable_joins: false, kind: 'foreign_key_across_databases'
      }
      databases = by_database.keys.sort
      if databases.size == 1
        owner_db = databases.first
        base.merge(to: by_database[owner_db].first, to_db: owner_db)
      else
        base.merge(to: nil, to_db: nil, ambiguous_owners: by_database.values.flatten.sort)
      end
    end

    # ──────────────────────────────────────────────────────────────────────
    # Volatile dependency helpers
    # ──────────────────────────────────────────────────────────────────────

    # PageRank computed once per analyzer instance.
    #
    # @return [Hash{String => Float}]
    def pagerank_scores
      @pagerank_scores ||= @graph.pagerank
    end

    # Every qualifying edge, unranked by {#volatile_dependencies}'s `limit`.
    # {#analyze} needs the full count separately from the persisted top 20.
    #
    # @return [Array<Hash>] sorted by pagerank, ratio, from, to, via
    def all_volatile_dependencies
      @all_volatile_dependencies ||= compute_volatile_dependencies
    end

    # Apply the optional hub cap after ranking, before the overall report
    # limit. Keep individual relationship edges; two `via` values consume two
    # slots. Type is part of dependency identity, never just the display name.
    def capped_volatile_dependencies
      return all_volatile_dependencies unless @volatile_limit_per_target

      counts = Hash.new(0)
      all_volatile_dependencies.select do |entry|
        target = [entry[:to_type], entry[:to]]
        counts[target] += 1
        counts[target] <= @volatile_limit_per_target
      end
    end

    # Preserve the default artifact exactly; expose extra selection metadata
    # only when the per-target cap was requested. The full count always means
    # all ratio-qualified edges, before either cap.
    def volatile_dependency_stats(reported)
      stats = { volatile_dependency_count: all_volatile_dependencies.size,
                volatile_dependencies_limit: DEFAULT_VOLATILE_LIMIT }
      if @volatile_limit_per_target
        stats[:volatile_dependencies_limit_per_target] = @volatile_limit_per_target
        stats[:volatile_dependency_reported_count] = reported.size
      end
      stats
    end

    # Short-circuits to `[]`, skipping the PageRank computation entirely,
    # when no node carries an Integer `commit_count` (git enrichment never
    # ran): there is nothing to rank.
    #
    # @return [Array<Hash>]
    def compute_volatile_dependencies
      nodes = graph_nodes
      return [] unless nodes.each_value.any? { |meta| meta[:commit_count].is_a?(Integer) }

      scores = pagerank_scores
      entries = nodes.keys.sort.flat_map do |from|
        from_meta = nodes[from]
        from_commits = from_meta[:commit_count]
        next [] unless from_commits.is_a?(Integer)

        @graph.edge_records(from, type: from_meta[:type]).filter_map do |edge|
          volatile_entry(from, from_meta, from_commits, edge, nodes, scores)
        end
      end
      entries.uniq { |e| [e[:from], e[:to], e[:via]] }
             .sort_by { |e| [-e[:pagerank], -e[:ratio], e[:from], e[:to], e[:via]] }
    end

    # @return [Hash, nil] the report entry for one edge, or nil when it is not volatile
    def volatile_entry(from, from_meta, from_commits, edge, nodes, scores)
      to = edge[:target]
      to_meta = nodes[to]
      return nil unless to_meta

      to_commits = to_meta[:commit_count]
      return nil unless to_commits.is_a?(Integer) && to_commits >= VOLATILE_MIN_COMMITS
      return nil if to_meta[:change_frequency] == 'new'

      ratio = to_commits.to_f / [from_commits, 1].max
      return nil if ratio < @volatile_ratio

      {
        from: from, from_type: from_meta[:type], to: to, to_type: to_meta[:type], via: edge[:via].to_s,
        from_commits: from_commits, to_commits: to_commits,
        ratio: ratio.round(2), pagerank: (scores[to] || 0.0).round(4)
      }
    end

    # ──────────────────────────────────────────────────────────────────────
    # Package boundary helpers
    # ──────────────────────────────────────────────────────────────────────

    # Short-circuits to `[]`, skipping declaration lookup entirely, when no
    # node carries a `package` attribute (no package extraction ran).
    #
    # @return [Array<Hash>]
    def compute_undeclared_package_edges
      nodes = graph_nodes
      return [] unless nodes.each_value.any? { |meta| meta.key?(:package) }

      declared = package_declarations(nodes)
      entries = nodes.keys.sort.flat_map do |from|
        meta = nodes[from]
        from_package = meta[:package]
        next [] if from_package.nil? || meta[:type] == :package

        @graph.edge_records(from, type: meta[:type]).filter_map do |edge|
          undeclared_entry(from, meta, from_package, edge, nodes, declared)
        end
      end
      entries.uniq.sort_by { |e| [e[:from], e[:to], e[:via]] }
    end

    # package identifier => Set of package identifiers it declares as
    # dependencies, read from that package unit's own `:package_dependency`
    # edges. A root package (`.`) declaring nothing is just another entry
    # with an empty Set, no special-cased root handling.
    #
    # @param nodes [Hash]
    # @return [Hash{String => Set<String>}]
    def package_declarations(nodes)
      nodes.each_with_object({}) do |(identifier, meta), declared|
        next unless meta[:type] == :package

        declared[identifier] = @graph.dependencies_of(identifier, via: :package_dependency).to_set
      end
    end

    # @return [Hash, nil] the report entry, or nil when the edge stays inside declared boundaries
    def undeclared_entry(from, from_meta, from_package, edge, nodes, declared)
      to = edge[:target]
      to_meta = nodes[to]
      to_package = to_meta && to_meta[:package]
      return nil if to_package.nil? || to_package == from_package

      declared_deps = declared[from_package] || Set.new
      return nil if declared_deps.include?(to_package)

      {
        from: from, from_type: from_meta[:type], to: to, to_type: to_meta[:type], via: edge[:via].to_s,
        from_package: from_package, to_package: to_package
      }
    end

    # ──────────────────────────────────────────────────────────────────────
    # Cycle Detection (Three-Color DFS)
    # ──────────────────────────────────────────────────────────────────────

    # Detects all cycles using iterative DFS with white/gray/black coloring.
    #
    # - White (unvisited): node has not been seen
    # - Gray (in-progress): node is on the current DFS stack
    # - Black (complete): node and all its descendants are fully explored
    #
    # When we encounter a gray node, we've found a cycle. We extract it
    # from the path stack.
    #
    # @return [Array<Array<String>>] Detected cycles
    def detect_cycles
      nodes = graph_nodes
      @cycle_limit_reached = false
      return [] if nodes.empty?

      init_indexed_graph
      color = Array.new(@indexed_ids.size, 0)
      path_pos = Array.new(@indexed_ids.size, -1)
      found_cycles = []
      seen = Set.new

      catch(:cycle_limit) do
        @sorted_node_count.times do |start_idx|
          next unless color[start_idx].zero?

          dfs_cycles_from(start_idx, color, path_pos, found_cycles, seen)
        end
      end

      # Deterministic without a final sort: the DFS starts from a sorted
      # node list, so cycles are discovered in the same order every run.
      found_cycles
    end

    # Iterative three-color DFS from +start_idx+ using integer node indices.
    # Non-negative stack entries mean `:enter`, bitwise-inverted (`~idx`) mean
    # `:exit`, avoiding per-edge 2-element array allocations.
    def dfs_cycles_from(start_idx, color, path_pos, found_cycles, seen)
      stack = [start_idx]
      path = []
      adj = @indexed_adjacency

      while (entry = stack.pop)
        if entry.negative?
          node_idx = ~entry
          color[node_idx] = 2
          path_pos[node_idx] = -1
          path.pop
          next
        end

        next unless color[entry].zero?

        color[entry] = 1
        path_pos[entry] = path.size
        path << entry
        stack << ~entry

        neighbors = adj[entry] || neighbors_for_index(entry)
        i = 0
        len = neighbors.size
        while i < len
          nb = neighbors[i]
          i += 1
          state = color[nb]
          if state.nil? || state.zero?
            color[nb] = 0 if state.nil?
            stack << nb
          elsif state == 1
            collect_indexed_cycle(path, path_pos[nb], nb, found_cycles, seen)
          end
        end
      end
    end

    def collect_indexed_cycle(path, start_pos, cycle_start_idx, found_cycles, seen)
      return if start_pos.nil? || start_pos.negative?

      len = path.size - start_pos
      if @cycle_max_length && len > @cycle_max_length
        @cycle_limit_reached = true
        return
      end

      cycle, min_i = build_indexed_cycle(path, start_pos, len, cycle_start_idx)
      signature = digest_rotated_cycle(cycle, len, min_i)
      return if seen.include?(signature)

      seen.add(signature)
      found_cycles << cycle
      return unless @cycle_limit && found_cycles.size >= @cycle_limit

      @cycle_limit_reached = true
      throw :cycle_limit
    end

    def build_indexed_cycle(path, start_pos, len, cycle_start_idx)
      ids = @indexed_ids
      cycle = Array.new(len + 1)
      min_i = 0
      min_str = ids[path[start_pos]]
      cycle[0] = min_str
      i = 1
      while i < len
        str = ids[path[start_pos + i]]
        cycle[i] = str
        if str < min_str
          min_str = str
          min_i = i
        end
        i += 1
      end
      cycle[len] = ids[cycle_start_idx]
      [cycle, min_i]
    end

    def digest_rotated_cycle(cycle, len, min_i)
      sha = Digest::SHA256.new
      sha << cycle[min_i, len - min_i].join('->')
      if min_i.positive?
        sha << '->'
        sha << cycle[0, min_i].join('->')
      end
      sha.hexdigest
    end

    # Record the cycle closed by a back-edge to +cycle_start+.
    #
    # Skips a cycle longer than the length cap and one already recorded under
    # another rotation. Throws +:cycle_limit+ once the count cap is full,
    # which ends the whole scan in {#detect_cycles}.
    #
    # @param path [Array<String>] Current DFS path
    # @param cycle_start [String] The node that closes the cycle
    # @param found_cycles [Array<Array<String>>] Accumulator
    # @param seen [Set<String>] Signatures already recorded
    # @return [void]
    def collect_cycle(path, cycle_start, found_cycles, seen)
      cycle = extract_cycle_from_path(path, cycle_start, max_length: @cycle_max_length)
      if cycle == :too_long
        @cycle_limit_reached = true
        return
      end
      return unless cycle

      signature = normalize_cycle_signature(cycle)
      return if seen.include?(signature)

      seen.add(signature)
      found_cycles << cycle
      return unless @cycle_limit && found_cycles.size >= @cycle_limit

      @cycle_limit_reached = true
      throw :cycle_limit
    end

    # Extracts a cycle from the current DFS path when a back-edge to
    # +cycle_start+ is found.
    #
    # The length check runs on indexes, before the slice: an over-long cycle
    # costs nothing beyond the +index+ lookup that found it.
    #
    # @param path [Array<String>] Current DFS path
    # @param cycle_start [String] The node that closes the cycle
    # @param max_length [Integer, nil] Longest cycle to build, in distinct nodes
    # @return [Array<String>, Symbol, nil] The cycle path ending with cycle_start
    #   repeated; +:too_long+ when it exceeds +max_length+; nil when cycle_start
    #   is not in the path
    def extract_cycle_from_path(path, cycle_start, max_length: nil)
      start_index = path.index(cycle_start)
      return nil unless start_index
      return :too_long if max_length && (path.size - start_index) > max_length

      path[start_index..] + [cycle_start]
    end

    # Normalize a cycle so that duplicate rotations are treated as the same cycle.
    # For example, [A, B, C, A] and [B, C, A, B] are the same cycle.
    #
    # Keyed by digest rather than by the joined path: the set holds one
    # 64-byte key per cycle instead of a string as long as the cycle, so
    # membership stays constant-cost however deep the DFS went.
    #
    # @param cycle [Array<String>] Cycle path with repeated last element
    # @return [String] Canonical hex digest of the rotated loop
    def normalize_cycle_signature(cycle)
      # Remove the trailing repeated element to get the raw loop
      loop_nodes = cycle[0..-2]
      return Digest::SHA256.hexdigest('') if loop_nodes.empty?

      # Rotate so the lexicographically smallest element is first
      min_index = loop_nodes.each_with_index.min_by { |node, _i| node }.last
      Digest::SHA256.hexdigest(loop_nodes.rotate(min_index).join('->'))
    end

    # ──────────────────────────────────────────────────────────────────────
    # Bridge Detection (Sampled Betweenness Centrality)
    # ──────────────────────────────────────────────────────────────────────

    # Generate random pairs of distinct nodes for betweenness sampling.
    #
    # @param node_ids [Array<String>] All node identifiers
    # @param sample_size [Integer] Number of pairs to generate
    # @param rng [Random] Random number generator for reproducibility
    # @return [Array<Array<String>>] Pairs of [source, target]
    def generate_sample_pairs(node_ids, sample_size, rng)
      max_possible = node_ids.size * (node_ids.size - 1)
      effective_sample = [sample_size, max_possible].min

      pairs = Set.new
      attempts = 0
      max_attempts = effective_sample * 3

      while pairs.size < effective_sample && attempts < max_attempts
        a = node_ids[rng.rand(node_ids.size)]
        b = node_ids[rng.rand(node_ids.size)]
        pairs.add([a, b]) unless a == b
        attempts += 1
      end

      pairs.to_a
    end

    def sorted_node_ids
      @sorted_node_ids ||= graph_nodes.keys.sort
    end

    def init_indexed_graph
      return if @indexed_ids

      @indexed_ids = sorted_node_ids.dup
      @sorted_node_count = @indexed_ids.size
      @node_index = {}
      @indexed_ids.each_with_index { |id, idx| @node_index[id] = idx }
      @indexed_adjacency = Array.new(@sorted_node_count)
    end

    def index_for(identifier)
      @node_index[identifier] ||= begin
        idx = @indexed_ids.size
        @indexed_ids << identifier
        idx
      end
    end

    def neighbors_for_index(idx)
      cached = @indexed_adjacency[idx]
      return cached if cached

      @indexed_adjacency[idx] = adjacency[@indexed_ids[idx]].map { |nb| index_for(nb) }
    end

    def generate_sample_index_pairs(node_count, sample_size, rng)
      max_possible = node_count * (node_count - 1)
      effective_sample = [sample_size, max_possible].min

      pairs = {}
      attempts = 0
      max_attempts = effective_sample * 3

      while pairs.size < effective_sample && attempts < max_attempts
        a = rng.rand(node_count)
        b = rng.rand(node_count)
        pairs[(a * node_count) + b] = [a, b] unless a == b
        attempts += 1
      end

      pairs.values
    end

    def accumulate_bridge_scores(pairs, scores)
      init_indexed_graph
      n = @indexed_ids.size
      visited = Array.new(n, 0)
      parent = Array.new(n, -1)
      queue = Array.new(n)
      scratch = []
      stamp = 0

      pairs.each do |src_idx, dst_idx|
        stamp += 1
        next unless bfs_index_path?(src_idx, dst_idx, visited, parent, queue, stamp)

        scratch.clear
        curr = parent[dst_idx]
        while curr != src_idx && curr != -1
          scratch << curr
          curr = parent[curr]
        end
        scratch.reverse_each { |idx| scores[idx] += 1 }
      end
    end

    def bfs_index_path?(src_idx, dst_idx, visited, parent, queue, stamp)
      adj = @indexed_adjacency
      visited[src_idx] = stamp
      parent[src_idx] = -1
      queue[0] = src_idx
      head = 0
      tail = 1

      while head < tail
        curr = queue[head]
        head += 1
        neighbors = adj[curr] || neighbors_for_index(curr)
        i = 0
        len = neighbors.size
        while i < len
          nb = neighbors[i]
          i += 1
          next if visited[nb] == stamp

          visited[nb] = stamp
          parent[nb] = curr
          return true if nb == dst_idx

          queue[tail] = nb
          tail += 1
        end
      end

      false
    end

    # Forward adjacency, resolved once per node per analyzer instance.
    #
    # {#bridges} runs `sample_size` whole-graph traversals, and
    # `DependencyGraph#dependencies_of` sorts and flattens the node's edge
    # buckets on every call, so an uncached BFS re-derived the same adjacency
    # list up to 200 times per node. Populated on demand rather than up front:
    # a traversal that never reaches a node should not pay for it.
    #
    # @return [Hash{String => Array<String>}]
    def adjacency
      @adjacency ||= Hash.new { |cache, identifier| cache[identifier] = @graph.dependencies_of(identifier) }
    end

    # BFS shortest path between two nodes, following forward edges.
    #
    # Carries parent pointers rather than a path per queue entry. The old form
    # allocated a copy of the path so far for every node it enqueued, which on
    # a large graph is a full array per node per traversal; the path is now
    # built once, for the one node that matched.
    #
    # @param source [String] Starting node identifier
    # @param target [String] Target node identifier
    # @return [Array<String>, nil] Shortest path or nil if unreachable
    def bfs_shortest_path(source, target)
      return [source] if source == target

      parents = { source => nil }
      queue = [source]
      head = 0

      while head < queue.size
        current = queue[head]
        head += 1

        adjacency[current].each do |neighbor|
          next if parents.key?(neighbor)

          parents[neighbor] = current
          return path_to(parents, neighbor) if neighbor == target

          queue.push(neighbor)
        end
      end

      nil
    end

    # Walk parent pointers back to the source and reverse.
    #
    # @param parents [Hash{String => String, nil}] node => the node it was reached from
    # @param node [String] the end of the path
    # @return [Array<String>] source-first path ending at +node+
    def path_to(parents, node)
      path = []
      while node
        path << node
        node = parents[node]
      end
      path.reverse
    end
  end
end
