# frozen_string_literal: true

require 'json'

module Woods
  # The part of a unit's JSON its extractor produced.
  #
  # A published unit also carries what later passes add after registration:
  # `dependents`, Git facts, and source-reference edges and occurrence metadata.
  # A freshly extracted unit has none of them yet, so the two are comparable
  # only in this form. Flow annotations stay in by default. A caller whose
  # flow refresh reconciles them afterwards removes them with
  # {.without_flow_annotation} first (#994).
  #
  # @example
  #   ExtractedForm.of(published, reference_edges: added) == ExtractedForm.of(fresh)
  module ExtractedForm
    # Metadata the Prism-walking passes derive from `source_code` and the
    # extractor's own metadata before a unit is written ({MethodTable},
    # {Extractors::TestExamples}): pure functions of the rest of the form.
    TABLE_KEYS = %w[methods examples].freeze
    # Entry lists whose `declaration` {CallbackSites} derives the same way.
    DECLARATION_LISTS = %w[callbacks filters].freeze
    # The controller metadata the flow pass writes after registration.
    FLOW_ANNOTATION = 'flow_paths'

    module_function

    # @param data [Hash] string-keyed unit JSON
    # @param reference_edges [Array<Hash>] string-keyed edges the
    #   source-reference pass added to this unit
    # @return [String, nil] canonical JSON, or nil when a recorded reference
    #   edge is absent from the unit
    def of(data, reference_edges: [])
      dependencies = own_dependencies(data['dependencies'], reference_edges)
      return nil unless dependencies

      form = data.except('extracted_at')
      form['dependents'] = []
      form['dependencies'] = dependencies
      form['metadata'] = without_git(form['metadata']) if form['metadata'].is_a?(Hash)
      JSON.generate(form)
    end

    # The form before the table passes run: {.of} without the method table,
    # the test example table and callback or filter declaration sites. Those
    # are derived from `source_code` and the remaining metadata alone, so two
    # units equal in this form are equal in {.of} once the passes have run.
    #
    # @param data [Hash] string-keyed unit JSON
    # @param reference_edges [Array<Hash>] as for {.of}
    # @return [String, nil] canonical JSON, or nil as for {.of}
    def before_tables(data, reference_edges: [])
      form = data
      form = data.merge('metadata' => without_tables(data['metadata'])) if data['metadata'].is_a?(Hash)
      of(form, reference_edges: reference_edges)
    end

    # The unit without its flow annotation, for a comparison made before the
    # flow pass runs. Only safe when that pass reconciles the annotation
    # afterwards; otherwise a stale annotation would look unchanged.
    #
    # @param data [Hash] string-keyed unit JSON
    # @return [Hash] a copy without `metadata.flow_paths`; +data+ itself when
    #   it carries none
    def without_flow_annotation(data)
      metadata = data['metadata']
      return data unless metadata.is_a?(Hash) && metadata.key?(FLOW_ANNOTATION)

      data.merge('metadata' => metadata.except(FLOW_ANNOTATION))
    end

    # @param metadata [Hash]
    # @return [Hash] metadata without the pass-derived tables and declaration sites
    def without_tables(metadata)
      stripped = metadata.except(*TABLE_KEYS)
      DECLARATION_LISTS.each do |key|
        list = stripped[key]
        next unless list.is_a?(Array)

        stripped[key] = list.map { |entry| entry.is_a?(Hash) ? entry.except('declaration') : entry }
      end
      stripped
    end

    # @param dependencies [Array<Hash>, nil] published edges
    # @param reference_edges [Array<Hash>, nil] edges the reference pass added
    # @return [Array<Hash>, nil] the extractor's own edges, or nil when an
    #   added edge is not among them
    def own_dependencies(dependencies, reference_edges)
      own = Array(dependencies).dup
      Array(reference_edges).each do |edge|
        position = own.index(edge)
        return nil unless position

        own.delete_at(position)
      end
      own
    end

    # @param metadata [Hash]
    # @return [Hash] metadata without Git facts and pass-derived references
    def without_git(metadata)
      stripped = metadata.except('git', 'references', 'dynamic_dispatch')
      contributors = stripped['source_contributors']
      return stripped unless contributors.is_a?(Array)

      stripped['source_contributors'] = contributors.map do |record|
        record.is_a?(Hash) ? record.except('git') : record
      end
      stripped
    end
  end
end
