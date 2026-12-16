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
      VERIFIED_BUFFER_MAX_BYTES = 64 * 1024 * 1024

      # @param root [String] application root
      # @param session [SourceInputs::Session] per-run capture and consumer ledger
      # @param collector [Collector] source-only parser
      # @param verified_sources [Hash, nil] optional per-run buffer of HMAC-verified source bytes
      def initialize(root:, session:, collector:, verified_sources: nil)
        @root = File.expand_path(root.to_s)
        @session = session
        @collector = collector
        @verified_sources = verified_sources
        @verified_buffer_bytes = 0
      end

      # @param units [Array<Hash>] complete typed unit set
      # @param baseline [Hash, nil] validated prior cache
      # @param fresh [Proc] true only for genuinely re-extracted units
      # @param extractor_keys [Hash{Symbol => Symbol}] consumer mapping
      # @return [Hash] relative paths to identity and candidate evidence
      PARALLEL_PARSE_MIN_FILES = 100

      def call(units:, baseline:, fresh:, extractor_keys:, verify_cached: false)
        prepare_call_state(baseline, verify_cached: verify_cached)
        grouped = group_sources(units)
        files = {}
        to_parse, to_verify = collect_cached_and_pending(grouped, files, fresh, extractor_keys)
        verify_cached_paths(to_verify, files)
        parse_uncached_paths(to_parse, files)
        files
      end

      def prepare_call_state(baseline, verify_cached: false)
        @bytes = 0
        @baseline = baseline
        @verify_cached = verify_cached
        @trusted_baseline = @session.respond_to?(:trusted_reference_baseline?) &&
                            @session.trusted_reference_baseline?(baseline)
        @baseline_owners = Array(baseline&.fetch('owners')).to_h do |owner|
          [owner.values_at('type', 'identifier'), owner]
        end
      end
      private :prepare_call_state

      def collect_cached_and_pending(grouped, files, fresh, extractor_keys)
        baseline_files = @baseline ? @baseline.fetch('files') : {}
        to_parse = []
        to_verify = []
        grouped.keys.sort.each do |path|
          identity = captured_identity(path)
          next unless identity

          grouped.fetch(path).each { |unit| verify_consumption(unit, path, fresh, extractor_keys) }
          classify_path(path, identity, baseline_files[path], files, to_parse, to_verify)
        end
        [to_parse, to_verify]
      end
      private :collect_cached_and_pending

      def classify_path(path, identity, prior, files, to_parse, to_verify) # rubocop:disable Metrics/ParameterLists -- internal partition step
        if prior && prior['identity'] == identity
          if cached_entry_verified?(path)
            files[path] = prior
          else
            files[path] = nil
            to_verify << [path, prior]
          end
        else
          files[path] = nil
          to_parse << path
        end
      end
      private :classify_path

      def cached_entry_verified?(path)
        return true unless @verify_cached

        @session.respond_to?(:verified_unchanged_since_capture?) && @session.verified_unchanged_since_capture?(path)
      end
      private :cached_entry_verified?

      def verify_cached_paths(to_verify, files)
        to_verify.each do |path, prior|
          _id, src = read_budgeted_source(path)
          buffer_verified_source(path, src)
          files[path] = prior
        end
      end
      private :verify_cached_paths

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
          buffer_verified_source(path, src)
          files[path] = { 'identity' => id, 'analysis' => analyze_source(path, src) }
        end
      end

      def parse_paths_parallel(paths, files)
        return if parallel_read_and_analyzed?(paths, files)

        sources = read_sources_for_parallel(paths)
        parsed = parallel_analyze_sources(sources)
        store_parallel_or_fallback(sources, parsed, files)
      end

      def parallel_read_and_analyzed?(paths, files)
        reader_config = parallel_reader_config
        return false unless reader_config

        parsed = parallel_read_and_analyze(paths, reader_config)
        return false unless parsed

        apply_parallel_results(paths, parsed, files)
        true
      end

      def read_sources_for_parallel(paths)
        paths.map do |path|
          id, src = read_budgeted_source(path)
          buffer_verified_source(path, src)
          [path, id, src]
        end
      end

      def store_parallel_or_fallback(sources, parsed, files)
        if parsed
          parsed.each { |path, entry| files[path] = entry }
        else
          sources.each { |path, id, src| files[path] = { 'identity' => id, 'analysis' => analyze_source(path, src) } }
        end
      end

      def parallel_reader_config
        return nil unless @session.respond_to?(:fork_reader_config)
        return nil if Woods::Extraction::ForkPool::PoolSupport.mocked_object?(@session)

        @session.fork_reader_config
      end

      def parallel_read_and_analyze(paths, reader_config)
        workers = [Woods::Extraction::ForkPool.worker_count(paths.size), 6].min
        return nil if workers < 2
        return nil unless estimated_bytes_within_budget?(paths)

        items = paths.map { |path| [path, @session.source_identity(path)] }
        buckets = distribute_sources(items, workers)
        Woods::Extraction::ForkPool::PoolSupport.disconnect!
        children = spawn_reader_workers(buckets, reader_config, buffer_limit: VERIFIED_BUFFER_MAX_BYTES / buckets.size)
        results = collect_source_workers(children)
        merge_reader_worker_results(results)
      end

      def estimated_bytes_within_budget?(paths)
        total = @bytes
        paths.each do |path|
          total += File.size(File.join(@root, path))
          return false if total > MAX_SOURCE_BYTES
        end
        true
      rescue SystemCallError
        false
      end

      def spawn_reader_workers(buckets, reader_config, buffer_limit:)
        children = []
        buckets.each do |bucket|
          reader, writer = IO.pipe
          pid = safe_fork_worker(reader, writer) do
            fork_reader_worker(bucket, reader_config, buffer_limit, reader, writer)
          end
          writer.close
          children << [pid, reader]
        end
        children
      rescue Exception # rubocop:disable Lint/RescueException -- clean up started workers on fork failure
        cleanup_source_workers(children)
        raise
      end

      def fork_reader_worker(bucket, reader_config, buffer_limit, reader, writer)
        Process.fork do
          reader.close
          writer.binmode
          run_reader_worker_bucket(bucket, reader_config, buffer_limit, writer)
        ensure
          writer.close unless writer.closed?
          exit!(0)
        end
      end

      def run_reader_worker_bucket(bucket, reader_config, buffer_limit, writer)
        stable_reader = SourceInputs::StableReader.new(**reader_config)
        worker_collector = @collector.respond_to?(:raw_collector) ? @collector.raw_collector : @collector
        buffered = 0
        current_path = nil
        out = bucket.map do |path, identity|
          current_path = path
          source = stable_reader.read(path, identity: identity)
          bytes = source.fetch('source')
          entry = { 'identity' => source.fetch('identity'), 'analysis' => analyze_with(worker_collector, path, bytes) }
          kept = if @verified_sources && buffered + bytes.bytesize <= buffer_limit
                   buffered += bytes.bytesize
                   bytes
                 end
          [path, entry, bytes.bytesize, kept]
        end
        Marshal.dump({ ok: out }, writer)
      rescue SourceInputs::StableReader::Error => e
        Marshal.dump({ stable_error: [current_path.to_s, e.reason] }, writer)
      rescue StandardError => e
        Marshal.dump({ error: e.message }, writer)
      end

      def merge_reader_worker_results(results)
        merged = {}
        results.each do |res|
          return nil unless res.is_a?(Hash)

          raise_stable_error(*res[:stable_error]) if res[:stable_error]
          raise Woods::ExtractionError, res[:error] if res[:error]

          res[:ok].each { |path, entry, size, src| merged[path] = [entry, size, src] }
        end
        merged
      end

      def apply_parallel_results(paths, parsed, files)
        paths.each do |path|
          entry, size, src = parsed.fetch(path)
          @bytes += size
          raise Woods::ExtractionError, 'Source-reference parse byte budget exceeded' if @bytes > MAX_SOURCE_BYTES

          buffer_verified_source(path, src) if src
          files[path] = entry
        end
      end

      def buffer_verified_source(path, bytes)
        return unless @verified_sources && bytes
        return if @verified_buffer_bytes + bytes.bytesize > VERIFIED_BUFFER_MAX_BYTES

        @verified_buffer_bytes += bytes.bytesize
        @verified_sources[path] = bytes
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
        return false unless @collector.respond_to?(:fork_parallelizable?) && @collector.fork_parallelizable?

        Woods::Extraction::ForkPool.fork_safe_for_cpu?(count)
      end

      def parallel_analyze_sources(sources)
        workers = [Woods::Extraction::ForkPool.worker_count(sources.size), 6].min
        return nil if workers < 2

        buckets = distribute_sources(sources, workers)
        Woods::Extraction::ForkPool::PoolSupport.disconnect!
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
        children = []
        buckets.each do |bucket|
          reader, writer = IO.pipe
          pid = safe_fork_worker(reader, writer) { fork_source_worker(bucket, reader, writer) }
          writer.close
          children << [pid, reader]
        end
        children
      rescue Exception # rubocop:disable Lint/RescueException -- clean up started workers on fork failure
        cleanup_source_workers(children)
        raise
      end

      def safe_fork_worker(reader, writer)
        yield
      rescue Exception # rubocop:disable Lint/RescueException -- close pipe endpoints if fork raises
        reader.close unless reader.closed?
        writer.close unless writer.closed?
        raise
      end

      def cleanup_source_workers(children)
        children.each do |pid, reader|
          reader.close unless reader.closed?
          terminate_worker(pid)
        end
        children.map(&:first).each { |pid| reap_worker(pid) }
      end

      def terminate_worker(pid)
        Process.kill('TERM', pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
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
        threads.map(&:value)
      ensure
        children.each do |(pid, reader)|
          reader.close unless reader.closed?
          reap_worker(pid)
        end
      end

      def read_worker_stream(reader)
        reader.binmode
        raw = reader.read
        reader.close unless reader.closed?
        raw && !raw.empty? ? Marshal.load(raw) : nil # rubocop:disable Security/MarshalLoad -- private pipe from forked child
      rescue ArgumentError, TypeError, IOError
        nil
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
        analyze_with(@collector, path, source)
      end

      def analyze_with(collector, path, source)
        result = collector.call(source)
        raise Woods::ExtractionError, "Could not parse source references in #{path}" if result['parse_error']

        dispatch = Extractors::ConstantRegistryScanner.call(source)
        dispatch.empty? ? result : result.merge('dispatch' => dispatch)
      end

      def stable_source(path)
        @session.read_source(path)
      rescue SourceInputs::StableReader::Error => e
        raise_stable_error(path, e.reason)
      end

      def raise_stable_error(path, reason)
        raise Woods::ExtractionError, "Could not verify source references in #{path}: #{reason}. " \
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
