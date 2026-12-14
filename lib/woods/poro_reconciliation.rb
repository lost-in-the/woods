# frozen_string_literal: true

require 'set'
require_relative 'source_references/runtime_lookup'
require_relative 'extractors/class_families'

module Woods
  # Keeps PORO units equal to a full extraction when ownership changes without
  # the file changing.
  #
  # Owner fallback: owned Ruby under the sweep globs whose owning extractors
  # emit no unit for it (helpers beside a serializer base, a module in a
  # services directory) goes to the PORO path instead of vanishing.
  #
  # The rule is per path and identical in both modes: after typed extraction,
  # a candidate from {Extractors::PoroExtractor#fallback_files} with no unit of
  # any owner's type gets {Extractors::PoroExtractor#extract_fallback_units}.
  # Full extraction reads the run's results; incremental extraction reads the
  # reconciled graph and re-checks every candidate, so hybrid owners replaced
  # wholesale and owners that moved without a path change are both seen.
  module PoroReconciliation # rubocop:disable Metrics/ModuleLength -- one ownership policy for both extraction modes
    private

    # Full extraction: add fallback units to the PORO results.
    #
    # @return [void]
    def extract_owner_fallbacks
      poros = resolve_fallback_poro_extractor
      return unless poros.respond_to?(:fallback_files)

      present = result_units_by_path
      ar_names = fallback_ar_names
      units = collect_fallback_units(poros, present, ar_names)
      finalize_fallback_units(units, poros)
    end

    def resolve_fallback_poro_extractor
      poros = @extractors[:poros]
      return poros if poros.respond_to?(:fallback_files)
      return nil unless poros.is_a?(Extraction::ForkPool::WorkerConsumer)

      extractor_for(:poros)
    end

    def collect_fallback_units(poros, present, ar_names)
      poros.fallback_files.flat_map do |path, keys|
        owners = owner_identifiers(keys, path_spellings(path).flat_map { |spelling| present[spelling].to_a })
        if owners.empty?
          poros.extract_fallback_units(path, ar_names: ar_names)
        elsif nested_owner?(keys)
          poros.extract_nested_units(path, ar_names: ar_names, owners: owners)
        else
          []
        end
      end
    end

    def finalize_fallback_units(units, poros)
      enrich_fallback_units(units)
      propagate_fallback_failure(poros)
      (@results[:poros] ||= []).concat(units)
    end

    def enrich_fallback_units(units)
      return unless @pre_enriched_units&.include?(:poros) && !units.empty?

      root = Rails.root.to_s
      units.each { |unit| Extraction::ForkPool::ChildRunner.enrich_unit(unit, root: root) }
    end

    def propagate_fallback_failure(poros)
      consumer = @extractors[:poros]
      return unless consumer.is_a?(Extraction::ForkPool::WorkerConsumer) && SourceInputs::ConsumerErrors.failed?(poros)

      SourceInputs::ConsumerErrors.mark_failed(consumer)
    end

    # Incremental extraction: bring every candidate's fallback units in line
    # with the reconciled graph.
    #
    # @param affected_types [Set<Symbol>]
    # @return [Set<String>] identifiers written or removed
    def reconcile_owner_fallbacks(affected_types)
      poros = extractor_for(:poros)
      return Set.new unless poros.respond_to?(:fallback_files)

      poros.fallback_files.each_with_object(Set.new) do |(path, keys), touched|
        present = path_spellings(path).flat_map { |spelling| @dependency_graph.units_for_path(spelling) }.uniq
        produced = fallback_units_for(poros, path, keys, present)
        next if produced.nil?

        touched.merge(register_and_write(:poros, produced, affected_types))
        touched.merge(remove_stale_poros(present, produced, affected_types))
      end
    end

    # @return [Array<ExtractedUnit>, nil] nil when the extraction failed, or
    #   when an owned file's units need no change this run
    def fallback_units_for(poros, path, keys, present)
      owners = owner_identifiers(keys, present)
      if owners.empty?
        return checked_extraction(:poros, poros) { poros.extract_fallback_units(path, ar_names: active_record_names) }
      end
      return [] unless nested_owner?(keys)
      return nil unless owners_refreshed?(present, keys)

      checked_extraction(:poros, poros) do
        poros.extract_nested_units(path, ar_names: active_record_names, owners: owners)
      end
    end

    # Owners whose files also contribute their nested classes through the
    # fallback. A GraphQL type file declares its errors, inputs and value
    # classes inline; nothing else indexes them.
    #
    # @param keys [Array<Symbol>] the path's owning extractor keys
    # @return [Boolean]
    def nested_owner?(keys)
      keys.include?(:graphql)
    end

    # @param keys [Array<Symbol>] the path's owning extractor keys
    # @param present [Array<Array(String, Symbol)>] identifier and type pairs at the path
    # @return [Array<String>] identifiers of the owner units, sorted
    def owner_identifiers(keys, present)
      types = owner_types(keys)
      present.filter_map { |identifier, type| identifier if types.include?(type) }.uniq.sort
    end

    # Incremental: an owned file's nested units are redone only when one of
    # its owner units was written this run (an edit, an add, or a kind change).
    # Deleting the file prunes them by path.
    def owners_refreshed?(present, keys)
      types = owner_types(keys)
      refreshed = @source_reference_refreshed || Set.new
      present.any? { |identifier, type| types.include?(type) && refreshed.include?([type.to_s, identifier]) }
    end

    def remove_stale_poros(present, produced, affected_types)
      kept = produced.to_set(&:identifier)
      present.each_with_object(Set.new) do |(identifier, type), removed|
        next unless type == :poro && !kept.include?(identifier)

        removed.add(identifier) if remove_unit(identifier, affected_types, type: :poro)
      end
    end

    # @return [Hash{String => Set<Array(String, Symbol)>}] identifier and type pairs by path
    def result_units_by_path
      @results.each_value.with_object(Hash.new { |hash, path| hash[path] = Set.new }) do |units, present|
        units.each do |unit|
          path_spellings(unit.file_path).each { |path| present[path].add([unit.identifier, unit.type]) }
        end
      end
    end

    # Incremental: a class can join a class-discovered family through another
    # file (a parent gains `include Sidekiq::Job`). Its PORO unit goes, as a
    # full extraction would leave it out.
    #
    # @param affected_types [Set<Symbol>]
    # @return [Set<String>] identifiers removed
    def prune_family_owned_poros(affected_types)
      lookup = SourceReferences::RuntimeLookup.new
      bases = Extractors::ClassFamilies.resolve_bases(lookup)
      @dependency_graph.units_of_type(:poro).each_with_object(Set.new) do |identifier, touched|
        value = lookup.call("::#{identifier}", allow_private: true)[:value]
        next unless lookup.class_object?(value) && Extractors::ClassFamilies.owner_of(value, lookup, bases: bases)

        touched.add(identifier) if remove_unit(identifier, affected_types, type: :poro)
      end
    end

    # Incremental: a swept file with no unit left can be PORO again after a
    # change elsewhere (a reload drops the job mixin a parent had). Unitless
    # swept files are few, so each run re-extracts all of them.
    #
    # @param affected_types [Set<Symbol>]
    # @return [Set<String>] identifiers written
    def extract_unitless_poro_files(affected_types)
      poros = extractor_for(:poros)
      return Set.new unless poros.respond_to?(:swept_files)

      poros.swept_files.each_with_object(Set.new) do |path, touched|
        next if path_spellings(path).any? { |spelling| @dependency_graph.units_for_path(spelling).any? }

        units = checked_extraction(:poros, poros) { poros.extract_poro_units(path, ar_names: active_record_names) }
        touched.merge(register_and_write(:poros, units, affected_types)) if units
      end
    end

    def owner_types(keys)
      keys.flat_map { |key| self.class::EXTRACTOR_KEY_TO_TYPES.fetch(key, []) }.to_set
    end

    # A runtime-discovered owner can report the realpath of a file the glob
    # named through a symlink. Only a path that crosses one has two spellings,
    # and checking directories (memoized) is far cheaper than a realpath per unit.
    def path_spellings(path)
      return [] unless path

      expanded = File.expand_path(path.to_s, Rails.root.to_s)
      return [expanded] unless crosses_symlink?(expanded)

      real = File.exist?(expanded) ? File.realpath(expanded) : expanded
      [expanded, real].uniq
    end

    def crosses_symlink?(expanded)
      root = File.expand_path(Rails.root.to_s)
      return true if symlinked_root?(root) || !expanded.start_with?("#{root}/")

      File.symlink?(expanded) || symlinked_dir_below?(File.dirname(expanded), root)
    end

    def symlinked_root?(root)
      @symlinked_root = File.realpath(root) != root if @symlinked_root.nil?
      @symlinked_root
    end

    def symlinked_dir_below?(dir, root)
      @symlinked_dirs ||= {}
      until dir == root
        return true if @symlinked_dirs.fetch(dir) { @symlinked_dirs[dir] = File.symlink?(dir) }

        dir = File.dirname(dir)
      end
      false
    end

    def fallback_ar_names
      defined?(ActiveRecord::Base) ? ActiveRecord::Base.descendants.filter_map(&:name).to_set : Set.new
    end
  end
end
