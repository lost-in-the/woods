# frozen_string_literal: true

require 'etc'
require_relative '../source_inputs/consumer_errors'
require_relative 'served_pools'

module Woods
  module Extraction
    # Runs full-extraction families across forked worker processes so CPU-bound
    # Prism parsing and Ruby introspection bypass the GVL while sharing the
    # booted Rails heap copy-on-write (WDS-236).
    #
    # Falls back transparently to the threaded pool whenever forking is
    # unsupported or unsafe (non-forking Ruby, multi-threaded host process such
    # as Puma or `woods:watch`, in-memory SQLite databases, fewer than 2
    # available workers, or anonymous test extractor doubles).
    module ForkPool # rubocop:disable Metrics/ModuleLength -- cohesive process coordinator with private IPC helpers
      MAX_WORKERS = 4
      SAFE_BACKGROUND_THREAD_NAMES = ['AR Pool Reaper'].freeze

      # Rough relative CPU weight per extractor family for LPT bin packing so
      # the heaviest families (models, controllers, views) run on separate
      # workers rather than landing sequentially in the same child.
      FAMILY_WEIGHTS = {
        models: 100, controllers: 60, views: 50, rails_source: 45,
        services: 40, gem_source: 35, components: 25, phlex: 25,
        graphql: 25, specs: 25, graphql_operations: 20, poros: 20,
        js_modules: 20, jobs: 15, mailers: 15, concerns: 15,
        serializers: 15, docs: 15, migrations: 15
      }.freeze

      # Lightweight stand-in placed in `Extractor#@extractors[type]` so summary
      # warnings and {SourceInputs::ConsumerErrors} checks work identically to
      # in-process extractors.
      class WorkerConsumer
        attr_reader :warnings

        def initialize(warnings:, failed:, schema_failures:)
          @warnings = warnings
          @woods_source_consumer_failed = failed
          @woods_schema_read_failures = schema_failures
        end
      end

      # ActiveRecord pool inspection and disconnect helpers shared between parent
      # and forked worker processes.
      module PoolSupport
        module_function

        def in_memory_database?
          return false unless defined?(ActiveRecord::Base)

          all_pools.any? do |pool|
            db = pool.db_config.database.to_s if pool.respond_to?(:db_config)
            db == ':memory:' || db&.include?('mode=memory')
          end
        rescue StandardError
          true
        end

        def disconnect!
          return unless defined?(ActiveRecord::Base)

          ActiveRecord::Base.connection_handler.clear_all_connections!
        rescue StandardError
          nil
        end

        def all_pools
          return [] unless defined?(ActiveRecord::Base)

          handler = ActiveRecord::Base.connection_handler
          if handler.respond_to?(:all_connection_pools)
            handler.all_connection_pools
          elsif handler.respond_to?(:connection_pool_list)
            handler.connection_pool_list
          else
            []
          end
        rescue StandardError
          []
        end

        def live_map
          all_pools.each_with_object({}) do |pool, map|
            key = key_for(pool)
            map[key] = pool if key
          end
        end

        def key_for(pool)
          return nil unless pool

          if pool.respond_to?(:db_config) && pool.db_config
            cfg = pool.db_config
            [cfg.name.to_s, cfg.env_name.to_s, cfg.database.to_s]
          else
            pool.object_id.to_s
          end
        rescue StandardError
          nil
        end
      end

      # Executes one bucket of extractor families inside a forked child and
      # writes the serialized payload back to the parent's private pipe.
      module ChildRunner
        module_function

        def execute(bucket, writer)
          payload = run_bucket(bucket)
          write_payload(writer, payload)
        rescue StandardError => e
          write_payload(
            writer,
            { status: :child_crash, error_class: e.class.name, message: e.message, types: bucket.map(&:first) }
          )
        ensure
          PoolSupport.disconnect!
          close_quietly(writer)
          exit!(0)
        end

        def run_bucket(bucket)
          entries = []
          served_keys = []
          ServedPools.during do |served|
            bucket.each { |type, klass| entries << run_family(type, klass) }
            served_keys = served.pool_keys { |pool| PoolSupport.key_for(pool) }
          end
          { status: :ok, entries: entries, served_pools: served_keys }
        end

        def run_family(type, extractor_class)
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          extractor = extractor_class.new
          units = extractor.extract_all
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

          entry = build_entry(type, extractor, units, elapsed)
          Marshal.dump(entry)
          entry
        rescue TypeError
          { status: :rerun_in_parent, type: type }
        rescue StandardError => e
          { status: :error, type: type, error_class: e.class.name, message: e.message }
        end

        def build_entry(type, extractor, units, elapsed)
          raw_failures = extractor.instance_variable_get(SourceInputs::ConsumerErrors::READ_FAILURES)
          schema_failures = Array(raw_failures).map { |f| { kind: f[:kind], pool_key: PoolSupport.key_for(f[:pool]) } }
          {
            status: :ok,
            type: type,
            units: units,
            elapsed: elapsed,
            warnings: extractor.respond_to?(:warnings) ? Array(extractor.warnings) : [],
            failed: SourceInputs::ConsumerErrors.failed?(extractor),
            schema_failures: schema_failures
          }
        end

        def write_payload(writer, payload)
          writer.write(Marshal.dump(payload))
          writer.flush
        rescue StandardError
          nil
        end

        def close_quietly(io)
          io.close
        rescue StandardError
          nil
        end
      end

      module_function

      # Whether forked extraction is safe and worthwhile in the current process.
      #
      # @param families [Array<Array(Symbol, Class)>]
      # @return [Boolean]
      def eligible?(families)
        return false unless process_forkable? && worker_count(families.size) >= 2
        return false unless named_extractor_classes?(families)

        !PoolSupport.in_memory_database?
      end

      def process_forkable?
        ENV.fetch('WOODS_FORK_EXTRACTION', nil) != '0' && Process.respond_to?(:fork) && safe_threads_only?
      end
      private_class_method :process_forkable?

      def safe_threads_only?
        Thread.list.all? do |thread|
          thread.equal?(Thread.current) || SAFE_BACKGROUND_THREAD_NAMES.include?(thread.name)
        end
      end
      private_class_method :safe_threads_only?

      def named_extractor_classes?(families)
        families.all? { |(_type, klass)| klass.is_a?(Class) && !klass.name.nil? }
      end
      private_class_method :named_extractor_classes?

      # Number of worker processes to spawn for `family_count` extractor families.
      #
      # @param family_count [Integer]
      # @return [Integer]
      def worker_count(family_count)
        configured = ENV.fetch('WOODS_FORK_WORKERS', nil).to_i
        cap = configured.positive? ? configured : MAX_WORKERS
        [Etc.nprocessors, cap, family_count].min
      rescue StandardError
        1
      end

      # Partition `families` into `count` buckets using Longest-Processing-Time
      # (LPT) greedy bin packing.
      #
      # @param families [Array<Array(Symbol, Class)>]
      # @param count [Integer]
      # @return [Array<Array<Array(Symbol, Class)>>]
      def partition(families, count)
        buckets = Array.new(count) { { weight: 0, items: [] } }
        sorted = families.sort_by { |(type, _klass)| [-FAMILY_WEIGHTS.fetch(type, 10), type.to_s] }
        sorted.each do |pair|
          lightest = buckets.min_by { |b| b[:weight] }
          lightest[:items] << pair
          lightest[:weight] += FAMILY_WEIGHTS.fetch(pair.first, 10)
        end
        buckets.map { |b| b[:items] }.reject(&:empty?)
      end

      # Execute `families` across forked workers and return per-family results
      # plus served pool identities.
      #
      # @param families [Array<Array(Symbol, Class)>]
      # @return [Hash] `{ results:, consumers:, timings:, rerun:, failures:, served_pools: }`
      def run(families)
        buckets = partition(families, worker_count(families.size))
        PoolSupport.disconnect!

        workers = buckets.map { |bucket| spawn_worker(bucket) }
        merge_worker_payloads(read_all_workers(workers))
      end

      def spawn_worker(bucket)
        reader, writer = IO.pipe
        reader.binmode
        writer.binmode

        pid = Process.fork do
          reader.close
          ChildRunner.execute(bucket, writer)
        end
        writer.close
        { pid: pid, reader: reader, bucket: bucket }
      end
      private_class_method :spawn_worker

      def read_all_workers(workers)
        workers.map do |worker|
          Thread.new do
            bytes = worker[:reader].read
            worker[:reader].close
            _pid, status = Process.waitpid2(worker[:pid])
            decode_worker_bytes(bytes, status, worker[:bucket])
          end
        end.map(&:value)
      end
      private_class_method :read_all_workers

      def decode_worker_bytes(bytes, status, bucket)
        if status.success? && bytes && !bytes.empty?
          Marshal.load(bytes) # rubocop:disable Security/MarshalLoad -- private anonymous pipe from our own forked child
        else
          { status: :child_crash, error_class: 'ProcessExit', message: "worker exited #{status.exitstatus}",
            types: bucket.map(&:first) }
        end
      rescue StandardError => e
        { status: :child_crash, error_class: e.class.name, message: e.message, types: bucket.map(&:first) }
      end
      private_class_method :decode_worker_bytes

      def merge_worker_payloads(payloads)
        pool_map = PoolSupport.live_map
        out = { results: {}, consumers: {}, timings: {}, rerun: [], failures: [], served_pools: [] }
        payloads.each { |payload| merge_one_payload(payload, pool_map, out) }
        out
      end
      private_class_method :merge_worker_payloads

      def merge_one_payload(payload, pool_map, out)
        if payload[:status] != :ok
          msg = "#{payload[:error_class]}: #{payload[:message]}"
          Array(payload[:types]).each { |type| out[:failures] << [type, msg] }
          return
        end

        payload[:entries].each { |entry| merge_entry(entry, pool_map, out) }
        Array(payload[:served_pools]).each do |key|
          pool = pool_map[key]
          out[:served_pools] << pool if pool
        end
      end
      private_class_method :merge_one_payload

      def merge_entry(entry, pool_map, out)
        case entry[:status]
        when :ok
          record_ok_entry(entry, pool_map, out)
        when :rerun_in_parent
          out[:rerun] << entry[:type]
        else
          out[:failures] << [entry[:type], "#{entry[:error_class]}: #{entry[:message]}"]
        end
      end
      private_class_method :merge_entry

      def record_ok_entry(entry, pool_map, out)
        type = entry[:type]
        out[:results][type] = entry[:units]
        out[:timings][type] = entry[:elapsed]
        schema_failures = Array(entry[:schema_failures]).map { |f| { kind: f[:kind], pool: pool_map[f[:pool_key]] } }
        out[:consumers][type] = WorkerConsumer.new(
          warnings: entry[:warnings], failed: entry[:failed], schema_failures: schema_failures
        )
      end
      private_class_method :record_ok_entry
    end
  end
end
