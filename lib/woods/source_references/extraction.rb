# frozen_string_literal: true

require_relative '../index_file'
require_relative 'pass'
require_relative 'cache'
require_relative 'projector'

module Woods
  module SourceReferences
    # Pipeline hooks keep candidate cache, typed forward edges and reverse graph
    # publication in one generation. A reference-only rewrite is not extraction
    # and must not refresh runtime metadata, timestamps or Git facts.
    module Extraction # rubocop:disable Metrics/ModuleLength -- shared full/incremental atomic publication hooks
      # The metadata the pass reads: {Declarations} confirms macros against
      # associations, callbacks, filters and scopes, {SourceContributors}
      # places a unit built from several files, and {Projector} reads the line
      # map. Copying the rest of a unit's metadata cost more than the pass.
      REFERENCE_METADATA_KEYS = %w[associations callbacks filters scopes source_contributors
                                   source_contributors_version source_line_map].freeze

      private

      def enrich_source_references_full
        @verified_source_buffer = {}
        @source_reference_baseline = prior_published_source_reference_cache
        units = @results.values.flatten
        records = units.map { |unit| reference_record(unit) }
        result = reference_pass(records, full: true)
        @source_reference_occurrences = result.references
        units.each { |unit| apply_source_references_full(unit, result) }
        write_source_reference_cache(result)
      ensure
        @source_reference_baseline = nil
      end

      # Load the previous published generation's validated source_references.json
      # so repeat full extractions reuse per-file Prism analyses whose HMAC-SHA256
      # matches, while still performing full runtime resolution.
      def prior_published_source_reference_cache
        payload = prior_published_payload_name
        return nil unless payload

        path = Pathname.new(@output_dir.to_s).join(payload, Cache::FILE_NAME)
        cache = Cache.read_frozen(path)
        cache if cache && cache['version'] == Cache::VERSION
      rescue StandardError
        nil
      end

      def prior_published_payload_name
        return nil unless @output_dir

        marker = Generation.new(output_dir: @output_dir).current
        marker.payload if marker.is_a?(Generation::Marker) && !marker.payload.to_s.empty?
      end

      def apply_source_references_full(unit, result)
        identity = [unit.type.to_s, unit.identifier]
        edges = result.dependencies[identity]
        return unless edges

        hint = result.dispatch[identity]
        unit.metadata[:dynamic_dispatch] = hint if hint
        # Full extraction only adds records, so retain each extractor's exact
        # in-memory representations for its existing specialized relationships.
        unit.dependencies += internal_reference_edges(edges.drop(unit.dependencies.size))
      end

      # Full extraction builds line maps after the reference pass. Projection
      # belongs here, after normalization and before any unit is serialized.
      def project_source_references_full
        projector = source_reference_projector
        @results.values.flatten.each do |unit|
          key = [unit.type.to_s, unit.identifier]
          raw = @source_reference_occurrences&.fetch(key, []) || []
          # The projector answers [] for no occurrences without reading the
          # record, and building one deep-copies part of the unit's metadata.
          unit.metadata[:references] = raw.empty? ? [] : projector.call(reference_record(unit), raw)
        end
      ensure
        @verified_source_buffer = nil
      end

      def source_reference_projector
        sources = @verified_source_buffer || {}
        reader = ->(path) { sources.fetch(path) { @source_inputs.read_source(path).fetch('source') } }
        Projector.new(source_reader: reader)
      end

      def internal_reference_edges(edges)
        edges.map do |edge|
          edge.transform_keys(&:to_sym).merge(type: edge.fetch('type').to_sym, via: edge.fetch('via').to_sym)
        end
      end

      def reference_record(unit)
        metadata = {}
        unit.metadata.each do |key, value|
          skey = key.to_s
          metadata[skey] = stringify_reference_value(value) if REFERENCE_METADATA_KEYS.include?(skey)
        end
        { 'type' => unit.type.to_s, 'identifier' => unit.identifier, 'file_path' => unit.file_path,
          'source_code' => unit.source_code, 'metadata' => metadata,
          'dependencies' => stringify_reference_value(unit.dependencies) }
      end

      def stringify_reference_value(value)
        case value
        when Hash
          value.each_with_object({}) { |(k, v), out| out[k.to_s] = stringify_reference_value(v) }
        when Array
          value.map { |item| stringify_reference_value(item) }
        when Symbol
          value.to_s
        else
          value
        end
      end

      # Called before any incremental consumer mutates the seeded generation.
      def prepare_source_reference_baseline
        @source_reference_baseline_loaded = false
        discarding_seed_on_refusal do
          @source_reference_baseline = Cache.read_frozen(payload_dir.join(Cache::FILE_NAME))
          if @source_reference_baseline
            @source_reference_baseline_loaded = true
          else
            empty_source_reference_baseline!
          end
        rescue Cache::Invalid
          empty_source_reference_baseline!
        end
      end

      # A refused run is never published, so nothing references the payload
      # seeded for it. Leaving it would only wait for the next run's create
      # to empty it; the active generation's payload is never touched.
      def discarding_seed_on_refusal
        yield
      rescue RebuildRequired
        discard_unpublished_seed
        raise
      end

      # +payload_dir+ falls back to the output root when no payload was
      # opened; that root holds every published generation.
      def discard_unpublished_seed
        seed = payload_dir
        return if File.expand_path(seed) == File.expand_path(@output_dir)

        active = Generation.new(output_dir: @output_dir).current.payload
        return if active && File.expand_path(active, @output_dir) == File.expand_path(seed)

        FileUtils.rm_rf(seed.to_s)
      end

      def empty_source_reference_baseline!
        if source_reference_identities.any? { |type, identifier| source_reference_node?(type, identifier) }
          raise RebuildRequired,
                'Source-reference baseline is missing or incompatible. Run bin/rails woods:extract once for a full ' \
                'extraction; the previous published generation remains active. ' \
                'woods:validate reports incremental readiness.'
        end
        @source_reference_baseline = { 'version' => Cache::VERSION, 'callers' => source_reference_policy.to_h,
                                       'files' => {}, 'owners' => [] }
      end

      def source_reference_node?(type, identifier)
        return false unless Registry::TYPES.include?(type)
        return false unless RuntimeLookup::CONSTANT.match?(identifier)

        path = @dependency_graph.node(identifier, type: type)[:file_path]
        return false if path.nil?

        relative = File.expand_path(path, Rails.root).delete_prefix("#{File.expand_path(Rails.root)}/")
        relative.match?(%r{\A(?:app|lib)/.*\.rb\z}) &&
          relative.split('/').none? { |part| %w[vendor node_modules assets].include?(part) }
      end

      def source_reference_identities
        @dependency_graph.typed_identifiers
      end

      def enrich_source_references_incremental(affected_types)
        @verified_source_buffer = {}
        cutoff_touched = enrich_source_references_incremental_cutoff(affected_types)
        return cutoff_touched unless cutoff_touched.nil?

        records = source_reference_payload_records
        result = discarding_seed_on_refusal do
          reference_pass(records.values.map { |entry| reference_pass_unit(entry.fetch(:data)) }, full: false)
        end
        apply_incremental_reference_result(records, result, affected_types)
      ensure
        @verified_source_buffer = nil
      end

      def apply_incremental_reference_result(records, result, affected_types)
        touched = Set.new
        projector = source_reference_projector
        result.dependencies.each do |identity, edges|
          record = records.fetch(identity)
          next unless record[:path]
          next unless update_reference_record(record, identity, edges, result, projector)

          rewrite_source_reference_edges(record, edges, affected_types)
          touched.add(identity.last)
        end
        write_source_reference_cache_if_changed(result)
        touched
      end

      def enrich_source_references_incremental_cutoff(affected_types)
        return nil unless cutoff_reference_fast_path_eligible?

        baseline_owners = index_baseline_owners
        changed_records = load_cutoff_changed_records(cutoff_changed_keys, baseline_owners)
        return nil unless changed_records

        extra_keys = cutoff_referencing_owner_keys(changed_records, baseline_owners) - changed_records.keys
        unless extra_keys.empty?
          extra_records = load_cutoff_changed_records(extra_keys, baseline_owners)
          return nil unless extra_records

          changed_records.merge!(extra_records)
        end
        return nil unless untouched_reference_inputs_valid?(changed_records, baseline_owners)

        result = run_cutoff_reference_pass(changed_records, baseline_owners)
        apply_incremental_reference_result(changed_records, result, affected_types)
      end

      def cutoff_referencing_owner_keys(changed_records, baseline_owners)
        leaves = cutoff_changed_constant_leaves(changed_records)
        return [] if leaves.empty?

        paths = source_reference_paths_naming(leaves)
        return [] if paths.empty?

        baseline_owners.filter_map do |key, owner|
          key if (owner['file_paths'] || [owner['file_path']]).any? { |path| paths.include?(path) }
        end
      end

      def cutoff_changed_constant_leaves(changed_records)
        leaves = Set.new
        changed_records.each do |(_type, identifier), record|
          identifier.to_s.split('::').each { |seg| leaves.add(seg) unless seg.empty? }
          source = record.dig(:data, 'source_code')
          next unless source.is_a?(String)

          source.scan(/\b([A-Z][A-Za-z0-9_]*)\s*=/).each { |(const)| leaves.add(const) }
        end
        leaves
      end

      def index_baseline_owners
        @source_reference_baseline.fetch('owners').to_h { |o| [[o['type'], o['identifier']], o] }
      end

      def cutoff_changed_keys
        (@source_reference_refreshed || Set.new).to_set | (@retained_units || Set.new).to_set
      end

      def run_cutoff_reference_pass(changed_records, baseline_owners)
        all_units = build_cutoff_registry_units(changed_records, baseline_owners)
        changed_units = changed_records.values.map { |entry| reference_pass_unit(entry.fetch(:data)) }
        discarding_seed_on_refusal do
          Pass.new(root: Rails.root, session: @source_inputs, units: all_units,
                   extractor_keys: self.class::TYPE_TO_EXTRACTOR_KEY, baseline: @source_reference_baseline,
                   refreshed: @source_reference_refreshed || [], full: false, collector: source_collector,
                   policy: source_reference_policy, verified_sources: @verified_source_buffer)
              .call_cutoff(changed_units: changed_units)
        end
      end

      def cutoff_reference_fast_path_eligible?
        return false unless @all_paths_cut_off && @source_reference_baseline_loaded
        return false unless @cutoff_before_stats && @cutoff_before_stats == @dependency_graph.stats
        return false unless @source_reference_baseline['callers'] == source_reference_policy.to_h

        true
      end

      def load_cutoff_changed_records(changed_keys, baseline_owners)
        verified_dirs = {}
        prepare_caller_cache
        records = {}
        changed_keys.each do |type_str, identifier|
          type = type_str.to_sym
          next unless Registry::TYPES.include?(type)
          next unless @dependency_graph.node(identifier, type: type)

          record = source_reference_caller_record(type, identifier, verified_dirs: verified_dirs)
          owner = baseline_owners[[type_str, identifier]]
          return nil unless owner && cutoff_owner_paths_match?(owner, record.fetch(:data))

          records[[type_str, identifier]] = record
        end
        records
      end

      def cutoff_owner_paths_match?(owner, data)
        root = File.expand_path(Rails.root.to_s)
        paths = SourceContributors.paths(data).map { |p| File.expand_path(p.to_s, root).delete_prefix("#{root}/") }
        (owner['file_paths'] || [owner['file_path']]) == paths
      end

      def untouched_reference_inputs_valid?(changed_records, baseline_owners)
        changed_paths = relative_changed_record_paths(changed_records)
        return false if shared_file_owner_missing?(changed_records, changed_paths, baseline_owners)
        return false unless untouched_file_identities_match?(changed_paths)
        return true if trusted_source_reference_baseline?

        untouched_owners_consumed?(changed_records, baseline_owners)
      end

      def shared_file_owner_missing?(changed_records, changed_paths, baseline_owners)
        baseline_owners.any? do |key, owner|
          next false if changed_records.key?(key)

          (owner['file_paths'] || [owner['file_path']]).any? { |path| changed_paths.include?(path) }
        end
      end

      def relative_changed_record_paths(changed_records)
        root = File.expand_path(Rails.root.to_s)
        prefix = "#{root}/"
        changed_records.values.flat_map { |r| SourceContributors.paths(r.fetch(:data)) }
                       .to_set { |p| File.expand_path(p.to_s, root).delete_prefix(prefix) }
      end

      def untouched_file_identities_match?(changed_paths)
        @source_reference_baseline.fetch('files').all? do |path, entry|
          changed_paths.include?(path) || @source_inputs.source_identity(path) == entry['identity']
        end
      end

      def trusted_source_reference_baseline?
        @source_inputs.respond_to?(:trusted_reference_baseline?) &&
          @source_inputs.trusted_reference_baseline?(@source_reference_baseline)
      end

      def untouched_owners_consumed?(changed_records, baseline_owners)
        baseline_owners.all? do |key, owner|
          next true if changed_records.key?(key)

          extractor_key = self.class::TYPE_TO_EXTRACTOR_KEY.fetch(owner['type'].to_sym)
          paths = owner['file_paths'] || [owner['file_path']]
          paths.all? { |path| @source_inputs.consumed_source?(extractor_key, path) }
        end
      end

      def build_cutoff_registry_units(changed_records, baseline_owners)
        verified_dirs = {}
        source_reference_identities.map do |type, identifier|
          key = [type.to_s, identifier]
          next changed_records[key].fetch(:data) if changed_records.key?(key)

          owner = baseline_owners[key]
          if owner && owner['file_paths']
            next source_reference_caller_record(type, identifier, verified_dirs: verified_dirs).fetch(:data)
          end

          node = @dependency_graph.node(identifier, type: type)
          { 'type' => type.to_s, 'identifier' => identifier, 'file_path' => node[:file_path], 'metadata' => {} }
        end
      end

      # Units of the preceding generation whose source holds a constant
      # reference with a segment in +leaves+, read off the baseline cache
      # without parsing. A unit counts for every file its source inlines.
      # @param leaves [Set<String>] constant name segments
      # @return [Array<String>] identifiers
      def source_reference_owners_naming(leaves)
        paths = source_reference_paths_naming(leaves)
        return [] if paths.empty?

        @source_reference_baseline.fetch('owners').filter_map do |owner|
          owner['identifier'] if (owner['file_paths'] || [owner['file_path']]).any? { |path| paths.include?(path) }
        end.uniq
      end

      # @param leaves [Set<String>] constant name segments
      # @return [Set<String>] cached source paths holding such a reference
      def source_reference_paths_naming(leaves)
        files = @source_reference_baseline&.fetch('files') || {}
        files.filter_map do |path, entry|
          references = entry.dig('analysis', 'references')
          path if references.any? { |reference| reference['name'].split('::').any? { |name| leaves.include?(name) } }
        end.to_set
      end

      def update_reference_record(record, identity, edges, result, projector)
        data = record.fetch(:data)
        references = project_incremental_references(record, data, result.references.fetch(identity), result, projector)
        hint = result.dispatch[identity]
        return if reference_record_unchanged?(data, edges, references, hint)

        data = hydrate_cached_caller_record(record)
        apply_projected_references(data, references, hint)
        true
      end

      def reference_record_unchanged?(data, edges, references, hint)
        metadata = data['metadata'] || {}
        data.fetch('dependencies', []) == edges &&
          metadata['references'] == references &&
          metadata['dynamic_dispatch'] == hint
      end

      def hydrate_cached_caller_record(record)
        return record.fetch(:data) unless record[:cached]

        relative = record.fetch(:relative)
        data = Woods::IndexFile.parse_json(IndexFile.read(payload_dir, relative), relative, expect: Hash)
        record[:data] = data
        record[:cached] = false
        data
      end

      def apply_projected_references(data, references, hint)
        metadata = (data['metadata'] ||= {})
        metadata['references'] = references
        hint ? metadata['dynamic_dispatch'] = hint : metadata.delete('dynamic_dispatch')
      end

      def project_incremental_references(record, data, raw, result, projector)
        return [] if raw.empty?

        cache_key = projection_cache_key(record, data, raw, result)
        return projector.call(data, raw) unless cache_key

        proj_cache = (@source_ref_projection_cache ||= {})
        proj_cache.clear if proj_cache.size > 20_000
        proj_cache[cache_key] ||= projector.call(data, raw)
      end

      def projection_cache_key(record, data, raw, result)
        inode_key = record[:inode_key]
        return nil unless inode_key
        return nil if @source_reference_refreshed&.include?([data['type'], data['identifier']])

        file_ids = SourceContributors.paths(data).map { |p| result.cache.dig('files', p, 'identity') }
        file_ids.none?(&:nil?) ? [inode_key, file_ids, raw] : nil
      end

      # A retained unit ({Extractor#retain_unit}) is fresh to the pass, which
      # takes a fresh unit's dependencies as the extractor's own. Its published
      # JSON still carries the previous pass's additions, so they come off
      # here; left in, the next cache would record no ownership for them.
      def reference_pass_unit(data)
        key = data.values_at('type', 'identifier')
        return data unless @retained_units&.include?(key)

        own = ExtractedForm.own_dependencies(data['dependencies'], reference_additions[key])
        own ? data.merge('dependencies' => own) : data
      end

      def source_reference_payload_records
        owned = baseline_owner_identities
        policy = source_reference_policy
        verified_dirs = {}
        prepare_caller_cache
        source_reference_identities.to_h do |type, identifier|
          record = build_source_reference_record(type, identifier, policy: policy, owned: owned,
                                                                   verified_dirs: verified_dirs)
          [[type.to_s, identifier], record]
        end
      end

      def baseline_owner_identities
        Array(@source_reference_baseline&.fetch('owners')).to_set do |owner|
          [owner['type'], owner['identifier']]
        end
      end

      def prepare_caller_cache
        @source_ref_caller_cache ||= {}
        @source_ref_caller_cache.clear if @source_ref_caller_cache.size > 20_000
      end

      def build_source_reference_record(type, identifier, policy:, owned:, verified_dirs:)
        read_caller = policy.caller?(type) &&
                      (source_reference_node?(type, identifier) || owned.include?([type.to_s, identifier]))
        return source_reference_caller_record(type, identifier, verified_dirs: verified_dirs) if read_caller

        node = @dependency_graph.node(identifier, type: type)
        { data: { 'type' => type.to_s, 'identifier' => identifier,
                  'file_path' => node[:file_path], 'dependencies' => [] } }
      end

      def source_reference_caller_record(type, identifier, verified_dirs: nil)
        key = self.class::TYPE_TO_EXTRACTOR_KEY.fetch(type)
        type_name = key.to_s
        filename = collision_safe_filename(identifier)
        relative = "#{type_name}/#{filename}"
        path = payload_dir.join(relative)
        data, inode_key = read_cached_caller_unit(type_name, filename, relative, verified_dirs)
        unless data.is_a?(Hash) && data['type'] == type.to_s && data['identifier'] == identifier
          raise Woods::ExtractionError, "Source-reference unit identity mismatch for #{type}:#{identifier}"
        end

        { data: data, path: path, relative: relative, extractor_key: key, cached: true, inode_key: inode_key }
      end

      def read_cached_caller_unit(type_name, filename, relative, verified_dirs)
        verified_dir = resolve_verified_type_dir(type_name, verified_dirs)
        raise IndexFile::Refused.new(:missing, relative) unless verified_dir

        cache = (@source_ref_caller_cache ||= {})
        IndexFile.open_in_directory(verified_dir, filename, relative: relative) do |io|
          read_or_fetch_caller_unit(io, relative, cache)
        end
      end

      def resolve_verified_type_dir(type_name, verified_dirs)
        return IndexFile.directory(payload_dir, type_name) unless verified_dirs
        return verified_dirs[type_name] if verified_dirs.key?(type_name)

        verified_dirs[type_name] = IndexFile.directory(payload_dir, type_name)
      end

      def read_or_fetch_caller_unit(io, relative, cache)
        st = io.stat
        inode_key = [st.dev, st.ino, st.size, st.mtime.to_r]
        cached = cache[inode_key]
        return [cached, inode_key] if cached

        bytes = io.binmode.read.force_encoding(Encoding::UTF_8)
        parsed = Woods::IndexFile.parse_json(bytes, relative, expect: Hash)
        [cache[inode_key] = slim_caller_unit_data(parsed), inode_key]
      end

      # Retain only the fields {Pass}, {Declarations}, {Projector}, and
      # {#update_reference_record} read. When a unit actually changes,
      # {#update_reference_record} reloads its full JSON from disk so every
      # unrelated field is preserved verbatim.
      def slim_caller_unit_data(parsed)
        meta = parsed['metadata']
        slim_meta = if meta.is_a?(Hash)
                      out = {}
                      REFERENCE_METADATA_KEYS.each { |k| out[k] = meta[k] if meta.key?(k) }
                      out['references'] = meta['references'] if meta.key?('references')
                      out['dynamic_dispatch'] = meta['dynamic_dispatch'] if meta.key?('dynamic_dispatch')
                      out
                    else
                      {}
                    end
        deep_freeze_value(
          {
            'type' => parsed['type'],
            'identifier' => parsed['identifier'],
            'file_path' => parsed['file_path'],
            'source_code' => parsed['source_code'],
            'dependencies' => parsed['dependencies'],
            'metadata' => slim_meta
          }
        )
      end

      def deep_freeze_value(value)
        case value
        when Hash
          value.each_value { |v| deep_freeze_value(v) }
          value.freeze
        when Array
          value.each { |v| deep_freeze_value(v) }
          value.freeze
        when String
          value.freeze
        else
          value
        end
      end

      def reference_pass(units, full:)
        Pass.new(root: Rails.root, session: @source_inputs, units: units,
                 extractor_keys: self.class::TYPE_TO_EXTRACTOR_KEY, baseline: @source_reference_baseline,
                 refreshed: @source_reference_refreshed || [], full: full, collector: source_collector,
                 policy: source_reference_policy, verified_sources: @verified_source_buffer).call
      end

      def source_reference_policy
        CallerPolicy.new(Woods.configuration.source_reference_callers)
      end

      # Shared with documentation: preserve metadata unless the owning pass changed it.
      def rewrite_source_reference_edges(record, edges, affected_types)
        data = record.fetch(:data)
        type = data.fetch('type').to_sym
        identifier = data.fetch('identifier')
        node = @dependency_graph.node(identifier, type: type)
        unit = reference_unit(data, node, edges)
        mark_dependents_dirty(identifier)
        @dependency_graph.register(unit)
        @dependency_graph.annotate(identifier, type: type, **DependencyGraph.persisted_node_attributes(node))
        mark_dependents_dirty(identifier)
        data['dependencies'] = edges
        AtomicFile.write(record.fetch(:path), json_serialize(data), durable: payload_writes_durable?)
        (@source_ref_rewritten_ids ||= Set.new).add(identifier)
        affected_types.add(record.fetch(:extractor_key))
      end

      def reference_unit(data, node, edges)
        unit = ExtractedUnit.new(type: data.fetch('type').to_sym, identifier: data.fetch('identifier'),
                                 file_path: node[:file_path])
        unit.namespace = node[:namespace]
        unit.metadata = data.fetch('metadata', {})
        unit.dependencies = edges
        unit
      end

      def write_source_reference_cache(result)
        Cache.write_with_durability(payload_dir.join(Cache::FILE_NAME), result.cache,
                                    durable: payload_writes_durable?)
        @source_reference_paths = result.paths.to_set
      end

      def write_source_reference_cache_if_changed(result)
        cache_path = payload_dir.join(Cache::FILE_NAME)
        if @source_reference_baseline_loaded && result.cache == @source_reference_baseline && cache_path.file?
          @source_reference_paths = result.paths.to_set
          return
        end

        write_source_reference_cache(result)
      end

      # The final source scan is already required by provenance publication.
      # Reuse it to reject graph evidence whose captured inputs became unstable.
      def verify_source_reference_publication!(manifest)
        return if @source_reference_paths.nil? || @source_reference_paths.empty?

        errors = manifest.data.fetch('errors')
        unstable = errors.select do |error|
          %w[source_changed_during_extraction source_changed_during_read source_file_unreadable
             source_tree_unavailable external_source_path nonregular_source unverified_symlink_directory
             undecodable_source_path
             scan_time_budget scan_file_budget scan_byte_budget].include?(error['reason'])
        end
        return if unstable.empty?

        raise Woods::ExtractionError,
              'Source-reference source changed or could not be verified before publication ' \
              "(#{source_verification_details(unstable)})"
      end

      def source_verification_details(errors)
        details = errors.first(3).map do |error|
          path = error['path']
          path ? "#{error['reason']}: #{SourcePathEncoding.diagnostic(path)}" : error['reason']
        end
        details << "#{errors.size - 3} more source verification errors" if errors.size > 3
        details.join('; ')
      end
    end
  end
end
