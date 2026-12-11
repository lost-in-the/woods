# frozen_string_literal: true

require 'json'
require 'digest'
require 'fileutils'
require 'open3'
require 'pathname'
require 'set'

require_relative 'filename_utils'
require_relative 'token_utils'
require_relative 'extracted_unit'
require_relative 'dependency_graph'
require_relative 'git_command'
require_relative 'git_provenance'
require_relative 'index_file'
require_relative 'index_write'
require_relative 'extractors/model_extractor'
require_relative 'extractors/controller_extractor'
require_relative 'extractors/phlex_extractor'
require_relative 'extractors/service_extractor'
require_relative 'extractors/job_extractor'
require_relative 'extractors/mailer_extractor'
require_relative 'extractors/graphql_extractor'
require_relative 'extractors/serializer_extractor'
require_relative 'extractors/rails_source_extractor'
require_relative 'extractors/view_component_extractor'
require_relative 'extractors/manager_extractor'
require_relative 'extractors/policy_extractor'
require_relative 'extractors/validator_extractor'
require_relative 'extractors/concern_extractor'
require_relative 'extractors/route_extractor'
require_relative 'extractors/middleware_extractor'
require_relative 'extractors/i18n_extractor'
require_relative 'extractors/pundit_extractor'
require_relative 'extractors/configuration_extractor'
require_relative 'extractors/engine_extractor'
require_relative 'extractors/view_template_extractor'
require_relative 'extractors/migration_extractor'
require_relative 'extractors/action_cable_extractor'
require_relative 'extractors/scheduled_job_extractor'
require_relative 'extractors/rake_task_extractor'
require_relative 'extractors/state_machine_extractor'
require_relative 'extractors/event_extractor'
require_relative 'extractors/decorator_extractor'
require_relative 'extractors/database_view_extractor'
require_relative 'extractors/caching_extractor'
require_relative 'extractors/factory_extractor'
require_relative 'extractors/test_mapping_extractor'
require_relative 'extractors/poro_extractor'
require_relative 'extractors/lib_extractor'
require_relative 'graph_analyzer'
require_relative 'model_name_cache'
require_relative 'flow_precomputer'

