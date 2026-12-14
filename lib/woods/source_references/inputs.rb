# frozen_string_literal: true

require_relative 'registry'
require_relative '../extractors/constant_registry_scanner'
require_relative '../source_inputs/stable_reader'
require_relative '../extraction/fork_pool'

module Woods
  module SourceReferences
    # Collects original, captured sources once per path and reuses only candidates
    # whose keyed identity still matches. Reads never advance runtime provenance.
    class Inputs # rubocop:disable Metrics/ClassLength -- includes bounded parallel parser for large cold runs
      MAX_SOURCE_BYTES = 256 * 1024 * 1024

      # @param root [String] application root
      # @param session [SourceInputs::Session] per-run capture and consumer ledger
      # @param collector [Collector] source-only parser
      def initialize(root:, session:, collector:)
        @root = File.expand_path(root.to_s)
        @session = session
        @collector = collector
      end

      # @param units [Array<Hash>] complete typed unit set
      # @param baseline [Hash, nil] validated prior cache
      # @param fresh [Proc] true only for genuinely re-extracted units
      # @param extractor_keys [Hash{Symbol => Symbol}] consumer mapping
      # @return [Hash] relative paths to identity and candidate evidence
      PARALLEL_PARSE_MIN_FILES = 100

      def call(units:, baseline:, fresh:, extractor_keys:)
        prepare_call_state(baseline)
        grouped = group_sources(units)
        files = {}
        to_parse = collect_cached_and_pending(grouped, files, fresh, extractor_keys)
        parse_uncached_paths(to_parse, files)
        files
      end

      def prepare_call_state(baseline)
        @bytes = 0
        @baseline = baseline
        @trusted_baseline = @session.respond_to?(:trusted_reference_baseline?) &&
                            @session.trusted_reference_baseline?(baseline)
        @baseline_owners = Array(baseline&.fetch('owners')).to_h do |owner|
          [owner.values_at('type', 'identifier'), owner]
        end
      end
      private :prepare_call_state

      def collect_cached_and_pending(grouped, files, fresh, extractor_keys)
        baseline_files = @baseline ? @baseline.fetch('files') : {}
        grouped.keys.sort.each_with_object([]) do |path, to_parse|
          identity = captured_identity(path)
          next unless identity

          grouped.fetch(path).each { |unit| verify_consumption(unit, path, fresh, extractor_keys) }
          prior = baseline_files[path]
          if prior && prior['identity'] == identity
            files[path] = prior
          else
            files[path] = nil
            to_parse << path
          end
        end
      end
      private :collect_cached_and_pending

      # @param path [String, nil] unit source path
      # @return [String, nil] application-relative path, or nil outside the root
      def relative(path)
        return if path.nil? || path.to_s.empty?

        absolute = File.expand_path(path.to_s, @root)
        absolute.delete_prefix("#{@root}/") if absolute.start_with?("#{@root}/")
      end

      private

      def group_sources(units)
        grouped = Hash.new { |hash, path| hash[path] = [] }
        units.select { |unit| eligible?(unit) }.each do |unit|
          SourceContributors.paths(unit).each do |source_path|
            path = relative(source_path)
            raise Woods::ExtractionError, 'Invalid source-reference contributor path' unless eligible_path?(path)

            grouped[path] << unit
          end
        end
        grouped
      end

      def eligible?(unit)
        path = relative(unit['file_path'])
        Registry::TYPES.include?(unit['type']&.to_sym) && eligible_path?(path) &&
          RuntimeLookup::CONSTANT.match?(unit['identifier'].to_s)
      end

      def eligible_path?(path)
        path&.end_with?('.rb') && path.match?(%r{\A(?:app|lib)/}) &&
          path.split('/').none? { |part| %w[vendor node_modules assets].include?(part) }
      end

      def captured_identity(path)
        identity = @session.source_identity(path)
        absolute = File.join(@root, path)
        if identity.nil? && (File.exist?(absolute) || File.symlink?(absolute))
          raise Woods::ExtractionError, uncaptured_message(path)
        end

        identity
      end

      def uncaptured_message(path)
        message = "Source-reference input was not captured: #{path}"
        gap = @session.capture_gap(path) if @session.respond_to?(:capture_gap)
        return message unless gap

        "#{message}. The source capture was incomplete: #{gap}. Retry the complete extraction; " \
          'the previous published generation remains active.'
      end

      def parse_uncached_paths(paths, files)
        return if paths.empty?
        return parse_paths_parallel(paths, files) if parallel_parse_eligible?(paths.size)

        paths.each do |path|
          id, src = read_budgeted_source(path)
          files[path] = { 'identity' => id, 'analysis' => analyze_source(path, src) }
        end
      end

      def parse_paths_parallel(paths, files)
        sources = paths.map { |path| [path, *read_budgeted_source(path)] }
        parsed = parallel_analyze_sources(sources)
        if parsed
          parsed.each { |path, entry| files[path] = entry }
        else
          sources.each { |path, id, src| files[path] = { 'identity' => id, 'analysis' => analyze_source(path, src) } }
        end
      end

      def read_budgeted_source(path)
        source = stable_source(path)
        bytes = source.fetch('source')
        @bytes += bytes.bytesize
        raise Woods::ExtractionError, 'Source-reference parse byte budget exceeded' if @bytes > MAX_SOURCE_BYTES

        [source.fetch('identity'), bytes]
      end

      def parallel_parse_eligible?(count)
        return false if count < PARALLEL_PARSE_MIN_FILES
        return false unless @collector.instance_of?(Collector)

        Extraction::ForkPool.fork_safe_for_cpu?(count)
      end

      def parallel_analyze_sources(sources)
        workers = [Extraction::ForkPool.worker_count(sources.size), 6].min
        return nil if workers < 2

        buckets = distribute_sources(sources, workers)
        Extraction::ForkPool::PoolSupport.disconnect!
        children = spawn_source_workers(buckets)
        results = collect_source_workers(children)
        merge_source_worker_results(results)
      end

      def distribute_sources(sources, workers)
        buckets = Array.new(workers) { [] }
        sources.each_with_index { |item, i| buckets[i % workers] << item }
        buckets.reject(&:empty?)
      end

      def spawn_source_workers(buckets)
        buckets.map do |bucket|
          reader, writer = IO.pipe
          pid = fork_source_worker(bucket, reader, writer)
          writer.close
          [pid, reader]
        end
      end

      def fork_source_worker(bucket, reader, writer)
        Process.fork do
          reader.close
          writer.binmode
          run_source_worker_bucket(bucket, writer)
        ensure
          writer.close unless writer.closed?
          exit!(0)
        end
      end

      def run_source_worker_bucket(bucket, writer)
        out = bucket.map { |path, id, src| [path, { 'identity' => id, 'analysis' => analyze_source(path, src) }] }
        Marshal.dump({ ok: out }, writer)
      rescue StandardError => e
        Marshal.dump({ error: e.message }, writer)
      end

      def collect_source_workers(children)
        threads = children.map { |(_pid, reader)| Thread.new { read_worker_stream(reader) } }
        results = threads.map(&:value)
        children.each { |(pid, _reader)| reap_worker(pid) }
        results
      end

      def read_worker_stream(reader)
        reader.binmode
        raw = reader.read
        reader.close unless reader.closed?
        raw && !raw.empty? ? Marshal.load(raw) : nil # rubocop:disable Security/MarshalLoad -- private pipe from forked child
      end

      def reap_worker(pid)
        Process.waitpid(pid)
      rescue Errno::ECHILD
        nil
      end

      def merge_source_worker_results(results)
        merged = {}
        results.each do |res|
          return nil unless res.is_a?(Hash)
          raise Woods::ExtractionError, res[:error] if res[:error]

          res[:ok].each { |path, entry| merged[path] = entry }
        end
        merged
      end

      def analyze_source(path, source)
        result = @collector.call(source)
        raise Woods::ExtractionError, "Could not parse source references in #{path}" if result['parse_error']

        dispatch = Extractors::ConstantRegistryScanner.call(source)
        dispatch.empty? ? result : result.merge('dispatch' => dispatch)
      end

      def stable_source(path)
        @session.read_source(path)
      rescue SourceInputs::StableReader::Error => e
        raise Woods::ExtractionError, "Could not verify source references in #{path}: #{e.reason}. " \
                                      'Retry the complete extraction batch in a fresh process against stable source; ' \
                                      'the previous published generation remains active.'
      end

      def retained_owner?(unit, path)
        return false unless @trusted_baseline

        prior = @baseline_owners[unit.values_at('type', 'identifier')]
        return false unless prior

        paths = SourceContributors.paths(unit).map { |source| relative(source) }
        paths.include?(path) && (prior['file_paths'] || [prior['file_path']]) == paths
      end

      def verify_consumption(unit, path, fresh, extractor_keys)
        return if fresh.call(unit)

        consumer = extractor_keys[unit['type'].to_sym]
        unchanged = @baseline&.dig('files', path, 'identity') == @session.source_identity(path)
        return if unchanged && consumer && (@session.consumed_source?(consumer, path) || retained_owner?(unit, path))

        raise RebuildRequired, "Source-reference baseline needs a full extraction: unverified source #{path}. " \
                               'Run bin/rails woods:extract; the previous published generation remains active.'
      end
    end
  end
end
