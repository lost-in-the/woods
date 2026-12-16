# frozen_string_literal: true

require 'etc'
require_relative '../atomic_file'
require_relative '../container_attribution'
require_relative '../source_size'
require_relative '../source_line_map'
require_relative '../method_table'
require_relative '../callback_sites'
require_relative '../extractors/test_examples'
require_relative '../source_inputs/consumer_errors'
require_relative 'served_pools'

module Woods
  module Extraction
    # Runs full-extraction workloads across forked worker processes so CPU-bound
    # Prism parsing, Ruby introspection, per-unit enrichment, and JSON output
    # bypass the GVL while sharing the booted Rails heap copy-on-write.
    #
    # Unlike whole-family-only partitioning (which is bottlenecked by the single
    # heaviest family, e.g. models), this pool also shards heavy families
    # (`:models`, `:controllers`, `:database_tables`) across all workers so every
    # CPU core contributes to the critical path. Co-locating each model shard
    # with the tables it owns preserves per-worker schema-cache reuse.
    #
    # Falls back transparently to in-process/threaded execution whenever forking
    # is unsupported or unsafe (non-forking Ruby, multi-threaded host process
    # such as Puma or `woods:watch`, in-memory SQLite databases, single-connection
    # pools, stubbed connections/pools in specs, or anonymous extractor doubles).
    module ForkPool # rubocop:disable Metrics/ModuleLength -- cohesive fork coordinator with safety guards and IPC
      DEFAULT_MAX_WORKERS = 8
      SHARD_THRESHOLD = 24
      WRITE_MIN_UNITS = 200
      SAFE_BACKGROUND_THREAD_NAMES = ['AR Pool Reaper'].freeze

      # Rough relative CPU weight per unsharded extractor family for LPT bin packing.
      FAMILY_WEIGHTS = {
        models: 100, controllers: 60, database_tables: 45, view_templates: 40,
        rails_source: 35, services: 30, concerns: 25, test_mappings: 25,
        components: 20, view_components: 20, graphql: 20, graphql_operations: 20,
        poros: 20, js_modules: 20, jobs: 15, mailers: 15, routes: 15,
        serializers: 15, libs: 15, docs: 15, migrations: 15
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
      module PoolSupport # rubocop:disable Metrics/ModuleLength -- cohesive ActiveRecord pool inspection and key helpers
        module_function

        def safe_for_fork?
          return true unless defined?(ActiveRecord::Base)

          pools = all_pools
          return true if pools.empty?

          pools.all? { |pool| pool_fork_safe?(pool) } && unique_pool_keys?(pools)
        rescue StandardError
          false
        end

        def unique_pool_keys?(pools)
          keys = pools.map { |pool| key_for(pool) }
          keys.none?(&:nil?) && keys.uniq.size == pools.size
        end

        def pool_fork_safe?(pool)
          return false if in_memory_pool?(pool) || small_or_busy_pool?(pool)
          return false if mocked_object?(pool) || mocked_connections?(pool)

          true
        rescue StandardError
          false
        end

        def small_or_busy_pool?(pool)
          (pool.respond_to?(:size) && pool.size.to_i < 2) ||
            (pool.respond_to?(:stat) && pool.stat[:busy].to_i.positive?)
        end

        def in_memory_pool?(pool)
          db = pool_database_name(pool)
          return true if db.nil? || db.empty?

          db == ':memory:' || db.include?('mode=memory')
        end

        def pool_database_name(pool)
          return pool.db_config.database.to_s if pool.respond_to?(:db_config) && pool.db_config
          return legacy_pool_config(pool)&.[](:database)&.to_s if pool.respond_to?(:spec)

          nil
        end

        def legacy_pool_config(pool)
          cfg = pool.spec&.config
          return nil unless cfg.is_a?(Hash)

          cfg.transform_keys(&:to_sym)
        end

        def mocked_connections?(pool)
          return false unless pool.respond_to?(:connections)

          pool.connections.any? { |conn| mocked_object?(conn) }
        rescue StandardError
          true
        end

        def mocked_object?(obj)
          return false unless defined?(RSpec::Mocks)

          RSpec::Mocks.space.registered?(obj)
        rescue StandardError
          false
        end

        def any_instance_stubs_active?
          return false unless defined?(RSpec::Mocks)

          !RSpec::Mocks.space.any_instance_recorders.empty?
        rescue StandardError
          false
        end

        def active_record_7_1?
          ::ActiveRecord.respond_to?(:version) && ::ActiveRecord.version >= Gem::Version.new('7.1')
        end

        def disconnect!
          return unless defined?(ActiveRecord::Base) && ActiveRecord::Base.respond_to?(:connection_handler)

          all_pools.each do |pool|
            pool.disconnect! if pool.respond_to?(:disconnect!)
          rescue StandardError
            next
          end
        rescue StandardError
          nil
        end

        def all_pools
          return [] unless defined?(ActiveRecord::Base) && ActiveRecord::Base.respond_to?(:connection_handler)

          handler = ActiveRecord::Base.connection_handler
          if handler.respond_to?(:all_connection_pools)
            handler.all_connection_pools
          elsif handler.respond_to?(:connection_pool_list)
            pool_list_from(handler)
          else
            []
          end
        rescue StandardError
          []
        end

        def pool_list_from(handler)
          meth = handler.method(:connection_pool_list)
          return Array(handler.connection_pool_list) if meth.arity.zero? || !active_record_7_1?

          Array(handler.connection_pool_list(:all))
        end

        def live_map
          all_pools.each_with_object({}) do |pool, map|
            key = key_for(pool)
            map[key] = pool if key
          end
        end

        def key_for(pool)
          return nil unless pool

          cfg = pool.respond_to?(:db_config) ? pool.db_config : nil
          return db_config_key(pool, cfg) if cfg

          legacy = pool.respond_to?(:spec) ? legacy_pool_config(pool) : nil
          return legacy_config_key(pool, legacy) if legacy

          pool.object_id.to_s
        rescue StandardError
          nil
        end

        def legacy_config_key(pool, cfg)
          [
            pool_owner(pool),
            pool.spec.respond_to?(:name) ? pool.spec.name.to_s : '',
            cfg[:database].to_s, cfg[:adapter].to_s,
            cfg[:host].to_s, cfg[:port].to_s, cfg[:schema_search_path].to_s
          ]
        end

        def db_config_key(pool, cfg)
          hash = cfg.respond_to?(:configuration_hash) ? cfg.configuration_hash : nil
          hash = {} unless hash.is_a?(Hash)
          [
            pool_owner(pool),
            cfg.name.to_s, cfg.env_name.to_s, cfg.database.to_s,
            pool_attr(pool, :role), pool_attr(pool, :shard), pool_attr(cfg, :adapter),
            hash[:host].to_s, hash[:port].to_s, hash[:schema_search_path].to_s
          ]
        end

        def pool_owner(pool)
          if pool.respond_to?(:pool_config) && pool.pool_config.respond_to?(:connection_specification_name)
            return pool.pool_config.connection_specification_name.to_s
          end
          return pool.connection_class.name.to_s if pool.respond_to?(:connection_class) && pool.connection_class
          return pool.spec_name.to_s if pool.respond_to?(:spec_name)

          ''
        end

        def pool_attr(obj, attr)
          obj.respond_to?(attr) ? obj.public_send(attr).to_s : ''
        end
      end

      # Executes one worker's slice (optional model/table/controller shards plus
      # whole families) inside a forked child and streams results back over a pipe.
      module ChildRunner # rubocop:disable Metrics/ModuleLength -- cohesive child-side worker execution and IPC framing
        module_function

        def execute(plan, writer, concern_classification:, root:, enrich:)
          writer.binmode
          served_keys = run_plan(plan, writer, concern_classification: concern_classification,
                                               root: root, enrich: enrich)
          write_frame(writer, [:done, served_keys])
        rescue StandardError => e
          write_frame(writer, [:child_crash, e.class.name, e.message])
        ensure
          PoolSupport.disconnect!
          close_quietly(writer)
          exit!(0)
        end

        def run_plan(plan, writer, concern_classification:, root:, enrich:)
          SchemaReads.reset_for_fork! if defined?(SchemaReads)
          live_pools = PoolSupport.live_map
          rebound_catalog = rebind_table_catalog(plan[:table_catalog], live_pools) if plan[:table_catalog]

          served_keys = []
          ServedPools.during do |served|
            plan[:shards].each do |shard|
              entry = run_shard(shard, root: root, enrich: enrich, table_catalog: rebound_catalog)
              write_entry_frame(writer, entry, shard[:type])
            end
            plan[:families].each do |type, klass|
              entry = run_family(type, klass, context: { concern_classification: concern_classification,
                                                         root: root, enrich: enrich, table_catalog: rebound_catalog })
              write_entry_frame(writer, entry, type)
            end
            served_keys = served.pool_keys { |pool| PoolSupport.key_for(pool) }
          end
          served_keys
        end

        def write_entry_frame(writer, entry, type)
          bytes = begin
            Marshal.dump([:entry, entry])
          rescue TypeError
            Marshal.dump([:entry, { status: :rerun_in_parent, type: type }])
          end
          writer.write(bytes)
        end

        def write_frame(writer, frame)
          Marshal.dump(frame, writer)
          writer.flush
        rescue StandardError
          nil
        end

        # Replace pre-fork ConnectionPool references (which ActiveRecord 8
        # discards on fork) with the child's live post-fork ConnectionPools.
        def rebind_table_catalog(catalog, live_pools)
          rebound_tables = catalog.tables.map do |table|
            live = live_pools[PoolSupport.key_for(table.pool)] || table.pool
            Extractors::TableCatalog::Table.new(
              name: table.name, database: table.database, models: table.models,
              qualified: table.qualified, pool: live
            )
          end
          Extractors::TableCatalog.new(rebound_tables)
        end

        def run_shard(shard, root:, enrich:, table_catalog: nil)
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          type = shard[:type]
          extractor = build_shard_extractor(shard, table_catalog: table_catalog)
          pending = {} if type == :view_templates
          indexed_units = extract_shard_items(extractor, shard, table_catalog: table_catalog, pending: pending)
          indexed_units.each { |(_, unit)| enrich_unit(unit, root: root) } if enrich
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

          meta = { enriched: enrich, pending: pending }
          build_shard_entry(shard[:type], extractor, indexed_units, elapsed: elapsed, meta: meta)
        rescue StandardError => e
          { status: :error, type: shard[:type], error_class: e.class.name, message: e.message }
        end

        def build_shard_extractor(shard, table_catalog: nil)
          case shard[:type]
          when :models, :database_tables
            shard[:klass].new(table_catalog: table_catalog || shard[:table_catalog])
          else
            shard[:klass].new
          end
        end

        def extract_shard_items(extractor, shard, table_catalog: nil, pending: nil)
          case shard[:type]
          when :models
            extract_indexed_items(shard[:items]) { |klass| extractor.extract_model(klass) }
          when :controllers
            extract_indexed_items(shard[:items]) { |klass| extractor.extract_controller(klass) }
          when :database_tables
            extract_table_shard(extractor, shard, table_catalog)
          when :view_templates
            extract_indexed_items(shard[:items]) { |file| extractor.extract_view_template_file(file, pending: pending) }
          else
            []
          end
        end

        def extract_indexed_items(items)
          items.filter_map do |idx, item|
            unit = yield item
            [idx, unit] if unit
          end
        end

        def extract_table_shard(extractor, shard, table_catalog)
          catalog = table_catalog || shard[:table_catalog]
          tables = catalog.tables
          shard[:items].filter_map do |idx|
            unit = extractor.extract_table(tables[idx], catalog)
            [idx, unit] if unit
          end
        end

        def run_family(type, extractor_class, context:)
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          extractor = build_family_extractor(type, extractor_class, context)
          units = extractor.extract_all
          units.each { |unit| enrich_unit(unit, root: context[:root]) } if context[:enrich]
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

          build_entry(type, extractor, units, elapsed, enriched: context[:enrich])
        rescue StandardError => e
          { status: :error, type: type, error_class: e.class.name, message: e.message }
        end

        def build_family_extractor(type, extractor_class, context)
          catalog = context[:table_catalog]
          extractor = if catalog && type == :external_consumers
                        extractor_class.new(table_catalog: catalog)
                      else
                        extractor_class.new
                      end
          cc = context[:concern_classification]
          extractor.concern_classification = cc if cc && extractor.respond_to?(:concern_classification=)
          extractor
        end

        # Run all graph-independent per-unit enrichments in parallel inside the
        # forked worker so the parent does not repeat Prism walks sequentially.
        def enrich_unit(unit, root:)
          ContainerAttribution.annotate(unit)
          SourceSize.record(unit, root: root)
          SourceLineMap.record(unit, root: root)
          MethodTable.record(unit)
          CallbackSites.record(unit)
          Extractors::TestExamples.record(unit)
        end

        def build_entry(type, extractor, units, elapsed, enriched:)
          {
            status: :ok,
            kind: :family,
            type: type,
            units: units,
            elapsed: elapsed,
            enriched: enriched,
            warnings: extractor.respond_to?(:warnings) ? Array(extractor.warnings) : [],
            failed: SourceInputs::ConsumerErrors.failed?(extractor),
            schema_failures: serialized_schema_failures(extractor)
          }
        end

        def build_shard_entry(type, extractor, indexed_units, elapsed:, meta:)
          entry = {
            status: :ok,
            kind: :shard,
            type: type,
            indexed_units: indexed_units,
            elapsed: elapsed,
            enriched: meta[:enriched],
            warnings: extractor.respond_to?(:warnings) ? Array(extractor.warnings) : [],
            failed: SourceInputs::ConsumerErrors.failed?(extractor),
            schema_failures: serialized_schema_failures(extractor)
          }
          entry[:pending] = meta[:pending] if meta[:pending] && !meta[:pending].empty?
          entry
        end

        def serialized_schema_failures(extractor)
          raw_failures = extractor.instance_variable_get(SourceInputs::ConsumerErrors::READ_FAILURES)
          Array(raw_failures).map { |f| { kind: f[:kind], pool_key: PoolSupport.key_for(f[:pool]) } }
        end

        def write_payload(writer, payload)
          writer.binmode
          Marshal.dump(payload, writer)
          writer.flush
        rescue StandardError
          nil
        end

        def close_quietly(io)
          io.close unless io.closed?
        rescue StandardError
          nil
        end
      end

      class << self # rubocop:disable Metrics/ClassLength -- parent-side planner, process spawner, and payload merger
        # Whether full extraction may safely fork worker processes.
        #
        # @param pairs [Array<Array(Symbol, Class)>] extractor pairs to run
        # @return [Boolean]
        def eligible?(pairs)
          return false unless base_fork_eligible? && pairs.size >= 2
          return false unless all_forkable_classes?(pairs) && PoolSupport.safe_for_fork?

          worker_count(pairs.size) >= 2
        end

        def all_forkable_classes?(pairs)
          pairs.all? do |(_type, klass)|
            klass.is_a?(Class) && !klass.name.nil? && !PoolSupport.mocked_object?(klass)
          end
        end
        private :all_forkable_classes?

        # Whether parallel forked CPU work (such as Prism parsing) is safe.
        #
        # @param item_count [Integer]
        # @return [Boolean]
        def fork_safe_for_cpu?(item_count)
          base_fork_eligible? && PoolSupport.safe_for_fork? && worker_count(item_count) >= 2
        end

        # Whether parallel forked unit JSON writing is safe and worthwhile.
        #
        # @param total_units [Integer]
        # @return [Boolean]
        def write_eligible?(total_units)
          return false if total_units < WRITE_MIN_UNITS
          return false unless base_fork_eligible? && PoolSupport.safe_for_fork?
          return false if PoolSupport.mocked_object?(Woods::AtomicFile)

          worker_count(total_units) >= 2
        end

        # Run full extraction across forked workers.
        #
        # @param pairs [Array<Array(Symbol, Class)>]
        # @param concern_classification [Object, nil]
        # @param root [String]
        # @param enrich [Boolean] whether workers should pre-compute per-unit metadata
        # @return [Hash] `{ results:, extractors:, timings:, rerun:, failures:, served_pools:, enriched_types: }`
        def run(pairs, concern_classification: nil, root: nil, enrich: true)
          workers = worker_count(pairs.size)
          plans, shared_catalog_consumer = build_worker_plans(pairs, workers)
          pool_map = PoolSupport.live_map

          PoolSupport.disconnect!
          compact_before_fork
          payloads = spawn_and_collect(plans, concern_classification: concern_classification,
                                              root: root, enrich: enrich)
          merge_payloads(payloads, pool_map, shared_catalog_consumer)
        end

        def compact_before_fork
          return unless ENV.fetch('WOODS_FORK_COMPACT', nil) == '1'
          return if defined?(RSpec::Mocks)

          GC.start(full_mark: true, immediate_sweep: true)
          GC.compact if GC.respond_to?(:compact)
        rescue StandardError
          nil
        end
        private :compact_before_fork

        # Whether threaded unit JSON writing is safe when forking is unavailable
        # (e.g. multi-threaded hosts such as Puma or `woods:watch`).
        def threaded_write_eligible?(total_units)
          return false if total_units < WRITE_MIN_UNITS
          return false if PoolSupport.mocked_object?(Woods::AtomicFile)

          true
        end

        # Write unit JSON files and per-type `_index.json` files across forked workers.
        #
        # @param type_jobs [Array<Hash>] `{ type_dir:, units: }` (optional `:index_entries`)
        # @param durable [Boolean]
        # @param pretty [Boolean]
        # @param filename_fn [#call]
        # @return [void]
        def write_results_parallel(type_jobs, durable:, pretty:, filename_fn:)
          handle = start_write_results_parallel(type_jobs, durable: durable, pretty: pretty, filename_fn: filename_fn)
          finish_write_results_parallel(handle)
        end

        # Spawn forked write workers and return a handle to be joined via
        # {.finish_write_results_parallel} so CPU-bound parent work (graph
        # analysis, graph serialization, commit table) overlaps unit JSON writes.
        def start_write_results_parallel(type_jobs, durable:, pretty:, filename_fn:)
          flat_units, index_jobs = flatten_write_jobs(type_jobs, filename_fn)
          workers = [worker_count(flat_units.size), 6].min
          unit_buckets = bucket_items(flat_units, workers)
          index_buckets = bucket_items(index_jobs, workers)

          PoolSupport.disconnect!
          spawn_write_children(workers, unit_buckets, index_buckets, durable: durable, pretty: pretty)
        end

        def spawn_write_children(workers, unit_buckets, index_buckets, durable:, pretty:)
          children = []
          workers.times do |w|
            units = unit_buckets[w]
            indexes = index_buckets[w]
            next if units.empty? && indexes.empty?

            children << fork_write_worker(units, indexes, durable: durable, pretty: pretty)
          end
          children
        rescue Exception # rubocop:disable Lint/RescueException -- clean up already-started workers on any launch failure
          cleanup_started_children(children)
          raise
        end
        private :spawn_write_children

        def finish_write_results_parallel(children, raise_on_error: true)
          return if children.nil? || children.empty?

          pending = children.shift(children.size)
          errors = collect_write_worker_errors(pending)
          raise Woods::ExtractionError, "Parallel write failed: #{errors.first}" if raise_on_error && !errors.empty?
        end

        # Bounded threaded fallback for multi-threaded hosts where `fork` is unsafe.
        def write_results_threaded(type_jobs, durable:, pretty:, filename_fn:)
          flat_units, index_jobs = flatten_write_jobs(type_jobs, filename_fn)
          workers = [4, flat_units.size].min
          unit_buckets = bucket_items(flat_units, workers)
          index_buckets = bucket_items(index_jobs, workers)
          errors = Array.new(workers)
          threads = []
          begin
            workers.times do |w|
              threads << Thread.new do
                write_unit_and_index_bucket(unit_buckets[w], index_buckets[w], durable: durable, pretty: pretty)
              rescue StandardError => e
                errors[w] = "#{e.class}: #{e.message}"
              end
            end
          ensure
            threads.each(&:join)
          end
          first = errors.compact.first
          raise Woods::ExtractionError, "Parallel write failed: #{first}" if first
        end

        def flatten_write_jobs(type_jobs, filename_fn)
          flat_units = []
          index_jobs = []
          type_jobs.each do |job|
            dir = job[:type_dir]
            job[:units].each { |unit| flat_units << [dir, filename_fn.call(unit.identifier), unit] }
            index_jobs << [dir, job[:index_entries], job[:units]]
          end
          [flat_units, index_jobs]
        end
        private :flatten_write_jobs

        def bucket_items(items, workers)
          buckets = Array.new(workers) { [] }
          items.each_with_index { |item, i| buckets[i % workers] << item }
          buckets
        end
        private :bucket_items

        # @param item_count [Integer]
        # @return [Integer]
        def worker_count(item_count)
          raw = ENV.fetch('WOODS_FORK_WORKERS', nil)
          cap = raw && !raw.empty? ? raw.to_i : [Etc.nprocessors, DEFAULT_MAX_WORKERS].min
          cap = 0 if cap < 1
          [cap, item_count].min
        end

        private

        def base_fork_eligible?
          return false unless Process.respond_to?(:fork)
          return false if ENV.fetch('WOODS_FORK_EXTRACTION', nil) == '0'
          return false unless safe_threads_only?
          return false if PoolSupport.any_instance_stubs_active?

          true
        end

        def safe_threads_only?
          Thread.list.all? do |thread|
            thread == Thread.current || SAFE_BACKGROUND_THREAD_NAMES.include?(thread.name)
          end
        end

        def build_worker_plans(pairs, workers)
          plans = Array.new(workers) { { shards: [], families: [], table_catalog: nil } }
          pair_map = pairs.to_h
          sharded_types = Set.new
          catalog_consumer = plan_model_and_table_shards(plans, workers, pair_map, sharded_types)
          plan_round_robin_family(plans, workers, pair_map, :controllers, sharded_types) do |klass|
            discover_shardable_classes(klass, :controllers)
          end
          plan_round_robin_family(plans, workers, pair_map, :view_templates, sharded_types) do |klass|
            discover_view_template_files(klass)
          end

          remaining = pairs.reject { |(type, _)| sharded_types.include?(type) }
          assign_lpt_families(plans, remaining)
          [plans.reject { |p| p[:shards].empty? && p[:families].empty? }, catalog_consumer]
        end

        def plan_model_and_table_shards(plans, workers, pair_map, sharded_types)
          model_classes = discover_shardable_classes(pair_map[:models], :models)
          return nil unless model_classes && model_classes.size >= SHARD_THRESHOLD

          sharded_types << :models
          table_catalog, catalog_consumer = build_shared_table_catalog(pair_map, plans)
          model_worker = assign_model_shards(plans, workers, pair_map[:models], model_classes, table_catalog)
          if table_catalog && pair_map[:database_tables] && table_catalog.tables.size >= SHARD_THRESHOLD
            sharded_types << :database_tables
            assign_table_shards(plans, workers, pair_map[:database_tables], table_catalog, model_worker)
          end
          catalog_consumer
        end

        def build_shared_table_catalog(pair_map, plans)
          return [nil, nil] unless pair_map.key?(:database_tables)

          consumer = WorkerConsumer.new(warnings: [], failed: false, schema_failures: [])
          catalog = Extractors::TableCatalog.from_runtime(consumer: consumer)
          plans.each { |plan| plan[:table_catalog] = catalog }
          [catalog, consumer]
        end

        def plan_round_robin_family(plans, workers, pair_map, type, sharded_types)
          items = yield pair_map[type]
          return unless items && items.size >= SHARD_THRESHOLD

          sharded_types << type
          assign_round_robin_shards(plans, workers, type, pair_map[type], items)
        end

        def discover_view_template_files(klass)
          return nil unless klass

          instance = klass.new
          dirs = instance.instance_variable_get(:@directories)
          engines = instance.instance_variable_get(:@engines)
          return nil unless dirs && engines

          glob_template_dirs(dirs, engines.flat_map(&:extensions).uniq)
        rescue StandardError
          nil
        end

        def glob_template_dirs(dirs, extensions)
          dirs.flat_map { |dir| extensions.flat_map { |ext| Dir[dir.join("**/*#{ext}")] }.uniq }
        end

        def discover_shardable_classes(klass, _type)
          return nil unless klass

          instance = klass.new
          return nil unless instance.respond_to?(:discoverable_classes)

          instance.discoverable_classes
        rescue StandardError
          nil
        end

        def assign_model_shards(plans, workers, model_klass, model_classes, table_catalog)
          model_worker = {}
          model_shards = Array.new(workers) { [] }
          model_classes.each_with_index do |klass, idx|
            w = idx % workers
            model_shards[w] << [idx, klass]
            model_worker[klass.name] = w if klass.name
          end
          workers.times do |w|
            next if model_shards[w].empty?

            plans[w][:shards] << {
              type: :models, klass: model_klass, items: model_shards[w], table_catalog: table_catalog
            }
          end
          model_worker
        end

        # Co-locate each table in the same worker as its owning model so per-worker
        # ActiveRecord schema caches and SchemaReads get near-100% hit rates.
        def assign_table_shards(plans, workers, table_klass, table_catalog, model_worker)
          table_shards = Array.new(workers) { [] }
          table_catalog.tables.each_with_index do |table, idx|
            w = (table.model && model_worker[table.model]) || (idx % workers)
            table_shards[w] << idx
          end
          table_shards.each_with_index do |items, w|
            plans[w][:shards] << { type: :database_tables, klass: table_klass, items: items } unless items.empty?
          end
        end

        def assign_round_robin_shards(plans, workers, type, klass, items)
          shards = Array.new(workers) { [] }
          items.each_with_index { |item, idx| shards[idx % workers] << [idx, item] }
          workers.times do |w|
            next if shards[w].empty?

            plans[w][:shards] << { type: type, klass: klass, items: shards[w] }
          end
        end

        def assign_lpt_families(plans, remaining)
          loads = Array.new(plans.size, 0)
          sorted = remaining.sort_by { |(type, _)| -FAMILY_WEIGHTS.fetch(type, 10) }
          sorted.each do |pair|
            w = loads.each_with_index.min_by(&:first).last
            plans[w][:families] << pair
            loads[w] += FAMILY_WEIGHTS.fetch(pair.first, 10)
          end
        end

        def spawn_and_collect(plans, concern_classification:, root:, enrich:)
          children = spawn_extraction_children(plans, concern_classification: concern_classification,
                                                      root: root, enrich: enrich)
          begin
            # Read every pipe concurrently so a child writing a large payload
            # cannot block on a full OS pipe buffer while the parent waits on another.
            threads = children.map { |_pid, reader| Thread.new { read_pipe(reader) } }
            threads.map(&:value)
          ensure
            children.each do |pid, reader|
              reader.close unless reader.closed?
              reap_pid(pid)
            end
          end
        end

        def spawn_extraction_children(plans, concern_classification:, root:, enrich:)
          children = []
          plans.each do |plan| # rubocop:disable Style/MapIntoArray -- accumulate so rescue cleans up started children
            children << fork_extraction_worker(plan, concern_classification: concern_classification,
                                                     root: root, enrich: enrich)
          end
          children
        rescue Exception # rubocop:disable Lint/RescueException -- clean up already-started children on launch failure
          cleanup_started_children(children)
          raise
        end

        def fork_extraction_worker(plan, concern_classification:, root:, enrich:)
          reader, writer = IO.pipe
          begin
            pid = Process.fork do
              reader.close
              ChildRunner.execute(plan, writer, concern_classification: concern_classification,
                                                root: root, enrich: enrich)
            end
          rescue Exception # rubocop:disable Lint/RescueException -- close pipe endpoints if fork fails
            reader.close unless reader.closed?
            writer.close unless writer.closed?
            raise
          end
          writer.close
          [pid, reader]
        end

        def cleanup_started_children(children)
          children.each do |pid, reader|
            reader.close unless reader.closed?
            terminate_pid(pid)
          end
          children.map(&:first).each { |pid| reap_pid(pid) }
        end

        def terminate_pid(pid)
          Process.kill('TERM', pid)
        rescue Errno::ESRCH, Errno::EPERM
          nil
        end

        def reap_pid(pid)
          Process.waitpid(pid)
        rescue Errno::ECHILD
          nil
        end

        def read_pipe(reader)
          reader.binmode
          read_pipe_frames(reader)
        rescue StandardError => e
          { status: :pipe_error, error_class: e.class.name, message: e.message }
        ensure
          reader.close unless reader.closed?
        end

        def read_pipe_frames(reader)
          entries = []
          until reader.eof?
            tag, payload, extra = Marshal.load(reader) # rubocop:disable Security/MarshalLoad -- private anonymous pipe from our own forked child
            return { status: :child_crash, error_class: payload, message: extra } if tag == :child_crash
            return { status: :ok, entries: entries, served_pools: payload } if tag == :done

            entries << payload if tag == :entry
          end
          { status: :empty }
        rescue EOFError
          { status: :empty }
        end

        def merge_payloads(payloads, pool_map, catalog_consumer)
          state = initial_merge_state(pool_map)
          seed_catalog_consumer_state(state[:consumer_state], catalog_consumer)
          payloads.each { |payload| apply_worker_payload(payload, state) }
          finalize_merged_state(state)
        end

        def initial_merge_state(pool_map)
          {
            results: {},
            shard_accum: Hash.new { |h, k| h[k] = [] },
            view_pending: {},
            timings: Hash.new(0.0),
            rerun: Set.new,
            failures: [],
            served_pools: [],
            enriched_types: Set.new,
            consumer_state: Hash.new { |h, k| h[k] = { warnings: [], failed: false, schema_failures: [] } },
            pool_map: pool_map
          }
        end

        def seed_catalog_consumer_state(consumer_state, catalog_consumer)
          return unless catalog_consumer

          cs = consumer_state[:database_tables]
          cs[:failed] ||= SourceInputs::ConsumerErrors.failed?(catalog_consumer)
          raw_sf = catalog_consumer.instance_variable_get(SourceInputs::ConsumerErrors::READ_FAILURES)
          cs[:schema_failures].concat(Array(raw_sf)) if raw_sf
        end

        def apply_worker_payload(payload, state)
          return record_worker_failure(payload, state) unless payload.is_a?(Hash) && payload[:status] == :ok

          Array(payload[:served_pools]).each do |key|
            pool = state[:pool_map][key]
            state[:served_pools] << pool if pool
          end
          payload[:entries].each { |entry| merge_entry(entry, state) }
        end

        def record_worker_failure(payload, state)
          msg = payload.is_a?(Hash) ? (payload[:message] || payload[:status].to_s) : payload.to_s
          state[:failures] << [:fork_worker, StandardError.new(msg)]
        end

        def finalize_merged_state(state)
          state[:shard_accum].each do |type, indexed|
            next if state[:rerun].include?(type)

            state[:results][type] = indexed.sort_by(&:first).map(&:last)
          end
          resolve_merged_view_partials(state)
          extractors = build_worker_consumers(state[:consumer_state])
          {
            results: state[:results], extractors: extractors, timings: state[:timings],
            rerun: state[:rerun].to_a, failures: state[:failures], served_pools: state[:served_pools],
            enriched_types: state[:enriched_types]
          }
        end

        def resolve_merged_view_partials(state)
          return if state[:view_pending].empty? || !state[:results][:view_templates]

          Extractors::ViewTemplateExtractor.new.send(
            :resolve_caller_partials, state[:results][:view_templates], state[:view_pending]
          )
        end

        def build_worker_consumers(consumer_state)
          consumer_state.transform_values do |cs|
            WorkerConsumer.new(warnings: cs[:warnings], failed: cs[:failed], schema_failures: cs[:schema_failures])
          end
        end

        def merge_entry(entry, state)
          type = entry[:type]
          case entry[:status]
          when :rerun_in_parent
            state[:rerun] << type
          when :error
            state[:failures] << [type, StandardError.new("#{entry[:error_class]}: #{entry[:message]}")]
          when :ok
            merge_ok_entry(type, entry, state)
          end
        end

        def merge_ok_entry(type, entry, state)
          if entry[:kind] == :shard
            merge_shard_entry(type, entry, state)
          else
            state[:results][type] = entry[:units]
            state[:timings][type] += entry[:elapsed].to_f
          end
          record_entry_consumer_state(type, entry, state)
        end

        def merge_shard_entry(type, entry, state)
          state[:shard_accum][type].concat(entry[:indexed_units])
          state[:view_pending].merge!(entry[:pending]) if type == :view_templates && entry[:pending]
          state[:timings][type] = [state[:timings][type], entry[:elapsed].to_f].max
        end

        def record_entry_consumer_state(type, entry, state)
          state[:enriched_types] << type if entry[:enriched]
          cs = state[:consumer_state][type]
          cs[:warnings].concat(Array(entry[:warnings]))
          cs[:failed] ||= entry[:failed]
          Array(entry[:schema_failures]).each do |sf|
            cs[:schema_failures] << { kind: sf[:kind], pool: state[:pool_map][sf[:pool_key]] }
          end
        end

        def spawn_write_workers(workers, unit_buckets, index_buckets, durable:, pretty:)
          children = workers.times.filter_map do |w|
            units = unit_buckets[w]
            indexes = index_buckets[w]
            next if units.empty? && indexes.empty?

            fork_write_worker(units, indexes, durable: durable, pretty: pretty)
          end
          collect_write_worker_errors(children)
        end

        def fork_write_worker(units, indexes, durable:, pretty:)
          reader, writer = IO.pipe
          begin
            pid = Process.fork do
              reader.close
              run_write_worker(units, indexes, writer, durable: durable, pretty: pretty)
            ensure
              writer.close unless writer.closed?
              exit!(0)
            end
          rescue Exception # rubocop:disable Lint/RescueException -- close pipe endpoints if fork fails
            reader.close unless reader.closed?
            writer.close unless writer.closed?
            raise
          end
          writer.close
          [pid, reader]
        end

        def run_write_worker(units, indexes, writer, durable:, pretty:)
          write_unit_and_index_bucket(units, indexes, durable: durable, pretty: pretty)
          writer.write('OK')
        rescue StandardError => e
          writer.write("ERR:#{e.class}: #{e.message}")
        end

        def write_unit_and_index_bucket(units, indexes, durable:, pretty:)
          units.each do |dir, filename, unit|
            body = pretty ? JSON.pretty_generate(unit.to_h) : JSON.generate(unit.to_h)
            AtomicFile.write(dir.join(filename), body, durable: durable, replace: false)
          end
          indexes.each do |dir, precomputed, type_units|
            entries = precomputed || build_type_index_entries(type_units)
            body = pretty ? JSON.pretty_generate(entries) : JSON.generate(entries)
            AtomicFile.write(dir.join('_index.json'), body, durable: durable, replace: false)
          end
        end

        def build_type_index_entries(units)
          units.sort_by(&:identifier).map do |u|
            {
              identifier: u.identifier,
              type: u.type.to_s,
              file_path: u.file_path,
              namespace: u.namespace,
              estimated_tokens: u.estimated_tokens,
              chunk_count: u.chunks.size
            }
          end
        end

        def collect_write_worker_errors(children)
          children.filter_map { |pid, reader| collect_one_write_worker(pid, reader) }
        ensure
          children.each do |pid, reader|
            reader.close unless reader.closed?
            reap_pid(pid)
          end
        end

        def collect_one_write_worker(pid, reader)
          msg = reader.read
          reader.close unless reader.closed?
          reap_pid(pid)
          return nil if msg == 'OK'

          msg.to_s.empty? ? 'worker exited without status' : msg
        rescue IOError => e
          e.message
        end
      end
    end
  end
end
