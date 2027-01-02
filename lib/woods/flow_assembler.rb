# frozen_string_literal: true

require 'digest'
require 'json'
require 'set'
require_relative 'ast/parser'
require_relative 'atomic_file'
require_relative 'flow_analysis/operation_extractor'
require_relative 'flow_document'
require_relative 'source_line_map'
require_relative 'unit_file_read'

module Woods
  # Orchestrates execution flow tracing from an entry point through the dependency graph.
  #
  # Given an entry point (e.g., "PostsController#create"), FlowAssembler:
  # 1. Loads the ExtractedUnit JSON from disk
  # 2. Parses its source_code with the AST layer
  # 3. Extracts operations in source line order
  # 4. Recursively expands targets that resolve to other units
  # 5. Detects cycles and respects max_depth
  # 6. Assembles a FlowDocument
  #
  # @example Assembling a flow
  #   assembler = FlowAssembler.new(graph: graph, extracted_dir: "/tmp/woods")
  #   flow = assembler.assemble("PostsController#create", max_depth: 5)
  #   puts flow.to_markdown
  #
  class FlowAssembler
    # How many entries each per-instance memo holds before the oldest is
    # dropped. One assembler serves a whole precompute run (every controller,
    # every action), so an unbounded memo would hold the source and the parsed
    # AST of every unit the run ever reached. A thousand covers the shared
    # services a large app's flows keep landing on without pinning the whole
    # index in memory.
    MEMO_LIMIT = 1_000

    # Maximum distinct method ports expanded per unit within one flow, keeping
    # method-scoped expansion bounded on classes with many helper calls.
    MAX_METHODS_PER_UNIT = 32

    # Node types whose children are statements run in turn.
    STATEMENT_LISTS = %i[program begin class module].freeze
    private_constant :STATEMENT_LISTS

    # A call target that can name a unit: a constant, or a `::`-joined
    # constant chain. A lowercase receiver is a local, a method, or an ivar;
    # resolving it by name matched FactoryBot factories (`widget`, `order`),
    # whose identifiers are the factory names.
    CONSTANT_RECEIVER = /\A(?:::)?[A-Z]\w*+(?:::[A-Z]\w*+)*+\z/

    # `Const.new` as a call target is an instance of Const, so it names the
    # same unit as the bare constant.
    INSTANCE_CALL_SUFFIX = '.new'

    # Unit types that exist only for the test suite. Application code never
    # calls one, so they are never flow callees.
    SPEC_ONLY_TYPES = %w[factory test_mapping].freeze

    # Where a booted precompute publishes its top-level constant verdicts
    # ({.top_level_constants}), relative to the index payload. A reader without
    # Rails (the MCP server's `trace_flow`) reads them back from here, so a flow
    # it assembles on demand reaches the same ambiguity verdicts as a
    # precomputed one.
    TOP_LEVEL_CONSTANTS_PATH = File.join('flows', 'top_level_constants.json')

    # A single-segment constant name: the only kind of target that resolves
    # by short-name suffix, so the only kind a top-level constant can shadow.
    SINGLE_SEGMENT = /\A[A-Z]\w*+\z/

    # The method an enqueued job runs, whichever enqueue method
    # (`perform_later`, `perform_async`, `perform_in`, `perform_at`) the
    # `:async` operation recorded.
    JOB_ENTRY_METHOD = 'perform'

    # Delivery methods on a mail message. `Mailer.action.deliver_later` runs
    # the mailer's +action+, in another process for the `_later` forms.
    DELIVERY_METHODS = %w[deliver_later deliver_later! deliver_now deliver_now! deliver].freeze

    # The `Mailer.action` receiver of a delivery.
    MAILER_ACTION = /\A(?<mailer>(?:::)?[A-Z]\w*+(?:::[A-Z]\w*+)*+)\.(?<action>[a-z_]\w*+)\z/

    # The callback types Rails runs for each persistence event, in the order
    # it runs them (W-5, #755). Commit callbacks carry the event in their
    # published `conditions.on`; one without `on` runs for every event.
    EVENT_CHAINS = {
      'create' => %w[before_validation after_validation before_save around_save before_create around_create
                     after_create after_save before_commit after_commit after_rollback],
      'update' => %w[before_validation after_validation before_save around_save before_update around_update
                     after_update after_save before_commit after_commit after_rollback],
      'destroy' => %w[before_destroy around_destroy after_destroy before_commit after_commit after_rollback]
    }.freeze

    # A model callback event entry point: `Post@create` (every callback a
    # create runs), `Post@after_commit(create)` (one callback type for one
    # event) or `Post@after_commit` (one type, every event).
    MODEL_EVENT = /\A(?<unit>(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*)@(?:(?<event>create|update|destroy)|
                    (?<type>[a-z][a-z_]*)(?:\((?<scoped>create|update|destroy)\))?)\z/x

    # @param entry_point [String]
    # @return [Array(String, String, String), nil] unit, callback type (or
    #   nil for a whole event) and event (or nil for every event), or nil
    #   when +entry_point+ is not a model event entry
    def self.model_event(entry_point)
      match = MODEL_EVENT.match(entry_point.to_s)
      return nil unless match

      [match[:unit], match[:type], match[:event] || match[:scoped]]
    end

    # The short names in +names+ that this process already defines as
    # top-level constants (#967).
    #
    # Only a booted precompute asks: it is the one process whose constants are
    # the application's. A name counts when `Object` defines it itself
    # (`const_defined?(name, false)`) and not only as a pending autoload, so
    # the check never loads a constant to decide.
    #
    # @param names [Enumerable<String>] candidate short names
    # @param namespace [Module] the root namespace, `Object` outside specs
    # @return [Array<String>] the defined names, sorted and unique
    def self.top_level_constants(names, namespace: Object)
      names.map(&:to_s).grep(SINGLE_SEGMENT).uniq.select do |name|
        namespace.const_defined?(name, false) && !namespace.autoload?(name, false)
      end.sort
    end

    # The published form of {.top_level_constants}: one sorted list under
    # its own key, so the artifact can grow without changing shape.
    #
    # @param names [Array<String>]
    # @return [Hash{String => Array<String>}]
    def self.publishable_top_level_constants(names)
      { 'top_level_constants' => names }
    end

    # @param document [Object] a parsed {TOP_LEVEL_CONSTANTS_PATH} artifact
    # @return [Array<String>, nil] its names, or nil when it is malformed
    def self.published_names(document)
      names = document.is_a?(Hash) ? document['top_level_constants'] : nil
      names if names.is_a?(Array) && names.all?(String)
    end

    # @param graph [DependencyGraph] The dependency graph for resolving targets
    # @param extracted_dir [String] Directory containing extracted unit JSON files
    # @param top_level_constants [Enumerable<String>, nil] short names a booted
    #   precompute found defined at the top level ({.top_level_constants}).
    #   Nil reads the verdicts the index published at
    #   {TOP_LEVEL_CONSTANTS_PATH}; an index without them has no verdicts, and
    #   every unique suffix match resolves as before.
    def initialize(graph:, extracted_dir:, top_level_constants: nil)
      @graph = graph
      @extracted_dir = extracted_dir
      @top_level_constants = top_level_constants&.to_set(&:to_s)
      @parser = Ast::Parser.new
      @operation_extractor = FlowAnalysis::OperationExtractor.new
      @body_extractor = FlowAnalysis::OperationExtractor.new(super_calls: true)
      @resolved_targets = {}
      @unit_cache = {}
      @ast_cache = {}
      @method_node_cache = {}
      @definitions_cache = {}
      @line_starts_cache = {}
    end

    # Assemble an execution flow from the given entry point.
    #
    # @param entry_point [String] Unit identifier, optionally with #method_name
    # @param max_depth [Integer] Maximum recursion depth
    # @return [FlowDocument] The assembled flow document
    # @raise [IOError] when a unit the flow reaches cannot be read safely: a
    #   flow that cannot trust a unit is refused, never published shorter
    def assemble(entry_point, max_depth: 5)
      event_entry = self.class.model_event(entry_point)
      return assemble_model_event(entry_point, *event_entry, max_depth: max_depth) if event_entry

      visited = Set.new
      steps = []

      expand(entry_point, steps, visited, depth: 0, max_depth: max_depth)

      route = extract_route(entry_point)

      FlowDocument.new(
        entry_point: entry_point,
        route: route,
        max_depth: max_depth,
        steps: steps
      )
    end

    private

    # A model callback event (W-5): one `model_event` step listing the
    # callbacks the event runs, in chain order, then each callback the model
    # defines expanded as its own `Model#method` step. Framework callbacks
    # (autosave, counter caches) and procs are listed but not expanded, and
    # say so; receiverless calls inside a callback stay as the operation
    # extractor labels them.
    #
    # @param entry_point [String]
    # @param unit_id [String]
    # @param type [String, nil]
    # @param event [String, nil]
    # @param max_depth [Integer]
    # @return [FlowDocument]
    def assemble_model_event(entry_point, unit_id, type, event, max_depth:)
      unit = load_unit(unit_id)
      callbacks = unit && unit[:type].to_s == 'model' ? event_callbacks(unit, type, event) : []
      steps = []
      unless callbacks.empty?
        operations = callbacks.map { |callback| callback_operation(unit_id, unit, callback) }
        steps << { unit: entry_point, type: 'model_event', file_path: unit[:file_path], operations: operations }
        expand_callbacks(unit_id, operations, steps, max_depth)
      end

      FlowDocument.new(entry_point: entry_point, route: nil, max_depth: max_depth, steps: steps)
    end

    # Each defined callback registration gets its own top-level step in chain
    # order, even when the same method is registered on multiple hooks or a
    # model declares more than {MAX_METHODS_PER_UNIT} callbacks. Deduplication
    # and the per-unit method cap still govern recursive calls reached from
    # inside those callbacks, and `path` still detects genuine cycles.
    def expand_callbacks(unit_id, operations, steps, max_depth)
      visited = Set.new
      operations.each do |operation|
        next if operation[:unexpanded]

        owner = operation[:defined_in] || unit_id
        expand(
          "#{owner}##{operation[:method]}",
          steps, visited,
          depth: 1, max_depth: max_depth, explicit_entry: true
        )
      end
    end

    # @return [Array<Hash>] the published callbacks the entry selects, in the
    #   order Rails runs them
    def event_callbacks(unit, type, event)
      callbacks = Array((unit[:metadata] || {})[:callbacks]).grep(Hash)
      chain = event ? EVENT_CHAINS.fetch(event) : nil
      selected = callbacks.select do |callback|
        callback_type = callback[:type].to_s
        next false if type && callback_type != type
        next false if chain && !chain.include?(callback_type)

        on = Array((callback[:conditions] || {})[:on]).map(&:to_s)
        event.nil? || on.empty? || on.include?(event)
      end
      if chain
        selected.each_with_index.sort_by do |callback, index|
          [chain.index(callback[:type].to_s), index]
        end.map(&:first)
      else
        selected
      end
    end

    def callback_operation(unit_id, unit, callback)
      name = callback[:filter].to_s
      operation = { type: :callback, callback: callback[:type].to_s, target: unit_id, method: name, line: nil,
                    conditions: stringify(callback[:conditions] || {}) }
      owner = name.match?(/\A\w+[?!]?\z/) && callback_owner(unit_id, unit, name)
      operation[:unexpanded] = 'not defined in the unit' unless owner
      operation[:defined_in] = owner if owner && owner != unit_id
      operation
    end

    # Where a callback method is defined: the model itself, or a concern it
    # inlines (`metadata.inlined_concerns`). A model's `source_code` carries
    # its concerns only as comment blocks, so their methods are read from the
    # concern units.
    #
    # @return [String, nil] the defining unit's identifier, or nil (a gem's or
    #   Rails' own callback, or a proc)
    def callback_owner(unit_id, unit, name)
      return unit_id if method_node(unit_id, unit[:source_code].to_s, name)

      Array((unit[:metadata] || {})[:inlined_concerns]).map(&:to_s).find do |concern_id|
        concern = load_unit(concern_id)
        concern && method_node(concern_id, concern[:source_code].to_s, name)
      end
    end

    def stringify(hash)
      hash.to_h { |key, value| [key.to_s, value] }
    end

    # Recursively expand a unit into flow steps.
    #
    # A cycle is a re-encounter on the CURRENT recursion path (tracked in
    # +path+, popped on exit — the gray set of a DFS). A unit already
    # expanded via a sibling branch (a DAG diamond: two services calling
    # the same model) is plain dedup, not a cycle — it is skipped silently
    # rather than mislabeled with a cycle marker.
    #
    # @param identifier [String] Unit identifier (may include #method)
    # @param steps [Array<Hash>] Accumulator for step hashes
    # @param visited [Set<String>] Already-expanded unit identifiers (dedup)
    # @param depth [Integer] Current recursion depth
    # @param max_depth [Integer] Maximum recursion depth
    # @param path [Set<String>] Identifiers on the current recursion path
    # @param method_name [String, nil] The method the caller actually invoked
    #   (from the triggering operation's `op[:method]`), for callers that
    #   resolve to a bare unit id and so cannot encode it in +identifier+
    #   itself. `identifier`'s own `#method` suffix (entry points) wins when
    #   both are present.
    # @param explicit_entry [Boolean] true for explicit callback registrations
    #   in {#expand_callbacks} so deduplication and {MAX_METHODS_PER_UNIT} apply
    #   to recursive calls without dropping registered callback steps.
    def expand(identifier, steps, visited, depth:, max_depth:, path: Set.new, method_name: nil, explicit_entry: false)
      return if depth > max_depth

      # Parse identifier into unit name and optional method
      unit_id, parsed_method = parse_identifier(identifier)
      method_name = parsed_method || method_name
      visit_key = [unit_id, method_name]

      if on_path?(path, unit_id, method_name)
        # Genuine cycle — the unit/method is an ancestor of itself on this path.
        steps << {
          unit: unit_id,
          type: 'cycle',
          operations: [{ type: :cycle, target: unit_id, line: nil }]
        }
        return
      end

      # Already expanded through another branch — dedup, not a cycle.
      return if !explicit_entry && already_visited?(visited, unit_id, method_name)

      visited.add(visit_key) unless explicit_entry
      path.add(visit_key)

      begin
        # Load the unit data from disk
        unit_data = load_unit(unit_id)
        return unless unit_data

        source_code = unit_data[:source_code]
        return unless source_code && !source_code.empty?

        metadata = unit_data[:metadata] || {}
        unit_type = unit_data[:type]&.to_s
        file_path = unit_data[:file_path]

        # Extract operations from the relevant method
        operations = extract_operations(unit_id, source_code, method_name, metadata, unit_type)

        step = {
          unit: identifier,
          type: unit_type,
          file_path: file_path,
          operations: operations
        }

        steps << step

        # Recursively expand targets that resolve to known units
        operations.each do |op|
          expand_operation(op, identifier, steps, visited, depth: depth, max_depth: max_depth, path: path)
        end
      ensure
        # Pop on every exit (including the early returns above) — a unit
        # left on the path would make sibling branches report false cycles.
        path.delete(visit_key)
      end
    end

    def on_path?(path, unit_id, method_name)
      return path.any? { |(id, _)| id == unit_id } if method_name.nil?

      path.include?([unit_id, method_name]) || path.include?([unit_id, nil])
    end

    def already_visited?(visited, unit_id, method_name)
      return true if visited.include?([unit_id, method_name]) || visited.include?([unit_id, nil])

      !method_name.nil? && visited.count { |(id, _)| id == unit_id } >= MAX_METHODS_PER_UNIT
    end

    # Extract operations from source code for a specific method — or, when no
    # method is named, from the entire source.
    #
    # A named method the unit does not define locally (inherited, dynamically
    # defined, metaprogrammed) yields no operations. It used to fall back to
    # the whole unit, which reported every other method's operations as the
    # called method's; a flow that says nothing is honest, one that lists
    # unrelated side effects is not (F5).
    #
    # A method the unit records in `metadata[:action_sources]` (a controller
    # action) runs the body Ruby dispatches, read by {#recorded_operations}.
    # The before filters still come from this unit.
    def extract_operations(unit_id, source_code, method_name, metadata, unit_type)
      operations = []

      # For controllers, prepend before_action callbacks
      prepend_callbacks(operations, metadata, method_name) if unit_type == 'controller'

      source = method_name && action_source(metadata, method_name)
      return operations.concat(recorded_operations(unit_id, source_code, method_name, source)) if source

      scope_node = method_name ? method_node(unit_id, source_code, method_name) : parsed_source(unit_id, source_code)
      operations.concat(locate(@operation_extractor.extract(scope_node), load_unit(unit_id))) if scope_node

      operations
    end

    # @return [Hash, nil] the action source the unit records for +method_name+
    def action_source(metadata, method_name)
      sources = metadata[:action_sources]
      return nil unless sources.is_a?(Hash)

      source = sources[method_name.to_sym] || sources[method_name.to_s]
      source.is_a?(Hash) ? source : nil
    end

    # The operations of the body Ruby dispatches for a recorded action, read
    # from the unit the extractor resolved it to (+defined_in+):
    #
    # - another unit (a concern, a prepended module, a base controller): that
    #   unit's definition, even when this unit defines the action too;
    # - this unit: the definition on the recorded line, so the later of two
    #   definitions of one name wins, as it does in Ruby;
    # - no indexed unit: no body, rather than a local definition Ruby skips.
    #
    # A body that calls `super` continues, at the `super` call, into the
    # definition the extractor recorded Ruby reaching from it (+super_source+,
    # one hop, read by the same rules). Without that record (an index written
    # before it, or a next definition no indexed unit holds) the flow stops
    # at the call and shows it as an unresolved `super` ({#unfollowed_super}),
    # never a guessed body.
    #
    # @param unit_id [String] the entry unit
    # @param source_code [String] its source
    # @param method_name [String]
    # @param source [Hash] its `action_sources` entry
    # @return [Array<Hash>] located operations
    def recorded_operations(unit_id, source_code, method_name, source)
      body = recorded_body(unit_id, source_code, method_name, source)
      return [] unless body

      next_source = source[:super_source] || source['super_source']
      following = next_source.is_a?(Hash) && recorded_body(unit_id, source_code, method_name, next_source)
      body_operations(*body, following ? body_operations(*following, nil) : nil)
    end

    # @return [Array(Ast::Node, Hash), nil] the definition an action source
    #   names and the unit holding it, or nil when no indexed unit holds it
    def recorded_body(unit_id, source_code, method_name, source)
      defined_in = source[:defined_in] || source['defined_in']
      return nil if defined_in.nil?

      holder = load_unit(defined_in)
      holder_source = defined_in == unit_id ? source_code : holder && holder[:source_code]
      return nil if holder.nil? || holder_source.nil? || holder_source.empty?

      node = recorded_node(defined_in, holder_source, holder, method_name, source)
      node && [node, holder]
    end

    # A body's operations with, at each `super` call, +continuation+ (the
    # next body's operations) or, without one, {#unfollowed_super}. Each
    # call is replaced where the extractor met it, so the continuation sits
    # inside the branch or transaction that holds the call, and in statement
    # order among operations on the same line.
    #
    # @return [Array<Hash>] located operations
    def body_operations(node, holder, continuation)
      continue_at_super(locate(@body_extractor.extract(node), holder), continuation, holder)
    end

    # @return [Array<Hash>] +operations+ with each `:super_call` marker replaced
    def continue_at_super(operations, continuation, holder)
      operations.flat_map do |operation|
        if operation[:type] == :super_call
          next continuation ? Marshal.load(Marshal.dump(continuation)) : [unfollowed_super(operation[:line], holder)]
        end

        FlowAnalysis::OperationExtractor::NESTED_KEYS.each do |key|
          operation[key] = continue_at_super(operation[key], continuation, holder) if operation[key]
        end
        [operation]
      end
    end

    # A `super` call the flow does not follow, in the vocabulary of a call it
    # cannot resolve.
    #
    # @return [Hash]
    def unfollowed_super(line, holder)
      { type: :dynamic_dispatch, target: nil, method: 'super', args_hint: [], line: line, file: holder[:file_path] }
    end

    # The definition of +method_name+ Ruby compiled for +source+, an
    # `action_sources` entry naming the holder's +line+ and the +owner+:
    #
    # - With a recorded +column+, the byte column at which the compiled
    #   `def` starts on that line: the definition on the line starting
    #   there, even a lone one. None when no definition starts there, or
    #   when the column is nil (no `def` compiled the body).
    # - Without one (an index written before it), a lone definition on the
    #   line. Of several, those +owner+'s body holds (all of them when it
    #   holds none), and of those the last only when they are statements of
    #   one list, since a later definition replaces an earlier one, even on
    #   one line. In any other arrangement, as in exclusive branches of an
    #   `if`, none: which one Ruby installed depends on the branch taken.
    # - Without a recorded line, or with one definition only and no column,
    #   that one.
    #
    # @return [Ast::Node, nil]
    def recorded_node(unit_id, source_code, holder, method_name, source)
      line = source[:line] || source['line']
      column_recorded = source.key?(:column) || source.key?('column')
      definitions = definitions(unit_id, source_code, method_name)
      return definitions.first&.first if line.nil? || (definitions.one? && !column_recorded)

      map = (holder[:metadata] || {})[:source_line_map]
      on_line = definitions.select { |(node, _)| SourceLineMap.translate(map, node.line) == line }
      if column_recorded && on_line.all? { |(node, _)| node.start_byte }
        column = source.key?(:column) ? source[:column] : source['column']
        return column && on_line.find { |(node, _)| line_column(unit_id, source_code, node) == column }&.first
      end

      owned = on_line.select { |(_, holder_owner)| holder_owner == (source[:owner] || source['owner']).to_s }
      candidates = owned.empty? ? on_line : owned
      candidates.last.first if candidates.one? || one_statement_list?(candidates)
    end

    # @param candidates [Array<Array(Ast::Node, String, Ast::Node)>] definitions with their parent nodes
    # @return [Boolean] true when every definition is a statement of one
    #   list, so each runs and the later replaces the earlier
    def one_statement_list?(candidates)
      list = candidates.first&.last
      !list.nil? && STATEMENT_LISTS.include?(list.type) && candidates.all? { |(_, _, parent)| parent.equal?(list) }
    end

    # @param node [Ast::Node] a definition with a start byte
    # @return [Integer] the byte column of its line at which it starts
    def line_column(unit_id, source_code, node)
      starts = memoize(@line_starts_cache, unit_id) do
        source_code.each_line.with_object([0]) { |text, offsets| offsets << (offsets.last + text.bytesize) }
      end
      node.start_byte - starts[node.line - 1]
    end

    # Instance-method definitions of +method_name+ in the unit, in source
    # order, each with the qualified name of the class or module whose body
    # holds it and the node that holds it. A `class << self` body holds no
    # instance methods.
    #
    # @return [Array<Array(Ast::Node, String, Ast::Node)>]
    def definitions(unit_id, source_code, method_name)
      index = memoize(@definitions_cache, unit_id) do
        collect_definitions(parsed_source(unit_id, source_code), [], []).group_by { |(node, _)| node.method_name }
      end
      index.fetch(method_name.to_s, [])
    end

    # Walks +node+ (held by +parent+) in source order. A definition's own
    # body is not entered.
    #
    # @return [Array<Array(Ast::Node, String, Ast::Node)>] +found+
    def collect_definitions(node, namespace, found, parent = nil)
      case node.type
      when :def then return found << [node, namespace.join('::'), parent]
      when :sclass then return found
      when :class, :module then namespace += [node.method_name]
      end
      Array(node.children).each do |child|
        collect_definitions(child, namespace, found, node) if child.is_a?(Ast::Node)
      end
      found
    end

    # Report each operation at its line in the file +unit_data+ was read
    # from, not in the annotated `source_code` the AST was parsed from, and
    # name that file. Nested operations are relocated with their parents.
    #
    # @param operations [Array<Hash>] operations parsed from +unit_data+
    # @param unit_data [Hash] the unit whose source was parsed
    # @return [Array<Hash>] +operations+, relocated in place
    def locate(operations, unit_data)
      map = (unit_data[:metadata] || {})[:source_line_map]
      file = unit_data[:file_path]
      FlowAnalysis::OperationExtractor.relocate(operations) { |line| [SourceLineMap.translate(map, line), file] }
    end

    # The unit's whole parsed source, parsed once per assembler instance.
    #
    # A unit reached from several controllers used to be re-parsed once per
    # action of every controller that reached it, and Prism dominates the
    # flow run's cost on a large app.
    #
    # @param unit_id [String] cache key; a unit's source is fixed for a run
    # @param source_code [String] the unit's source
    # @return [Ast::Node] root node
    def parsed_source(unit_id, source_code)
      memoize(@ast_cache, unit_id) { @parser.parse(source_code) }
    end

    # The `def` or `def self.` node for +method_name+, from a per-unit index
    # built off the memoized parse.
    #
    # First definition wins for a name defined more than once, matching
    # {Ast::MethodExtractor#extract_method}'s first-match lookup. An instance
    # method wins over a class method of the same name: the common
    # `def self.call(*args) = new(*args).call` shape does its work in the
    # instance method, and the unit is expanded only once per flow. A class
    # method with no instance twin used to fall through to the whole unit (F5).
    #
    # @param unit_id [String] cache key
    # @param source_code [String] the unit's source
    # @param method_name [String, nil] the method the caller invoked
    # @return [Ast::Node, nil] nil when no method was named, or the unit does
    #   not define one by that name
    def method_node(unit_id, source_code, method_name)
      return nil unless method_name

      nodes = memoize(@method_node_cache, unit_id) do
        root = parsed_source(unit_id, source_code)
        (root.find_all(:def) + root.find_all(:defs)).each_with_object({}) do |node, index|
          index[node.method_name] ||= node
        end
      end

      nodes[method_name.to_s]
    end

    # Read +key+ from +cache+, computing and storing it on a miss.
    #
    # Least-recently-used, using the fact that a Ruby Hash iterates in
    # insertion order: a hit re-inserts the key at the young end, and
    # +Hash#shift+ drops the old end once the cache is over {MEMO_LIMIT}.
    # A nil value is a real answer (most call targets are not units) and is
    # cached like any other.
    #
    # @param cache [Hash]
    # @param key [Object]
    # @return [Object] the cached or freshly computed value
    def memoize(cache, key)
      return cache[key] = cache.delete(key) if cache.key?(key)

      value = yield
      cache[key] = value
      cache.shift while cache.size > MEMO_LIMIT
      value
    end

    # Prepend before_action callbacks from controller metadata.
    #
    # Handles two metadata formats:
    # - metadata[:callbacks] with :name key (legacy/test format)
    # - metadata[:filters] with :filter key (ControllerExtractor format)
    def prepend_callbacks(operations, metadata, method_name)
      callbacks = metadata[:callbacks] || metadata[:filters]
      return unless callbacks.is_a?(Array)

      callbacks.each do |cb|
        cb_kind = cb[:kind]&.to_s
        next unless cb_kind == 'before'

        # Handle both :name (callbacks format) and :filter (controller filters format)
        cb_name = cb[:name] || cb[:filter]
        next unless cb_name

        # Check if callback applies to this action (via :only/:except)
        only = cb[:only]
        except = cb[:except]

        next if only.is_a?(Array) && method_name && !only.map(&:to_s).include?(method_name.to_s)

        next if except.is_a?(Array) && method_name && except.map(&:to_s).include?(method_name.to_s)

        # The declaration site the extractor recorded, or nil when it could
        # not be known; it is a line of the declaring file, not of this
        # unit's annotated source, so it is not translated.
        operations << {
          type: :call,
          target: nil,
          method: cb_name.to_s,
          line: cb[:line],
          file: cb[:file]
        }
      end
    end

    # Recursively expand an operation's target if it resolves to a known unit.
    #
    # `op[:method]` is threaded into the recursive {#expand} call so the
    # callee is scoped to the method actually invoked, not its whole source.
    # When {#resolve_target} answers with an ambiguity marker (several
    # namespaces share the target's short name) this does not recurse at
    # all — it mutates +op+ in place with `:ambiguous_candidates` so the
    # unresolved call is still visible in the flow output, naming every
    # candidate instead of silently expanding whichever one the graph's
    # suffix index happened to pick.
    #
    # @param op [Hash] The operation to potentially expand
    # @param current_unit [String] The identifier of the unit containing this operation
    # @param steps [Array<Hash>] Accumulator for step hashes
    # @param visited [Set<String>] Visited unit identifiers for cycle detection
    # @param depth [Integer] Current recursion depth
    # @param max_depth [Integer] Maximum recursion depth
    def expand_operation(op, current_unit, steps, visited, depth:, max_depth:, path: Set.new)
      case op[:type]
      when :call, :async
        target = op[:target]
        return unless target

        if (action = mailer_action(op))
          op[:mailer_action] = action
          return expand(action, steps, visited, depth: depth + 1, max_depth: max_depth, path: path)
        end

        resolution = resolve_target(target)
        return unless resolution

        if resolution.is_a?(Hash)
          # Several namespaces share this short name (Tier 1 suffix match) —
          # record which ones rather than silently expanding whichever the
          # graph's deterministic-but-arbitrary suffix index picked.
          op[:ambiguous_candidates] = resolution[:candidates]
          return
        end

        expand(
          resolution, steps, visited,
          depth: depth + 1, max_depth: max_depth, path: path,
          method_name: op[:type] == :async ? JOB_ENTRY_METHOD : op[:method]
        )
      when :transaction
        (op[:nested] || []).each do |nested_op|
          expand_operation(nested_op, current_unit, steps, visited, depth: depth, max_depth: max_depth, path: path)
        end
      when :conditional
        ((op[:then_ops] || []) + (op[:else_ops] || [])).each do |branch_op|
          expand_operation(branch_op, current_unit, steps, visited, depth: depth, max_depth: max_depth, path: path)
        end
      end
    end

    # A mail delivery (`MailingListMailer.new_post(user).deliver_later`)
    # continues into the mailer action it runs, named on the operation as
    # `mailer_action` so a reader need not parse the receiver text. Anything
    # but an indexed mailer is left to the ordinary call path.
    #
    # @param op [Hash] a call operation
    # @return [String, nil] `Mailer#action`, or nil when +op+ delivers no indexed mailer
    def mailer_action(op)
      return nil unless op[:type] == :call && DELIVERY_METHODS.include?(op[:method].to_s)

      match = MAILER_ACTION.match(op[:target].to_s)
      mailer = match && resolve_target(match[:mailer])
      return nil unless mailer.is_a?(String) && load_unit(mailer)&.dig(:type).to_s == 'mailer'

      "#{mailer}##{match[:action]}"
    end

    # Resolve a call target to a unit identifier using graph-wide lookup.
    #
    # Uses node existence checks rather than dependency edges, because
    # dependency edges are structural (associations, includes) and don't
    # represent actual call relationships in execution flows.
    #
    # Tier 1: Graph-wide lookup — checks if the node exists anywhere in the graph,
    #          including suffix matching for unqualified class names.
    # Tier 2: Disk fallback — attempts to load the unit JSON from disk, covering
    #          units that exist in the index but were not loaded into the graph.
    #
    # A rooted target (`::Billing::Invoice`) names its constant from the top
    # level, so it matches that exact identifier in either tier and never a
    # suffix. This is a static approximation of Ruby's constant lookup, not
    # lexical resolution: an unrooted name still resolves by unique suffix
    # whatever the caller's nesting.
    #
    # @param target [String] The call target name to resolve
    # @return [String, Hash, nil] see {#compute_resolved_target}
    # Memoized per assembler instance, and negative results are cached too
    # (`nil` is a real answer — most call targets are not units). Resolution
    # used to run a linear suffix scan over every graph node *and*, on a miss,
    # a set of disk globs, once per operation encountered. A flow touching a
    # few hundred operations on a host with tens of thousands of nodes paid
    # that every time, including for the same target repeatedly. The memo key
    # carries the rooted flag beside the bare name, so `::Invoice` and
    # `Invoice` never share an answer.
    def resolve_target(target)
      name = target.delete_suffix(INSTANCE_CALL_SUFFIX)
      rooted = name.start_with?('::')
      key = [name.delete_prefix('::'), rooted]
      return @resolved_targets[key] if @resolved_targets.key?(key)

      @resolved_targets[key] = compute_resolved_target(*key, constant: name.match?(CONSTANT_RECEIVER))
    end

    # @param name [String] the target without a leading `::` or `.new`
    # @param rooted [Boolean] whether the call spelled a leading `::`
    # @param constant [Boolean] whether the target is a constant reference
    # @return [String, Hash, nil] a resolved unit identifier; a
    #   `{ ambiguous: true, candidates: }` marker when several namespaces
    #   share +name+, or a top-level constant shares it with one app unit;
    #   or nil when nothing resolves
    def compute_resolved_target(name, rooted, constant:)
      return nil unless constant
      return exact_target(name) if rooted

      # Tier 1: Graph-wide lookup
      return callee(name) if @graph.node_exists?(name)

      suffix_matches = @graph.find_all_by_suffix(name)
      return { ambiguous: true, candidates: suffix_matches } if suffix_matches.size > 1
      return shadowed_suffix_match(name, suffix_matches.first) if suffix_matches.size == 1

      # Tier 2: Disk fallback (unit JSON exists but isn't in the graph)
      callee(name) if load_unit(name)
    end

    # A rooted name's exact identifier, from the graph or from disk: the
    # same reading `SourceReferences::Registry` gives a `::`-rooted
    # reference.
    #
    # @param name [String] the target without its leading `::`
    # @return [String, nil]
    def exact_target(name)
      callee(name) if @graph.node_exists?(name) || load_unit(name)
    end

    # A unique suffix match, unless the precompute found a top-level constant
    # of the same single-segment name (#967): `I18n.t` beside an app unit
    # `Lint::I18n` could be either, so the step names both and expands
    # neither. The top-level candidate is spelled rooted (`::I18n`) because
    # it is a constant, not a unit.
    #
    # @param name [String] the unrooted target
    # @param match [String] the one identifier the suffix index returned
    # @return [String, Hash, nil]
    def shadowed_suffix_match(name, match)
      return callee(match) unless top_level_constant?(name)

      { ambiguous: true, candidates: ["::#{name}", match] }
    end

    # @param name [String]
    # @return [Boolean] whether the verdicts name +name+ as a top-level constant
    def top_level_constant?(name)
      return false unless name.match?(SINGLE_SEGMENT)

      @top_level_constants ||= published_top_level_constants
      @top_level_constants.include?(name)
    end

    # The verdicts a booted precompute published with the index's flows.
    #
    # @return [Set<String>] empty when the index published none
    # @raise [JSON::ParserError, IOError] when the artifact is present but
    #   unreadable, or the index read refuses it ({IndexFile}), so a reader
    #   reports a corrupt artifact instead of quietly resolving targets the
    #   precompute marked ambiguous
    def published_top_level_constants
      text = IndexFile.read_if_present(@extracted_dir, TOP_LEVEL_CONSTANTS_PATH)
      return Set.new unless text

      names = self.class.published_names(Woods::IndexFile.parse_json(text, TOP_LEVEL_CONSTANTS_PATH, expect: Hash))
      raise JSON::ParserError, "#{TOP_LEVEL_CONSTANTS_PATH} does not list constant names" unless names

      names.to_set
    rescue Errno::ENOENT
      Set.new
    end

    # @param identifier [String] a resolved unit identifier
    # @return [String, nil] +identifier+, or nil when its unit exists only
    #   for the test suite
    def callee(identifier)
      SPEC_ONLY_TYPES.include?(load_unit(identifier)&.dig(:type).to_s) ? nil : identifier
    end

    # Parse an identifier into [unit_id, method_name].
    # "PostsController#create" => ["PostsController", "create"]
    # "PostService" => ["PostService", nil]
    def parse_identifier(identifier)
      if identifier.include?('#')
        identifier.split('#', 2)
      else
        [identifier, nil]
      end
    end

    # Load an ExtractedUnit's data from its JSON file on disk, memoized per
    # assembler instance.
    #
    # The glob and the JSON parse used to run once per expansion, so a unit
    # reached from many controllers paid for both once per action of every one
    # of them. The memo also makes {#extract_route} free: the entry unit it
    # asks for is the one {#expand} just loaded.
    #
    # @param unit_id [String] Unit identifier
    # @return [Hash, nil] symbolized unit data, or nil when no file matched
    #   and the graph does not list the unit
    # @raise [IOError] see {#read_unit}
    def load_unit(unit_id)
      memoize(@unit_cache, unit_id) { read_unit(unit_id) }
    end

    # The disk half of {#load_unit}.
    #
    # Uses {Extractor#collision_safe_filename} convention (with SHA256 digest suffix).
    # Falls back to legacy {Extractor#safe_filename} for older indexes.
    # Searches across type subdirectories since the extractor writes to
    # `<output_dir>/<type>/<filename>.json`.
    #
    # The first entry found at a unit's file name is read through
    # {UnitFileRead.read}, whatever it is, so a symlink, a directory or a
    # body naming another unit there refuses the flow instead of being passed
    # over. A unit the graph lists is indexed, so no file for it refuses the
    # flow too; anything else without a file is not a unit.
    #
    # @raise [IOError] when the unit's file cannot be trusted, or the graph
    #   lists the unit and no file holds it
    def read_unit(unit_id)
      base = unit_id.gsub('::', '__').gsub(/[^a-zA-Z0-9_-]/, '_')
      digest = Digest::SHA256.hexdigest(unit_id)[0, 8]
      filenames = [
        "#{base}_#{digest}.json",
        "#{base}.json"
      ]

      filenames.each do |filename|
        directory = unit_directory(filename)
        next unless directory

        return UnitFileRead.read(@extracted_dir, directory, filename, identifier: unit_id, symbolize_names: true)
      end
      raise IOError, 'missing unit file for a unit the dependency graph lists' if @graph.node_exists?(unit_id)

      nil
    end

    # @param filename [String] a unit file name
    # @return [String, nil] the first directory, in name order, holding any
    #   entry at +filename+, or one that cannot be searched for it
    def unit_directory(filename)
      Dir.children(@extracted_dir).sort.find do |directory|
        File.lstat(File.join(@extracted_dir, directory, filename))
      rescue Errno::ENOENT, Errno::ENOTDIR
        false
      rescue SystemCallError
        true
      end
    end

    # Extract route information from controller metadata.
    #
    # Handles two on-disk shapes:
    # - Hash keyed by action (what ControllerExtractor writes):
    #     { "create" => [{ verb:, path:, ... }, ...] }
    # - Array of route hashes (older / test fixture shape):
    #     [{ action:, verb:, path: }, ...]
    def extract_route(entry_point)
      unit_id, method_name = parse_identifier(entry_point)
      unit_data = load_unit(unit_id)
      return nil unless unit_data

      metadata = unit_data[:metadata] || {}
      route = resolve_route_entry(metadata[:routes], method_name)
      return nil unless route

      { verb: route[:verb], path: route[:path] }
    end

    def resolve_route_entry(routes, method_name)
      case routes
      when Hash
        action_routes = method_name ? routes[method_name.to_s] || routes[method_name.to_sym] : routes.values.first
        Array(action_routes).first
      when Array
        method_name ? routes.find { |r| r[:action]&.to_s == method_name } : routes.first
      end
    end
  end
end
