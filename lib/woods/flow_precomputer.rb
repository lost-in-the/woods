# frozen_string_literal: true

require 'json'
require 'fileutils'
require 'woods'
require_relative 'filename_utils'
require_relative 'flow_assembler'
require_relative 'atomic_file'
require_relative 'index_file'

module Woods
  # Orchestrates pre-computation of request flow maps for all controller actions.
  #
  # After the dependency graph is built, FlowPrecomputer iterates controller units,
  # runs FlowAssembler for each action, and writes flow documents to disk.
  #
  # All persisted path values — `flow_index.json` entries and each controller
  # unit's `metadata[:flow_paths]` — are RELATIVE to the output dir
  # (e.g. "flows/OrdersController_create.json"), matching the #166 portability
  # contract: extraction inside a container must not bake `/app/...` prefixes
  # into artifacts a host reads through a volume mount, and identical trees at
  # different roots must produce identical bytes (which is also what keeps
  # {#canonical_json}'s churn-avoidance honest). Readers join the relative
  # value against their own index dir (see the MCP server's
  # `load_precomputed_flow`).
  #
  # @example
  #   precomputer = FlowPrecomputer.new(units: all_units, graph: dep_graph, output_dir: out)
  #   flow_map = precomputer.precompute
  #   flow_map["OrdersController#create"] #=> "flows/OrdersController_create.json"
  #
  class FlowPrecomputer
    # Default maximum recursion depth for flow assembly
    DEFAULT_MAX_DEPTH = 3
    # The reason a best-effort run records for an action whose flow did not assemble.
    FAILURE_REASON = 'flow_assembly_error'

    # @return [Hash{String => Hash}] best-effort failures by entry point after
    #   {#precompute} or {#recompute_delta}: +entry_point+, +controller+,
    #   +action+, +reason+ and +error+ (string keys, ready to publish)
    attr_reader :failures

    # @param units [Array<ExtractedUnit>] All extracted units
    # @param graph [DependencyGraph] The dependency graph
    # @param output_dir [String] Base output directory
    # @param max_depth [Integer] Maximum flow assembly depth
    # @param best_effort [Boolean] record an action that fails to assemble in
    #   {#failures} and leave it out of the index, instead of raising (W-14)
    # @param root [String, nil] application root, stripped from recorded error
    #   messages so the published bytes do not depend on where the app lives
    def initialize(units:, graph:, output_dir:, max_depth: DEFAULT_MAX_DEPTH, best_effort: false, root: nil)
      @units = units
      @graph = graph
      @output_dir = output_dir
      @max_depth = max_depth
      @best_effort = best_effort
      @root = root&.to_s
      @flows_dir = File.join(output_dir, 'flows')
      @by_unit = {}
      @failures = {}
      @top_level_constants = nil
    end

    # Pre-compute flow documents for all controller actions.
    #
    # Assembly is fail closed (M3 review round 3): a per-action failure
    # raises instead of skipping the entry, so a partial index — missing
    # entries alongside a freshly written graph — is never written and the
    # caller aborts before publishing. The full extraction path shares this
    # contract with the incremental delta. In best-effort mode (W-14) the
    # failure is recorded in {#failures} instead and the entry is left out;
    # every write failure still raises.
    #
    # @return [Hash{String => String}] Map of entry_point to output_dir-relative
    #   flow file path (e.g. "flows/OrdersController_create.json")
    # @raise [Woods::ExtractionError] when any action fails to assemble
    def precompute
      flows_directory!
      @by_unit = {}
      @failures = {}

      assembler = new_assembler
      flow_map = {}

      controller_units.each do |unit|
        entries, unit_flow_paths = assemble_controller_unit(assembler, unit)
        flow_map.merge!(entries)
        unit.metadata[:flow_paths] = unit_flow_paths if unit_flow_paths.any?
      end

      write_flow_index(flow_map)

      flow_map
    end

    # Recompute the flow documents for the controllers an incremental run
    # touched (M3), carrying every untouched controller's entries forward
    # from the previous generation's flow_index.json — payload seeding
    # hardlinks it into this run's payload directory — and rewriting the
    # index with the merged result.
    #
    # Touched controllers replace their previous entries wholesale (a full
    # run would emit exactly their current actions), so an action removed
    # from a re-extracted controller leaves the index even though the file
    # still exists. Controllers named in +removed_identifiers+ lost their
    # unit this run (deleted or renamed) and leave the index entirely;
    # {Woods::Extractor#sweep_orphaned_flow_files} then removes the
    # documents nothing references anymore.
    #
    # @param touched_units [Array<ExtractedUnit>] the run's re-extracted
    #   controller units, rehydrated from the payload this run seeded
    # @param removed_identifiers [Array<String>] controller identifiers
    #   whose unit the run pruned
    # @param carried_identifiers [Array<String>] controllers the run
    #   re-extracted whose flows it established cannot have changed. Their
    #   index entries stay as they are and their annotation is read back out
    #   of those entries, because a re-extracted unit lost the annotation
    #   whether or not its flows moved. Skipping the assembly is the whole
    #   saving; skipping the annotation would diverge from a full run.
    # @param previous_failures [Array<Hash>] the previous generation's
    #   best-effort failures; those of controllers this delta does not
    #   replace carry forward into {#failures}, as their index entries do
    # @return [Hash{String => Hash{String => String}}] per-controller
    #   annotation (action => relative flow path) to write into the units'
    #   metadata; an empty hash means "no flows", which clears any
    #   annotation a previous run had written
    def recompute_delta(touched_units:, removed_identifiers: [], carried_identifiers: [], previous_failures: [])
      flows_directory!

      previous = previous_flow_index
      replaced = touched_units.map(&:identifier) + Array(removed_identifiers)
      carried = previous.reject { |entry_point, _path| replaced.include?(controller_of(entry_point)) }
      @failures = Array(previous_failures).reject { |failure| replaced.include?(failure['controller']) }
                                          .to_h { |failure| [failure['entry_point'], failure] }
      @by_unit = carried_inverse(carried)

      assembler = new_assembler
      delta = {}
      annotations = {}

      touched_units.each do |unit|
        # A per-action skip would publish an index missing that entry, so
        # assembly raises. The incremental path must not advance publication
        # over a broken assembly; the caller aborts before the generation
        # bump.
        entries, unit_flow_paths = assemble_controller_unit(assembler, unit)
        annotations[unit.identifier] = unit_flow_paths
        delta.merge!(entries)
      end

      Array(carried_identifiers).each do |identifier|
        annotations[identifier] = carried_annotation(previous, identifier)
      end

      write_flow_index(carried.merge(delta))

      annotations
    end

    private

    # Create flows/ only where it stays inside the index ({IndexFile.writable_directory}).
    #
    # @raise [Woods::ExtractionError] when flows/ is a link out of the index
    def flows_directory!
      IndexFile.writable_directory(@output_dir, 'flows')
    rescue IndexFile::Refused => e
      raise Woods::ExtractionError, "flow precompute cannot write flows/: #{e.message}", cause: nil
    end

    # An assembler over this run's graph, deciding #967's top-level shadowing
    # from this booted process rather than from the verdicts a previous
    # generation published.
    #
    # @return [FlowAssembler]
    def new_assembler
      FlowAssembler.new(graph: @graph, extracted_dir: @output_dir, top_level_constants: top_level_constants)
    end

    # The graph's short names that this process defines as top-level
    # constants. Derived from the whole graph, not from the flows this run
    # assembled, so a full run and an incremental delta over the same graph
    # publish the same verdicts.
    #
    # @return [Array<String>]
    def top_level_constants
      @top_level_constants ||= FlowAssembler.top_level_constants(@graph.suffix_names)
    end

    # Filter units to only controllers.
    #
    # @return [Array<ExtractedUnit>]
    def controller_units
      @units.select { |u| u.type.to_s == 'controller' }
    end

    # Assemble and write every flow for one controller unit.
    #
    # Both entry points fail closed: a per-action failure aborts the run
    # rather than publishing a flow index missing that entry (EXTB-14 — the
    # old `fail_closed:` switch documented a log-and-skip contract for the
    # full path that no caller ever asked for).
    #
    # @param assembler [FlowAssembler]
    # @param unit [ExtractedUnit]
    # @return [Array(Hash{String => String}, Hash{String => String})] the
    #   entry_point => relative-path entries for the flow index, and the
    #   action => relative-path annotation for the unit's metadata
    # @raise [Woods::ExtractionError] when an action fails to assemble
    def assemble_controller_unit(assembler, unit)
      entries = {}
      unit_flow_paths = {}

      actions = unit.metadata[:actions] || unit.metadata['actions'] || []
      actions.each do |action|
        entry_point = "#{unit.identifier}##{action}"
        flow = assemble(assembler, entry_point, unit.identifier, action)
        next unless flow

        flow_path = write_flow(flow, entry_point, unit.identifier, action)
        entries[entry_point] = flow_path
        unit_flow_paths[action] = flow_path
      end

      [entries, unit_flow_paths]
    end

    # One controller's annotation, rebuilt from the index entries it keeps.
    #
    # @param previous [Hash{String => String}] the previous flow index
    # @param identifier [String] controller identifier
    # @return [Hash{String => String}] action to relative flow path
    def carried_annotation(previous, identifier)
      previous.each_with_object({}) do |(entry_point, path), annotation|
        controller, action = entry_point.to_s.split('#', 2)
        annotation[action] = path if action && controller == identifier
      end
    end

    # The controller part of a flow index entry point.
    #
    # @param entry_point [String]
    # @return [String]
    def controller_of(entry_point)
      entry_point.to_s.split('#', 2).first
    end

    # The previous generation's flow index, or an empty hash when none was
    # published. A missing index means there is nothing to carry forward
    # (the caller established whether the family is genuinely absent); a
    # corrupt one raises — publication must not advance over unreadable
    # prior flow state.
    #
    # @return [Hash{String => String}]
    # @raise [Woods::ExtractionError] when the index does not parse
    def previous_flow_index
      text = IndexFile.read_if_present(@output_dir, 'flows/flow_index.json')
      return {} unless text

      IndexFile.parse_json(text, 'flows/flow_index.json', expect: Hash)
    rescue JSON::ParserError => e
      raise Woods::ExtractionError, "previous flow_index.json does not parse: #{e.class}", cause: nil
    rescue IndexFile::Refused => e
      raise Woods::ExtractionError, "previous flow_index.json cannot be read: #{e.message}", cause: nil
    end

    # Assemble the flow for one entry point. In best-effort mode a failure is
    # recorded and nil returned; otherwise it raises.
    #
    # @param assembler [FlowAssembler]
    # @param entry_point [String]
    # @param controller_id [String]
    # @param action [String]
    # @return [Hash, nil] the flow document, nil when best-effort recorded a failure
    # @raise [Woods::ExtractionError] when assembly fails outside best-effort mode
    def assemble(assembler, entry_point, controller_id, action)
      assembler.assemble(entry_point, max_depth: @max_depth).to_h
    rescue StandardError => e
      unless @best_effort
        raise Woods::ExtractionError, "flow precompute failed for #{entry_point}: #{IndexFile.failure_detail(e)}",
              cause: IndexFile.failure_cause(e)
      end

      @failures[entry_point] = { 'entry_point' => entry_point, 'controller' => controller_id, 'action' => action.to_s,
                                 'reason' => FAILURE_REASON, 'error' => portable(IndexFile.failure_summary(e)) }
      nil
    end

    # An error message without this machine's application root.
    #
    # @param message [String]
    # @return [String]
    def portable(message)
      @root ? message.to_s.gsub("#{@root}/", '') : message.to_s
    end

    # Write one assembled flow document.
    #
    # Written via {Woods::AtomicFile} (temp + rename) like every other index
    # artifact. A plain +File.write+ interrupted mid-write left a torn
    # partial for the MCP read side to trip over. Not durable by default: see
    # {#durable_writes?}.
    #
    # @param data [Hash] the assembled flow document
    # @param entry_point [String]
    # @param controller_id [String]
    # @param action [String]
    # @return [String] The output_dir-relative path of the written file
    #   (e.g. "flows/OrdersController_create.json")
    # @raise [Woods::ExtractionError] when the write fails
    def write_flow(data, entry_point, controller_id, action)
      index_flow_steps(data, entry_point)

      filename = Woods::FilenameUtils.flow_filename(controller_id, action)

      Woods::AtomicFile.write(File.join(@flows_dir, filename), canonical_json(data), durable: durable_writes?)

      # Relative — this value is persisted (flow_index.json and the unit's
      # metadata[:flow_paths]), so it must not carry this machine's root.
      File.join('flows', filename)
    rescue StandardError => e
      raise Woods::ExtractionError, "flow precompute failed for #{entry_point}: #{IndexFile.failure_detail(e)}",
            cause: IndexFile.failure_cause(e)
    end

    # Write the flow index mapping entry points to output_dir-relative file paths.
    #
    # @param flow_map [Hash{String => String}]
    def write_flow_index(flow_map)
      index_path = File.join(@flows_dir, 'flow_index.json')
      Woods::AtomicFile.write(index_path, canonical_json(flow_map), durable: durable_writes?)
      @by_unit.each_value { |types| types.transform_values! { |entries| entries.uniq.sort } }
      Woods::AtomicFile.write(File.join(@flows_dir, 'by_unit.json'), canonical_json(@by_unit), durable: durable_writes?)
      Woods::AtomicFile.write(File.join(@output_dir, FlowAssembler::TOP_LEVEL_CONSTANTS_PATH),
                              canonical_json(FlowAssembler.publishable_top_level_constants(top_level_constants)),
                              durable: durable_writes?)
    end

    # Retain memberships only for entries the delta carries. An older generation
    # may have no inverse; reconstruct those entries from its published documents
    # once, without assembling flows against a different generation's source.
    #
    # @param carried [Hash{String => String}] retained entry points and paths
    # @return [Hash{String => Hash{String => Array<String>}}]
    def carried_inverse(carried)
      text = IndexFile.read_if_present(@output_dir, 'flows/by_unit.json')
      unless text
        @by_unit = {}
        carried.each do |entry_point, relative|
          # +relative+ is a value of the previous flow index: read only inside the payload.
          document = IndexFile.parse_json(IndexFile.read(@output_dir, relative.to_s), relative.to_s, expect: Hash)
          index_flow_steps(document, entry_point)
        end
        return @by_unit
      end

      inverse = IndexFile.parse_json(text, 'flows/by_unit.json', expect: Hash)
      validate_inverse!(inverse)
      inverse.each_with_object({}) do |(identifier, types), result|
        retained = types.transform_values { |entries| entries.select { |entry| carried.key?(entry) } }
                        .reject { |_type, entries| entries.empty? }
        result[identifier] = retained unless retained.empty?
      end
    rescue JSON::ParserError, IOError => e
      raise Woods::ExtractionError,
            "previous flow inverse cannot be read (by_unit.json): #{IndexFile.failure_detail(e)}", cause: nil
    end

    # Reject a present but malformed inverse rather than losing memberships.
    def validate_inverse!(inverse)
      valid = inverse.is_a?(Hash) && inverse.all? do |identifier, types|
        identifier.is_a?(String) && !identifier.empty? && types.is_a?(Hash) && types.all? do |type, entries|
          type.is_a?(String) && !type.empty? && entries.is_a?(Array) &&
            entries.all? { |entry| entry.is_a?(String) && !entry.empty? }
        end
      end
      raise Woods::ExtractionError, 'previous by_unit.json has an invalid typed membership map' unless valid
    end

    # Only expanded steps are evidence of membership. Operation targets may be
    # unresolved or beyond max_depth, and cycle markers do not carry a unit type.
    # An action suffix belongs to the entry point, not to the unit identity.
    def index_flow_steps(document, entry_point)
      unless document.is_a?(Hash) && (document[:entry_point] || document['entry_point']) == entry_point
        raise Woods::ExtractionError, 'flow document entry_point does not match flow index for inverse'
      end

      steps = document.is_a?(Hash) && (document[:steps] || document['steps'])
      raise Woods::ExtractionError, 'flow document has invalid steps for inverse' unless steps.is_a?(Array)

      steps.each do |step|
        raise Woods::ExtractionError, 'flow document has invalid step for inverse' unless step.is_a?(Hash)

        type = step[:type] || step['type']
        next if type.to_s == 'cycle'

        unit = step[:unit] || step['unit']
        identifier = unit.split('#', 2).first if unit.is_a?(String)
        unless identifier && !identifier.empty? && (type.is_a?(String) || type.is_a?(Symbol)) && !type.to_s.empty?
          raise Woods::ExtractionError, 'flow step has no typed identity for inverse'
        end

        types = (@by_unit[identifier] ||= {})
        (types[type.to_s] ||= []) << entry_point
      end
    end

    # Whether a flow document pays for its own fsync as it is written.
    #
    # False by default. A flow document is a payload file: nothing reads it
    # until +generation.json+ names the payload, and
    # {Woods::AtomicFile.sync_directory_tree} flushes the whole payload before
    # that pointer is written. `durable_payload_writes = true` buys the
    # per-file fsync back for a host that wants it.
    #
    # @return [Boolean]
    def durable_writes?
      Woods.configuration&.durable_payload_writes ? true : false
    end

    # Emit deterministic pretty JSON — keys recursively sorted so two runs
    # over identical input produce byte-identical output. Without this,
    # diff-based tooling (snapshot review, flow-change detection) flags
    # spurious churn from incidental key-order differences in `flow.to_h`.
    #
    # @param value [Hash, Array, Object]
    # @return [String]
    def canonical_json(value)
      JSON.pretty_generate(sort_keys_deep(value))
    end

    def sort_keys_deep(value)
      case value
      when Hash  then value.keys.sort_by(&:to_s).to_h { |k| [k, sort_keys_deep(value[k])] }
      when Array then value.map { |v| sort_keys_deep(v) }
      else value
      end
    end
  end
end