module Woods
  # Extractor is the main orchestrator for codebase extraction.
  #
  # It coordinates all individual extractors, builds the dependency graph,
  # enriches with git data, and outputs structured JSON for the indexing pipeline.
  #
  # @example Full extraction
  #   extractor = Extractor.new(output_dir: "tmp/woods")
  #   results = extractor.extract_all
  #
  # @example Incremental extraction (for CI)
  #   extractor = Extractor.new
  #   extractor.extract_changed(["app/models/user.rb", "app/services/checkout.rb"])
  #
  class Extractor
    include FilenameUtils

    # Directories under app/ that contain classes we need to extract.
    # Used by eager_load_extraction_directories as a fallback when
    # Rails.application.eager_load! fails (e.g., NameError from graphql/).
    EXTRACTION_DIRECTORIES = %w[
      models
      controllers
      services
      jobs
      mailers
      components
      interactors
      operations
      commands
      use_cases
      serializers
      decorators
      blueprinters
      managers
      policies
      validators
      channels
      presenters
      form_objects
    ].freeze

    EXTRACTORS = {
      models: Extractors::ModelExtractor,
      controllers: Extractors::ControllerExtractor,
      graphql: Extractors::GraphQLExtractor,
      components: Extractors::PhlexExtractor,
      view_components: Extractors::ViewComponentExtractor,
      services: Extractors::ServiceExtractor,
      jobs: Extractors::JobExtractor,
      mailers: Extractors::MailerExtractor,
      serializers: Extractors::SerializerExtractor,
      managers: Extractors::ManagerExtractor,
      policies: Extractors::PolicyExtractor,
      validators: Extractors::ValidatorExtractor,
      concerns: Extractors::ConcernExtractor,
      routes: Extractors::RouteExtractor,
      middleware: Extractors::MiddlewareExtractor,
      i18n: Extractors::I18nExtractor,
      pundit_policies: Extractors::PunditExtractor,
      configurations: Extractors::ConfigurationExtractor,
      engines: Extractors::EngineExtractor,
      view_templates: Extractors::ViewTemplateExtractor,
      migrations: Extractors::MigrationExtractor,
      action_cable_channels: Extractors::ActionCableExtractor,
      scheduled_jobs: Extractors::ScheduledJobExtractor,
      rake_tasks: Extractors::RakeTaskExtractor,
      state_machines: Extractors::StateMachineExtractor,
      events: Extractors::EventExtractor,
      decorators: Extractors::DecoratorExtractor,
      database_views: Extractors::DatabaseViewExtractor,
      caching: Extractors::CachingExtractor,
      factories: Extractors::FactoryExtractor,
      test_mappings: Extractors::TestMappingExtractor,
      rails_source: Extractors::RailsSourceExtractor,
      poros: Extractors::PoroExtractor,
      libs: Extractors::LibExtractor
    }.freeze

    # Maps singular unit types (as stored in ExtractedUnit/graph nodes)
    # to the plural keys used in the EXTRACTORS constant.
    #
    # @return [Hash{Symbol => Symbol}]
    TYPE_TO_EXTRACTOR_KEY = {
      model: :models,
      controller: :controllers,
      service: :services,
      component: :components,
      view_component: :view_components,
      job: :jobs,
      mailer: :mailers,
      graphql_type: :graphql,
      graphql_mutation: :graphql,
      graphql_resolver: :graphql,
      graphql_query: :graphql,
      serializer: :serializers,
      manager: :managers,
      policy: :policies,
      validator: :validators,
      concern: :concerns,
      route: :routes,
      middleware: :middleware,
      i18n: :i18n,
      pundit_policy: :pundit_policies,
      configuration: :configurations,
      engine: :engines,
      view_template: :view_templates,
      migration: :migrations,
      action_cable_channel: :action_cable_channels,
      scheduled_job: :scheduled_jobs,
      rake_task: :rake_tasks,
      state_machine: :state_machines,
      event: :events,
      decorator: :decorators,
      database_view: :database_views,
      caching: :caching,
      factory: :factories,
      test_mapping: :test_mappings,
      rails_source: :rails_source,
      poro: :poros,
      lib: :libs
    }.freeze

    # Maps unit types to class-based extractor methods (constantize + call).
    CLASS_BASED = {
      model: :extract_model, controller: :extract_controller,
      component: :extract_component, view_component: :extract_component,
      mailer: :extract_mailer, action_cable_channel: :extract_channel
    }.freeze

    # Maps unit types to file-based extractor methods (pass file_path).
    FILE_BASED = {
      service: :extract_service_file, job: :extract_job_file,
      serializer: :extract_serializer_file, manager: :extract_manager_file,
      policy: :extract_policy_file, validator: :extract_validator_file,
      concern: :extract_concern_file,
      i18n: :extract_i18n_file,
      pundit_policy: :extract_pundit_file,
      configuration: :extract_configuration_file,
      view_template: :extract_view_template_file,
      migration: :extract_migration_file,
      rake_task: :extract_rake_file,
      decorator: :extract_decorator_file,
      database_view: :extract_view_file,
      caching: :extract_caching_file,
      test_mapping: :extract_test_file,
      poro: :extract_poro_file,
      lib: :extract_lib_file
    }.freeze

    # GraphQL types all use the same extractor method.
    GRAPHQL_TYPES = %i[graphql_type graphql_mutation graphql_resolver graphql_query].freeze

    attr_reader :output_dir, :dependency_graph

    def initialize(output_dir: nil)
      @output_dir = Pathname.new(output_dir || Rails.root.join('tmp/woods'))
      @dependency_graph = DependencyGraph.new
      @results = {}
      @extractors = {}
    end

    # ══════════════════════════════════════════════════════════════════════
    # Full Extraction
    # ══════════════════════════════════════════════════════════════════════

    # Perform full extraction of the codebase
    #
    # @return [Hash] Results keyed by extractor type
    def extract_all
      setup_output_directory
      ModelNameCache.reset!

      # Eager load once — all extractors need loaded classes for introspection.
      safe_eager_load!

      # Phase 1: Extract all units
      if Woods.configuration.concurrent_extraction
        extract_all_concurrent
      else
        extract_all_sequential
      end

      # Phase 1.5: Deduplicate results
      Rails.logger.info '[Woods] Deduplicating results...'
      deduplicate_results

      # Rebuild graph from deduped results — Phase 1 registered all units including
      # duplicates, and DependencyGraph has no remove/unregister API.
      @dependency_graph = DependencyGraph.new
      @results.each_value { |units| units.each { |u| @dependency_graph.register(u) } }

      # Phase 2: Resolve dependents (reverse dependencies)
      Rails.logger.info '[Woods] Resolving dependents...'
      resolve_dependents

      # Phase 3: Graph analysis (PageRank, structural metrics)
      Rails.logger.info '[Woods] Analyzing dependency graph...'
      @graph_analysis = GraphAnalyzer.new(@dependency_graph).analyze

      # Phase 4: Enrich with git data
      Rails.logger.info '[Woods] Enriching with git data...'
      enrich_with_git_data

      # Phase 4.5: Normalize file_path to relative paths
      Rails.logger.info '[Woods] Normalizing file paths...'
      normalize_file_paths

      # Phase 5: Write output
      Rails.logger.info '[Woods] Writing output...'
      write_results

      # Phase 5.5: Precompute request flows (opt-in). Must run AFTER
      # write_results — FlowAssembler loads unit JSON from disk, so running
      # earlier assembled every flow from absent (fresh output dir) or
      # stale (previous run's) data. precompute_flows re-writes the
      # controller units it annotates with metadata[:flow_paths].
      if Woods.configuration.precompute_flows
        Rails.logger.info '[Woods] Precomputing request flows...'
        precompute_flows
      end

      write_dependency_graph
      write_graph_analysis
      write_manifest
      write_structural_summary
      capture_snapshot

      log_summary

      @results
    end

    # ══════════════════════════════════════════════════════════════════════
    # Incremental Extraction
    # ══════════════════════════════════════════════════════════════════════

    # Extract only units affected by changed files
    # Used for incremental indexing in CI
    #
    # @param changed_files [Array<String>] List of changed file paths
    # @return [Array<String>] List of re-extracted unit identifiers
    def extract_changed(changed_files)
      # Load existing graph
      if IndexFile.present?(@output_dir, 'dependency_graph.json')
        graph = IndexFile.parse_json(IndexFile.read(@output_dir, 'dependency_graph.json'), 'dependency_graph.json',
                                     expect: Hash)
        @dependency_graph = DependencyGraph.from_h(graph)
      end

      ModelNameCache.reset!

      # Eager load to ensure newly-added classes are discoverable.
      safe_eager_load!

      # Normalize relative paths (from git diff) to absolute (as stored in file_map)
      absolute_files = changed_files.map do |f|
        Pathname.new(f).absolute? ? f : Rails.root.join(f).to_s
      end

      # Compute affected units
      affected_ids = @dependency_graph.affected_by(absolute_files)
      Rails.logger.info "[Woods] #{changed_files.size} changed files affect #{affected_ids.size} units"

      # Re-extract affected units
      affected_types = Set.new
      affected_ids.each do |unit_id|
        re_extract_unit(unit_id, affected_types: affected_types)
      end

      # Regenerate type indexes for affected types
      affected_types.each do |type_key|
        regenerate_type_index(type_key)
      end

      # Update graph, manifest, and summary. No capture_snapshot here:
      # snapshots must hash the FULL unit set, and incremental runs only
      # re-extract affected units (@results stays empty) — capturing would
      # record a snapshot whose diff reports every unit as deleted.
      # Snapshots are captured on full extraction only.
      write_dependency_graph
      write_manifest(incremental: true)
      write_structural_summary
      if Woods.configuration.enable_snapshots
        Rails.logger.info '[Woods] Skipping snapshot capture — snapshots are captured on full extraction only'
      end

      affected_ids
    end

    private

    # ──────────────────────────────────────────────────────────────────────
    # Eager Loading
    # ──────────────────────────────────────────────────────────────────────

    # Attempt eager_load!, falling back to per-directory loading on NameError.
    #
    # A single NameError (e.g., app/graphql/ referencing an uninstalled gem)
    # aborts eager_load! entirely. Zeitwerk processes dirs alphabetically,
    # so graphql/ before models/ means models never load. The fallback
    # loads only the directories we actually need for extraction.
    def safe_eager_load!
      Rails.application.eager_load!
    rescue NameError => e
      Rails.logger.warn "[Woods] eager_load! hit NameError: #{e.message}"
      Rails.logger.warn '[Woods] Falling back to per-directory eager loading'
      eager_load_extraction_directories
    end

    # Load classes from each extraction-relevant app/ subdirectory individually.
    # Uses Zeitwerk's eager_load_dir when available (Rails 7.1+/Zeitwerk 2.6+),
    # otherwise falls back to Dir.glob + require.
    def eager_load_extraction_directories
      loader = Rails.autoloaders.main

      EXTRACTION_DIRECTORIES.each do |subdir|
        dir = Rails.root.join('app', subdir)
        next unless dir.exist?

        begin
          if loader.respond_to?(:eager_load_dir)
            loader.eager_load_dir(dir.to_s)
          else
            Dir.glob(dir.join('**/*.rb')).each do |file|
              require file
            rescue NameError, LoadError => e
              Rails.logger.warn "[Woods] Skipped #{file}: #{e.message}"
            end
          end
        rescue NameError, LoadError => e
          Rails.logger.warn "[Woods] Failed to eager load app/#{subdir}/: #{e.message}"
        end
      end
    end

    # ──────────────────────────────────────────────────────────────────────
    # Extraction Strategies
    # ──────────────────────────────────────────────────────────────────────

    def extract_all_sequential
      EXTRACTORS.each do |type, extractor_class|
        Rails.logger.info "[Woods] Extracting #{type}..."
        start_time = Time.current

        extractor = extractor_class.new
        @extractors[type] = extractor
        units = extractor.extract_all

        @results[type] = units

        elapsed = Time.current - start_time
        Rails.logger.info "[Woods] Extracted #{units.size} #{type} in #{elapsed.round(2)}s"

        # Register in dependency graph
        units.each { |unit| @dependency_graph.register(unit) }
      end
    end

    # Run each extractor in its own thread, then register results sequentially.
    #
    # Thread safety notes:
    # - ModelNameCache is pre-computed before threads start (avoids ||= race)
    # - Each thread gets its own extractor instance (no shared mutable state)
    # - Results collected via Mutex-protected Hash
    # - DependencyGraph registration is sequential (post-join)
    def extract_all_concurrent
      # Pre-compute ModelNameCache to avoid race on lazy memoization.
      # Multiple threads calling model_names concurrently could trigger
      # duplicate compute_model_names calls without this warm-up. All four
      # derived caches must be warmed — `short_name_map` and
      # `short_names_regex` were added for the three-pass dependency
      # scanner and are reached from every extractor that calls
      # `scan_model_dependencies`.
      ModelNameCache.model_names
      ModelNameCache.model_names_regex
      ModelNameCache.short_name_map if ModelNameCache.respond_to?(:short_name_map)
      ModelNameCache.short_names_regex if ModelNameCache.respond_to?(:short_names_regex)

      results_mutex = Mutex.new
      threads = EXTRACTORS.map do |type, extractor_class|
        Thread.new do
          Rails.logger.info "[Woods] [Thread] Extracting #{type}..."
          start_time = Time.current

          extractor = extractor_class.new
          results_mutex.synchronize { @extractors[type] = extractor }

          units = extractor.extract_all

          elapsed = Time.current - start_time
          Rails.logger.info "[Woods] [Thread] Extracted #{units.size} #{type} in #{elapsed.round(2)}s"

          results_mutex.synchronize do
            @results[type] = units
          end
        rescue StandardError => e
          Rails.logger.error "[Woods] [Thread] #{type} failed: #{IndexFile.failure_detail(e)}"
          results_mutex.synchronize { @results[type] = [] }
        end
      end

      threads.each(&:join)

      # Register into dependency graph sequentially — DependencyGraph is not thread-safe
      EXTRACTORS.each_key do |type|
        (@results[type] || []).each { |unit| @dependency_graph.register(unit) }
      end
    end

    # ──────────────────────────────────────────────────────────────────────
    # Setup
    # ──────────────────────────────────────────────────────────────────────

    def setup_output_directory
      FileUtils.mkdir_p(@output_dir)
      EXTRACTORS.each_key do |type|
        IndexFile.writable_directory(@output_dir, type.to_s)
      end
    end

    # Write a file below the output directory through {IndexWrite}: a link
    # at the file, or a directory linked outside the index, refuses the write
    # and leaves what is there as it was.
    #
    # @param path [Pathname] a path below +@output_dir+
    # @param content [String]
    # @raise [IndexFile::Refused]
    def write_output(path, content)
      IndexWrite.write(@output_dir, Pathname.new(path).relative_path_from(@output_dir), content)
    end

    # ──────────────────────────────────────────────────────────────────────
    # Dependency Resolution
    # ──────────────────────────────────────────────────────────────────────

    def resolve_dependents
      # Build complete unit map first (cross-type dependencies require all units indexed).
      unit_map = @results.each_with_object({}) do |(_type, units), map|
        units.each { |u| map[u.identifier] = u }
      end

      # Resolve dependents using the complete map.
      @results.each_value do |units|
        units.each do |unit|
          unit.dependencies.each do |dep|
            target_unit = unit_map[dep[:target]]
            next unless target_unit

            target_unit.dependents ||= []
            target_unit.dependents << {
              type: unit.type,
              identifier: unit.identifier
            }
          end
        end
      end
    end

    # Remove duplicate units (same identifier) within each type, keeping the first occurrence.
    # Duplicates arise when multiple extractors produce the same unit (e.g., engine-mounted
    # routes duplicating app routes). Without dedup, downstream phases would produce inflated
    # counts, duplicate _index.json entries, and last-writer-wins file overwrites.
    def deduplicate_results
      @results.each do |type, units|
        deduped = units.uniq(&:identifier)
        dropped = units.size - deduped.size

        Rails.logger.warn "[Woods] Deduplicated #{type}: dropped #{dropped} duplicate(s)" if dropped.positive?

        @results[type] = deduped
      end
    end

    # ──────────────────────────────────────────────────────────────────────
    # Flow Precomputation
    # ──────────────────────────────────────────────────────────────────────

    def precompute_flows
      all_units = @results.values.flatten(1)
      precomputer = FlowPrecomputer.new(units: all_units, graph: @dependency_graph, output_dir: @output_dir.to_s)
      flow_map = precomputer.precompute
      rewrite_flow_annotated_units
      Rails.logger.info "[Woods] Precomputed #{flow_map.size} request flows"
    rescue StandardError => e
      Rails.logger.error "[Woods] Flow precomputation failed: #{IndexFile.failure_detail(e)}"
    end

    # Precompute runs after write_results (FlowAssembler reads unit JSON
    # from disk), so units annotated in memory with metadata[:flow_paths]
    # must be re-written and their type index refreshed to pick up the
    # annotation.
    #
    # The index is rebuilt from the in-memory `units` (the authoritative
    # full-extraction `@results`), NOT from a disk glob: this is a full
    # extraction, the output dir is never wiped, and globbing would
    # resurrect stale unit files for app classes deleted since the last run.
    # (The incremental path, which only holds changed units in memory, still
    # rebuilds from disk via {#regenerate_type_index}.)
    def rewrite_flow_annotated_units
      @results.each do |type, units|
        annotated = units.select { |u| u.metadata[:flow_paths] }
        next if annotated.empty?

        type_dir = @output_dir.join(type.to_s)
        annotated.each do |unit|
          write_output(
            type_dir.join(collision_safe_filename(unit.identifier)),
            json_serialize(unit.to_h)
          )
        end
        write_output(
          type_dir.join('_index.json'),
          json_serialize(type_index_entries(units))
        )
      end
    end

    # ──────────────────────────────────────────────────────────────────────
    # Git Enrichment
    # ──────────────────────────────────────────────────────────────────────

    def enrich_with_git_data
      return unless git_available?

      # Collect all file paths that need git data
      file_paths = []
      @results.each do |type, units|
        next if %i[rails_source gem_source].include?(type)

        units.each do |unit|
          file_paths << unit.file_path if unit.file_path && File.exist?(unit.file_path)
        end
      end

      # Batch-fetch all git data in minimal subprocess calls
      git_data = batch_git_data(file_paths)
      root = "#{Rails.root}/"

      # Assign results to units
      @results.each do |type, units|
        next if %i[rails_source gem_source].include?(type)

        units.each do |unit|
          next unless unit.file_path

          relative = unit.file_path.sub(root, '')
          unit.metadata[:git] = git_data[relative] if git_data[relative]
        end
      end
    end

    # Normalize all unit file_paths to relative paths (relative to Rails.root).
    #
    # Extractors set file_path via source_location, which returns absolute paths.
    # This normalization ensures consistent relative paths (e.g., "app/models/user.rb")
    # across all environments (local, Docker, CI) where Rails.root differs.
    #
    # Must run after enrich_with_git_data, which needs absolute paths for
    # File.exist? checks and git log commands.
    def normalize_file_paths
      @results.each_value do |units|
        units.each do |unit|
          unit.file_path = normalize_file_path(unit.file_path)
        end
      end
    end

    # Strip Rails.root prefix from a file path, converting it to a relative path.
    #
    # @param path [String, nil] Absolute or relative file path
    # @return [String, nil] Relative path, or the original value if already relative,
    #   nil, or not under Rails.root (e.g., a gem path)
    def normalize_file_path(path)
      return path unless path

      root = Rails.root.to_s
      prefix = root.end_with?('/') ? root : "#{root}/"
      path.start_with?(prefix) ? path.sub(prefix, '') : path
    end

    def git_available?
      return @git_available if defined?(@git_available)

      @git_available = begin
        _, status = Open3.capture2(Woods::GitCommand::CHILD_ENV,
                                   *Woods::GitCommand.argv(Rails.root, 'rev-parse', '--git-dir'))
        status.success?
      rescue StandardError
        false
      end
    end

    # Safe git command execution — no shell interpolation
    #
    # @param args [Array<String>] Git command arguments
    # @return [String] Command output (empty string on failure)
    def run_git(*args)
      output, status = Open3.capture2(Woods::GitCommand::CHILD_ENV, *Woods::GitCommand.argv(Rails.root, *args))
      status.success? ? output.strip : ''
    rescue StandardError
      ''
    end

    # Batch-fetch git data for all file paths in two git commands.
    #
    # @param file_paths [Array<String>] Absolute file paths
    # @return [Hash{String => Hash}] Keyed by relative path
    def batch_git_data(file_paths)
      return {} if file_paths.empty?

      root = "#{Rails.root}/"
      relative_paths = file_paths.map { |f| f.sub(root, '') }
      result = {}
      relative_paths.each { |rp| result[rp] = {} }

      path_set = relative_paths.to_set
      relative_paths.each_slice(500) do |batch|
        log_output = run_git(
          '-c', 'log.showSignature=false',
          'log', '--all', '--name-only',
          '--format=__COMMIT__%H|||%an|||%cI|||%s',
          '--since=365 days ago',
          '--', *batch
        )
        parse_git_log_output(log_output, path_set, result)
      end

      ninety_days_ago = (Time.current - 90.days).iso8601
      result.each do |relative_path, data|
        result[relative_path] = build_file_metadata(data, ninety_days_ago)
      end

      result
    end

    # Parse git log output line-by-line, populating result with per-file commit data.
    def parse_git_log_output(log_output, path_set, result)
      current_commit = nil

      log_output.each_line do |line|
        line = line.strip
        next if line.empty?

        if line.start_with?('__COMMIT__')
          parts = line.sub('__COMMIT__', '').split('|||', 4)
          current_commit = { sha: parts[0], author: parts[1], date: parts[2], message: parts[3] }
        elsif current_commit && path_set.include?(line)
          entry = result[line] ||= {}
          unless entry[:last_modified]
            entry[:last_modified] = current_commit[:date]
            entry[:last_author] = current_commit[:author]
          end
          (entry[:commits] ||= []) << current_commit
          (entry[:contributors] ||= Hash.new(0))[current_commit[:author]] += 1
        end
      end
    end

    # Classify how frequently a file changes based on commit counts.
    def classify_change_frequency(total_count, recent_count)
      if total_count <= 2
        :new
      elsif recent_count >= 10
        :hot
      elsif recent_count >= 3
        :active
      elsif recent_count >= 1
        :stable
      else
        :dormant
      end
    end

    # Build final metadata hash from raw commit data.
    def build_file_metadata(data, ninety_days_ago)
      all_commits = data[:commits] || []
      contributor_counts = data[:contributors] || {}
      recent_count = all_commits.count { |c| c[:date] && c[:date] > ninety_days_ago }

      {
        last_modified: data[:last_modified],
        last_author: data[:last_author],
        commit_count: all_commits.size,
        contributors: contributor_counts
                      .sort_by { |_, count| -count }
                      .first(5)
                      .map { |name, count| { name: name, commits: count } },
        recent_commits: all_commits.first(5).map do |c|
          { sha: c[:sha]&.first(8), message: c[:message], date: c[:date], author: c[:author] }
        end,
        change_frequency: classify_change_frequency(all_commits.size, recent_count)
      }
    end

    # ──────────────────────────────────────────────────────────────────────
    # Output Writers
    # ──────────────────────────────────────────────────────────────────────

    def write_results
      @results.each do |type, units|
        type_dir = @output_dir.join(type.to_s)

        units.each do |unit|
          write_output(
            type_dir.join(collision_safe_filename(unit.identifier)),
            json_serialize(unit.to_h)
          )
        end

        # Also write a type index for fast lookups
        write_output(
          type_dir.join('_index.json'),
          json_serialize(type_index_entries(units))
        )
      end
    end

    # Build the `_index.json` entry list for a set of in-memory units.
    # Shared by {#write_results} and {#rewrite_flow_annotated_units} so both
    # emit the index from the authoritative in-memory `@results` rather than
    # re-deriving it from disk.
    #
    # @param units [Array<ExtractedUnit>]
    # @return [Array<Hash>]
    def type_index_entries(units)
      units.map do |u|
        {
          identifier: u.identifier,
          file_path: u.file_path,
          namespace: u.namespace,
          estimated_tokens: u.estimated_tokens,
          chunk_count: u.chunks.size
        }
      end
    end

    def write_dependency_graph
      graph_data = @dependency_graph.to_h
      graph_data[:pagerank] = @dependency_graph.pagerank

      write_output(
        @output_dir.join('dependency_graph.json'),
        json_serialize(graph_data)
      )
    end

    def write_graph_analysis
      return unless @graph_analysis

      enriched = @graph_analysis.merge(
        generated_at: Time.current.iso8601,
        graph_sha: Digest::SHA256.hexdigest(
          IndexFile.read(@output_dir, 'dependency_graph.json')
        )
      )

      write_output(
        @output_dir.join('graph_analysis.json'),
        json_serialize(enriched)
      )
    end

    def write_manifest(incremental: false)
      # Worktree-aware git provenance. In a linked worktree +.git+ is a file
      # pointing at the real git dir; when that dir is unreachable (e.g. an
      # unmounted host path inside a container) this resolves to "unknown"
      # rather than a stale GIT_BRANCH/GIT_SHA build arg. See GitProvenance (#137).
      provenance = GitProvenance.new(root: Rails.root).to_h

      # Incremental runs never populate @results — deriving counts from
      # memory would clobber a good manifest with zeros. Recompute from the
      # persisted per-type _index.json files instead.
      counts, total_chunks =
        if incremental
          persisted_counts
        else
          [@results.transform_values(&:size),
           @results.sum { |_, units| units.sum { |u| u.chunks.size } }]
        end

      manifest = {
        extracted_at: Time.current.iso8601,
        rails_version: Rails.version,
        ruby_version: RUBY_VERSION,

        # Counts by type
        counts: counts,

        # Total stats
        total_units: counts.values.sum,
        total_chunks: total_chunks,

        # Git provenance (branch/sha), or "unknown" when unresolvable
        git_sha: provenance[:git_sha],
        git_branch: provenance[:git_branch],

        # For change detection
        gemfile_lock_sha: gemfile_lock_sha,
        schema_sha: schema_sha
      }

      write_output(
        @output_dir.join('manifest.json'),
        json_serialize(manifest)
      )
    end

    # Unit and chunk counts derived from the per-type _index.json files on
    # disk — the source of truth after an incremental run, where only the
    # affected units were re-extracted.
    #
    # @return [Array(Hash{Symbol => Integer}, Integer)] counts by type, total chunk count
    def persisted_counts
      counts = {}
      chunks = 0

      Dir.glob('*/_index.json', base: @output_dir.to_s).each do |index_path|
        entries = IndexFile.parse_json(IndexFile.read(@output_dir, index_path), index_path, expect: Array)
        IndexFile.reading(index_path) do
          counts[File.basename(File.dirname(index_path)).to_sym] = entries.size
          chunks += entries.sum { |e| e['chunk_count'].to_i }
        end
      rescue JSON::ParserError => e
        # An unreadable index silently drops that whole type from the manifest
        # counts — warn rather than undercount without a trace. The parser's
        # message quotes the file's bytes, so only its class is named.
        type = File.basename(File.dirname(index_path))
        Rails.logger.warn("[Woods] Skipping unreadable #{type}/_index.json in manifest counts: #{e.class}")
        next
      end

      [counts, chunks]
    end

    # Capture a temporal snapshot after extraction completes.
    #
    # Reads the manifest and computes per-unit content hashes, then delegates
    # to the SnapshotStore for storage and diff computation. Requires
    # enable_snapshots and a valid git_sha in the manifest.
    #
    # @return [void]
    def capture_snapshot
      return unless Woods.configuration.enable_snapshots

      return unless IndexFile.present?(@output_dir, 'manifest.json')

      manifest = IndexFile.parse_json(IndexFile.read(@output_dir, 'manifest.json'), 'manifest.json', expect: Hash)
      # Snapshots are keyed on the commit SHA — an unresolvable provenance
      # ("unknown", see GitProvenance/#137) must not key or collide a snapshot.
      git_sha = manifest['git_sha']
      return if git_sha.nil? || git_sha == Woods::GitProvenance::UNKNOWN

      store = build_snapshot_store
      return unless store

      unit_hashes = @results.flat_map do |type, units|
        units.map do |unit|
          {
            'identifier' => unit.identifier,
            'type' => type.to_s,
            'source_hash' => Digest::SHA256.hexdigest(unit.source_code.to_s),
            'metadata_hash' => Digest::SHA256.hexdigest(unit.metadata.to_json),
            'dependencies_hash' => Digest::SHA256.hexdigest(unit.dependencies.to_json)
          }
        end
      end

      store.capture(manifest, unit_hashes)
      Rails.logger.info "[Woods] Snapshot captured for #{manifest['git_sha'][0..7]}"
    rescue StandardError => e
      Rails.logger.error "[Woods] Snapshot capture failed (#{e.class}): #{IndexFile.failure_detail(e)}"
    end

    # Build a snapshot store, preferring SQLite with JSON file fallback.
    #
    # @return [Woods::Temporal::SnapshotStore, Woods::Temporal::JsonSnapshotStore, nil]
    def build_snapshot_store
      require 'sqlite3'
      require_relative 'db/migrator'
      require_relative 'temporal/snapshot_store'

      Temporal::SnapshotStore::DATABASE_FILES.each { |name| IndexFile.regular_file?(@output_dir, name, writable: true) }
      db_path = @output_dir.join('woods.sqlite3')
      db = SQLite3::Database.new(db_path.to_s)
      db.results_as_hash = true

      Db::Migrator.new(connection: db).migrate!
      Temporal::SnapshotStore.new(connection: db)
    rescue LoadError
      Rails.logger.info '[Woods] sqlite3 gem not available, using JSON snapshot store'
      require_relative 'temporal/json_snapshot_store'
      Temporal::JsonSnapshotStore.new(dir: @output_dir.to_s)
    end

    # Write a compact TOC-style summary of extracted units.
    #
    # Produces a SUMMARY.md under 8K tokens (~24KB) by listing one line per
    # category with count and top-5 namespace breakdown, rather than enumerating
    # every unit. Per-unit detail is available in the per-category _index.json files.
    #
    # @return [void]
    def write_structural_summary
      return if @results.empty?

      total_units    = @results.values.sum(&:size)
      total_chunks   = @results.sum { |_, units| units.sum { |u| [u.chunks.size, 1].max } }
      category_count = @results.count { |_, units| units.any? }

      summary = []
      summary << '# Codebase Index Summary'
      summary << "Generated: #{Time.current.iso8601}"
      summary << "Rails #{Rails.version} / Ruby #{RUBY_VERSION}"
      summary << "Units: #{total_units} | Chunks: #{total_chunks} | Categories: #{category_count}"
      summary << ''

      @results.each do |type, units|
        next if units.empty?

        summary << "## #{type.to_s.titleize} (#{units.size})"

        ns_counts = units
                    .group_by { |u| u.namespace.nil? || u.namespace.empty? ? '(root)' : u.namespace }
                    .transform_values(&:size)
                    .sort_by { |_, count| -count }
                    .first(5)

        ns_parts = ns_counts.map { |ns, count| "#{ns} #{count}" }
        summary << "Namespaces: #{ns_parts.join(', ')}" unless ns_parts.empty?
        summary << ''
      end

      summary << '## Dependency Overview'
      summary << ''

      graph_stats = @dependency_graph.to_h[:stats]
      if graph_stats
        summary << "- Total nodes: #{graph_stats[:node_count]}"
        summary << "- Total edges: #{graph_stats[:edge_count]}"
      end

      if @graph_analysis
        hub_nodes = @graph_analysis[:hubs]
        significant_hubs = hub_nodes&.select { |h| h[:dependent_count] > 20 }
        if significant_hubs&.any?
          hub_names = significant_hubs.map { |h| h[:identifier] }.join(', ')
          summary << "- Hub nodes (>20 dependents): #{hub_names}"
        end
      end

      summary << ''

      write_output(
        @output_dir.join('SUMMARY.md'),
        summary.join("\n")
      )
    end

    def regenerate_type_index(type_key)
      type_dir = @output_dir.join(type_key.to_s)
      return unless type_dir.directory?

      # Scan existing unit JSON files (exclude _index.json)
      index = Dir[type_dir.join('*.json')].filter_map do |file|
        next if File.basename(file) == '_index.json'

        relative = File.join(type_key.to_s, File.basename(file))
        data = IndexFile.parse_json(IndexFile.read(@output_dir, relative), relative, expect: Hash)
        IndexFile.reading(relative) do
          {
            identifier: data['identifier'],
            file_path: data['file_path'],
            namespace: data['namespace'],
            # Unit JSON has no estimated_tokens field (ExtractedUnit#to_h
            # doesn't emit one) — recompute it, or every unit of a type
            # touched by an incremental run would index as null.
            estimated_tokens: estimated_tokens_from(data),
            chunk_count: (data['chunks'] || []).size
          }
        end
      end

      write_output(
        type_dir.join('_index.json'),
        json_serialize(index)
      )
    end

    # Token estimate for a unit parsed back from JSON, mirroring
    # ExtractedUnit#estimated_tokens (see docs/TOKEN_BENCHMARK.md).
    #
    # @param data [Hash] Parsed unit JSON (string keys)
    # @return [Integer]
    def estimated_tokens_from(data)
      source = data['source_code']
      metadata = data['metadata'] || {}

      source_tokens = source ? TokenUtils.estimate_tokens(source) : 0
      metadata_tokens = metadata.any? ? TokenUtils.estimate_tokens(metadata.to_json) : 0
      source_tokens + metadata_tokens
    end

    # ──────────────────────────────────────────────────────────────────────
    # Helpers
    # ──────────────────────────────────────────────────────────────────────

    def gemfile_lock_sha
      lock_path = Rails.root.join('Gemfile.lock')
      return nil unless lock_path.exist?

      Digest::SHA256.file(lock_path).hexdigest
    end

    def schema_sha
      %w[db/schema.rb db/structure.sql].each do |path|
        full = Rails.root.join(path)
        return Digest::SHA256.file(full).hexdigest if full.exist?
      end
      nil
    end

    def json_serialize(data)
      if Woods.configuration.pretty_json
        JSON.pretty_generate(data)
      else
        JSON.generate(data)
      end
    end

    def log_summary
      total = @results.values.sum(&:size)
      chunks = @results.sum { |_, units| units.sum { |u| u.chunks.size } }

      Rails.logger.info '[Woods] ═══════════════════════════════════════════'
      Rails.logger.info '[Woods] Extraction Complete'
      Rails.logger.info '[Woods] ═══════════════════════════════════════════'
      @results.each do |type, units|
        Rails.logger.info "[Woods]   #{type}: #{units.size} units"
      end
      Rails.logger.info '[Woods] ───────────────────────────────────────────'
      Rails.logger.info "[Woods]   Total: #{total} units, #{chunks} chunks"
      Rails.logger.info "[Woods]   Output: #{@output_dir}"
      Rails.logger.info '[Woods] ═══════════════════════════════════════════'

      all_warnings = @extractors.flat_map do |_type, ext|
        ext.respond_to?(:warnings) ? ext.warnings : []
      end

      return if all_warnings.empty?

      Rails.logger.warn '[Woods] ───────────────────────────────────────────'
      Rails.logger.warn "[Woods]   Warnings (#{all_warnings.size}):"
      all_warnings.each { |w| Rails.logger.warn "[Woods]     #{w}" }
    end

    # ──────────────────────────────────────────────────────────────────────
    # Incremental Re-extraction
    # ──────────────────────────────────────────────────────────────────────

    def re_extract_unit(unit_id, affected_types: nil)
      # Framework source only changes on version updates
      if unit_id.start_with?('rails/') || unit_id.start_with?('gems/')
        Rails.logger.debug "[Woods] Skipping framework re-extraction for #{unit_id}"
        return
      end

      # Find the unit's type from the graph
      node = @dependency_graph.to_h[:nodes][unit_id]
      return unless node

      type = node[:type]&.to_sym
      file_path = node[:file_path]

      return unless file_path && File.exist?(file_path)

      # Re-extract based on type
      extractor_key = TYPE_TO_EXTRACTOR_KEY[type]
      return unless extractor_key

      extractor = EXTRACTORS[extractor_key]&.new
      return unless extractor

      unit = if (method = CLASS_BASED[type])
               klass = if unit_id.match?(/\A[A-Z][A-Za-z0-9_:]*\z/)
                         begin
                           unit_id.constantize
                         rescue StandardError
                           nil
                         end
                       end
               extractor.public_send(method, klass) if klass
             elsif (method = FILE_BASED[type])
               extractor.public_send(method, file_path)
             elsif GRAPHQL_TYPES.include?(type)
               extractor.extract_graphql_file(file_path)
             end

      return unless unit

      # File-based extractors can return several units from one file (a .rake
      # file defining multiple tasks, etc.); class-based extractors return one.
      # Normalize to an array so every unit is registered and written — passing
      # an Array straight to DependencyGraph#register crashes on unit.identifier.
      units = unit.is_a?(Array) ? unit : [unit]
      return if units.empty?

      # Track which type was affected
      affected_types&.add(extractor_key)

      type_dir = @output_dir.join(extractor_key.to_s)

      units.each do |extracted|
        # Update dependency graph. Register BEFORE normalizing the path —
        # the graph's file_map stores absolute paths (affected_by matches
        # changed files against them), exactly as full extraction registers
        # in Phase 1 and only normalizes in Phase 4.5.
        @dependency_graph.register(extracted)

        # Unit JSON carries Rails.root-relative paths (full extraction's
        # Phase 4.5); writing the raw absolute source_location here would
        # leak container-absolute paths into the index after incremental runs.
        extracted.file_path = normalize_file_path(extracted.file_path)

        # Write updated unit
        write_output(
          type_dir.join(collision_safe_filename(extracted.identifier)),
          json_serialize(extracted.to_h)
        )
      end

      Rails.logger.info "[Woods] Re-extracted #{unit_id}"
    end
  end
end
