# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'digest'
require 'fileutils'
require 'open3'
require 'pathname'
require 'set'

require_relative 'atomic_file'
require_relative 'source_file'
require_relative 'version'
require_relative 'build_identity'
require_relative 'filename_utils'
require_relative 'token_utils'
require_relative 'extracted_unit'
require_relative 'extracted_form'
require_relative 'dependency_graph'
require_relative 'render_scope'
require_relative 'container_attribution'
require_relative 'source_size'
require_relative 'extraction_identities'
require_relative 'payload_store'
require_relative 'publication_seam'
require_relative 'coordination/pipeline_lock'
require_relative 'git_provenance'
require_relative 'git_history'
require_relative 'git_commit_table'
require_relative 'index_file'
require_relative 'git_enrichment_summary'
require_relative 'schema_readability'
require_relative 'temporal/snapshot_unit_facts'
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
require_relative 'extractors/graphql_operation_extractor'
require_relative 'extractors/config_file_extractor'
require_relative 'extractors/database_table_extractor'
require_relative 'extractors/external_consumer_extractor'
require_relative 'extractors/js_module_extractor'
require_relative 'extractors/doc_extractor'
require_relative 'extractors/caching_extractor'
require_relative 'extractors/factory_extractor'
require_relative 'extractors/test_examples'
require_relative 'extractors/test_mapping_extractor'
require_relative 'extractors/test_support_extractor'
require_relative 'extractors/poro_extractor'
require_relative 'extractors/lib_extractor'
require_relative 'extractors/package_extractor'
require_relative 'graph_analyzer'
require_relative 'model_name_cache'
require_relative 'flow_precomputer'
require_relative 'source_line_map'
require_relative 'method_table'
require_relative 'callback_sites'
require_relative 'change_set'
require_relative 'generation'
require_relative 'resilience/incremental_readiness'
require_relative 'path_dispatcher'
require_relative 'source_inputs/session'
require_relative 'source_references/extraction'
require_relative 'module_reconciliation'
require_relative 'poro_reconciliation'
require_relative 'skipped_files'
require_relative 'namespace_files'
require_relative 'source_references/memo_collector'
require_relative 'doc_references'
require_relative 'extraction/manifest_facts'
require_relative 'extraction/git_capture'
require_relative 'extraction/extractor_timings'
require_relative 'extraction/flow_reach'
require_relative 'extraction/served_pools'
require_relative 'extraction/schema_reads'
require_relative 'extraction/fork_pool'
require_relative 'extraction/declaration_table'
require_relative 'extraction/early_cutoff'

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
    include ExtractionIdentities
    include FilenameUtils
    include Extractors::SourceNesting
    include SourceReferences::Extraction
    include DocReferences::Extraction
    include ModuleReconciliation
    include PoroReconciliation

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
      database_tables: Extractors::DatabaseTableExtractor,
      external_consumers: Extractors::ExternalConsumerExtractor,
      caching: Extractors::CachingExtractor,
      factories: Extractors::FactoryExtractor,
      test_mappings: Extractors::TestMappingExtractor,
      test_support: Extractors::TestSupportExtractor,
      rails_source: Extractors::RailsSourceExtractor,
      poros: Extractors::PoroExtractor,
      libs: Extractors::LibExtractor,
      packages: Extractors::PackageExtractor,
      graphql_operations: Extractors::GraphQLOperationExtractor,
      config_files: Extractors::ConfigFileExtractor,
      js_modules: Extractors::JsModuleExtractor,
      docs: Extractors::DocExtractor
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
      database_table: :database_tables,
      external_consumer: :external_consumers,
      caching: :caching,
      factory: :factories,
      test_mapping: :test_mappings,
      test_support: :test_support,
      rails_source: :rails_source,
      # RailsSourceExtractor emits BOTH :rails_source and :gem_source units
      # into the rails_source/ output directory. Without this entry the
      # wholesale-replacement path could not prune a stale gem_source unit
      # ({EXTRACTOR_KEY_TO_TYPES} would not list the type) and {#remove_unit}
      # could not resolve its JSON file on disk (#169) — the GraphQL history
      # in CLAUDE.md is the cautionary tale for an extractor whose emitted
      # types are not all mapped.
      gem_source: :rails_source,
      poro: :poros,
      lib: :libs,
      package: :packages,
      graphql_operation: :graphql_operations,
      config_file: :config_files,
      # RouteExtractor emits a route_file unit per draw file beside its routes.
      route_file: :routes,
      js_module: :js_modules,
      doc: :docs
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
      decorator: :extract_decorator_file,
      database_view: :extract_view_file,
      caching: :extract_caching_file,
      test_mapping: :extract_test_file,
      poro: :extract_poro_units,
      lib: :extract_lib_file,
      config_file: :extract_config_file,
      doc: :extract_doc_file
    }.freeze

    # GraphQL types all use the same extractor method.
    GRAPHQL_TYPES = %i[graphql_type graphql_mutation graphql_resolver graphql_query].freeze

    # Edge kinds `incremental_blast_radius_depth = :structural` follows to
    # any depth (#946 option 3): a subclass, an includer or an extender
    # reflects what it inherits, so a change reaches it however far down the
    # chain it sits. Every other edge carries a change one hop.
    STRUCTURAL_VIAS = %w[inheritance include extend].freeze

    # File-based unit types the full path ALSO discovers by class, with the
    # class-based entry point to re-extract them through. Re-extracting one
    # of these by file is faithful only when the file names the unit; see
    # {#re_extracted_units}.
    CLASS_DISCOVERED_FALLBACK = { job: :extract_job_class, serializer: :extract_serializer_class }.freeze

    # These families combine file discovery with runtime descendants. Only
    # their union can authorize removals; a per-file pass cannot see nested
    # classes, while a descendant-only pass cannot see source-only units.
    HYBRID_DISCOVERY_EXTRACTORS = %i[jobs serializers].freeze

    # Families whose edges are resolved against the loaded constant tables: a
    # render target can move when any Ruby file adds or removes a constant,
    # with no graph edge to walk. They re-run with the hybrid families on a
    # Ruby edit; an unchanged unit is not rewritten.
    RUNTIME_RESOLVED_EXTRACTORS = %i[components view_components].freeze

    # Unit types each extractor owns — the inverse of {TYPE_TO_EXTRACTOR_KEY}.
    #
    # Wholesale replacement of an extractor's output has to know every type it
    # can produce, and one extractor can own several (`graphql` covers types,
    # mutations, resolvers and queries).
    #
    # @return [Hash{Symbol => Array<Symbol>}]
    EXTRACTOR_KEY_TO_TYPES = TYPE_TO_EXTRACTOR_KEY.each_with_object({}) do |(type, key), map|
      (map[key] ||= []) << type
    end.freeze

    # Class-based extractors, which discover their units by walking runtime
    # descendants rather than by globbing files. The incremental path
    # reconciles each extractor's `discoverable_classes` against the
    # identifiers already in the graph, so a class added since the last
    # extraction is found without having to guess a constant name from a
    # path (#164, gap 1).
    #
    # `reconcile_removals: false` opts an entry out of the removal half. Only
    # GraphQL sets it, and the reason is that its unit type is produced by two
    # independent discovery mechanisms whose union is the truth: runtime schema
    # introspection *and* a static file pass over `app/graphql`. Every other
    # entry here owns its type outright, which is what makes
    # "in the graph but not in `discoverable_classes`" mean "deleted".
    #
    # For GraphQL that inference is wrong twice over. Without graphql-ruby
    # loaded the runtime set is empty, so removal would delete every GraphQL
    # unit in the index; with it loaded, a type defined in a file but not
    # attached to the schema is legitimately absent from the type map, so
    # removal would delete units a full extraction still emits. Additions are
    # safe in both worlds — they are exactly the runtime-only types no changed
    # path can dispatch to, which is the #167 divergence.
    #
    # The consequence, stated so it does not read as a bug later: a runtime-only
    # type that *disappears* is never removed by an incremental run. It survives
    # until a full extraction rebuilds the type. Confirmed against a live schema
    # during review — probe units outlived deletion of the file that defined
    # them. That is the cost of the opt-out, and it is the right side to err on:
    # a stale unit is recoverable by one full run, whereas the removal half
    # would delete units a full extraction still emits.
    #
    # @return [Hash{Symbol => Hash}] extractor key => { type:, method: }
    CLASS_BASED_DISCOVERY = {
      models: { type: :model, method: :extract_model },
      controllers: { type: :controller, method: :extract_controller },
      mailers: { type: :mailer, method: :extract_mailer },
      components: { type: :component, method: :extract_component },
      view_components: { type: :view_component, method: :extract_component },
      action_cable_channels: { type: :action_cable_channel, method: :extract_channel },
      # Additions and known-type role changes, without discovery-based removals.
      # See `reconcile_removals: false`. GraphQL is the one
      # entry whose discovery set is not authoritative for its unit type
      # (#167).
      # `types:` because this extractor emits four unit types, not one:
      # `classify_runtime_type` returns :graphql_type, :graphql_mutation,
      # :graphql_resolver or :graphql_query. Declaring only :graphql_type made
      # `known` miss the others — the schema's query root is always in
      # `Schema.types` and classifies as :graphql_query — so they were
      # re-"discovered" and re-added on *every* incremental run. That leaves
      # `touched` non-empty on a genuine no-op, which rewrites the manifest and
      # bumps the generation each cycle: the #164 gap-4 symptom, reintroduced.
      graphql: { type: :graphql_type, types: GRAPHQL_TYPES,
                 method: :extract_from_runtime_type, reconcile_removals: false }
    }.freeze

    # Runtime-introspected unit types whose extracted metadata can reflect
    # class-body calls into another file's method bodies (e.g. `validates` or
    # `before_action` options). Early cutoff always re-evaluates these
    # dependents instead of skipping them.
    RUNTIME_CUTOFF_RETAINED_TYPES = CLASS_BASED_DISCOVERY.values
                                                         .flat_map { |spec| spec[:types] || [spec[:type]] }
                                                         .to_set.freeze

    # Extractors requiring a complete source set: they scan the whole app (or
    # introspect the whole runtime) in one pass, so an incremental run
    # replaces their output wholesale rather than per unit. Before #164
    # these types were simply skipped by incremental runs while
    # `config/routes.rb` still triggered one — the run rewrote the manifest,
    # zeroing the staleness clock, without updating the data.
    #
    # @return [Hash{Symbol => Symbol}] extractor key => unit type
    WHOLE_APP_EXTRACTORS = {
      libs: :lib,
      rake_tasks: :rake_task,
      routes: :route,
      middleware: :middleware,
      engines: :engine,
      scheduled_jobs: :scheduled_job,
      state_machines: :state_machine,
      factories: :factory,
      # Shared examples, shared contexts, matchers and helper modules are
      # referenced by name across files, and a helper's `included_for` reads
      # every support file's `config.include` lines: the support units, and
      # the test mappings that resolve those names (and rake task names), are
      # functions of the whole support set. A changed test file alone still
      # dispatches per file.
      test_support: :test_support,
      test_mappings: :test_mapping,
      events: :event,
      # DatabaseViewExtractor keeps only the highest `_vNN` of each Scenic
      # view, so its unit set is a function of the whole directory rather
      # than of each file independently: dispatching db/views/foo_v01.sql to
      # the per-file method would index a version a full extraction drops.
      database_views: :database_view,
      # Table units are a function of the live schema and of which models
      # claim each table; declared consumers are a function of the
      # declaration. Neither has a per-file entry point.
      database_tables: :database_table,
      external_consumers: :external_consumer,
      # A view template's render edges depend on which pages reach it
      # (Extractors::CallerPrefixPartials), a function of the whole view tree
      # and of the controllers and mailers that own its directories.
      view_templates: :view_template,
      # Framework/gem sources are a function of the installed dependency set,
      # so `Gemfile.lock` is their trigger path (#169). Before this the only
      # incremental writer was `woods:extract_framework`, which hand-wrote
      # JSON around the whole pipeline — no AtomicFile, no _index.json, no
      # manifest counts, no lock, no generation bump — and its output then
      # sat stale forever. The value here names the primary unit type, like
      # every other entry; the extractor also owns :gem_source, and
      # {EXTRACTOR_KEY_TO_TYPES} (which wholesale replacement consults) lists
      # both. Participation is gated by `include_framework_sources` — see
      # {#skip_by_configuration?}.
      rails_source: :rails_source,
      # A package root decides which package every other unit belongs to,
      # and the undeclared-edge report reads the whole declared set, so any
      # package.yml change re-runs the extractor wholesale (#280). Task 8
      # re-annotates unit membership in the same run.
      packages: :package,
      # Operation documents resolve selections against the booted schema and
      # fragments across documents, so their units are a function of every
      # document plus app/graphql, not of each file.
      graphql_operations: :graphql_operation,
      # A module's kind and registered names come from other files (an index
      # that registers it), so the type is a function of the whole tree.
      js_modules: :js_module
    }.freeze

    # Extractors whose units reference JavaScript modules by name (x-data,
    # data-controller, custom element tags). Their edges are a function of
    # their own source and the name-to-module map, so they re-run wholesale
    # when a module change moves that map, and only then.
    #
    # @return [Array<Symbol>] extractor keys
    JS_NAME_CONSUMER_EXTRACTORS = %i[components view_components view_templates].freeze

    # Extractors whose output embeds the route table, and which therefore go
    # stale when routes change even though none of their own files did.
    #
    # ControllerExtractor writes each action's routes into unit metadata and
    # into the action chunks; everything that includes `RouteHelperResolver`
    # resolves `_path`/`_url` references into navigation edges against the
    # same table. The dependency graph can't express this — a route unit
    # depends *on* its controller, so walking dependents from
    # `config/routes.rb` never reaches it — so the relationship is declared
    # here instead and these types are re-extracted wholesale whenever the
    # route set is re-run (#164).
    #
    # @return [Array<Symbol>] extractor keys
    ROUTE_CONSUMER_EXTRACTORS = %i[
      controllers
      mailers
      components
      view_components
      view_templates
      test_mappings
    ].freeze

    # Extractors that resolve table names through the live table catalog, and
    # so go stale when the table set or a table's owning model changes even
    # though none of their own files did. Re-run wholesale with the tables.
    #
    # @return [Array<Symbol>] extractor keys
    TABLE_CONSUMER_EXTRACTORS = %i[migrations database_views external_consumers].freeze

    # Extractors whose units are read from the live database schema. A partial
    # run that rewrites one while that schema cannot be read refuses.
    #
    # @return [Array<Symbol>] extractor keys
    SCHEMA_READING_TYPES = %i[models database_tables database_views].freeze

    # Payload artifacts that live at the top of a payload directory rather
    # than inside a per-type directory. Used when seeding a payload from a
    # flat index — the output root also holds `generation.json`, `dumps/`,
    # `tasks/`, `woods.sqlite3` and `payloads/` itself, none of which belong
    # to a generation's payload.
    PAYLOAD_FILES = %w[
      manifest.json source_inputs.json source_references.json dependency_graph.json graph_analysis.json SUMMARY.md
    ].freeze

    # Payload directories that are not per-type unit directories.
    PAYLOAD_DIRS = %w[flows].freeze

    attr_reader :output_dir, :dependency_graph

    # The size of the last incremental run's blast radius: every unit the
    # pre-change graph reaches from the changed files under the configured
    # bound, before any is re-extracted. Wholesale re-runs and units with no
    # file of their own are re-derived without being counted among the
    # units written, so this is larger than what {#extract_changed} returns
    # (#966).
    #
    # @return [Integer, nil] nil before any incremental run
    attr_reader :last_blast_radius_size

    # Units {#remove_stale_classes} pruned although this process still
    # resolves their constant: the runtime no longer discovers the class, so a
    # full extraction here would not produce the unit either, but a fresh
    # process may. The one shape seen in the wild is a once-owned subclass of
    # a base the main loader reloaded (N-ra-2): it keeps the pre-reload base
    # object, leaves `descendants`, and no later reload restores it. Without
    # this record the unit vanished silently behind a healthy status.
    #
    # @return [Array<Hash>] `{ identifier:, type:, reason: }` per pruned unit
    def pruned_resolvable_classes
      @pruned_resolvable_classes ||= []
    end

    def initialize(output_dir: nil)
      @output_dir = Pathname.new(output_dir || Rails.root.join('tmp/woods'))
      @payload_store = PayloadStore.new(@output_dir)
      @payload_dir = nil
      @payload_generation = nil
      @payload_pid = nil
      @dependency_graph = DependencyGraph.new
      @cached_graph_stamp = nil
      @cached_graph_sha = nil
      @cached_graph_analysis = nil
      @inode_index_entries = {}
      @results = {}
      @extractors = {}
      @publication_error = nil
    end

    # Where this run reads and writes payload artifacts.
    #
    # A run publishes into an immutable per-generation directory, so that the
    # single atomic write of `generation.json` commits the whole payload at
    # once. Falls back to the output root when no payload directory could be
    # opened — a flat index is non-atomic but perfectly readable, and failing
    # the extraction over it would be worse.
    #
    # @return [Pathname]
    def payload_dir
      @payload_dir || @output_dir
    end

    # ══════════════════════════════════════════════════════════════════════
    # Full Extraction
    # ══════════════════════════════════════════════════════════════════════

    # Perform full extraction of the codebase
    #
    # @return [Hash] Results keyed by extractor type
    def extract_all
      with_parse_cache { perform_extract_all }
    ensure
      discard_unpromoted_stage
    end

    def extract_changed(changed_files)
      with_parse_cache { perform_extract_changed(changed_files) }
    ensure
      discard_unpromoted_stage
    end

    # One Prism parse per distinct source for the length of the run; see
    # {Woods::ParseCache}. Also scopes shared database schema reads and the
    # shared route-helper map for the length of the run.
    def with_parse_cache(&block)
      Extraction::SchemaReads.with do
        Extractors::RouteHelperResolver.with_shared_map do
          with_parse_cache_only(&block)
        end
      end
    end

    def with_parse_cache_only
      Woods::ParseCache.with(budget: parse_cache_budget) do
        result = yield
        if profiling? && (store = Woods::ParseCache.active)
          Rails.logger.info "[Woods] [profile] parse cache: #{store.parses} parses, #{store.hits} reuses"
        end
        result
      end
    end

    def parse_cache_budget
      budget = Woods.configuration&.parse_cache_source_bytes
      budget.nil? ? Woods::ParseCache::DEFAULT_BUDGET : budget
    end

    def perform_extract_all
      enable_yjit_if_available
      profile_started = Process.clock_gettime(Process::CLOCK_MONOTONIC) if profiling?
      @cached_graph_stamp = nil
      @cached_graph_sha = nil
      @cached_graph_analysis = nil
      reset_git_capture
      setup_output_directory
      @results = {}
      @extractors = {}
      @timing_collector = Extraction::ExtractorTimings.new
      profile_phase('source capture') { begin_source_inputs('full') }
      ModelNameCache.reset!
      # @package_resolver alone is not enough: #package_resolver builds
      # through #extractor_for, which memoizes into @incremental_extractors.
      # Without this reset, a second full run on the same instance would
      # resolve membership through the first run's PackageExtractor and its
      # already-memoized (now stale) package_files/package_roots, missing a
      # package added between the two runs.
      @package_resolver = nil
      @incremental_extractors = nil
      @source_collector = nil
      @concern_classification = nil
      @persisted_index_stats = nil
      @graph_sha = nil
      @symlinked_root = nil
      @symlinked_dirs = nil
      @pre_enriched_units = nil
      @all_paths_cut_off = false
      @cutoff_before_graph = nil
      @cutoff_before_stats = nil
      @source_ref_rewritten_ids = nil
      @previous_graph_sha = nil
      @baseline_graph_stamp = nil
      @incremental_written = nil
      rewritten = replaced_payload_dirs
      # A full run rewrites every unit file of every family it extracts and
      # sweeps the rest, so seeding those is work the run undoes.
      profile_phase('payload seed') { begin_payload!(rewritten_dirs: rewritten) }
      @full_staged_rewritten_dirs = @payload_dir ? rewritten.to_set : nil

      Extraction::ServedPools.during do |served|
        # Eager load once — all extractors need loaded classes for introspection.
        profile_phase('eager load') { safe_eager_load! }
        profile_phase('component load') { load_runtime_discovery_files }
        @schema_readability = profile_phase('schema readability') { read_schema_readability }

        # Phase 1: Extract all units
        profile_phase('extraction') do
          @skip_initial_graph_register = true
          begin
            if Woods.configuration.concurrent_extraction
              extract_all_concurrent(served: served)
            else
              extract_all_sequential(served: served)
            end
          ensure
            @skip_initial_graph_register = false
          end
        end
        raise_on_schema_read_failure!(served.method(:served?))
      end

      # Phase 1.2: Owned files whose owners emitted nothing go to the PORO path.
      profile_phase('owner fallback') { extract_owner_fallbacks }

      # Phase 1.5: Deduplicate results
      Rails.logger.info '[Woods] Deduplicating results...'
      profile_phase('deduplication') { deduplicate_results }

      # Phase 1.6: Package membership. Runs before the graph is rebuilt so
      # registration copies metadata[:package] onto the node (#280).
      Rails.logger.info '[Woods] Annotating units...'
      profile_phase('package annotation') { annotate_packages }
      # Container attribution (W-9) is a function of each unit's own type and
      # metadata, so the incremental path applies it per unit in
      # #register_and_write and both modes publish the same value.
      profile_phase('container annotation') do
        pre = @pre_enriched_units
        @results.each_value do |units|
          units.each { |unit| ContainerAttribution.annotate(unit) unless pre&.key?(unit) }
        end
      end
      # Source size (#810) is a function of the unit's type and its file's
      # bytes; #register_and_write records it per unit on the incremental path.
      profile_phase('source size') do
        root = Rails.root.to_s
        pre = @pre_enriched_units
        @results.each_value do |units|
          units.each { |unit| SourceSize.record(unit, root: root) unless pre&.key?(unit) }
        end
      end
      profile_phase('source references') { enrich_source_references_full }

      # Rebuild the graph from deduped results. #164 gave DependencyGraph
      # `#remove`/`#unregister`, so surgical removal is now possible — but a
      # full extraction has just registered every unit including duplicates,
      # and rebuilding from the deduped set is both cheaper and less
      # error-prone than unwinding registrations one at a time.
      Rails.logger.info '[Woods] Rebuilding dependency graph...'
      profile_phase('graph rebuild') do
        @dependency_graph = DependencyGraph.new
        @results.each_value { |units| units.each { |u| @dependency_graph.register(u) } }
      end
      profile_phase('doc references') { enrich_doc_references_full }

      # Phase 2: Resolve dependents (reverse dependencies)
      Rails.logger.info '[Woods] Resolving dependents...'
      profile_phase('dependents') { resolve_dependents }

      # Phase 3: Enrich with git data. Runs BEFORE analysis now: the
      # volatile_dependencies report reads commit counts off graph nodes.
      Rails.logger.info '[Woods] Enriching with git data...'
      profile_phase('git enrichment') do
        enrich_with_git_data
        annotate_graph_with_git_data
      end

      if async_write_results_eligible?
        perform_overlapped_full_tail
      else
        perform_sequential_full_tail
      end

      Rails.logger.info '[Woods] Writing manifest...'
      profile_phase('manifest and summary') do
        write_manifest
        write_structural_summary
      end
      profile_phase('source accounting') { @source_inputs.full_units(@results, consumers: @extractors) }
      Rails.logger.info '[Woods] Publishing generation...'
      published = publish_generation('full')
      # After the publish, and only when it succeeded: an obsolete writer
      # (lock taken over) never reaches the snapshot store.
      profile_phase('snapshot') { capture_published_snapshot } if published

      profile_phase('summary') { log_summary }

      @results
    ensure
      log_profile_total('full', profile_started)
    end

    # ══════════════════════════════════════════════════════════════════════
    # Incremental Extraction
    # ══════════════════════════════════════════════════════════════════════

    # Extract only units affected by changed files.
    #
    # Used for incremental indexing in CI and by any caller that maintains a
    # live index. The goal is equivalence: after this returns, the on-disk
    # index should match what a cold full extraction of the same tree would
    # have produced.
    #
    # The run proceeds in a fixed order, and the order matters:
    #
    # 1. Blast radius is computed against the *pre-change* graph, so
    #    dependents of a file that just disappeared still get re-extracted.
    # 2. Known units in the blast radius are re-extracted.
    # 3. Changed paths the index has never seen are dispatched to an
    #    extractor by path ({PathDispatcher}).
    # 4. Class-based types are reconciled against their runtime discovery
    #    sets, catching classes added since the last extraction.
    # 5. Whole-app extractors whose trigger paths changed are re-run and
    #    their type replaced wholesale.
    # 6. Units whose source file has vanished are pruned last, so anything
    #    resurrected by steps 2–5 against a deleted file is swept in the
    #    same run rather than surviving as a ghost until the next one.
    #
    # @param changed_files [Array<String>] List of changed file paths
    # @return [Array<String>] Identifiers of units re-extracted, added, or removed
    # @raise [Woods::ExtractionError] when boot-captured inputs require a fresh
    #   Rails process and full extraction instead of reusing this runtime
    def perform_extract_changed(changed_files)
      enable_yjit_if_available
      profile_started = Process.clock_gettime(Process::CLOCK_MONOTONIC) if profiling?
      change_set = ChangeSet.new(paths: changed_files, root: Rails.root)
      require_relative 'input_rules'
      restart_paths = change_set.relative_paths.select { |path| InputRules.new.action(path) == :full }
      unless restart_paths.empty?
        raise Woods::ExtractionError,
              "Restart-sensitive inputs (#{restart_paths.join(', ')}) require a fresh Rails process; " \
              'run woods:extract after applying schema/configuration changes'
      end
      prepare_incremental_run(operation: 'incremental')
      @changed_source_paths = change_set.absolute_paths.to_set
      affected_types = Set.new
      # Read before any unit is rewritten: the map the published units resolved against.
      @published_js_names = Extractors::JsModuleRegistry.published_names_for(payload_dir, change_set.relative_paths)

      # Blast radius from the pre-change graph, bounded by
      # `incremental_blast_radius_depth` (nil = the unbounded closure).
      affected_ids = profile_phase('blast radius') do
        @dependency_graph.affected_by(change_set.absolute_paths, **blast_radius_bounds)
      end
      scope = render_scope(change_set)
      @hybrid_discovery_keys = hybrid_discovery_keys(change_set, affected_ids, scope: scope)
      affected_ids |= render_retarget_ids(change_set, scope: scope)
      affected_ids |= reference_retarget_ids(scope)
      @flow_scope = profile_phase('flow radius') { flow_scope_for(change_set) }
      @flow_changed_units = flow_changed_units_for(change_set)
      @last_blast_radius_size = affected_ids.size
      Rails.logger.info "[Woods] #{change_set.size} changed files affect #{affected_ids.size} units"

      # Snapshot directly changed Ruby files before re-extraction for payload-free
      # early cutoff (skipping reverse dependents when declarations and external
      # contracts are unchanged).
      cutoff_snapshots = capture_early_cutoff_snapshots(change_set)
      direct_ids = change_set.absolute_paths.flat_map { |p| @dependency_graph.identifiers_for_path(p) }.uniq
      @all_paths_cut_off = false

      touched = profile_phase('re-extraction') do
        acc = reconcile_changed_paths(change_set, affected_types)

        # Re-extract direct class-based units first so early cutoff can evaluate
        # their post-edit contracts before touching reverse dependents.
        (direct_ids - acc.to_a).each do |unit_id|
          acc.add(unit_id) if re_extract_unit(unit_id, affected_types: affected_types)
        end

        remaining_ids = evaluate_early_cutoff(change_set, cutoff_snapshots, affected_ids, acc)

        extra_touched = Set.new
        (remaining_ids - acc.to_a).each do |unit_id|
          next unless re_extract_unit(unit_id, affected_types: affected_types)

          acc.add(unit_id)
          extra_touched.add(unit_id)
        end
        @all_paths_cut_off = false unless extra_touched.empty?

        acc
      end

      profile_phase('reconciliation') do
        @reconcile_discovery_ran = false
        hybrid_touched = Set.new
        @hybrid_discovery_keys.each { |key| hybrid_touched.merge(replace_type_wholesale(key, affected_types)) }
        touched.merge(hybrid_touched)
        @all_paths_cut_off = false unless hybrid_touched.empty?
        first_reconciled = reconcile_class_based_types(affected_types)
        touched.merge(first_reconciled)
        @all_paths_cut_off = false unless first_reconciled.empty?
        cutoff_skip_discovery = @all_paths_cut_off && @eager_load_complete &&
                                change_set.existing_paths.size == change_set.absolute_paths.size
        mixin_touched = cutoff_skip_discovery ? Set.new : reconcile_model_mixins(affected_types)
        touched.merge(mixin_touched)
        whole_app_touched = rerun_whole_app_extractors(change_set, affected_types)
        touched.merge(whole_app_touched)
        @all_paths_cut_off = false unless whole_app_touched.empty?
        touched.merge(reannotate_packages(change_set, affected_types))
        pruned = prune_vanished_units(change_set, affected_types)
        touched.merge(pruned)
        @all_paths_cut_off = false unless pruned.empty?

        # Reconcile once more only when pruning, discovery-capable extraction,
        # or another reconciliation step could have moved the known class set.
        unless pruned.empty? && !@reconcile_discovery_ran &&
               first_reconciled.empty? && mixin_touched.empty? && whole_app_touched.empty?
          touched.merge(reconcile_class_based_types(
                          affected_types, except: pruned - readdable_pruned_classes(pruned, change_set)
                        ))
        end
        # Last: ownership is final only after every family reconciled.
        unless cutoff_skip_discovery && whole_app_touched.empty? && pruned.empty?
          touched.merge(reconcile_owner_fallbacks(affected_types))
          touched.merge(prune_family_owned_poros(affected_types))
          touched.merge(extract_unitless_poro_files(affected_types))
        end
      end

      # Ahead of the extraction-failure refusal: an unreadable database is
      # the cause of the model failures it would report. A type whose
      # extractor failed wrote nothing, so it is not in +affected_types+.
      raise_on_unreadable_schema!(affected_types.to_a | @failed_consumers.to_a)
      raise_on_handled_extraction_failure!
      touched.merge(profile_phase('source references') { enrich_source_references_incremental(affected_types) })
      touched.merge(profile_phase('doc references') { enrich_doc_references_incremental(affected_types) })
      touched.merge(finalize_incremental_unit_json(affected_types).to_a)

      # Regenerate type indexes for affected types
      profile_phase('type index') do
        affected_types.each do |type_key|
          regenerate_type_index(type_key)
        end
      end

      finalize_incremental_run(touched)

      touched.to_a
    ensure
      join_git_warm_thread!
      log_profile_total('incremental', profile_started)
    end

    # ══════════════════════════════════════════════════════════════════════
    # Targeted Refresh
    # ══════════════════════════════════════════════════════════════════════

    # Re-run one or more extractors wholesale against the already-booted app,
    # replacing every unit of the types they own.
    #
    # This is the escape hatch for the unit types that have no per-file entry
    # point — routes are derived from `Rails.application.routes`, the
    # middleware unit from the live stack, events from a two-pass scan of all
    # of `app/`. Incremental runs reach them by trigger path
    # ({PathDispatcher.whole_app_rules}); this reaches them by name, for a
    # caller that already knows what went stale: a resident process that just
    # reloaded, a `woods:refresh` invocation after editing `config/routes.rb`,
    # a deploy hook after a dependency bump.
    #
    # "Full extraction required for these types" was always a cold-boot
    # artifact rather than something inherent: in a booted process re-running
    # one extractor is seconds.
    #
    # Any extractor key works, not just the whole-app ones — `refresh(:models)`
    # is a legitimate way to re-derive every model after a schema change.
    #
    # @example After editing config/routes.rb
    #   Woods::Extractor.new(output_dir: "tmp/woods").refresh(:routes)
    #
    # @param keys [Array<Symbol>] keys into {EXTRACTORS}
    # @return [Hash] `{ types:, touched:, unknown: }` — the extractors that
    #   ran, the identifiers written or removed, and any key that isn't an
    #   extractor
    # @raise [ArgumentError] when no recognized key is given
    def refresh(*keys)
      enable_yjit_if_available
      profile_started = Process.clock_gettime(Process::CLOCK_MONOTONIC) if profiling?
      keys = Array(keys).flatten.map(&:to_sym).uniq
      known, unknown = keys.partition { |key| EXTRACTORS.key?(key) }
      raise ArgumentError, "No known extractor in #{keys.inspect}" if known.empty?

      prepare_incremental_run(operation: 'refresh')
      known += dependent_families(known)
      known += ROUTE_CONSUMER_EXTRACTORS if known.include?(:routes)
      known += TABLE_CONSUMER_EXTRACTORS if known.include?(:database_tables)
      known += JS_NAME_CONSUMER_EXTRACTORS if known.include?(:js_modules)
      known.uniq!

      raise_on_unreadable_schema!(known)
      affected_types = Set.new
      touched = known.each_with_object(Set.new) do |key, acc|
        acc.merge(replace_type_wholesale(key, affected_types))
      end

      touched.merge(reconcile_model_table_edges(affected_types)) if known.include?(:database_tables)
      touched.merge(reconcile_model_mixins(affected_types)) if (known & %i[models poros concerns libs]).any?
      raise_on_handled_extraction_failure!
      touched.merge(profile_phase('source references') { enrich_source_references_incremental(affected_types) })
      touched.merge(profile_phase('doc references') { enrich_doc_references_incremental(affected_types) })
      touched.merge(finalize_incremental_unit_json(affected_types).to_a)
      profile_phase('type index') { affected_types.each { |type_key| regenerate_type_index(type_key) } }
      finalize_incremental_run(touched, reason: "refresh:#{known.sort.join(',')}")

      { types: known, touched: touched.to_a, unknown: unknown }
    ensure
      join_git_warm_thread!
      discard_unpromoted_stage
      log_profile_total('refresh', profile_started)
    end

    # The whole-app families a refresh re-runs with the named ones (#1124): each
    # family whose rule ({PathDispatcher.whole_app_rules}) matches a file of a
    # named family that the family's own `whole:` scope does not record yet.
    # Without the re-run that new file stays missing from the scope, which the
    # freshness check reads as drift, though nothing is stale.
    #
    # Only a file the family has never recorded: a file it already records,
    # edited or not, keeps the identity of the bytes that family last read.
    # Re-running a family because a refresh of another one read the same file
    # would certify that file for a family nobody asked to refresh
    # (docs/SOURCE_FRESHNESS.md: a named refresh does not certify unrelated
    # application inputs).
    #
    # @param keys [Array<Symbol>] the named families
    # @return [Array<Symbol>] the families to re-run with them
    def dependent_families(keys)
      return [] unless @source_inputs

      scopes = keys.flat_map { |key| %W[file:#{key} whole:#{key}] }
      paths = scopes.flat_map { |scope| @source_inputs.scope_paths(scope) }.uniq
      return [] if paths.empty?

      PathDispatcher.whole_app_rules.filter_map do |rule|
        key = rule.extractor_key
        next if keys.include?(key) || !EXTRACTORS.key?(key) || skip_by_configuration?(key)

        unrecorded = paths & @source_inputs.unrecorded_paths("whole:#{key}")
        key if unrecorded.any? { |path| rule.matches?(path) }
      end.uniq
    end

    # Raise when the most recent extraction run wrote a payload but could not
    # publish its generation marker.
    #
    # The extractor records this failure instead of raising immediately so
    # the resident watch daemon can keep its recoverable posture: it detects
    # the unchanged generation, reports degraded, and carries the paths into
    # a later cycle. One-shot callers have no later cycle, so the rake tasks
    # and embedded pipeline tool call this method before reporting success.
    # They receive a typed failure instead of claiming an unreachable payload
    # was published.
    #
    # @return [void]
    # @raise [Woods::ExtractionError] when the generation marker could not be
    #   published; the previously published generation remains active
    def raise_on_publication_failure!
      raise @publication_error if @publication_error
    end

    # Wall seconds each extractor family spent in the most recent run on this
    # instance, keyed by extractor key (string), rounded to three decimals.
    #
    # A full extraction times every family it ran; an incremental run or a
    # targeted refresh names only the families it reached. The same hash is
    # published in the generation manifest as `extractor_timings`, and the
    # extraction tasks print it sorted (LOS-130).
    #
    # @return [Hash{String => Float}] empty before any run
    def extractor_timings
      @timing_collector ? @timing_collector.to_h : {}
    end

    private

    # The run's timing collector, created on demand so the incremental choke
    # point ({#checked_extraction}) never needs a reset to be safe to call.
    #
    # @return [Extraction::ExtractorTimings]
    def timing_collector
      @timing_collector ||= Extraction::ExtractorTimings.new
    end

    # Whole-run wall time, including unprofiled setup and failed runs. This
    # separate log family must never be added to the individual phase times.
    def log_profile_total(name, started)
      return unless started

      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      Rails.logger.info "[Woods] [profile total] #{name} in #{elapsed.round(2)}s"
    end

    # Time one phase of a run and log how long it took, when WOODS_PROFILE=1.
    #
    # The per-extractor lines (see {#extract_all_sequential}) already report
    # extraction itself. Everything after it (the graph load, the analysis,
    # the flows, the publish) was unattributed, so a slow run could only be
    # split by guessing. Off by default and free when off: the block is
    # yielded directly, with no timing and no log line. Timed on the
    # monotonic clock, so a wall-clock adjustment mid-run cannot produce a
    # negative phase.
    #
    # @param name [String] phase name, as it appears in the log line
    # @return [Object] whatever the block returned
    def profile_phase(name)
      return yield unless profiling?

      start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = yield
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
      Rails.logger.info "[Woods] [profile] #{name} in #{elapsed.round(2)}s"
      result
    end

    # How many reverse hops {#extract_changed} walks from the changed files
    # before it stops re-extracting dependents.
    #
    # Unbounded by default. A unit outside the cap keeps its content, and the
    # one derived field a re-extraction elsewhere can change (`dependents`)
    # is refreshed regardless: {#register_and_write} marks every target of a
    # re-extracted unit's edges, before and after registration, so a unit
    # that gains or loses an inbound edge is rewritten by
    # {#finalize_incremental_unit_json} whether or not the walk reached it.
    #
    # @return [Integer, Symbol, nil] a hop count, +:structural+ ({#blast_radius_bounds}), or nil
    def blast_radius_depth
      Woods.configuration&.incremental_blast_radius_depth
    end

    # The keywords {DependencyGraph#affected_by} takes for the configured
    # bound: a hop count, or the edge-kind walk.
    #
    # @return [Hash]
    def blast_radius_bounds
      depth = blast_radius_depth
      depth == :structural ? { structural_vias: STRUCTURAL_VIAS } : { max_depth: depth }
    end

    # The units a controller's flow document could reach from this run's
    # changed files, read off the pre-change graph.
    #
    # {FlowAssembler} stops expanding at {FlowPrecomputer::DEFAULT_MAX_DEPTH},
    # so a controller further than that from everything the run changed
    # assembles the same document it already has. The bound is the
    # assembler's own constant, not a second literal: raising the assembly
    # depth widens this walk with it.
    #
    # Reverse reachability is the same relation the refresh already rested on
    # (`touched` is itself the graph's reverse closure), so this narrows the
    # distance without changing the edge set behind the decision. The
    # assembler can step into a unit the graph holds no edge to; those
    # controllers come from the previous flow inverse instead
    # ({#flow_stepped_controllers}, #945).
    #
    # @param change_set [Woods::ChangeSet]
    # @return [Set<String>]
    def flow_scope_for(change_set)
      return Set.new unless Woods.configuration.precompute_flows

      @dependency_graph.affected_by(
        change_set.absolute_paths, max_depth: FlowPrecomputer::DEFAULT_MAX_DEPTH
      ).to_set
    end

    # The units defined by the run's changed files, read off the pre-change
    # graph, so a deleted file still names the units it held.
    #
    # The flow refresh looks these up in the previous flow inverse
    # ({#flow_stepped_controllers}): a flow can step into a unit the graph
    # holds no edge to, which {#flow_scope_for} cannot see (#945).
    #
    # @param change_set [Woods::ChangeSet]
    # @return [Set<String>]
    def flow_changed_units_for(change_set)
      return Set.new unless Woods.configuration.precompute_flows

      change_set.absolute_paths.each_with_object(Set.new) do |path, units|
        units.merge(@dependency_graph.identifiers_for_path(path))
      end
    end

    # @return [Boolean] whether phase timing is enabled for this process
    def profiling?
      ENV.fetch('WOODS_PROFILE', nil) == '1'
    end

    # Load the persisted graph and reset the per-run bookkeeping that the
    # incremental helpers read. Shared by {#extract_changed} and {#refresh};
    # calling either without this leaves `@dependents_dirty` and
    # `@incremental_written` holding a previous run's state.
    #
    # `begin_payload!(strict: true)`: an incremental write set is only the
    # touched units, so a degrade to flat here (see {#begin_payload!}) would
    # both read the wrong baseline graph below and publish an index missing
    # every unit it didn't touch. Raises rather than degrading; the caller
    # sees {Woods::ExtractionError} and the generation is left unbumped.
    #
    # @return [void]
    # @raise [Woods::ExtractionError] see {#begin_payload!} and
    #   {#ensure_published_payload_readable!}
    def prepare_incremental_run(operation: 'incremental')
      ensure_published_payload_readable!
      reset_git_capture
      baseline_manifest = ensure_supported_incremental_writer!
      @baseline_extraction_config = baseline_extraction_config(baseline_manifest)
      @baseline_schema_readability = baseline_manifest&.fetch(SchemaReadability::MANIFEST_KEY, nil)
      profile_phase('source capture') { begin_source_inputs(operation) }
      profile_phase('payload seed') { begin_payload!(strict: true) }
      start_git_warm_thread
      graph_path = payload_dir.join('dependency_graph.json')
      ensure_incremental_baseline!(graph_path)
      @previous_graph_sha = nil
      @baseline_graph_stamp = nil
      profile_phase('previous graph load') do
        load_or_reuse_previous_graph(graph_path)
      end

      prepare_source_reference_baseline
      ModelNameCache.reset!
      profile_phase('eager load') { safe_eager_load! }
      profile_phase('component load') { load_runtime_discovery_files }

      @results = {}
      @timing_collector = Extraction::ExtractorTimings.new
      @dependents_dirty = Set.new
      @published_table_units = nil
      @incremental_written = {}
      @retained_units = Set.new
      @changed_source_paths = nil
      @reference_additions = nil
      @library_replacement_touched = nil
      @identity_claims = {}
      # nil = no scope was computed for this run, so every re-extracted
      # controller has its flows reassembled. {#refresh} leaves it that way.
      @flow_scope = nil
      # The units the run's changed files define, read off the pre-change
      # graph; nil (a targeted {#refresh}) adds no controller from the flow
      # inverse. See {#flow_stepped_controllers}.
      @flow_changed_units = nil
      @previous_flow_index_entries = nil
      # Controllers the unchanged check retained without comparing their flow
      # annotation, and whether the seeded payload holds a flow family (#994).
      @flow_retained_controllers = Set.new
      @flow_family_published = nil
      @incremental_extractors = nil
      @source_collector = nil
      @concern_classification = nil
      @hybrid_discovery_keys = Set.new
      @active_record_names = nil
      @package_resolver = nil
      @persisted_index_stats = nil
      @graph_sha = nil
      @symlinked_root = nil
      @symlinked_dirs = nil
      @pre_enriched_units = nil
      @full_staged_rewritten_dirs = nil
      @all_paths_cut_off = false
      @cutoff_before_graph = nil
      @cutoff_before_stats = nil
      @source_ref_rewritten_ids = nil
    end

    # Write the graph and the derived artifacts after an incremental run.
    #
    # The manifest is rewritten only when the run actually changed something.
    # `staleness_seconds` is derived from the manifest timestamp, so touching
    # it after a no-op run reports the index as freshly synced when nothing
    # was re-read — the misleading half of #164 gap 4. A staged payload's
    # graph is written only when this run will publish; no reader sees an
    # abandoned stage. Retained Git coverage is still backfilled before the
    # decision, without becoming a new publication trigger. Runs already known
    # to publish and legacy flat mode keep their graph-before-report/table
    # write and error order.
    #
    # No `capture_snapshot` here: snapshots must hash the FULL unit set, and
    # incremental runs only hold changed units in memory — capturing would
    # record a snapshot whose diff reports every other unit as deleted.
    #
    # @param touched [Set<String>] identifiers added, re-extracted, or removed
    # @param reason [String] what produced this run, recorded on the generation
    #   so `woods_status` can distinguish a targeted refresh from a file-driven
    #   incremental run — they have different blast radii and an operator
    #   reading "incremental" after a `woods:refresh[routes]` is being misled
    # @return [void]
    def finalize_incremental_run(touched, reason: 'incremental')
      withdrew_flows = withdraw_disabled_flows unless Woods.configuration.precompute_flows
      # Coverage migration still runs before the publication decision. Only
      # the disposable staged graph write can wait until a publish is needed.
      defer_graph_write = !@payload_dir.nil? && touched.empty? && !withdrew_flows
      previous_namespace_files = published_namespace_files if touched.empty? && !withdrew_flows
      backfilled = false
      profile_phase(defer_graph_write ? 'git coverage backfill' : 'graph write') do
        backfilled = backfill_git_source_counts
        write_dependency_graph(allow_cutoff: true) unless defer_graph_write
      end
      # A skip reason can change while no unit does (a namespace-only file
      # turns into a parse error), so a changed report alone warrants a publish.
      # A payload without one predates the report and gains it on its next
      # publishing run; that absence alone does not publish.
      skipped, published_skipped = profile_phase('skipped files') { skipped_files_report }
      tree_skipped = skipped
      @flow_failures = published_flow_failures(published_skipped)
      skipped = SkippedFiles.with_flow_failures(tree_skipped, @flow_failures)
      skipped_changed = !published_skipped.nil? && skipped != published_skipped
      # HEAD can move while no indexed file does (a commit of files already
      # extracted), and the table must follow it like a full run would.
      join_git_warm_thread!
      commits_changed = profile_phase('commit table') { refresh_commit_table }
      namespace_files_changed =
        touched.empty? && !withdrew_flows && !skipped_changed && !commits_changed &&
        namespace_files_changed?(previous_namespace_files)

      if touched.empty? && !withdrew_flows && !skipped_changed && !commits_changed && !namespace_files_changed
        if !backfilled && @incremental_written&.empty? && @dependents_dirty&.empty? &&
           @baseline_graph_stamp && @baseline_graph_stamp == published_graph_stamp
          record_cached_graph_stamp(stamp: @baseline_graph_stamp)
        end
        Rails.logger.info '[Woods] Incremental run changed nothing — leaving manifest timestamp untouched'
        return
      end

      profile_phase('graph write') { write_dependency_graph(allow_cutoff: true) } if defer_graph_write
      profile_phase('graph analysis') { reuse_or_write_incremental_graph_analysis }
      profile_phase('flows') { refresh_incremental_flows(touched) }
      skipped = SkippedFiles.with_flow_failures(tree_skipped, @flow_failures)
      SkippedFiles.write(payload_dir, skipped, durable: payload_writes_durable?) unless skipped == published_skipped
      profile_phase('manifest and summary') do
        write_manifest(incremental: true)
        write_structural_summary
      end
      publish_generation(reason)

      return unless Woods.configuration.enable_snapshots

      Rails.logger.info '[Woods] Skipping snapshot capture — snapshots are captured on full extraction only'
    end

    # Publish a new generation — the last write of any successful run.
    #
    # Every extraction mode does this, so a long-lived reader can detect that
    # the index moved without stat-ing the whole directory, whatever produced
    # the change: a full run, an incremental run, a targeted refresh, or the
    # watch daemon. Ordering is the contract: the generation goes last, so a
    # reader that sees generation N knows N's files are already on disk. A run
    # that raised, or that changed nothing, never reaches this.
    #
    # The irreversible steps — promoting the private stage to `gen-<n>`,
    # writing the marker, and retention — run inside the writer fence
    # ({#with_writer_fence}). A writer whose lock was taken over while it was
    # paused reaches the fence, finds the token is no longer its own, and
    # stops: it renames, publishes and prunes nothing, and its own stage is
    # discarded. Everything before the fence touched only that stage.
    #
    # @param reason [String] what produced this generation
    # @return [void]
    def publish_generation(reason)
      generation = Generation.new(output_dir: @output_dir)
      # Resolve the generation number first, so the source manifest written
      # below names the generation the pointer will carry.
      payload = publishable_payload_name(generation)
      profile_phase('source verification') { write_source_inputs } if payload
      # The index-relative name a failure below is reported on.
      step = 'payloads/'
      profile_phase('payload sync') { sync_payload }
      PublicationSeam.reach(:before_promotion, @output_dir)
      marker = with_writer_fence do
        promote_payload(generation)
        PublicationSeam.reach(:promoted, @output_dir)
        step = Generation::FILENAME
        published = profile_phase('publish') { generation.bump!(reason: reason, payload: payload) }
        PublicationSeam.reach(:marker_published, @output_dir)
        step = 'payloads/'
        profile_phase('payload prune') { prune_payloads(published.number) }
        published
      end
      PublicationSeam.reach(:published, @output_dir)
      record_cached_graph_stamp(marker)
      marker
    rescue StandardError => e
      # A failed bump must not fail the extraction that produced a perfectly
      # good index. But "readers keep their current view until the next run" is
      # too comfortable a way to put it: the generation *is* the freshness
      # contract, so readers keep serving the old index for as long as the
      # cause persists, and the next incremental may be a no-op that bumps
      # nothing either. Error, not warn — and `Watch::Daemon` cross-checks that
      # the number actually moved so the daemon reports degraded rather than
      # running.
      discard_unpromoted_stage
      @publication_error = Woods::ExtractionError.new(
        "Could not publish generation for #{@output_dir} (#{IndexFile.failure_summary(e, on: step)}); " \
        'the previous generation remains active'
      )
      Rails.logger.error "[Woods] #{@publication_error.message}"
      nil
    end

    # Run the publish steps under the index writer lock, proving ownership
    # under the same guard a takeover takes ({Coordination::PipelineLock#fenced}).
    #
    # A run whose caller holds the lock (every rake task, the watch daemon,
    # the MCP operator tools, {Woods.extract!}) uses that lock. A run that
    # holds none — a direct `Extractor#refresh`, `#extract_changed` or
    # `#extract_all` from a console or a resident process — takes the same
    # lock itself for the publish, waiting as the rake writers do
    # (`WOODS_LOCK_WAIT`, default {Coordination::PipelineLock::INDEX_WRITER_STALE_TIMEOUT}
    # seconds). Publishing is never unfenced: without the lock, the number
    # check and the promotion would not be serialized against a locked
    # writer publishing the same number.
    #
    # @raise [Coordination::LockLostError] when the lock was taken over
    # @raise [Coordination::LockError] when the lock could not be taken
    def with_writer_fence(&block)
      lock = @writer_lock || index_writer_lock
      return lock.fenced(&block) if lock

      with_publication_lock(&block)
    end

    # @return [Object] the block's value, run inside a lock taken for it
    def with_publication_lock(&block)
      lock = Coordination::PipelineLock.for_index(@output_dir)
      unless acquire_publication_lock(lock)
        raise Coordination::LockError,
              "Could not take the index writer lock for #{@output_dir} to publish; another writer holds it. " \
              'Run `woods:refresh`/`woods:incremental`/`woods:extract`, or `Woods.extract!`, which wait for it'
      end

      begin
        lock.fenced(&block)
      ensure
        lock.release
      end
    end

    def acquire_publication_lock(lock)
      wait = Float(ENV.fetch('WOODS_LOCK_WAIT', Coordination::PipelineLock::INDEX_WRITER_STALE_TIMEOUT))
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
      loop do
        return true if lock.acquire(guard_wait: Coordination::PipelineLock.guard_wait_until(deadline))
        return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep 0.05
      end
    end

    # The index writer lock this process holds for this output directory.
    #
    # A process that holds the writer lock for some *other* index while
    # writing this one is a wiring mistake (a lock taken on one path, an
    # extractor pointed at another), and publishing unfenced there would
    # silently drop the protection. Refuse instead.
    #
    # @return [Coordination::PipelineLock, nil] nil only when this process
    #   owns no index writer lock at all
    # @raise [Woods::ExtractionError] when it owns one for another directory
    def index_writer_lock
      lock = Coordination::PipelineLock.held_for_index(@output_dir)
      return lock if lock

      elsewhere = Coordination::PipelineLock.owned_index_writer_dirs
      return if elsewhere.empty?

      raise Woods::ExtractionError,
            "This process holds the index writer lock for #{elsewhere.join(', ')} but is writing " \
            "#{@output_dir}; take the lock for the directory being written"
    end

    # Move the finished private stage into place as `gen-<n>`. Inside the
    # fence the marker cannot move except through this writer, so a number
    # that changed since the stage was opened means another writer published
    # meanwhile (a locked writer while a direct call ran unlocked, or a writer
    # that does not take the lock); refuse rather than publish a stage that
    # lacks its changes.
    #
    # @param generation [Woods::Generation]
    # @return [void]
    def promote_payload(generation)
      return unless @payload_dir && @payload_store.stage?(@payload_dir)

      actual = generation.current!.number + 1
      unless actual == @payload_generation
        raise Woods::ExtractionError,
              "generation moved to #{actual - 1} during publication (expected #{@payload_generation - 1})"
      end

      PublicationSeam.reach(:number_checked, @output_dir)
      @payload_dir = @payload_store.promote(@payload_dir, @payload_generation)
    end

    # Remove this run's private stage if it was never promoted: a no-op
    # incremental run, a failed run, or a run whose lock was taken over. Only
    # a path under the stage prefix is ever removed, and only this run's own.
    #
    # A child forked during the run inherits this instance and unwinds the
    # same cleanup. The stage belongs to the process that opened it, so the
    # child only forgets it.
    #
    # @return [void]
    def discard_unpromoted_stage
      return unless @payload_dir && @payload_store.stage?(@payload_dir)

      @payload_store.discard_stage(@payload_dir) if @payload_pid == Process.pid
      @payload_dir = nil
      @payload_generation = nil
    rescue SystemCallError => e
      Rails.logger.warn "[Woods] Could not remove unpublished stage #{@payload_dir}: #{e.message}"
    end

    # Capture before eager loading or extraction; only an explicit fresh-launch
    # handoff can additionally establish the pre-Bundler/Rails boot boundary.
    def begin_source_inputs(operation)
      @failed_consumers = Set.new
      @source_reference_refreshed = Set.new
      @source_reference_paths = nil
      @source_reference_occurrences = nil
      @source_reference_baseline = nil
      @source_inputs = SourceInputs::Session.new(root: Rails.root, output_dir: @output_dir,
                                                 baseline_path: source_input_baseline_path,
                                                 operation: operation)
    end

    def source_input_baseline_path
      generation = Generation.new(output_dir: @output_dir)
      marker = generation.current
      directory = generation.payload_dir(marker)
      return nil unless marker.payload && directory != generation.root

      directory.join(SourceInputs::Manifest::FILE_NAME)
    rescue TypeError, NoMethodError
      nil
    end

    def source_consumer_failed?(key, consumer = extractor_for(key))
      failed = consumer.nil? || SourceInputs::ConsumerErrors.failed?(consumer)
      @source_inputs&.unverified("extractor:#{key}") if failed
      failed
    end

    # A rescued consumer error is not a successful empty result. Reset the
    # per-call flag because one extractor instance serves several paths, but
    # retain the failed scope for the run so a later success cannot authorize
    # publication. Watch then carries the complete batch forward for retry.
    def checked_extraction(key, consumer, &block)
      (@failed_consumers ||= Set.new).add(key) if SourceInputs::ConsumerErrors.failed?(consumer)
      SourceInputs::ConsumerErrors.reset(consumer)
      result = timing_collector.time(key, &block)
      return result unless source_consumer_failed?(key, consumer)

      (@failed_consumers ||= Set.new).add(key)
      nil
    end

    def raise_on_handled_extraction_failure!
      return if @failed_consumers.nil? || @failed_consumers.empty?

      raise Woods::ExtractionError,
            "Extraction failed for #{@failed_consumers.to_a.sort.join(', ')}; " \
            'the previous generation remains active. Fix the logged source errors and retry the complete batch.'
    end

    # A full run publishes past an extractor's handled source errors, and past
    # a database no read can reach (it warns), but not past a schema read that
    # failed on a database the run could otherwise read: a checkout that timed
    # out, or a connection that failed, on a pool that answered another of
    # the run's queries, or a refused statement
    # ({SourceInputs::ConsumerErrors.schema_failed?}). What that
    # extractor built would pass for a database without tables. The run
    # raises before any unit is written, and the previous generation stays
    # active. Incremental and refresh runs already refuse every handled
    # failure through {#raise_on_handled_extraction_failure!}.
    #
    # @param readable [#call] pool => whether the run could read it
    # @return [void]
    # @raise [Woods::ExtractionError] when an extractor recorded such a read
    def raise_on_schema_read_failure!(readable)
      failed = @extractors.select { |_type, extractor| SourceInputs::ConsumerErrors.schema_failed?(extractor, readable) }
      return if failed.empty?

      raise Woods::ExtractionError,
            "Database reads failed for #{failed.keys.map(&:to_s).sort.join(', ')}; the previous generation " \
            'remains active. Check the logged connection errors and retry the complete batch.'
    end

    # A partial run that rewrites models, table or view units reads them from
    # the live database. When it cannot read that database now, publishing
    # would empty those units under a manifest that carries the baseline's
    # readable record; the run refuses instead. Runs that touch none of them
    # keep going. A refresh names its types up front and asks before any
    # extractor runs; an incremental run asks once it knows what it rewrote.
    #
    # @param types [Enumerable<Symbol>] extractor keys the run rewrites
    # @return [void]
    # @raise [Woods::ExtractionError] when the live schema is unreadable
    def raise_on_unreadable_schema!(types)
      return if (types.to_a & SCHEMA_READING_TYPES).empty?

      summary = SchemaReadability.build(Extractors::TableCatalog.schema_readability)
      return unless summary['state'] == SchemaReadability::UNREADABLE

      raise Woods::ExtractionError,
            "The database schema cannot be read now (#{SchemaReadability.causes(summary)}); publishing would " \
            'leave the models and table units this run re-extracted without columns. The previous generation ' \
            'remains active. Prepare the database (bin/rails db:prepare) and retry.'
    end

    def enable_yjit_if_available
      return if ENV.fetch('WOODS_YJIT', nil) == '0'
      return if defined?(RSpec::Mocks)

      RubyVM::YJIT.enable if defined?(RubyVM::YJIT) && RubyVM::YJIT.respond_to?(:enable)
    rescue StandardError
      nil
    end

    def async_commit_table_eligible?
      return false if @payload_dir.nil?
      return false if defined?(RSpec::Mocks) &&
                      (RSpec::Mocks.space.registered?(self) ||
                       RSpec::Mocks.space.registered?(Open3) ||
                       RSpec::Mocks.space.registered?(GitCommitTable))

      true
    rescue StandardError
      false
    end

    def start_git_warm_thread
      @git_warm_thread = nil
      return unless git_warm_safe?

      capture = git_capture
      @git_warm_thread = Thread.new do
        capture.warm!
      rescue StandardError
        nil
      end
    end

    def join_git_warm_thread!
      thread = @git_warm_thread
      @git_warm_thread = nil
      thread&.join
    end

    def git_warm_safe?
      return false if defined?(RSpec::Mocks) &&
                      (RSpec::Mocks.space.registered?(Open3) ||
                       RSpec::Mocks.space.registered?(Extraction::GitCapture))

      true
    rescue StandardError
      false
    end

    def parallel_incremental_setup_safe?
      return false if PublicationSeam.hook
      return false if defined?(RSpec::Mocks) &&
                      (RSpec::Mocks.space.registered?(PayloadStore) ||
                       RSpec::Mocks.space.registered?(SourceInputs::Session) ||
                       RSpec::Mocks.space.registered?(self))

      true
    rescue StandardError
      false
    end

    def write_source_inputs
      return unless @source_inputs

      manifest = @source_inputs.finish(generation: @payload_generation, eager_load_complete: @eager_load_complete)
      verify_source_reference_publication!(manifest)
      if manifest.unavailable?
        manifest.bind_reference_cache!(SourceReferences::Cache.read_frozen(payload_dir.join(SourceReferences::Cache::FILE_NAME)))
      end
      dest = payload_dir.join(SourceInputs::Manifest::FILE_NAME)
      AtomicFile.write(dest, manifest.pretty_json, durable: payload_writes_durable?)
      SourceInputs::Session.record_written_baseline(dest, manifest)
    end

    # Open the payload directory this run publishes into, seeded from the
    # generation currently on disk.
    #
    # Seeding is what lets a run that touches ten files publish a whole
    # generation: the unchanged artifacts are hardlinked in, and the run
    # overwrites only what it changed. It also means every payload read during
    # the run — the persisted graph, the per-type indexes, the unit JSON an
    # incremental run patches — sees the previous generation, exactly as it
    # did when the index was flat.
    #
    # A failure here fails the run closed: the last good generation stays
    # published. `WOODS_ALLOW_FLAT_FALLBACK=1` opts a full extraction back into
    # publishing flat, which is only sound when a flat publish can actually be
    # complete. A full extraction's write set is every unit in the app, so a
    # flat publish from it is a whole index (though not an atomic one); the
    # next successful run restores the payload boundary. `strict:` refuses
    # that degrade even with the flag, for {#extract_changed} and
    # {#refresh}, whose write set is only the units they touched: over a
    # payload-born index (`marker.payload` set), the flat root holds nothing
    # newer than the last time this index was flat — possibly nothing at all
    # — so publishing there would both compute the wrong incremental baseline
    # ({#prepare_incremental_run} reads its graph from wherever `payload_dir`
    # resolves to) and, even with the right baseline, redirect every reader
    # to a near-empty directory missing every untouched unit. There is no
    # complete flat index an incremental degrade can produce, so this raises
    # instead — see {Woods::ExtractionError}. The generation is never bumped
    # over a raised run, so readers keep serving the last good index.
    #
    # @param strict [Boolean] raise instead of degrading to a flat publish
    #   when the published generation names a payload, flag or not
    # @return [void]
    # @raise [Woods::ExtractionError] when the payload directory could not be
    #   opened and flat fallback is not allowed, or when `strict` and a
    #   payload-born index's payload directory could not be opened
    def begin_payload!(strict: false, rewritten_dirs: [])
      @publication_error = nil
      discard_unpromoted_stage
      marker = published_marker_for_write
      @payload_generation = marker.number + 1
      @writer_lock = index_writer_lock
      @payload_dir = @payload_store.create_stage(@payload_generation, stage_owner)
      @payload_pid = Process.pid
      seed_payload(marker, rewritten_dirs: rewritten_dirs, strict: strict)
      PublicationSeam.reach(:staged, @output_dir)
    rescue Coordination::LockLostError, Woods::ExtractionError
      raise
    rescue IndexFile::Refused => e
      raise Woods::ExtractionError,
            "Could not stage this run's payload: #{e.message}. Woods never reads, copies or writes through a " \
            'symbolic link or special file below the index, or from a payload outside it. Remove that entry ' \
            'from the index directory, then run again.',
            cause: nil
    rescue StandardError => e
      if strict && marker&.payload
        raise Woods::ExtractionError, <<~MSG.tr("\n", ' ').strip, cause: IndexFile.failure_cause(e)
          Could not open a payload directory for this incremental run
          (#{IndexFile.failure_summary(e, on: 'payloads/')}), and generation #{marker.number}'s payload
          lives in the directory generation.json names (its `payload` field) rather than the flat output root. An
          incremental run only writes the units it touched, so publishing flat
          here would produce an index missing every untouched unit. Fix the
          underlying filesystem issue (permissions, free space, a broken
          mount), or run a full `woods:extract` to rebuild a complete flat
          index before incremental runs resume.
        MSG
      end

      raise_payload_open_failure(e, marker) unless flat_fallback_allowed?

      Rails.logger.warn(
        "[Woods] Could not open a payload directory (#{IndexFile.failure_summary(e, on: 'payloads/')}). " \
        'WOODS_ALLOW_FLAT_FALLBACK=1 is set, so this full extraction publishes flat into the output root. ' \
        'That publish is not atomic: readers can see a mix of old and new files while it runs.'
      )
      @payload_dir = nil
      @payload_generation = nil
    end

    # The published marker a writer numbers its next generation from. A
    # marker that exists but cannot be read is not "nothing published":
    # numbering from 0 would stage generation 1, replace the retained
    # unpinned gen-1 and move the marker backward while readers refuse the
    # same file. Fail closed, ahead of the flat-fallback rescue.
    #
    # @return [Generation::Marker]
    # @raise [Woods::ExtractionError] when the marker is present but invalid
    def published_marker_for_write
      Generation.new(output_dir: @output_dir).current!
    rescue Generation::InvalidMarker => e
      raise Woods::ExtractionError,
            "#{e.message} (#{File.join(@output_dir.to_s, Generation::FILENAME)}); refusing to publish a new " \
            "generation over it. #{Generation::RESTORE_ADVICE}"
    end

    # @return [Boolean] whether a full extraction may publish flat when no payload directory opens
    def flat_fallback_allowed?
      ENV.fetch('WOODS_ALLOW_FLAT_FALLBACK', nil) == '1'
    end

    # A full extraction that cannot open a payload directory fails closed.
    # Publishing flat replaces files in the output root one by one, so readers
    # would see a mix of generations; the last good generation stays published
    # instead.
    #
    # @raise [Woods::ExtractionError] always
    def raise_payload_open_failure(error, marker)
      raise Woods::ExtractionError, <<~MSG.tr("\n", ' ').strip, cause: IndexFile.failure_cause(error)
        Could not open a payload directory for this full extraction
        (#{IndexFile.failure_summary(error, on: 'payloads/')}). Generation #{marker&.number} stays
        published. Fix the underlying filesystem issue (permissions, free
        space, a broken mount) and run again. To publish a flat index into
        the output root anyway, accepting that the publish is not atomic, set
        WOODS_ALLOW_FLAT_FALLBACK=1.
      MSG
    end

    # Readers retain legacy compatibility, but partial writers cannot migrate
    # retained v1 units. A missing version in a generation manifest is allowed:
    # early v2 prereleases published generations before recording provenance.
    #
    # @return [Hash, nil] the published manifest, nil when there is none
    def ensure_supported_incremental_writer!
      check = Resilience::IncrementalReadiness.check_writer(Generation.new(output_dir: @output_dir))
      return check.manifest unless check.problem

      raise Woods::ExtractionError,
            "Cannot incrementally update #{check.problem}; run a full woods:extract first " \
            '(woods:validate reports incremental readiness)'
    end

    # The baseline's extraction fingerprint, once this run's configuration is
    # known to match it. Only a key both sides record with different digests
    # refuses: a key one Woods version adds or retires must not force a full
    # run on upgrade. A baseline without a fingerprint, or missing a key,
    # warns and runs; its next full extraction records the current one.
    #
    # @param manifest [Hash, nil] the published manifest
    # @return [Hash, nil] digests to carry into this run's manifest
    # @raise [Woods::ExtractionConfigChanged] when a recorded key changed
    def baseline_extraction_config(manifest)
      return nil unless manifest

      recorded = manifest['extraction_config']
      unless recorded.is_a?(Hash)
        Rails.logger.warn '[Woods] The baseline index records no configuration fingerprint, so this run cannot ' \
                          'verify it uses the configuration of the full extraction it builds on. The next full ' \
                          'woods:extract records one.'
        return nil
      end

      current = Woods.configuration.extraction_fingerprint
      changed = current.keys.select { |key| recorded.key?(key) && recorded[key] != current[key] }
      unless changed.empty?
        raise Woods::ExtractionConfigChanged,
              "Extraction configuration differs from the baseline index (#{changed.join(', ')}). An incremental " \
              'run would publish an index missing the units and edges those settings produce. Run a full ' \
              'woods:extract; the previous published generation remains active.'
      end

      unrecorded = current.keys - recorded.keys
      unless unrecorded.empty?
        Rails.logger.warn "[Woods] The baseline index predates fingerprinting #{unrecorded.join(', ')}; this run " \
                          'cannot verify them. The next full woods:extract records them.'
      end
      recorded
    end

    # Refuse an incremental run that has no baseline to be incremental
    # against (CORE-2). With no published generation and no dependency
    # graph — a failed CI cache restore, a typo'd WOODS_OUTPUT, a first run
    # on a fresh runner — {#extract_changed} would compute an empty blast
    # radius, dispatch only the diffed paths, and publish generation 1: a
    # near-empty index that readers, `woods:validate`, and retrieval all
    # treat as the complete truth of the app, and that nothing self-heals
    # until a full extraction. The watch daemon already enforces this
    # invariant on its side (a missing generation marker means one full
    # extraction); the one-shot entry points must refuse rather than
    # publish silently. Legacy flat manifests are refused by the writer
    # compatibility check before seeding; a bare graph can still provide an
    # embedding caller's baseline without asserting a legacy writer version.
    #
    # A published generation always has a graph:
    # {#ensure_published_payload_readable!} checks before seeding. A seeded
    # stage without one means the published baseline disappeared after that
    # check, so the run refuses rather than publish whatever graph it holds
    # in memory.
    #
    # @param graph_path [Pathname] the seeded payload's dependency graph
    # @return [void]
    # @raise [Woods::ExtractionError] when no baseline exists, or a published
    #   generation's baseline was seeded without its graph
    def ensure_incremental_baseline!(graph_path)
      return if graph_path.exist?

      published = Generation.new(output_dir: @output_dir).current.number
      if published.positive?
        raise Woods::ExtractionError, <<~MSG.tr("\n", ' ').strip
          Generation #{published} under #{@output_dir} is published, but the
          baseline seeded from it holds no dependency_graph.json
          (#{graph_path}): its payload or graph disappeared during this run.
          Publishing now would drop every unit and edge the run did not touch.
          Run a full `woods:extract` to rebuild the index.
        MSG
      end
      # An embedding caller that already holds a populated graph (a prior
      # in-process run, or seeded registrations) IS the baseline —
      # {#prepare_incremental_run} keeps the in-memory graph whenever no
      # disk graph exists.
      return unless @dependency_graph.nil? || @dependency_graph.empty?

      raise Woods::ExtractionError, <<~MSG.tr("\n", ' ').strip
        No baseline index found under #{@output_dir}: no generation has been
        published and no dependency_graph.json exists. An incremental run
        only re-extracts what changed relative to an existing index, so
        running it here would publish a near-empty index as the complete
        truth of the application. Run a full `woods:extract` first (or point
        WOODS_OUTPUT at the directory holding the existing index).
      MSG
    end

    # Refuse an incremental run whose published generation names a payload
    # this run cannot read. {Generation#payload_dir} resolves a missing
    # payload to the output root, and {#seed_payload} then seeds from the flat
    # root: an empty graph, or a stale one, which the run would publish as
    # the new generation without the units it did not touch. Runs before
    # anything is written, including the source-input key.
    #
    # A published flat generation (no payload pointer) reads its graph from
    # the output root, and refuses the same way when none is there.
    #
    # A graph held in memory never stands in for a published generation's
    # graph file: it may predate that generation. Only an unpublished
    # directory accepts one ({#ensure_incremental_baseline!}).
    #
    # @return [void]
    # @raise [Woods::ExtractionError] when the payload pointer is empty, the
    #   payload directory is missing, or the published baseline holds no
    #   dependency_graph.json
    def ensure_published_payload_readable!
      marker = Generation.new(output_dir: @output_dir).current
      name = marker.payload
      return ensure_flat_graph_readable!(marker.number) if name.nil?

      if name.empty?
        raise Woods::ExtractionError,
              "Generation #{marker.number} under #{@output_dir} names an empty payload pointer, which an " \
              'incremental run cannot build on. Run a full `woods:extract` to rebuild the index.'
      end

      directory = @output_dir.join(name)
      unless directory.directory?
        raise Woods::ExtractionError, <<~MSG.tr("\n", ' ').strip
          The payload directory generation.json names (its `payload` field)
          under #{@output_dir} is missing. An incremental run builds on that payload, so
          running it here would publish an index without every unit it did
          not touch. Run a full `woods:extract` to rebuild the index.
        MSG
      end
      return if directory.join('dependency_graph.json').file?

      raise Woods::ExtractionError, <<~MSG.tr("\n", ' ').strip
        The payload directory generation.json names (its `payload` field)
        under #{@output_dir} holds no
        dependency_graph.json. An incremental run computes what changed from
        that graph, so running it here would publish an index without the
        edges and units it did not touch. Run a full `woods:extract` to
        rebuild the index.
      MSG
    end

    # @param published [Integer] the flat marker's generation number; 0
    #   leaves an unpublished directory to {#ensure_incremental_baseline!}
    # @return [void]
    # @raise [Woods::ExtractionError] when a published flat generation has no
    #   graph in the output root
    def ensure_flat_graph_readable!(published)
      return unless published.positive?
      return if @output_dir.join('dependency_graph.json').file?

      raise Woods::ExtractionError, <<~MSG.tr("\n", ' ').strip
        Generation #{published} under #{@output_dir} names no payload
        directory, and no dependency_graph.json exists there. An incremental
        run computes what changed from that graph, so running it here would
        publish an index without every unit and edge it did not touch. Run a
        full `woods:extract` to rebuild the index.
      MSG
    end

    # Copy the published generation's payload into this run's directory.
    #
    # Two sources. A generation that already names a payload directory is
    # cloned wholesale — by construction it holds payload artifacts and
    # nothing else. A flat index (every index written before payloads, and any
    # index whose last run degraded) is cloned entry by entry from an
    # allowlist, because the output root also holds `generation.json`,
    # `dumps/`, `tasks/`, `woods.sqlite3` and `payloads/` itself.
    #
    # @param marker [Woods::Generation::Marker] the published generation
    # @return [void]
    # @param rewritten_dirs [Array<String>] top-level payload directories
    #   whose unit files this run writes in full, so they are not seeded;
    #   anything else inside them (the non-JSON files and subdirectories the
    #   orphan sweep also never touches) still carries forward
    # @param strict [Boolean] refuse, rather than seed from the flat root,
    #   when the marker names a payload directory that is missing, or an
    #   empty pointer: the root can hold an older graph an incremental run
    #   would publish
    # @raise [Woods::ExtractionError] when `strict` and the named payload is
    #   gone or the pointer is empty
    def seed_payload(marker, rewritten_dirs: [], strict: false)
      # An empty name joins to the output root itself, which holds payloads/.
      named = marker.payload && !marker.payload.empty?
      # The seed source must resolve inside the index root, as for every
      # read ({IndexFile.contained_directory}); clone then judges each entry.
      if named && (source = IndexFile.contained_directory(@output_dir, marker.payload))
        @payload_store.clone(source, @payload_dir, without_json: rewritten_dirs)
      elsif strict && marker.payload
        raise Woods::ExtractionError,
              "Generation #{marker.number} names a payload directory (generation.json `payload`) that went " \
              'missing before this run could seed from it. Run a full `woods:extract` to rebuild the index.'
      else
        # A flat root is seeded once, on the first payload-publishing run.
        seed_payload_from_flat_root
      end
    end

    # Resolve a marker's payload directory only when it stays strictly inside
    # `@output_dir` with no symlinked segments escaping the index root.
    def contained_payload_source(name)
      return nil if name.include?("\0") || Pathname.new(name).absolute?

      segments = Pathname.new(name).each_filename.to_a
      return nil if segments.empty? || segments.any? { |seg| seg == '..' }

      cursor = @output_dir
      segments.each do |segment|
        cursor = cursor.join(segment)
        return nil if File.symlink?(cursor.to_s)
      end
      return nil unless cursor.directory?

      root_real = File.realpath(@output_dir.to_s)
      target_real = File.realpath(cursor.to_s)
      prefix = root_real.end_with?('/') ? root_real : "#{root_real}/"
      target_real.start_with?(prefix) ? cursor : nil
    rescue SystemCallError
      nil
    end

    # The payload directories whose JSON a full run writes in full and then
    # sweeps, so none of it is seeded:
    #
    # * every extractor family the configuration does not gate out
    #   ({#sweep_orphaned_unit_files}). A gated family (`rails_source` with
    #   `include_framework_sources` off) keeps its seeded units, as before.
    # * `flows/`, in either mode: {#precompute_flows} writes every document
    #   and the three indexes again and sweeps the rest, and
    #   {#withdraw_disabled_flows} removes the directory.
    #
    # On the 11k-unit field app seeding was 3.4s of hardlinks that the run
    # then replaced one by one; the sweep then had nothing to find.
    #
    # @return [Array<String>]
    def replaced_payload_dirs
      EXTRACTORS.keys.reject { |key| skip_by_configuration?(key) }.map(&:to_s) + PAYLOAD_DIRS
    end

    # Uses {PayloadStore#link_or_copy} rather than a bare +FileUtils.ln+ for
    # the same reason {PayloadStore#clone} does: a filesystem that disallows
    # hardlinks (EXDEV/EPERM/EMLINK/NotImplementedError) must still seed the
    # payload, just by copying. Before this, that raise was caught by
    # {#begin_payload!}'s rescue and degraded every run on such a filesystem
    # to a flat publish — the fallback existed in {PayloadStore} but this,
    # the only other file-level linker, never reached it.
    #
    # @return [void]
    #
    # Each entry is judged by +lstat+: a directory is cloned, a regular file
    # linked or copied, and a symbolic link or special file refused
    # ({PayloadStore#link_or_copy}), never followed.
    #
    # @raise [IndexFile::Refused] for a symlink or special file among the entries
    def seed_payload_from_flat_root
      (PAYLOAD_FILES + payload_entry_dirs).each do |entry|
        source = @output_dir.join(entry)
        stat = File.lstat(source)
        if stat.directory?
          @payload_store.clone(source, @payload_dir.join(entry))
        else
          @payload_store.link_or_copy(source, @payload_dir.join(entry), stat: stat)
        end
      rescue Errno::ENOENT
        next
      end
    end

    # @return [Array<String>] every directory name a payload can contain
    def payload_entry_dirs
      EXTRACTORS.keys.map(&:to_s) + PAYLOAD_DIRS
    end

    # Whether payload files pay for their own durability as they are written.
    #
    # False by default and false on every host that has not asked otherwise:
    # {#sync_payload} makes the whole payload durable in one flush before the
    # pointer names it, so a per-file fsync buys only the window in which
    # nothing can read the file anyway. `durable_payload_writes = true`
    # restores the per-file cost for a host that wants it; it does not, and
    # cannot, remove the publish flush.
    #
    # @return [Boolean]
    def payload_writes_durable?
      Woods.configuration&.durable_payload_writes ? true : false
    end

    # One filesystem flush that makes this run's whole payload durable,
    # immediately before the pointer that names it is written durably.
    #
    # This is the guarantee that replaces the per-file fsync {#write_results}
    # used to pay for every unit: **when `generation.json` is durable, every
    # file in the payload it names is durable.** What is given up is an
    # individual payload file being durable before the pointer exists, and
    # nobody reads a payload file in that window: every reader resolves
    # through the pointer, and a crash leaves an unreferenced partial payload
    # that the next run prunes.
    #
    # Unconditional on purpose. `durable_payload_writes` decides whether the
    # per-file fsyncs are *also* paid; it can never turn this off, because
    # that would be the one change that actually weakens the contract.
    # {Woods::AtomicFile.sync_directory_tree} degrades through `sync -f`, a
    # bare `sync`, and finally a per-file fsync pass, so the flush cannot
    # silently become a no-op either.
    #
    # A run that degraded to a flat publish has no payload directory;
    # {#payload_dir} then returns the output directory, which is the tree that
    # needs flushing in exactly the same way.
    #
    # @return [Symbol, nil] the strategy {Woods::AtomicFile} used
    def sync_payload
      AtomicFile.sync_directory_tree(payload_dir)
    end

    # The pointer to publish, or nil when this run built no payload directory.
    #
    # The stage was opened ({#begin_payload!}) as the generation after the one
    # current then, and seeded from it. That number is kept, never moved to
    # the generation after whatever is current now: a stage seeded from
    # generation N holds none of N+1's changes, so publishing it as N+2 would
    # drop them from the live index. A locked writer cannot see the number
    # move; a direct call that takes the lock only for its publish can, and
    # {#promote_payload} then refuses inside the fence.
    #
    # @param _generation [Woods::Generation]
    # @return [String, nil]
    def publishable_payload_name(_generation)
      return nil unless @payload_dir

      PayloadStore.name_for(@payload_generation)
    end

    # A name only this run may stage under: a random part unique to the run,
    # after the lock token when this process holds the index writer lock.
    #
    # The token alone is not enough. It names an acquisition, and every run in
    # the process finds the same held lock, so two runs staging the same
    # generation would share one directory and {PayloadStore#create_stage}
    # would empty the first run's work for the second.
    #
    # @return [String]
    def stage_owner
      [@writer_lock&.token, SecureRandom.hex(8)].compact.join('-')
    end

    # @param published [Integer] the generation just published
    # @return [void]
    def prune_payloads(published)
      return unless @payload_dir

      @payload_store.prune(keep: payload_retention, protect: published) do |number, _reason|
        Rails.logger.info "[Woods] Retaining generation #{number}: persistent pin"
      end
      @payload_store.sweep_abandoned_stages if @writer_lock
    rescue StandardError => e
      Rails.logger.warn "[Woods] Payload retention failed: #{IndexFile.failure_detail(e, on: 'payloads/')}"
    end

    # @return [Integer] how many payload generations to keep on disk
    def payload_retention
      value = ENV.fetch('WOODS_PAYLOAD_RETENTION', nil).to_i
      value.positive? ? value : PayloadStore::DEFAULT_RETENTION
    end

    # Recompute graph_analysis.json after an incremental graph write.
    #
    # Structural analysis (orphans, hubs, cycles, bridges) is derived purely
    # from the graph, so leaving it at the last full extraction's values let
    # it drift continuously between full runs (#164 gap 5).
    #
    # Re-raises rather than warn-and-continue: a caller that swallowed this
    # went on to write the manifest and publish a fresh generation over an
    # index whose graph_analysis.json never updated — a failed analysis write
    # must abort the run the same way a failed extraction does, not ship
    # under a generation that says everything landed.
    #
    # @return [void]
    # @raise [StandardError] whatever GraphAnalyzer or the write raised
    def write_incremental_graph_analysis
      @graph_analysis = build_graph_analyzer.analyze
      write_graph_analysis
    rescue StandardError => e
      Rails.logger.error "[Woods] Incremental graph analysis failed: #{IndexFile.failure_detail(e)}"
      raise
    end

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
      # Recorded because it decides whether the runtime discovery sets are
      # *complete*. On the fallback path they are known-partial — whole
      # directories may have failed to load — and treating "absent from
      # descendants" as "deleted" would then erase live units by the type.
      # See {#stale_class_based_units}.
      @eager_load_complete = true
    rescue NameError => e
      Rails.logger.warn "[Woods] eager_load! hit NameError: #{e.message}"
      Rails.logger.warn '[Woods] Falling back to per-directory eager loading'
      @eager_load_complete = false
      eager_load_extraction_directories
    end

    # Finish the configured component-directory autoload walk before anything
    # reads the shared concern classification (#1040).
    #
    # {Extractors::ConcernClassification} answers "is this module a concern?"
    # by what is loaded, and memoizes the answer for the run. A concern kept
    # under an autoload-only root (`app/views`) is loaded by nothing but the
    # component walk, which used to run inside the component extractors. Path
    # dispatch or an earlier family could read the classification first, and
    # reconciliation then pruned the live concern as no longer owned; after a
    # Rails reload every incremental run repeated the loss. Running the walk
    # here, right after the eager load, gives full, concurrent, incremental and
    # refresh runs the load state a full extraction classifies in.
    #
    # It walks only the configured component directories, loads only files an
    # autoload root owns, and does not touch {#safe_eager_load!}'s record of
    # whether the eager load was complete.
    #
    # @return [void]
    def load_runtime_discovery_files
      Extractors::ComponentDiscovery.load_component_files
    end

    # Load classes from each extraction-relevant app/ subdirectory individually.
    # Uses Zeitwerk's eager_load_dir when available (Rails 7.1+/Zeitwerk 2.6+),
    # otherwise falls back to Dir.glob + require. A directory created after boot
    # is not managed by the loader and is skipped with a warning.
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
        rescue NameError, LoadError, *(defined?(Zeitwerk::Error) ? [Zeitwerk::Error] : []) => e
          Rails.logger.warn "[Woods] Failed to eager load app/#{subdir}/: #{e.message}"
        end
      end
    end

    # ──────────────────────────────────────────────────────────────────────
    # Extraction Strategies
    # ──────────────────────────────────────────────────────────────────────

    # Should this extractor be skipped under the current configuration?
    #
    # `include_framework_sources` (default: true — see
    # docs/CONFIGURATION_REFERENCE.md) was documented and consumed by nothing
    # (#169). It now gates both automatic paths at once: the full-run pass
    # over {EXTRACTORS} and the `Gemfile.lock` whole-app trigger
    # ({#rerun_whole_app_extractors}). The {PathDispatcher} rule itself stays
    # ungated — rules are memoized per-process while configuration is not,
    # and `relevant?` stays correct either way because `Gemfile.lock` already
    # triggers :engines and :middleware — so the gate sits where the
    # extractor would actually run. Gating only one side would either extract
    # units a knob-off full run does not produce (a phantom `touched` cycle
    # bumping the generation) or leave a knob-on host with framework sources
    # that never refresh on a dependency bump.
    #
    # A by-name {#refresh} (and its `woods:extract_framework` alias) is
    # deliberately NOT gated: the knob controls automatic participation, and
    # the explicit refresh is the escape hatch for hosts that want framework
    # sources on demand without paying for them every run.
    #
    # @param key [Symbol] key into {EXTRACTORS}
    # @return [Boolean]
    def skip_by_configuration?(key)
      key == :rails_source && !Woods.configuration.include_framework_sources
    end

    def extract_all_sequential(served: nil)
      pairs = EXTRACTORS.reject { |type, _| skip_by_configuration?(type) }.to_a
      if pairs.size >= 10 && Extraction::ForkPool.eligible?(pairs)
        ModelNameCache.model_names
        ModelNameCache.model_names_regex
        ModelNameCache.short_name_map if ModelNameCache.respond_to?(:short_name_map)
        ModelNameCache.short_names_regex if ModelNameCache.respond_to?(:short_names_regex)
        warm_routes_for_concurrent_extraction
        concern_classification
        return extract_all_forked(pairs, served: served)
      end

      pairs.each do |type, extractor_class|
        Rails.logger.info "[Woods] Extracting #{type}..."
        start_time = Time.current

        extractor = share_source_collector(extractor_class.new)
        @extractors[type] = extractor
        units = timing_collector.time(type) { extractor.extract_all }

        @results[type] = units

        elapsed = Time.current - start_time
        Rails.logger.info "[Woods] Extracted #{units.size} #{type} in #{elapsed.round(2)}s"

        # Register in dependency graph
        units.each { |unit| @dependency_graph.register(unit) } unless @skip_initial_graph_register
      end
    end

    # Run the extractors on a bounded pool of threads, then register results
    # sequentially.
    #
    # Thread safety notes:
    # - ModelNameCache is pre-computed before threads start (avoids ||= race)
    # - Each extractor type gets its own extractor instance
    # - The one shared parser, {#source_collector}, serializes its own calls
    # - Results collected via Mutex-protected Hash
    # - DependencyGraph registration is sequential (post-join)
    # - The pool is no wider than the ActiveRecord connections free at
    #   start, each worker holds one only while an extractor runs, and with
    #   none free the extractors run on the calling thread rather than wait on the pool; see
    #   {#concurrent_extraction_workers}
    def extract_all_concurrent(served: nil)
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

      # Pre-warm Rails lazy route drawing and shared route-helper map once
      # before spawning threads or forked workers so Rails 8 lazy routes never
      # race and forked workers inherit the frozen map copy-on-write.
      warm_routes_for_concurrent_extraction

      # One classification (and its parser) for every worker: build it before
      # the threads/forks start, so no two workers race to build their own.
      concern_classification

      pairs = EXTRACTORS.reject { |type, _| skip_by_configuration?(type) }.to_a
      return extract_all_forked(pairs, served: served) if Extraction::ForkPool.eligible?(pairs)

      results_mutex = Mutex.new
      failures = []
      queue = Queue.new
      pairs.each { |pair| queue << pair }
      queue.close
      workers = concurrent_extraction_workers(queue.size)
      schema_context = Extraction::SchemaReads.current
      route_context = Extractors::RouteHelperResolver.current
      drain = lambda do
        Extraction::SchemaReads.with_context(schema_context) do
          Extractors::RouteHelperResolver.with_context(route_context) do
            while (pair = queue.pop)
              type, extractor_class = pair
              begin
                Rails.logger.info "[Woods] [Thread] Extracting #{type}..."
                start_time = Time.current

                extractor = share_source_collector(extractor_class.new)
                results_mutex.synchronize { @extractors[type] = extractor }

                units = with_worker_connection { timing_collector.time(type) { extractor.extract_all } }

                elapsed = Time.current - start_time
                Rails.logger.info "[Woods] [Thread] Extracted #{units.size} #{type} in #{elapsed.round(2)}s"

                results_mutex.synchronize { @results[type] = units }
              rescue StandardError => e
                Rails.logger.error "[Woods] [Thread] #{type} failed: #{IndexFile.failure_detail(e)}"
                results_mutex.synchronize { failures << [type, e] }
              end
            end
          end
        end
      end

      if workers.zero?
        # Every pool connection is already leased (typically the only one, by
        # this thread): a worker could never check one out, so run here, on
        # the connection this thread already holds.
        Rails.logger.info '[Woods] Concurrent extraction: no free pool connection; ' \
                          "#{queue.size} extractors on the calling thread"
        drain.call
      else
        Rails.logger.info "[Woods] Concurrent extraction: #{queue.size} extractors on #{workers} threads"
        Array.new(workers) { Extraction::ServedPools.thread(&drain) }.each(&:join)
      end

      # Fail closed, matching sequential extraction: a raise there aborts
      # before registering anything for the run. Silently substituting `[]`
      # for a failed type let the run finish, register a partial graph, and
      # publish it under a generation that says every type succeeded.
      if failures.any?
        names = failures.map { |(type, _e)| type }.sort.join(', ')
        raise Woods::ExtractionError, "Concurrent extraction failed for: #{names}"
      end

      # Register into dependency graph sequentially — DependencyGraph is not thread-safe
      return if @skip_initial_graph_register

      EXTRACTORS.each_key do |type|
        (@results[type] || []).each { |unit| @dependency_graph.register(unit) }
      end
    end

    def warm_routes_for_concurrent_extraction
      return unless defined?(Rails) && Rails.respond_to?(:application) && Rails.application.respond_to?(:routes)

      routes = Rails.application.routes
      routes.routes if routes.respond_to?(:routes)
      Extractors::ControllerExtractor.new.send(:build_route_helper_map)
    rescue StandardError
      nil
    end

    def extract_all_forked(pairs, served: nil)
      Rails.logger.info "[Woods] Forked extraction: #{pairs.size} extractors across " \
                        "#{Extraction::ForkPool.worker_count(pairs.size)} workers"
      outcome = Extraction::ForkPool.run(
        pairs,
        concern_classification: concern_classification,
        root: Rails.root.to_s,
        enrich: true
      )
      outcome[:served_pools].each { |pool| served&.mark_pool(pool) }
      outcome[:timings].each { |type, elapsed| timing_collector.record(type, elapsed) }
      @extractors.merge!(outcome[:extractors])
      @results.merge!(outcome[:results])

      pre = (@pre_enriched_units = {}.compare_by_identity)
      outcome[:enriched_types].each do |type|
        (@results[type] || []).each { |unit| pre[unit] = true }
      end

      failures = outcome[:failures].dup
      outcome[:rerun].each do |type|
        extractor_class = EXTRACTORS[type]
        next unless extractor_class

        begin
          extractor = share_source_collector(extractor_class.new)
          @extractors[type] = extractor
          @results[type] = timing_collector.time(type) { extractor.extract_all }
        rescue StandardError => e
          Rails.logger.error "[Woods] [ForkFallback] #{type} failed: #{IndexFile.failure_detail(e)}"
          failures << [type, e]
        end
      end

      if failures.any?
        names = failures.map { |(type, _e)| type }.sort.join(', ')
        raise Woods::ExtractionError, "Concurrent extraction failed for: #{names}"
      end

      return if @skip_initial_graph_register

      EXTRACTORS.each_key do |type|
        (@results[type] || []).each { |unit| @dependency_graph.register(unit) }
      end
    end

    # How many worker threads {#extract_all_concurrent} starts: the number of
    # extractors, capped at the connections nobody holds right now in the
    # scarcest pool a worker can reach, so every worker can check one out of
    # each pool at once. A pool's size is its total capacity; a connection
    # this thread (or another) already leases is not available to a worker,
    # and counting it let a worker wait out `checkout_timeout` while the
    # caller sat in `join` holding the only connection. Zero means run on the
    # calling thread. Without ActiveRecord there is nothing to cap on.
    #
    # @param extractor_count [Integer]
    # @return [Integer] 0 (run on the calling thread) up to +extractor_count+
    def concurrent_extraction_workers(extractor_count)
      available = available_pool_connections
      return extractor_count if available.nil?

      [extractor_count, available].min.clamp(0, extractor_count)
    end

    # @return [Integer, nil] connections not currently leased in the
    #   scarcest pool; nil without ActiveRecord or a pool to ask
    def available_pool_connections
      return nil unless defined?(ActiveRecord::Base)

      worker_pools(configured_connection_pool).filter_map { |candidate| free_connections(candidate) }.min
    rescue StandardError
      nil
    end

    # The default pool and every writable pool the connection handler lists.
    # A model on a second database reads its schema through that database's
    # pool, and a connection a worker takes there stays with the worker's
    # thread, so a second pool smaller than the worker count leaves a worker
    # waiting on it until `checkout_timeout`.
    #
    # @param default_pool [Object, nil] {#configured_connection_pool}, or nil
    #   when no default pool is configured
    # @return [Array<Object>] distinct pools, the default one first
    def worker_pools(default_pool)
      [default_pool, *listed_connection_pools.reject { |pool| replica_pool?(pool) }].compact.uniq
    end

    # @return [Integer, nil] the pool's connections nobody leases, nil when
    #   it reports no usable size
    def free_connections(pool)
      size = pool.size
      return nil unless size.is_a?(Integer) && size.positive?

      busy = pool.respond_to?(:stat) ? pool.stat[:busy].to_i : 0
      [size - busy, 0].max
    end

    # Every role's pools on Rails 7.1 and later, where a call without a role
    # is deprecated on 7.1; the current role's pools before that, and on 6.0,
    # whose list takes no role. A handler that cannot list leaves the
    # default pool alone to size by.
    #
    # @return [Array<Object>]
    def listed_connection_pools
      return [] unless ActiveRecord::Base.respond_to?(:connection_handler)

      handler = ActiveRecord::Base.connection_handler
      return handler.connection_pool_list if handler.method(:connection_pool_list).arity.zero?
      return handler.connection_pool_list(:all) if ActiveRecord.version >= Gem::Version.new('7.1')

      handler.connection_pool_list
    rescue StandardError
      []
    end

    # @return [Boolean] whether the pool connects to a replica, which no
    #   extractor reads
    def replica_pool?(pool)
      config = pool.respond_to?(:db_config) ? pool.db_config : nil
      return false unless config.respond_to?(:replica?)

      config.replica? == true
    end

    # Hold one pool connection for exactly one extractor, and give it back
    # when the extractor returns, so a worker never keeps a connection
    # leased between extractors or after its thread ends.
    # Lease a connection for the worker only when a pool is configured, the
    # same decision {#available_pool_connections} makes, so extractors that
    # never touch a database still run with Active Record loaded but no
    # connection. Checkout and query failures on a real pool still raise.
    def with_worker_connection(&block)
      pool = configured_connection_pool
      return yield unless pool

      pool.with_connection(&block)
    end

    # @return [Object, nil] the Active Record connection pool, or nil when
    #   Active Record is absent or has no connection configured
    def configured_connection_pool
      return nil unless defined?(ActiveRecord::Base) && ActiveRecord::Base.respond_to?(:connection_pool)

      ActiveRecord::Base.connection_pool
    rescue ActiveRecord::ConnectionNotEstablished
      nil
    end

    # ──────────────────────────────────────────────────────────────────────
    # Setup
    # ──────────────────────────────────────────────────────────────────────

    def setup_output_directory
      FileUtils.mkdir_p(@output_dir)
    end

    # ──────────────────────────────────────────────────────────────────────
    # Dependency Resolution
    # ──────────────────────────────────────────────────────────────────────

    # `unit_map` is identifier => Array<unit>, not identifier => unit (#225).
    # An identifier is not unique across types (a Scenic view and a factory
    # can both be `reports`), so a single-valued map let the later
    # registration overwrite the earlier one and every dependent land on
    # whichever unit happened to be indexed last — the other unit serialized
    # `dependents: []` forever. {#rewrite_unit_json_of_type} already treats
    # `dependents` as a property of the identifier and writes the same list
    # to every type that identifier owns; this brings the full-extraction
    # path into agreement with it.
    def resolve_dependents
      # Build complete unit map first (cross-type dependencies require all units indexed).
      unit_map = @results.each_with_object(Hash.new { |h, k| h[k] = [] }) do |(_type, units), map|
        units.each { |u| map[u.identifier] << u }
      end

      # Resolve dependents using the complete map. Edges collapse as
      # DependencyGraph.normalize_edges collapses them: `type` describes the
      # target, so one target reached under two types counts once.
      @results.each_value do |units|
        units.each do |unit|
          unit.dependencies.uniq { |dep| dep.except(:type) }.each do |dep|
            unit_map[dep[:target]].each do |target_unit|
              target_unit.dependents ||= []
              target_unit.dependents << {
                type: unit.type,
                identifier: unit.identifier,
                via: dep[:via]&.to_sym
              }
            end
          end
        end
      end
    end

    # Remove duplicate units (same identifier) within each type, keeping the first occurrence.
    # Duplicates arise when the same identifier is legitimately re-derived from the same
    # source (e.g., engine-mounted routes duplicating app routes: both carry no file path).
    # Without dedup, downstream phases would produce inflated counts, duplicate
    # _index.json entries, and last-writer-wins file overwrites.
    #
    # A duplicate derived from a DIFFERENT file is not a duplicate — it is two distinct
    # real-world constants collapsing onto one identifier (finding G-1: wrapper-named
    # sources all indexed as the wrapper class). Only one could ever be indexed; the
    # other silently vanished. That is unrepresentable — `variants:` carries cross-type
    # graph identity only — so extraction aborts with both files named.
    def deduplicate_results
      @results.each do |type, units|
        @results[type] = deduplicate_type_units(type, units)
      end
    end

    # First-occurrence dedup for one type, fail-closed on cross-file collisions.
    #
    # A retained identifier remembers its source file. A later unit with the
    # same identifier and the same file (or the same absence of one — runtime
    # and engine units carry nil) is the legitimate re-derivation {#deduplicate_results}
    # documents and is dropped. A later unit from a different file raises
    # {Woods::ExtractionError} listing both paths.
    #
    # @param type [Symbol] Result type, for the log line and error message
    # @param units [Array<ExtractedUnit>]
    # @return [Array<ExtractedUnit>] Deduplicated units, first occurrence order
    # @raise [Woods::ExtractionError] when one type+identifier is derived
    #   from two different files
    def deduplicate_type_units(type, units)
      deduped = []
      dropped = 0
      retained_paths = {}

      units.each do |unit|
        identity = unit.identifier
        path = identity_source(unit.file_path)
        if retained_paths.key?(identity)
          prior_path = retained_paths[identity]
          reject_identity_collision!(unit, prior_path) if path != prior_path

          dropped += 1
          next
        end

        retained_paths[identity] = path
        deduped << unit
      end

      Rails.logger.warn "[Woods] Deduplicated #{type}: dropped #{dropped} duplicate(s)" if dropped.positive?

      deduped
    end

    # @param type [Symbol]
    # @param unit [ExtractedUnit] The colliding (later) unit
    # @param prior_path [String, nil] File path of the retained unit
    # @return [String]
    def same_type_collision_message(type, unit, prior_path)
      "same-type identifier collision: #{type.to_s.singularize} '#{unit.identifier}' derived from " \
        "two different sources ('#{prior_path || 'no file'}' and '#{unit.file_path || 'no file'}'); " \
        'only one unit could ever be indexed, so extraction aborted. ' \
        'Wrapper-nested class naming requires Zeitwerk mode with Zeitwerk >= 2.6.9; on older loaders or ' \
        'classic-mode hosts, check that support before changing valid namespace wrappers. ' \
        'After moving a class, run woods:extract in a fresh Rails process if incremental ownership cannot be proven. ' \
        'For a genuine duplicate, merge the declarations into one file or split them into distinct constants'
    end

    # ──────────────────────────────────────────────────────────────────────
    # Flow Precomputation
    # ──────────────────────────────────────────────────────────────────────

    # Full-path counterpart of {#refresh_incremental_flows}: assemble every
    # controller's flows, annotate the in-memory units, rewrite them, and
    # sweep orphans. Failure-closed — any error raises to {#extract_all},
    # which aborts before write_manifest/publish_generation, so a partial
    # flow index or half-rewritten annotations can never be published.
    #
    # @return [void]
    # @raise [Woods::ExtractionError] when any flow-family step fails
    def precompute_flows
      all_units = @results.values.flatten(1)
      precomputer = flow_precomputer(all_units)
      flow_map = precomputer.precompute
      @flow_failures = precomputer.failures.values
      rewrite_flow_annotated_units
      sweep_orphaned_flow_files
      Rails.logger.info "[Woods] Precomputed #{flow_map.size} request flows"
      log_flow_failures
    end

    # @param units [Array<ExtractedUnit>]
    # @return [FlowPrecomputer] in the configured mode (W-14)
    def flow_precomputer(units)
      FlowPrecomputer.new(units: units, graph: @dependency_graph, output_dir: payload_dir.to_s,
                          best_effort: Woods.configuration.best_effort_flows?, root: Rails.root)
    end

    def log_flow_failures
      return if Array(@flow_failures).empty?

      Rails.logger.warn "[Woods] #{@flow_failures.size} request flow(s) did not assemble (best effort); " \
                        "recorded in skipped_files.json: #{@flow_failures.map { |f| f['entry_point'] }.sort.join(', ')}"
    end

    # The best-effort failures the previous generation published, which an
    # incremental run carries for the controllers it does not reassemble.
    # Outside best-effort mode there is nothing to carry, and a published
    # failure cannot stand: a full run would raise on that action, so the
    # incremental one does too rather than publish a different index.
    #
    # @param published [Hash, nil] the payload's skipped_files.json
    # @return [Array<Hash>]
    # @raise [Woods::ExtractionError] when strict mode meets a recorded failure
    def published_flow_failures(published)
      failures = Array(published&.fetch('flow_failures', nil))
      return [] unless Woods.configuration.precompute_flows
      return failures if Woods.configuration.best_effort_flows? || failures.empty?

      raise Woods::ExtractionError,
            'the published index records best-effort flow failures but precompute_flows is true; ' \
            "run a full extraction (#{failures.map { |f| f['entry_point'] }.sort.join(', ')})"
    end

    # Withdraw the derived family in this unpublished payload. Atomic unit
    # replacement preserves hardlinked bytes in the preceding generation.
    # @return [Boolean] whether disabling precomputation changed the payload
    def withdraw_disabled_flows(fresh_controllers: false)
      flows = payload_dir.join('flows')
      changed = flows.exist?
      FileUtils.remove_entry(flows) if changed
      return changed if fresh_controllers

      controllers = IndexFile.directory(payload_dir, 'controllers')
      return changed unless controllers

      clean_inodes = (@flow_withdrawal_clean_inodes ||= {})
      clean_inodes.clear if clean_inodes.size > 10_000
      annotated = false
      Dir.children(controllers.to_s).sort.each do |name|
        next unless name.end_with?('.json') && name != '_index.json'

        relative = "controllers/#{name}"
        data = nil
        IndexFile.open_in_directory(controllers, name, relative: relative) do |io|
          st = io.stat
          inode_key = [st.dev, st.ino, st.size, st.mtime.to_r]
          next if clean_inodes[inode_key]

          bytes = io.binmode.read.force_encoding(Encoding::UTF_8)
          parsed = Woods::IndexFile.parse_json(bytes, relative, expect: Hash)
          if parsed.fetch('metadata', {}).key?('flow_paths')
            data = parsed
          else
            clean_inodes[inode_key] = true
          end
        end
        next unless data

        data['metadata'].delete('flow_paths')
        AtomicFile.write(controllers.join(name), json_serialize(data), durable: payload_writes_durable?)
        annotated = true
      end
      regenerate_type_index(:controllers) if annotated
      changed || annotated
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

        type_dir = payload_dir.join(type.to_s)
        annotated.each do |unit|
          AtomicFile.write(
            type_dir.join(collision_safe_filename(unit.identifier)),
            json_serialize(unit.to_h),
            durable: payload_writes_durable?
          )
        end
        AtomicFile.write(
          type_dir.join('_index.json'),
          json_serialize(type_index_entries(units)),
          durable: payload_writes_durable?
        )
      end
    end

    # Incremental counterpart of Phase 5.5 (M3): the run's controller delta
    # gets the same flow annotations a full run would give it, flow
    # documents and flow_index.json are refreshed for the touched
    # controllers while untouched controllers' entries carry forward, and
    # flows/ documents no entry references are swept. Without this, a
    # controller re-extracted incrementally lost metadata[:flow_paths],
    # flow_index.json described pre-change routes, and flows/ files for
    # deleted or renamed controllers persisted across every generation —
    # seeded forward by PAYLOAD_DIRS.
    #
    # Runs inside {#finalize_incremental_run} so both extract_changed and
    # refresh (whose routes cascade rewrites controllers wholesale) get it,
    # and so a no-op run — which returns before this — leaves flows alone.
    #
    # Skip rule: the refresh participates whenever the gate is on and
    # something is touched. A genuinely absent family — no flows/ directory,
    # or an empty one — skips: there is nothing to carry forward, publication
    # proceeds, and the next full extraction with the gate on builds the
    # family. Once the family holds ANY artifact it is authoritative: a
    # missing flow_index.json among documents, a corrupt one, a failed
    # rehydration, write, patch, sweep, or type-index regeneration raises,
    # and the raise propagates out of {#finalize_incremental_run} BEFORE
    # {#publish_generation} — no generation bump, the preceding generation
    # stays resolved and readable. ( woods:validate applies the same rule
    # for a populated family without an index.)
    #
    # @param touched [Set<String>] identifiers added, re-extracted, or removed;
    #   a retained controller whose annotation this rewrites is added to it
    # @return [void]
    # @raise [Woods::ExtractionError] when authoritative flow state is
    #   missing or corrupt, or a flow-family write fails
    def refresh_incremental_flows(touched)
      return unless Woods.configuration.precompute_flows
      return if touched.empty?
      return unless flow_family_present?

      controllers_dir = payload_dir.join('controllers')
      reextracted = touched.select { |id| controllers_dir.join(collision_safe_filename(id)).exist? }
      removed = previous_flow_index_controllers & (touched.to_set - reextracted.to_set)
      verdicts_changed = changed_top_level_constants
      stepped = flow_stepped_controllers | flow_verdict_controllers(verdicts_changed)
      # Controllers retained without comparing their annotation still reach
      # the refresh that owns it; changed constant verdicts force reassembly.
      retained = Array(@flow_retained_controllers).to_set
      unchanged = ((stepped | flow_scope_controllers | retained) - reextracted - removed).select do |id|
        controllers_dir.join(collision_safe_filename(id)).exist?
      end
      return if reextracted.empty? && unchanged.empty? && removed.empty? && verdicts_changed.empty?

      reassemble, carried = partition_flow_controllers(
        (reextracted + unchanged.sort).filter_map { |id| unit_from_payload(:controllers, id) }, stepped
      )
      # Every published flow the run neither reassembles nor removes is kept
      # as it was; under a bounded radius most of them were never re-extracted,
      # so counting only the re-extracted ones would understate it (#966).
      kept = (previous_flow_index_controllers - reassemble.map(&:identifier) - removed).size
      Rails.logger.info "[Woods] Refreshing flows for #{reassemble.size} controller(s), " \
                        "#{kept} kept, #{removed.size} removed..."
      precomputer = flow_precomputer([])
      annotations = precomputer.recompute_delta(
        touched_units: reassemble,
        removed_identifiers: removed.to_a,
        carried_identifiers: carried.map(&:identifier),
        previous_failures: Array(@flow_failures)
      )
      @flow_failures = precomputer.failures.values
      log_flow_failures
      # A controller retained by the unchanged check is written here only when
      # its annotation really changed; it counts as touched like any write.
      touched.merge(Array(patch_flow_annotations(annotations)))
      sweep_orphaned_flow_files
      # The annotation patch changed controller JSON after the run's type
      # index regeneration; the index carries estimated_tokens, which the
      # flow_paths are part of — a full run builds its index from the
      # annotated in-memory units, so the incremental one re-derives it from
      # the annotated files to match. A failure here raises like every
      # other refresh failure.
      regenerate_type_index(:controllers) if annotations.any?
    end

    # Split the run's re-extracted controllers into the ones whose flow
    # documents have to be reassembled and the ones that only need their
    # annotation back.
    #
    # A controller is reassembled when the run changed something its flow can
    # reach ({#flow_scope_for}), when its previous flow steps into a unit a
    # changed file defines (+stepped+, {#flow_stepped_controllers}), or when
    # its own action set no longer matches the previous generation's index. The second test is what catches an
    # action arriving from further up a controller inheritance chain than the
    # flow radius reaches, and a controller the index has never seen.
    #
    # Without a scope (a targeted {#refresh}, or a routes re-run) everything
    # is reassembled, which is what this path always did.
    #
    # @param units [Array<ExtractedUnit>] the run's re-extracted controllers,
    #   plus the unchanged ones whose previous flow steps into a changed unit
    # @param stepped [Set<String>] controllers whose previous flow steps into
    #   a unit a changed file defines
    # @return [Array(Array<ExtractedUnit>, Array<ExtractedUnit>)]
    def partition_flow_controllers(units, stepped = Set.new)
      return [units, []] if @flow_scope.nil?

      previous = previous_flow_index_actions
      units.partition do |unit|
        @flow_scope.include?(unit.identifier) || stepped.include?(unit.identifier) ||
          flow_actions_of(unit) != previous[unit.identifier]
      end
    end

    # Previously published controllers inside the flow assembly radius
    # ({#flow_scope_for}).
    #
    # Under the unbounded blast radius every one of them was re-extracted
    # already. A bounded radius (`:structural`, an Integer) re-extracts fewer,
    # yet a controller a few code references from the change still expands
    # into it and a full run would reassemble its flow, so the refresh takes
    # it from its previous payload (#961).
    #
    # @return [Set<String>]
    def flow_scope_controllers
      return Set.new if @flow_scope.nil? || @flow_scope.empty?

      @flow_scope & previous_flow_index_controllers
    end

    # Controllers whose previous flow documents step into a unit the run's
    # changed files define, read from the previous flow inverse.
    #
    # The graph walk behind {#flow_scope_for} misses a flow that steps into a
    # unit the graph holds no edge to, for example a lib class instantiated
    # inside an action. Such a controller kept its old step lines (#945). The
    # inverse records every expanded step, so it names them directly, whether
    # or not the controller itself was re-extracted.
    #
    # @return [Set<String>]
    # @raise [Woods::ExtractionError] when the previous inverse or a flow
    #   document cannot be read
    def flow_stepped_controllers
      return Set.new if @flow_changed_units.nil? || @flow_changed_units.empty?

      Extraction::FlowReach.new(payload_dir: payload_dir, index_entries: previous_flow_index_entries)
                           .controllers_through(@flow_changed_units)
    end

    # The short names whose top-level constant verdict (#967) differs between
    # the previous generation and this run's graph, in either direction. A
    # previous generation without verdicts assembled its flows with none.
    #
    # @return [Set<String>]
    # @raise [Woods::ExtractionError] when the previous verdicts cannot be read
    def changed_top_level_constants
      current = FlowAssembler.top_level_constants(@dependency_graph.suffix_names).to_set
      current ^ previous_top_level_constants
    end

    # @return [Set<String>] the verdicts the seeded payload carries
    # @raise [Woods::ExtractionError] when they are present but unreadable
    def previous_top_level_constants
      text = IndexFile.read_if_present(payload_dir, FlowAssembler::TOP_LEVEL_CONSTANTS_PATH)
      return Set.new unless text

      names = FlowAssembler.published_names(JSON.parse(text))
      raise Woods::ExtractionError, 'previous flows/top_level_constants.json does not list constant names' unless names

      names.to_set
    rescue JSON::ParserError => e
      raise Woods::ExtractionError, "previous flows/top_level_constants.json does not parse: #{e.class}", cause: nil
    rescue IndexFile::Refused => e
      raise Woods::ExtractionError, "previous flows/top_level_constants.json cannot be read: #{e.message}",
            cause: nil
    end

    # Controllers whose previous flows call a receiver whose verdict changed,
    # so a carried document would disagree with a full run's.
    #
    # @param names [Set<String>] from {#changed_top_level_constants}
    # @return [Set<String>]
    # @raise [Woods::ExtractionError] when a flow document cannot be read
    def flow_verdict_controllers(names)
      return Set.new if names.empty?

      Extraction::FlowReach.new(payload_dir: payload_dir, index_entries: previous_flow_index_entries)
                           .controllers_calling(names)
    end

    # The actions a unit's metadata declares, as the index records them.
    #
    # @param unit [ExtractedUnit]
    # @return [Set<String>]
    def flow_actions_of(unit)
      Array(unit.metadata[:actions] || unit.metadata['actions']).to_set(&:to_s)
    end

    # The previous generation's flow index, grouped by controller.
    #
    # @return [Hash{String => Set<String>}] controller identifier to its
    #   recorded action names, defaulting to an empty set
    # @raise [Woods::ExtractionError] when the index is missing or corrupt
    def previous_flow_index_actions
      previous_flow_index_entries.keys.each_with_object(Hash.new { Set.new }) do |entry_point, grouped|
        controller, action = entry_point.to_s.split('#', 2)
        next unless action

        grouped[controller] = grouped[controller] + [action]
      end
    end

    # Does the run's seeded payload hold a flow family at all? An absent
    # family (no flows/ directory, or an empty one) is a genuine absence —
    # typically an index built while the gate was off — and skips the
    # refresh rather than publishing a delta-only index.
    #
    # @return [Boolean]
    def flow_family_present?
      flows_dir = payload_dir.join('flows')
      return false unless flows_dir.directory?

      !Dir[flows_dir.join('*.json')].empty?
    end

    # Controller identifiers that hold entries in the previous generation's
    # flow_index.json. Only these can be flow-removed this run: a controller
    # with no index entries has no documents to sweep and no annotation to
    # clear.
    #
    # The read is authoritative ({#flow_family_present?} guaranteed the
    # family holds artifacts): a missing index among documents, or a corrupt
    # one, raises so publication aborts.
    #
    # @return [Set<String>]
    # @raise [Woods::ExtractionError] when the index is missing or corrupt
    def previous_flow_index_controllers
      previous_flow_index_entries.keys.to_set { |entry_point| entry_point.to_s.split('#', 2).first } |
        Array(@flow_failures).to_set { |failure| failure['controller'] }
    end

    # The previous generation's flow index itself, read once per run: both
    # the removal set and the reassembly partition are derived from it.
    #
    # @return [Hash{String => String}] entry point to relative document path
    # @raise [Woods::ExtractionError] when the index is missing or corrupt
    def previous_flow_index_entries
      return @previous_flow_index_entries if @previous_flow_index_entries

      text = IndexFile.read_if_present(payload_dir, 'flows/flow_index.json')
      raise Woods::ExtractionError, 'flows/ is populated but flow_index.json is missing' unless text

      @previous_flow_index_entries = Woods::IndexFile.parse_json(text, 'flows/flow_index.json', expect: Hash)
    rescue JSON::ParserError => e
      raise Woods::ExtractionError, "previous flow_index.json does not parse: #{e.class}", cause: nil
    rescue IndexFile::Refused => e
      raise Woods::ExtractionError, "previous flow_index.json cannot be read: #{e.message}", cause: nil
    end

    # Rehydrate one unit from its payload JSON for the incremental flow
    # pass. FlowPrecomputer only needs the identifier and the actions
    # metadata; the source lives on disk, where FlowAssembler reads it.
    #
    # @param type_key [Symbol] extractor key naming the payload directory
    # @param identifier [String]
    # @return [ExtractedUnit, nil]
    # @raise [Woods::ExtractionError] when the unit JSON does not parse —
    #   skipping it would publish annotations against stale state
    def unit_from_payload(type_key, identifier)
      text = IndexFile.read_if_present(payload_dir, File.join(type_key.to_s, collision_safe_filename(identifier)))
      return unless text

      data = Woods::IndexFile.parse_json(text, File.join(type_key.to_s, collision_safe_filename(identifier)),
                                         expect: Hash)
      unit = ExtractedUnit.new(
        type: data['type'],
        identifier: data['identifier'] || identifier,
        file_path: data['file_path']
      )
      unit.metadata = data['metadata'] || {}
      unit.source_code = data['source_code']
      unit
    rescue JSON::ParserError, IndexFile::Refused => e
      raise Woods::ExtractionError,
            "could not rehydrate #{identifier} for flow refresh: #{IndexFile.failure_detail(e)}", cause: nil
    end

    # Write metadata[:flow_paths] into the re-extracted controllers' unit
    # JSON — the incremental counterpart of {#rewrite_flow_annotated_units}.
    # A controller with no flows this run loses any annotation a previous
    # run had written, which is what a full run would have produced for the
    # same tree. Read-compare-write, like {#rewrite_unit_json_of_type}; a
    # read or write failure raises so publication aborts.
    #
    # @param annotations [Hash{String => Hash{String => String}}] from
    #   {FlowPrecomputer#recompute_delta}
    # @return [Set<String>] the controllers whose unit JSON was rewritten
    def patch_flow_annotations(annotations)
      annotations.each_with_object(Set.new) do |(identifier, flow_paths), written|
        path = payload_dir.join('controllers', collision_safe_filename(identifier))
        text = IndexFile.read_if_present(payload_dir, File.join('controllers', path.basename.to_s))
        next unless text

        data = Woods::IndexFile.parse_json(text, File.join('controllers', path.basename.to_s), expect: Hash)
        before = JSON.generate(data)

        metadata = (data['metadata'] ||= {})
        if flow_paths.any?
          metadata['flow_paths'] = flow_paths
        else
          metadata.delete('flow_paths')
        end
        next if JSON.generate(data) == before

        AtomicFile.write(path, json_serialize(data), durable: payload_writes_durable?)
        written.add(identifier)
      end
    end

    # Remove flows/ documents no entry of flow_index.json references.
    #
    # Deliberately NOT part of {#sweep_orphaned_unit_files}: that sweep
    # deletes per-type unit files no in-memory unit accounts for, while
    # flows/ holds neither units nor an _index.json. The flow family is
    # defined by flow_index.json's references, and this validates against
    # exactly those (M3) — the same artifact the validator treats separately
    # (G-2). Before this, a controller deleted or renamed incrementally left
    # its flow documents behind forever.
    #
    # Reconciled skip rule: a genuinely empty directory is an absence and is
    # skipped; a populated one whose index is missing, or an index that does
    # not parse, is corruption and raises — with nothing to validate
    # against, deleting every document would be the one outcome worse than
    # keeping orphans. Failures raise so the incremental caller aborts
    # publication.
    #
    # @return [void]
    # @raise [Woods::ExtractionError] when authoritative flow state is
    #   missing or corrupt
    def sweep_orphaned_flow_files
      flows_dir = writable_payload_directory('flows', create: false)
      return unless flows_dir.directory?

      index_path = flows_dir.join('flow_index.json')
      unless index_path.exist?
        return if Dir[flows_dir.join('*.json')].empty?

        raise Woods::ExtractionError, 'flows/ is populated but flow_index.json is missing'
      end

      keep = parse_flow_index_for_sweep(index_path)
             .to_set { |relative| File.basename(relative.to_s) } << 'flow_index.json' << 'by_unit.json' <<
             File.basename(FlowAssembler::TOP_LEVEL_CONSTANTS_PATH)
      orphans = Dir[flows_dir.join('*.json').to_s].reject { |file| keep.include?(File.basename(file)) }
      return if orphans.empty?

      orphans.each { |file| FileUtils.rm_f(file) }
      Rails.logger.info "[Woods] Swept #{orphans.size} orphaned flow file(s)"
    end

    # @param index_path [Pathname]
    # @return [Array<String>] the referenced document paths
    # @raise [Woods::ExtractionError] when the index does not parse
    def parse_flow_index_for_sweep(index_path)
      text = IndexFile.read(payload_dir, payload_relative(index_path))
      Woods::IndexFile.parse_json(text, 'flows/flow_index.json', expect: Hash).values
    rescue JSON::ParserError => e
      raise Woods::ExtractionError, "flow_index.json does not parse: #{e.class}", cause: nil
    rescue IndexFile::Refused => e
      raise Woods::ExtractionError, "flow_index.json cannot be read: #{e.message}", cause: nil
    end

    # ──────────────────────────────────────────────────────────────────────
    # Git Enrichment
    # ──────────────────────────────────────────────────────────────────────

    def enrich_with_git_data
      return unless git_available?

      # Collect all file paths that need git data. Only app-owned paths under
      # Rails.root qualify — see {#git_enrichable_path?}.
      root = "#{Rails.root}/"
      file_paths = []
      @results.each do |type, units|
        next if %i[rails_source gem_source].include?(type)

        units.each do |unit|
          SourceContributors.paths(unit).each do |source|
            path = File.expand_path(source, Rails.root)
            file_paths << path if git_enrichable_path?(path, root)
          end
        end
      end

      # Batch-fetch all git data in minimal subprocess calls
      git_data = git_capture.file_facts(file_paths)

      # Assign results to units
      @results.each do |type, units|
        next if %i[rails_source gem_source].include?(type)

        units.each do |unit|
          next unless unit.file_path

          if SourceContributors.multiple?(unit)
            SourceContributors.annotate_git(unit, git_data)
          else
            relative = unit.file_path.sub(root, '')
            unit.metadata[:git] = git_data[relative] if git_data[relative]
          end
        end
      end
    end

    # Copy git facts onto graph nodes so the analyzer can read them without
    # the units (an incremental run never holds every unit in memory).
    #
    # @return [void]
    # GitCapture#file_facts always emits commit_count and change_frequency together
    # and non-nil, so no nil compaction is needed here (contrast annotate_node_from_git).
    def annotate_graph_with_git_data
      @results.each_value do |units|
        units.each do |unit|
          annotate_node_git_sources(unit)
          git = unit.metadata[:git]
          next unless git.is_a?(Hash)

          @dependency_graph.annotate(
            unit.identifier,
            type: unit.type,
            commit_count: git[:commit_count],
            change_frequency: git[:change_frequency]
          )
        end
      end
    end

    # A multi-source unit keeps its Git facts per source file, so its node has
    # no `commit_count`; record how many sources have facts for coverage.
    #
    # @param unit [ExtractedUnit, Hash]
    # @return [void]
    def annotate_node_git_sources(unit)
      return unless SourceContributors.multiple?(unit)

      count = SourceContributors.git_source_count(unit)
      @dependency_graph.annotate(unit.identifier, type: unit.type, git_sources: count)
    end

    # Pre-summary writers kept contributor facts only in unit JSON. Migrate
    # their retained library nodes before publishing known coverage. An
    # explicit zero distinguishes counted-but-unavailable from not yet read.
    # Once a verified count is published, subsequent publications need no
    # extra unit reads. Unreadable metadata remains unknown and can be retried.
    #
    # @return [void]
    def backfill_git_source_counts
      annotated = false
      @dependency_graph.each_node do |identifier, node|
        next unless node[:type] == :lib && node[:source_paths]&.size.to_i > 1 && !node.key?(:git_sources)

        unit = read_published_unit(identifier, :lib)
        next unless SourceContributors.multiple?(unit)

        @dependency_graph.annotate(identifier, type: :lib, git_sources: SourceContributors.git_source_count(unit))
        annotated = true
      end
      annotated
    end

    # Reuse the in-memory graph (and its memoized PageRank) when this Extractor
    # instance published the exact generation currently on disk.
    def load_or_reuse_previous_graph(graph_path)
      stamp = @cached_graph_stamp
      prev_sha = @cached_graph_sha
      @cached_graph_stamp = nil
      root = graph_path.dirname
      name = graph_path.basename.to_s
      return unless IndexFile.regular_file?(root, name)

      seeded_stat = begin
        IndexFile.open(root, name, &:stat)
      rescue IndexFile::Refused, SystemCallError
        nil
      end
      current_stamp = published_graph_stamp
      if seeded_stat && current_stamp && current_stamp[4] == seeded_stat.dev && current_stamp[5] == seeded_stat.ino
        @baseline_graph_stamp = current_stamp
      end
      if stamp && @dependency_graph && @baseline_graph_stamp && stamp == @baseline_graph_stamp
        @dependency_graph.absolutize_paths!
        @previous_graph_sha = prev_sha
        Rails.logger.info '[Woods] Reusing in-memory dependency graph from previous generation'
        return
      end

      @cached_graph_analysis = nil
      @graph_analysis = nil
      graph_text = IndexFile.read_if_present(root, name)
      return unless graph_text

      @previous_graph_sha = Digest::SHA256.hexdigest(graph_text)
      graph = Woods::IndexFile.parse_json(graph_text, name, expect: Hash)
      @dependency_graph = DependencyGraph.from_h(graph)
    end

    def record_cached_graph_stamp(marker = nil, stamp: nil)
      @cached_graph_stamp = stamp || published_graph_stamp(marker)
      @cached_graph_sha = @graph_sha || @previous_graph_sha
      @cached_graph_analysis = @graph_analysis
    end

    def published_graph_stamp(marker = nil)
      current = marker || Generation.new(output_dir: @output_dir).current
      return nil unless current.is_a?(Generation::Marker) && current.number.positive? &&
                        current.payload && !current.payload.empty?
      return nil unless defined?(Rails) && Rails.respond_to?(:root) && Rails.root

      stat = IndexFile.open(@output_dir, File.join(current.payload, 'dependency_graph.json'), &:stat)
      [current.number, current.token, current.payload, File.expand_path(Rails.root.to_s),
       stat.dev, stat.ino, stat.size, stat.mtime.to_r]
    rescue IndexFile::Refused, SystemCallError
      nil
    end

    def reuse_or_write_incremental_graph_analysis
      if @all_paths_cut_off && @previous_graph_sha && @graph_sha == @previous_graph_sha &&
         payload_dir.join('graph_analysis.json').file?
        @graph_analysis = @cached_graph_analysis
        return
      end

      if @cached_graph_analysis && cutoff_graph_structure_unchanged?
        @graph_analysis = @cached_graph_analysis.merge(package_sizes: build_graph_analyzer.package_sizes)
        write_graph_analysis
        return
      end

      write_incremental_graph_analysis
    end

    def cutoff_graph_structure_unchanged?
      return false unless @all_paths_cut_off && @cutoff_before_graph

      ids = @cutoff_before_graph[:ids]
      return false if @incremental_written && !@incremental_written.each_key.all? { |id| ids.include?(id) }
      return false if @source_ref_rewritten_ids && !@source_ref_rewritten_ids.all? { |id| ids.include?(id) }
      return false unless @dependency_graph.stats == @cutoff_before_graph[:stats]

      @cutoff_before_graph[:nodes].all? do |(id, type), (before_node, before_edges)|
        after_node = @dependency_graph.node(id, type: type)
        before_node && after_node &&
          after_node.except(:lines, :loc) == before_node.except(:lines, :loc) &&
          @dependency_graph.edge_records(id, type: type) == before_edges
      end
    end

    def capture_early_cutoff_snapshots(change_set)
      return {} if ENV.fetch('WOODS_EARLY_CUTOFF', nil) == '0'
      return {} if Woods.configuration.precompute_flows && !flow_family_present?

      @cutoff_before_stats = @dependency_graph.stats
      change_set.existing_paths.each_with_object({}) do |abs_path, snapshots|
        next unless abs_path.end_with?('.rb')

        owners = @dependency_graph.units_for_path(abs_path)
        next if owners.empty?

        contracts = {}
        single_type = {}
        blocked = {}
        before_decl = nil
        owners.each do |id, type|
          single_type[id] = @dependency_graph.node_types(id).size == 1
          blocked[id] = @dependency_graph.dependents_of(id, via: Extraction::EarlyCutoff::BLOCKING_VIAS).any?
          unit_json = read_published_unit(id, type)
          ref_edges = reference_additions[[type.to_s, id]]
          contracts[id] = Extraction::EarlyCutoff.contract_digest(unit_json, reference_edges: ref_edges)
          before_decl ||= Extraction::DeclarationTable.digest_for(unit_json['source_code']) if unit_json
        end

        graph_nodes = owners.to_h do |id, type|
          node = @dependency_graph.node(id, type: type)
          edges = @dependency_graph.edge_records(id, type: type)
          [[id, type], [node&.dup, edges.map(&:dup)]]
        end

        snapshots[abs_path] = {
          before_owners: owners,
          before_decl: before_decl,
          contracts: contracts,
          single_type: single_type,
          blocked: blocked,
          graph_nodes: graph_nodes
        }
      end
    end

    def evaluate_early_cutoff(change_set, snapshots, affected_ids, processed_ids)
      return affected_ids if snapshots.empty?

      processed = processed_ids | @retained_units.map(&:last)
      cut_off_paths = Set.new
      snapshots.each do |abs_path, snap|
        after_owners = @dependency_graph.units_for_path(abs_path)
        file_decl = Extraction::DeclarationTable.digest_for_file(abs_path)
        after_decl = nil
        after_contracts = after_owners.to_h do |id, type|
          unit_json = read_published_unit(id, type)
          after_decl ||= Extraction::DeclarationTable.digest_for(unit_json['source_code']) if unit_json && file_decl
          ref_edges = @retained_units.include?([type.to_s, id]) ? reference_additions[[type.to_s, id]] : []
          [id, Extraction::EarlyCutoff.contract_digest(unit_json, reference_edges: ref_edges)]
        end
        if Extraction::EarlyCutoff.cut_off?(snap, after_owners: after_owners, after_contracts: after_contracts,
                                                  after_decl: after_decl, processed_ids: processed)
          cut_off_paths.add(abs_path)
        end
      end

      return affected_ids if cut_off_paths.empty?

      non_cutoff = change_set.absolute_paths.reject { |p| cut_off_paths.include?(p) }
      runtime_dependents = runtime_introspected_dependents(affected_ids)
      if non_cutoff.empty?
        @all_paths_cut_off = true
        @cutoff_before_graph = {
          stats: @cutoff_before_stats,
          nodes: snapshots.each_value.with_object({}) { |s, out| out.merge!(s[:graph_nodes]) },
          ids: snapshots.each_value.flat_map { |s| s[:before_owners].map(&:first) }.to_set
        }
        direct = change_set.absolute_paths.flat_map { |p| @dependency_graph.identifiers_for_path(p) }
        return (direct | runtime_dependents).uniq
      end

      non_cutoff_change_set = ChangeSet.new(paths: non_cutoff, root: Rails.root)
      non_cutoff_scope = render_scope(non_cutoff_change_set)
      remaining = @dependency_graph.affected_by(non_cutoff, **blast_radius_bounds)
      remaining |= render_retarget_ids(non_cutoff_change_set, scope: non_cutoff_scope)
      remaining |= reference_retarget_ids(non_cutoff_scope)
      remaining | runtime_dependents
    end

    def runtime_introspected_dependents(affected_ids)
      affected_ids.select do |unit_id|
        @dependency_graph.node_types(unit_id).any? { |type| RUNTIME_CUTOFF_RETAINED_TYPES.include?(type) }
      end
    end

    # The one constructor for the analyzer both extraction paths use.
    # `Woods.configuration` can be nil in specs that reset it; fall back to
    # the analyzer's own default rather than raising mid-run.
    #
    # @return [GraphAnalyzer]
    def build_graph_analyzer
      config = Woods.configuration
      ratio = config&.volatile_dependency_ratio || GraphAnalyzer::DEFAULT_VOLATILE_RATIO
      GraphAnalyzer.new(
        @dependency_graph,
        volatile_ratio: ratio,
        volatile_limit_per_target: config&.volatile_dependency_limit_per_target,
        cycle_limit: config ? config.graph_cycle_limit : GraphAnalyzer::DEFAULT_CYCLE_LIMIT,
        cycle_max_length: config ? config.graph_cycle_max_length : GraphAnalyzer::DEFAULT_CYCLE_MAX_LENGTH,
        controller_resolver: method(:defined_controller?),
        application_source: method(:application_source?)
      )
    end

    # Whether a graph node's file is the application's own: relative to
    # Rails.root (a node read back from disk) or absolute under it (one this
    # run registered). A gem's files, such as Active Storage's models, are not.
    #
    # @param path [String]
    # @return [Boolean]
    def application_source?(path)
      return true unless path.start_with?('/')

      root = Rails.root.to_s
      path.start_with?(root.end_with?('/') ? root : "#{root}/")
    end

    # Whether a route's controller constant names a class in the running
    # app. The unresolvable-route report uses this to leave out controllers
    # a gem or engine defines, which the index does not extract.
    #
    # @param name [String] controller class name
    # @return [Boolean]
    def defined_controller?(name)
      name.safe_constantize.is_a?(Class)
    rescue StandardError, ScriptError
      false
    end

    # ──────────────────────────────────────────────────────────────────────
    # Package membership (#280)
    # ──────────────────────────────────────────────────────────────────────

    # The package extractor instance this run resolves membership through.
    # Always built through {#extractor_for}, never `@extractors[:packages]`
    # (the instance Phase 1 used to extract package units): reading that one
    # would tie package-membership lookups to whichever instance happened to
    # run first, instead of to this run's own memoized, on-demand build.
    # Reset at the start of every run (both {#extract_all} and
    # {#prepare_incremental_run}), so a later run never resolves membership
    # against a prior run's package set.
    #
    # @return [Extractors::PackageExtractor]
    def package_resolver
      @package_resolver ||= extractor_for(:packages) || Extractors::PackageExtractor.new
    end

    # Set or clear metadata[:package] on one unit. Framework units and
    # units with no path are never members. The key is deleted rather than
    # set to nil so a unit outside every package serializes as before.
    #
    # `unit.file_path` may be absolute (the full path, before Phase 4.5
    # relativization, and {#register_and_write}'s incremental path, before
    # its own normalization) or Rails.root-relative (unit JSON already on
    # disk); {Extractors::PackageExtractor#package_for} accepts either.
    #
    # @param unit [ExtractedUnit]
    # @return [String, nil] the package name
    def annotate_package(unit)
      return nil if %i[rails_source gem_source].include?(unit.type) || unit.file_path.nil?

      package = SourceContributors.annotate_package(unit, package_resolver)
      if package
        unit.metadata[:package] = package
      else
        unit.metadata.delete(:package)
      end
      package
    end

    # Full-path pass over every extracted unit. Skipped entirely when the
    # app declares no packages, so a non-Packwerk app's output is unchanged
    # (I5): no work, and no `package` key on any unit or node.
    #
    # @return [void]
    def annotate_packages
      return if package_resolver.package_roots.empty?

      @results.each_value { |units| units.each { |unit| annotate_package(unit) } }
    end

    # Incremental counterpart: when a package file changed, membership of
    # units this run never touched may have changed too (a new package
    # root, a renamed package). Walk the payload's unit JSON, rewrite the
    # ones whose package differs, and annotate their nodes. Bounded to runs
    # where a package trigger fired, which is rare; every other run pays
    # nothing.
    #
    # @param change_set [ChangeSet]
    # @param affected_types [Set<Symbol>]
    # @return [Set<String>] identifiers rewritten
    def reannotate_packages(change_set, affected_types)
      keys = PathDispatcher.new.whole_app_keys_for_all(change_set.relative_paths)
      return Set.new unless keys.include?(:packages)

      Dir[payload_dir.join('*', '*.json').to_s].each_with_object(Set.new) do |file, touched|
        next if File.basename(file) == '_index.json'

        type_dir = File.basename(File.dirname(file))
        next if type_dir == 'rails_source' || PAYLOAD_DIRS.include?(type_dir)

        identifier = reannotate_unit_file(file, type_dir)
        next unless identifier

        touched.add(identifier)
        affected_types&.add(type_dir.to_sym)
      end
    end

    # @param file [String] absolute path to one unit JSON file
    # @param type_dir [String] the extractor key directory it lives in
    # @return [String, nil] the identifier when the file was rewritten
    def reannotate_unit_file(file, type_dir)
      relative = File.join(type_dir, File.basename(file))
      data = Woods::IndexFile.parse_json(IndexFile.read(payload_dir, relative), relative, expect: Hash)
      relative_path = data['file_path']
      return nil if relative_path.nil? || relative_path.start_with?('/')

      metadata = (data['metadata'] ||= {})
      before = JSON.generate(metadata)
      package = SourceContributors.annotate_package(data, package_resolver)

      if package
        metadata['package'] = package
      else
        metadata.delete('package')
      end
      return nil if JSON.generate(metadata) == before

      AtomicFile.write(file, json_serialize(data), durable: payload_writes_durable?)

      identifier = data['identifier']
      type = (data['type'] || type_dir.singularize).to_sym
      @dependency_graph.annotate(identifier, type: type, package: package)
      identifier
    rescue JSON::ParserError => e
      Rails.logger.warn "[Woods] Could not re-annotate package on #{payload_relative(file)}: #{e.class}"
      nil
    end

    # Is this a path worth asking git about?
    #
    # A gem-owned unit (an engine model) carries its real path. Outside
    # Rails.root, it has no app repository history. Inside Rails.root, a bundle
    # vendored at `vendor/bundle` puts the same gem files under the root
    # prefix, gitignored, so requesting their history serves no app-owned unit.
    # Same exclusions as {Extractors::SharedUtilityMethods#app_source?}.
    #
    # @param path [String, nil] absolute file path
    # @param root [String] Rails.root with a trailing separator
    # @return [Boolean]
    def git_enrichable_path?(path, root)
      GitEnrichmentSummary.enrichable_path?(path, root)
    end

    # Normalize all unit file_paths to relative paths (relative to Rails.root).
    #
    # Extractors set file_path via source_location, which returns absolute paths.
    # This normalization ensures consistent relative paths (e.g., "app/models/user.rb")
    # across all environments (local, Docker, CI) where Rails.root differs.
    #
    # Must run after enrich_with_git_data, which needs absolute paths for
    # File.exist? checks and git log commands.
    # Write a unit's JSON, unless the bytes on disk are already exactly that.
    #
    # A routes change replaces every `ROUTE_CONSUMER_EXTRACTORS` type wholesale
    # — on a production-shaped host that measured 1,707 units, roughly a quarter
    # of the index — and almost all of them re-serialize to the bytes already
    # there. `AtomicFile.write` is a tempfile plus an fsync plus a rename each
    # time, so the fsync is the cost being avoided here; the comparison read is
    # cheaper than the write it replaces.
    #
    # This helper skips only the write. Incremental registration separately
    # checks complete serialized equality before marking dependents or Git work;
    # differences in those derived fields still require the normal finalization.
    #
    # Compared as bytes: `AtomicFile.write` is binmode, and the encoding a read
    # comes back tagged with depends on the process's default external encoding
    # (US-ASCII under `LANG=C`, which is where the daemon runs).
    #
    # @param path [Pathname] destination
    # @param unit [ExtractedUnit] unit to serialize
    # @return [void]
    def write_unit_file(path, unit)
      unit.metadata[:references] = [] unless unit.metadata.key?(:references) || unit.metadata.key?('references')
      payload = json_serialize(unit.to_h)
      return if identical_on_disk?(path, payload)

      AtomicFile.write(path, payload, durable: payload_writes_durable?)
    end

    # The serialized `extracted_at` scalar as {ExtractedUnit#to_h} +
    # {#json_serialize} emit it, compact or pretty. `Time#iso8601` produces
    # exactly this value shape — no fractional seconds, `Z` or a `±hh:mm`
    # offset — and `spec/extracted_unit_spec.rb` pins that, so a change to the
    # stamp's shape fails a spec instead of quietly un-matching this mask.
    # Match only the final top-level stamp, followed by the source_hash field
    # and the document's closing brace. Nested metadata may use the same key
    # and timestamp shape; changing it must still rewrite the unit. Escaped
    # quotes inside string values cannot match these JSON field boundaries.
    EXTRACTED_AT_SCALAR =
      /("extracted_at":\s*")\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:Z|[+-]\d{2}:\d{2})
       (?=",\s*"source_hash":\s*"[0-9a-f]{64}"\s*}\s*\z)/x
    # An implementation detail of the byte comparison, not part of the
    # extractor's surface (`private` does not scope constants).
    private_constant :EXTRACTED_AT_SCALAR

    # @return [Boolean] true when the file already holds exactly these bytes,
    #   the `extracted_at` stamp aside
    def identical_on_disk?(path, payload)
      text = IndexFile.read_file_if_present(path)
      return false unless text

      mask_extracted_at(text.b) == mask_extracted_at(payload.b)
    rescue StandardError
      # An unreadable or half-written file is not a match; fall through and
      # rewrite it.
      false
    end

    # Blank the `extracted_at` value so the byte comparison ignores it.
    #
    # {ExtractedUnit#to_h} stamps `extracted_at: Time.now.iso8601` on every
    # serialization, so compared raw the two sides *always* differed across
    # runs and the skip was inert (#208): every write did the comparison read
    # and then paid the fsync anyway. Masked with a regex rather than parsed,
    # because a JSON parse of both sides would cost more than the write being
    # avoided. A skipped write leaves the older stamp on disk deliberately —
    # the equivalence oracle (`spec/support/index_comparison.rb`) lists
    # `extracted_at` in `VOLATILE_UNIT_KEYS`: "a unit an incremental run
    # correctly left alone keeps an older stamp".
    #
    # @param bytes [String] serialized unit JSON, binary-tagged (`.b`) — the
    #   ASCII-only pattern matches bytewise regardless of the content's
    #   original encoding
    # @return [String] the bytes with the stamp's value removed
    def mask_extracted_at(bytes)
      bytes.sub(EXTRACTED_AT_SCALAR, '\1')
    end

    def normalize_file_paths
      root = Rails.root.to_s
      pre = @pre_enriched_units
      @results.each_value do |units|
        units.each do |unit|
          unless pre&.key?(unit)
            SourceLineMap.record(unit, root: root)
            MethodTable.record(unit)
            CallbackSites.record(unit)
            Extractors::TestExamples.record(unit)
          end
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

    # This run's Git capture ({Extraction::GitCapture}): the availability
    # probe, the HEAD every Git fact is read at, and the ledger of units given
    # facts. Built on first use and dropped at every entry point by
    # {#reset_git_capture}, so no run sees an earlier run's HEAD.
    #
    # @return [Extraction::GitCapture]
    def git_capture
      @git_capture ||= Extraction::GitCapture.new(
        root: Rails.root, logger: Rails.logger,
        recent_limit: Woods.configuration&.git_recent_commits || GitHistory::DEFAULT_RECENT_LIMIT
      )
    end

    # @return [void]
    def reset_git_capture
      @git_capture = nil
    end

    # @return [Boolean] whether this run can read Git facts at all
    def git_available?
      git_capture.available?
    end

    # Write, keep or withdraw this generation's `git_commits.json` (W-3), as
    # {Extraction::GitCapture#commit_table} decides. Without a readable
    # history the table is withdrawn rather than published empty.
    #
    # Runs after the graph is final, because the indexed path set is read
    # off it.
    #
    # @return [Symbol, nil] `:written` or `:withdrawn` when the payload's
    #   table changed, nil when it is unchanged
    def refresh_commit_table
      published = published_commit_table
      table = git_capture.commit_table(published, graph: @dependency_graph)
      return nil if table == published

      if table
        GitCommitTable.write(payload_dir, table, durable: payload_writes_durable?)
        :written
      else
        GitCommitTable.delete(payload_dir)
        :withdrawn
      end
    end

    # @return [Hash, nil] the table this payload was seeded with; an unreadable
    #   one counts as none, so it is rebuilt or withdrawn
    def published_commit_table
      GitCommitTable.read(payload_dir)
    rescue JSON::ParserError, SystemCallError => e
      Rails.logger.warn "[Woods] Rebuilding #{GitCommitTable::FILENAME}: the seeded copy is unreadable (#{e.class})"
      nil
    end

    # ──────────────────────────────────────────────────────────────────────
    # Output Writers
    # ──────────────────────────────────────────────────────────────────────

    # @param relative [String] a directory below {#payload_dir}
    # @param create [Boolean] create it when missing; false for a caller that
    #   only removes files from it
    # @return [Pathname] the directory, created only where every component is a real directory
    # @raise [Woods::ExtractionError] for a directory link below the payload
    def writable_payload_directory(relative, create: true)
      IndexFile.writable_directory(payload_dir, relative, create: create)
    rescue IndexFile::Refused => e
      raise Woods::ExtractionError, "cannot write #{relative}/: #{e.message}", cause: nil
    end

    def perform_sequential_full_tail
      Rails.logger.info '[Woods] Analyzing dependency graph...'
      @graph_analysis = profile_phase('graph analysis') { build_graph_analyzer.analyze }
      Rails.logger.info '[Woods] Normalizing file paths...'
      profile_phase('path normalization') { normalize_file_paths }
      profile_phase('reference projection') { project_source_references_full }
      Rails.logger.info '[Woods] Writing output...'
      profile_phase('write results') { write_results }
      profile_phase('orphan sweep') { sweep_orphaned_unit_files }
      run_full_flow_phase
      write_full_graph_and_tables
    end

    def perform_overlapped_full_tail
      Rails.logger.info '[Woods] Normalizing file paths...'
      profile_phase('path normalization') { normalize_file_paths }
      profile_phase('reference projection') { project_source_references_full }
      Rails.logger.info '[Woods] Writing output...'
      async_write_handle = start_async_write_results
      commit_state = nil
      begin
        commit_state = start_async_commit_table
        Rails.logger.info '[Woods] Analyzing dependency graph...'
        @graph_analysis = profile_phase('graph analysis') { build_graph_analyzer.analyze }
        profile_phase('write results') do
          Extraction::ForkPool.finish_write_results_parallel(async_write_handle)
          async_write_handle = nil
        end
        profile_phase('orphan sweep') { sweep_orphaned_unit_files }
        run_full_flow_phase
        write_full_graph_and_tables(commit_state: commit_state)
      ensure
        commit_state&.[](:thread)&.join
        if async_write_handle
          Extraction::ForkPool.finish_write_results_parallel(async_write_handle, raise_on_error: false)
        end
      end
    end

    def run_full_flow_phase
      @flow_failures = []
      if Woods.configuration.precompute_flows
        Rails.logger.info '[Woods] Precomputing request flows...'
        profile_phase('flows') { precompute_flows }
      else
        profile_phase('flow withdrawal') { withdraw_disabled_flows(fresh_controllers: !@payload_dir.nil?) }
      end
    end

    def write_full_graph_and_tables(commit_state: nil)
      Rails.logger.info '[Woods] Writing dependency graph...'
      profile_phase('graph write') do
        write_dependency_graph
        write_graph_analysis
      end
      Rails.logger.info '[Woods] Writing skipped files report...'
      profile_phase('skipped files') do
        write_skipped_files(@dependency_graph.registered_paths, flow_failures: Array(@flow_failures))
      end
      Rails.logger.info '[Woods] Building git commit table...'
      finish_full_commit_table(commit_state)
    end

    def start_async_commit_table
      return nil unless async_commit_table_eligible?

      state = { error: nil, thread: nil }
      state[:thread] = Thread.new do
        refresh_commit_table
      rescue StandardError => e
        state[:error] = e
      end
      state
    end

    def finish_full_commit_table(commit_state)
      if commit_state
        profile_phase('commit table') do
          commit_state[:thread].join
          raise commit_state[:error] if commit_state[:error]
        end
      else
        profile_phase('commit table') { refresh_commit_table }
      end
    end

    def async_write_results_eligible?
      return false if @payload_dir.nil? || Woods.configuration.precompute_flows
      return false if defined?(RSpec::Mocks) && RSpec::Mocks.space.registered?(self)

      total_units = @results.sum { |_, units| units.size }
      Extraction::ForkPool.write_eligible?(total_units)
    end

    def start_async_write_results
      type_jobs = @results.map do |type, units|
        { type_dir: writable_payload_directory(type.to_s), units: units }
      end
      Extraction::ForkPool.start_write_results_parallel(
        type_jobs,
        durable: payload_writes_durable?,
        pretty: Woods.configuration.pretty_json,
        filename_fn: method(:collision_safe_filename)
      )
    end

    def write_results
      replace_existing = @payload_dir.nil?
      total_units = @results.sum { |_, units| units.size }
      if !replace_existing && Extraction::ForkPool.write_eligible?(total_units)
        Extraction::ForkPool.finish_write_results_parallel(start_async_write_results)
        return
      end

      if !replace_existing && Extraction::ForkPool.threaded_write_eligible?(total_units)
        type_jobs = @results.map do |type, units|
          { type_dir: writable_payload_directory(type.to_s), units: units }
        end
        Extraction::ForkPool.write_results_threaded(
          type_jobs,
          durable: payload_writes_durable?,
          pretty: Woods.configuration.pretty_json,
          filename_fn: method(:collision_safe_filename)
        )
        return
      end

      @results.each do |type, units|
        type_dir = writable_payload_directory(type.to_s)

        units.each do |unit|
          AtomicFile.write(
            type_dir.join(collision_safe_filename(unit.identifier)),
            json_serialize(unit.to_h),
            durable: payload_writes_durable?,
            replace: replace_existing
          )
        end

        # Also write a type index for fast lookups
        AtomicFile.write(
          type_dir.join('_index.json'),
          json_serialize(type_index_entries(units)),
          durable: payload_writes_durable?,
          replace: replace_existing
        )
      end
    end

    # Delete unit JSON files in the just-written type directories that this
    # full run did not write (#177).
    #
    # A full extraction never wipes the output directory —
    # {#setup_output_directory} only mkdir_p's — so extracting into a
    # directory that saw a different version of the app left the previous
    # run's `<Unit>_<digest>.json` files behind. The manifest and the freshly
    # written `_index.json` were correct, but the NEXT incremental run's
    # {#regenerate_type_index} rebuilds the index from a disk glob of the type
    # dir, resurrecting every orphan into the listed index, and
    # {#persisted_counts} then writes the inflated counts into the manifest —
    # orphans became listed, retrievable-by-listing units the graph knows
    # nothing about. On a full run the in-memory `@results` are authoritative
    # — the same argument {#rewrite_flow_annotated_units} makes for refusing
    # the disk glob — so a unit file no current unit accounts for is stale by
    # definition and is removed here.
    #
    # The boundary is deliberately narrow:
    #
    # * Only the per-type directories this run produced — `@results` keys —
    #   are entered. When `include_framework_sources` gates rails_source out
    #   of the run ({#skip_by_configuration?}), `@results` holds no
    #   `:rails_source` key, so a knob-off full run leaves explicitly
    #   extracted framework units (`woods:extract_framework`) alone — the
    #   #169 preservation decision. Nothing outside those directories is
    #   reachable: manifest, graph, generation, `woods.json`, `dumps/`,
    #   `flows/` and the lock/status files all live in the output root or in
    #   directories no extractor key names.
    # * Only `*.json` directly inside a type dir is considered, and
    #   `_index.json` is always kept. Non-JSON files and subdirectories are
    #   never touched.
    # * Legitimate names are exactly what {#write_results} just wrote —
    #   {FilenameUtils#collision_safe_filename} over the type's deduped units
    #   (which covers every unit type the extractor emits: gem_source shares
    #   `@results[:rails_source]`). Legacy {FilenameUtils#safe_filename} names
    #   carry no digest suffix, so they never match a current name and are by
    #   definition orphans of a pre-collision-safe run.
    #
    # The incremental path deliberately has no counterpart: it holds only
    # changed units in memory, so "not in memory" means nothing there —
    # deletion on that path is driven by the graph and the change set
    # ({#prune_vanished_units}, {#remove_replaced_units}).
    #
    # @return [void]
    def sweep_orphaned_unit_files
      @results.each do |type, units|
        type_dir = writable_payload_directory(type.to_s, create: false)
        next unless type_dir.directory?

        keep = units.to_set { |unit| collision_safe_filename(unit.identifier) }
        keep << '_index.json'

        orphans = Dir[type_dir.join('*.json').to_s].reject { |file| keep.include?(File.basename(file)) }
        next if orphans.empty?

        orphans.each { |file| FileUtils.rm_f(file) }
        Rails.logger.info "[Woods] Swept #{orphans.size} orphaned unit file(s) from #{type}/"
      end
    rescue StandardError => e
      # The extraction itself already succeeded; aborting the run over cleanup
      # would trade orphaned files for a lost index. Error, not warn: the
      # files this leaves behind are exactly what the next incremental run's
      # disk glob resurrects.
      Rails.logger.error "[Woods] Orphaned-unit sweep failed: #{IndexFile.failure_detail(e)}"
    end

    # Build the `_index.json` entry list for a set of in-memory units.
    # Shared by {#write_results} and {#rewrite_flow_annotated_units} so both
    # emit the index from the authoritative in-memory `@results` rather than
    # re-deriving it from disk.
    #
    # Entries are sorted by identifier so the file does not depend on the
    # order discovery enumerated units in; {#regenerate_type_index} sorts the
    # same way.
    #
    # @param units [Array<ExtractedUnit>]
    # @return [Array<Hash>]
    def type_index_entries(units)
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

    def write_dependency_graph(allow_cutoff: false)
      if allow_cutoff && cutoff_graph_unchanged?
        @graph_sha = @previous_graph_sha
        return
      end

      # Key-sorted for the same reason `to_h` sorts its own sections: the
      # digest published as `graph_sha` covers these bytes, so node
      # registration order must not reach it (B-180). The serialization is
      # only read here (`merge` makes the one Hash this method adds a key to),
      # so it is not copied.
      pagerank = @dependency_graph.pagerank.sort_by { |identifier, _| identifier }.to_h
      graph_data = @dependency_graph.to_h(detached: false).merge(pagerank: pagerank)
      ns_files = build_namespace_files
      graph_data = graph_data.merge(namespace_files: ns_files) unless ns_files.empty?

      payload = json_serialize(graph_data)
      # The bytes about to land on disk are the bytes `graph_sha` covers, so
      # keep the digest here rather than reading a whole large-app graph back
      # to compute it. AtomicFile writes in binary mode and reads back as
      # UTF-8, so the two digests are the same either way.
      @graph_sha = Digest::SHA256.hexdigest(payload)
      if @all_paths_cut_off && @previous_graph_sha && @graph_sha == @previous_graph_sha &&
         payload_dir.join('dependency_graph.json').file?
        return
      end

      AtomicFile.write(payload_dir.join('dependency_graph.json'), payload, durable: payload_writes_durable?)
    end

    def cutoff_graph_unchanged?
      return false unless @all_paths_cut_off && @previous_graph_sha && @cutoff_before_graph
      return false unless payload_dir.join('dependency_graph.json').file?

      ids = @cutoff_before_graph[:ids]
      return false if @incremental_written && !@incremental_written.each_key.all? { |id| ids.include?(id) }
      return false if @source_ref_rewritten_ids && !@source_ref_rewritten_ids.all? { |id| ids.include?(id) }
      return false unless @dependency_graph.stats == @cutoff_before_graph[:stats]

      @cutoff_before_graph[:nodes].all? do |(id, type), (before_node, before_edges)|
        @dependency_graph.node(id, type: type) == before_node &&
          @dependency_graph.edge_records(id, type: type) == before_edges
      end
    end

    # The digest of the dependency graph this run wrote.
    #
    # Falls back to reading the file for a caller that writes the analysis
    # without having written the graph in the same run.
    #
    # @return [String] hex SHA256 of dependency_graph.json
    def graph_sha
      @graph_sha || Digest::SHA256.hexdigest(IndexFile.read(payload_dir, 'dependency_graph.json'))
    end

    # Swept Ruby files that produced no unit, with reasons. A pure function of
    # the tree and the graph's registered paths, so both extraction modes write
    # the same bytes.
    #
    # @param unit_paths [Enumerable<String, nil>] every path the graph registers, including secondary contributors
    # @return [void]
    # @param flow_failures [Array<Hash>] best-effort flow failures (W-14)
    def write_skipped_files(unit_paths, flow_failures: [])
      report = SkippedFiles.with_flow_failures(SkippedFiles.new(root: Rails.root).build(unit_paths), flow_failures)
      SkippedFiles.write(payload_dir, report, durable: payload_writes_durable?)
    end

    def build_namespace_files
      return {} unless defined?(Rails) && Rails.respond_to?(:root) && Rails.root

      NamespaceFiles.new(root: Rails.root).build(@dependency_graph)
    end

    def published_namespace_files
      return nil unless defined?(Rails) && Rails.respond_to?(:root) && Rails.root

      text = IndexFile.read_if_present(payload_dir, 'dependency_graph.json')
      return nil unless text

      published = IndexFile.parse_json(text, 'dependency_graph.json', expect: Hash)
      published['namespace_files'].is_a?(Hash) ? published['namespace_files'] : {}
    rescue JSON::ParserError, IOError, SystemCallError, IndexFile::Refused
      nil
    end

    def namespace_files_changed?(previous = published_namespace_files)
      return false if previous.nil?

      build_namespace_files != previous
    end

    # @return [Array(Hash, Hash)] the report for the reconciled graph and the
    #   one this payload holds (nil when the payload predates the report)
    def skipped_files_report
      [SkippedFiles.new(root: Rails.root).build(@dependency_graph.registered_paths), SkippedFiles.read(payload_dir)]
    end

    def write_graph_analysis
      return unless @graph_analysis

      enriched = @graph_analysis.merge(
        generated_at: Time.current.iso8601,
        graph_sha: graph_sha
      )

      AtomicFile.write(
        payload_dir.join('graph_analysis.json'),
        json_serialize(enriched),
        durable: payload_writes_durable?
      )
    end

    # Whether every database a concrete model reads could be read, for the
    # manifest. An unreadable one is warned about here, once per run, with
    # the connection errors the manifest leaves out.
    #
    # @return [Hash] {SchemaReadability.build} for this run
    def read_schema_readability
      databases = Extractors::TableCatalog.schema_readability
      summary = SchemaReadability.build(databases)
      warning = SchemaReadability.warning(summary)
      return summary unless warning

      errors = databases.select { |database| database[:error] }
                        .map { |database| "#{database[:name] || 'default'}: #{database[:error]}" }
      Rails.logger.warn("[Woods] #{warning}#{" Connection errors: #{errors.join('; ')}." unless errors.empty?}")
      summary
    end

    def write_manifest(incremental: false)
      # Preserve the run capture and the existing fallback acquisition order.
      provenance = git_capture.provenance || GitProvenance.new(root: Rails.root).to_h

      # Incremental results are partial; counts come from staged per-type indexes,
      # while configuration remains the published baseline's fingerprint.
      counts, total_chunks =
        if incremental
          persisted_counts
        else
          [@results.transform_values(&:size),
           @results.sum { |_, units| units.sum { |u| u.chunks.size } }]
        end

      extracted_at = Time.current.iso8601
      woods_version = Woods::VERSION
      rails_version = Rails.version
      ruby_version = RUBY_VERSION
      lock_digest = gemfile_lock_sha
      schema_digest = schema_sha
      extraction_config = incremental ? @baseline_extraction_config : Woods.configuration.extraction_fingerprint
      schema_readability = incremental ? @baseline_schema_readability : @schema_readability
      enrichment = git_capture.enrichment_summary(graph: @dependency_graph, full: !incremental)
      filter_available = GitSourceFilter.new(root: Rails.root).available?

      manifest = Extraction::ManifestFacts.build(
        counts: counts, total_chunks: total_chunks, provenance: provenance,
        extraction_config: extraction_config, git_enrichment: enrichment, git_filter_available: filter_available,
        extracted_at: extracted_at, woods_version: woods_version, rails_version: rails_version,
        ruby_version: ruby_version, gemfile_lock_sha: lock_digest, schema_sha: schema_digest,
        extractor_timings: extractor_timings, woods_build: BuildIdentity.current.manifest_fields,
        root: File.expand_path(Rails.root.to_s), schema_readability: schema_readability
      )

      AtomicFile.write(
        payload_dir.join('manifest.json'),
        json_serialize(manifest),
        durable: payload_writes_durable?
      )
    end

    # Unit and chunk counts derived from the per-type _index.json files on
    # disk: the source of truth after an incremental run, where only the
    # affected units were re-extracted.
    #
    # @return [Array(Hash{Symbol => Integer}, Integer)] counts by type, total chunk count
    def persisted_counts
      stats = persisted_index_stats
      # In the order a full extraction lists the types (the extractors'
      # order), not the directory listing's alphabetical one: `woods:stats`
      # and the manifest of a full and an incremental run then read alike.
      order = EXTRACTORS.keys
      counts = stats.sort_by { |type, _| [order.index(type) || order.size, type.to_s] }
                    .to_h { |type, type_stats| [type, type_stats[:count]] }
      [counts, stats.sum { |_type, type_stats| type_stats[:chunks] }]
    end

    # One pass over the persisted per-type _index.json files.
    #
    # {#persisted_counts} feeds the manifest and {#persisted_summary_stats}
    # feeds SUMMARY.md, they run back to back at the end of every incremental
    # run, and each used to parse every type index for itself. Reading once and
    # deriving both is also what keeps the two artifacts from disagreeing about
    # totals, which was previously a property of them using the same source
    # rather than the same read.
    #
    # An unreadable index drops that whole type from the manifest and the
    # summary alike, with one warning rather than the two the separate passes
    # emitted. Sorted for determinism, since the glob order is the
    # filesystem's.
    #
    # Memoized per run: invalidated at the start of {#extract_all} and
    # {#prepare_incremental_run}, and again whenever {#regenerate_type_index}
    # rewrites an index underneath it.
    #
    # @return [Hash{Symbol => Hash}] type => `{ count:, chunks:, namespaces: }`
    def persisted_index_stats
      return @persisted_index_stats if @persisted_index_stats

      directories = payload_dir.directory? ? payload_dir.children.sort : []
      paths = directories.filter_map do |directory|
        directory.join('_index.json') if directory.directory? && directory.join('_index.json').file?
      end
      @persisted_index_stats_cache ||= {}
      @persisted_index_stats ||= paths.each_with_object({}) do |path, stats|
        relative = payload_relative(path)
        type_sym = File.basename(File.dirname(path)).to_sym
        inode_key = IndexFile.open(payload_dir, relative) do |io|
          st = io.stat
          [st.dev, st.ino, st.size, st.mtime.to_r]
        end
        cached = @persisted_index_stats_cache[inode_key]
        if cached
          stats[type_sym] = cached
        else
          entries = Woods::IndexFile.parse_json(IndexFile.read(payload_dir, relative), relative, expect: Array)
          computed = {
            count: entries.size,
            chunks: entries.sum { |entry| entry['chunk_count'].to_i },
            namespaces: namespace_histogram(entries.map { |entry| entry['namespace'] })
          }.freeze
          @persisted_index_stats_cache.clear if @persisted_index_stats_cache.size > 500
          @persisted_index_stats_cache[inode_key] = computed
          stats[type_sym] = computed
        end
      rescue JSON::ParserError, IndexFile::Refused => e
        type = File.basename(File.dirname(path))
        Rails.logger.warn(
          "[Woods] Skipping unreadable #{type}/_index.json in manifest counts and summary totals: " \
          "#{IndexFile.failure_detail(e)}"
        )
      end
    end

    # Capture a temporal snapshot after extraction completes.
    #
    # Reads the manifest and computes per-unit content hashes, then delegates
    # to the SnapshotStore for storage and diff computation. Requires
    # enable_snapshots and a valid git_sha in the manifest.
    # Snapshot identities use each unit's type, not its extractor family.
    #
    # @return [void]
    def capture_snapshot
      return unless Woods.configuration.enable_snapshots

      manifest_text = IndexFile.read_if_present(payload_dir, 'manifest.json')
      return unless manifest_text

      manifest = Woods::IndexFile.parse_json(manifest_text, 'manifest.json', expect: Hash)
      # Snapshots are keyed on the commit SHA — an unresolvable provenance
      # ("unknown", see GitProvenance/#137) must not key or collide a snapshot.
      git_sha = manifest['git_sha']
      return if git_sha.nil? || git_sha == Woods::GitProvenance::UNKNOWN

      store = build_snapshot_store
      return unless store

      unit_hashes = Temporal::SnapshotUnitFacts.build(unit_groups: @results.values)

      store.capture(manifest, unit_hashes)
      Rails.logger.info "[Woods] Snapshot captured for #{manifest['git_sha'][0..7]}"
    rescue StandardError => e
      Rails.logger.error "[Woods] Snapshot capture failed (#{e.class}): #{IndexFile.failure_detail(e)}"
    end

    # {#capture_snapshot} for a run that has just published, inside the
    # writer fence so a writer taken over after its publish does not write
    # the snapshot store either.
    #
    # @return [void]
    def capture_published_snapshot
      with_writer_fence { capture_snapshot }
    rescue Coordination::LockLostError => e
      Rails.logger.warn "[Woods] Snapshot skipped: #{e.message}"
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
    # The full path derives its numbers from the in-memory results. An
    # incremental run holds only changed units in memory, so it derives the
    # same shape from the persisted per-type _index.json files — the same
    # source {#persisted_counts} feeds the manifest from, which is what keeps
    # SUMMARY.md's totals agreeing with manifest.json. (M4: the hardlinked
    # previous generation's summary this path used to leave in place carried
    # stale totals after any run that added or removed units.) The `Generated:`
    # stamp keeps its meaning either way: it names the moment the summary was
    # written.
    #
    # @return [void]
    def write_structural_summary
      stats = @results.empty? ? persisted_summary_stats : results_summary_stats
      return unless stats

      total_units    = stats.sum { |_, s| s[:count] }
      # Matches the manifest's count (`write_manifest`/`persisted_counts`
      # both sum chunk counts directly) — the previous `[size, 1].max`
      # floor made SUMMARY.md disagree with manifest.json for every
      # unchunked unit.
      total_chunks   = stats.sum { |_, s| s[:chunks] }

      summary = []
      summary << '# Codebase Index Summary'
      summary << "Generated: #{Time.current.iso8601}"
      summary << "Rails #{Rails.version} / Ruby #{RUBY_VERSION}"
      summary << "Units: #{total_units} | Chunks: #{total_chunks} | Categories: #{stats.size}"
      summary << ''

      stats.sort_by { |type, _| type.to_s }.each do |type, s|
        summary << "## #{type.to_s.titleize} (#{s[:count]})"

        ns_counts = s[:namespaces].sort_by { |ns, count| [-count, ns] }.first(5)
        ns_parts = ns_counts.map { |ns, count| "#{ns} #{count}" }
        summary << "Namespaces: #{ns_parts.join(', ')}" unless ns_parts.empty?
        summary << ''
      end

      summary << '## Dependency Overview'
      summary << ''

      graph_stats = if @dependency_graph.respond_to?(:stats)
                      @dependency_graph.stats
                    else
                      @dependency_graph.to_h(detached: false)[:stats]
                    end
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

        volatile = Array(@graph_analysis[:volatile_dependencies]).first(5)
        if volatile.any?
          lines = volatile.map { |v| "#{v[:from]} -> #{v[:to]} (#{v[:from_commits]} vs #{v[:to_commits]} commits)" }
          summary << "- Volatile dependencies (top #{lines.size}): #{lines.join('; ')}"
        end
      end

      summary << ''

      AtomicFile.write(
        payload_dir.join('SUMMARY.md'),
        summary.join("\n"),
        durable: payload_writes_durable?
      )
    end

    # Per-type `{ count:, chunks:, namespaces: }` for {#write_structural_summary},
    # derived from the in-memory results a full extraction holds.
    #
    # @return [Hash{Symbol => Hash}]
    def results_summary_stats
      @results.each_with_object({}) do |(type, units), stats|
        next if units.empty?

        stats[type] = {
          count: units.size,
          chunks: units.sum { |u| u.chunks.size },
          namespaces: namespace_histogram(units.map(&:namespace))
        }
      end
    end

    # The incremental path's counterpart to {#results_summary_stats}: the same
    # shape, read back through {#persisted_index_stats}. A type whose index is
    # empty is left out, where the manifest still counts it as zero.
    #
    # @return [Hash{Symbol => Hash}, nil] nil when the payload holds no
    #   non-empty type index, so a bare index writes no summary, matching the
    #   full path's early return when it extracted nothing
    def persisted_summary_stats
      stats = persisted_index_stats.reject { |_type, type_stats| type_stats[:count].zero? }

      stats.empty? ? nil : stats
    end

    # Group namespaces for a SUMMARY.md section: a missing or empty namespace
    # is the root, everything else counts as-is.
    #
    # @param namespaces [Array<String, nil>]
    # @return [Hash{String => Integer}]
    def namespace_histogram(namespaces)
      namespaces.group_by { |ns| ns.nil? || ns.empty? ? '(root)' : ns }
                .transform_values(&:size)
    end

    def regenerate_type_index(type_key)
      type_name = type_key.to_s
      type_dir = payload_dir.join(type_name)
      return unless type_dir.directory?

      # This run's counts and summary totals are read from the index files;
      # rewriting one invalidates whatever was read before.
      @persisted_index_stats = nil

      # Scan existing unit JSON files (exclude _index.json). The directory
      # stays the authority on which units exist; only the entry derived from
      # a file's bytes is remembered, and only for this publication's
      # directory. A run rebuilds a type's index more than once (controllers
      # again after the flow pass, any type a later phase touches), and each
      # rebuild leaves almost every file untouched. Each publication stages
      # in its own directory, so nothing is carried from one run to the next,
      # and one entry set is kept per type.
      directory, remembered = (@type_index_entries ||= {})[type_key]
      remembered = {} unless directory == type_dir.to_s
      inode_cache = (@inode_index_entries ||= {})
      inode_cache.clear if inode_cache.size > 20_000
      current = {}
      json_names = Dir.children(type_dir.to_s).select { |n| n.end_with?('.json') && n != '_index.json' }.sort
      verified_dir = json_names.empty? ? nil : IndexFile.directory(payload_dir, type_name)
      entries = json_names.filter_map do |name|
        relative = "#{type_name}/#{name}"
        entry = nil
        IndexFile.open_in_directory(verified_dir, name, relative: relative) do |io|
          st = io.stat
          inode_key = [st.dev, st.ino, st.size, st.mtime.to_r]
          entry = inode_cache[inode_key]
          if entry
            current[name] = remembered[name] if remembered.key?(name)
          else
            bytes = io.binmode.read.force_encoding(Encoding::UTF_8)
            digest = Digest::SHA256.digest(bytes)
            digest_was, prev_entry = remembered[name]
            entry = if digest_was == digest
                      prev_entry
                    else
                      type_index_entry(Woods::IndexFile.parse_json(bytes, relative, expect: Hash))
                    end
            current[name] = [digest, entry]
            inode_cache[inode_key] = entry
          end
        end
        entry
      end
      @type_index_entries[type_key] = [type_dir.to_s, current]
      index = entries.sort_by { |entry| entry[:identifier].to_s }

      AtomicFile.write(
        type_dir.join('_index.json'),
        json_serialize(index),
        durable: payload_writes_durable?
      )
    end

    # @param data [Hash] parsed unit JSON (string keys)
    # @return [Hash] the unit's `_index.json` entry; frozen, shared between runs
    def type_index_entry(data)
      {
        identifier: data['identifier'],
        type: data['type'],
        file_path: data['file_path'],
        namespace: data['namespace'],
        # Unit JSON has no estimated_tokens field (ExtractedUnit#to_h
        # doesn't emit one) — recompute it, or every unit of a type
        # touched by an incremental run would index as null.
        estimated_tokens: estimated_tokens_from(data),
        chunk_count: (data['chunks'] || []).size
      }.freeze
    end

    # Token estimate for a unit parsed back from JSON, mirroring
    # ExtractedUnit#estimated_tokens (see docs/TOKEN_BENCHMARK.md).
    #
    # `JSON.generate`, not `Hash#to_json`: with ActiveSupport loaded the
    # latter applies HTML-safe escaping, rendering `>` as `\\u003e` — six
    # characters where the file on disk has one. A model with
    # `scope :recent, -> { ... }` in its metadata therefore estimated one
    # token higher here than {ExtractedUnit#estimated_tokens} did over the
    # same content, so a full and an incremental run disagreed on that unit's
    # `_index.json` entry (#164). Both sides now measure the serialization
    # {#json_serialize} actually writes.
    #
    # @param data [Hash] Parsed unit JSON (string keys)
    # @return [Integer]
    def estimated_tokens_from(data)
      source = data['source_code']
      metadata = data['metadata'] || {}

      source_tokens = source ? TokenUtils.estimate_tokens(source) : 0
      metadata_tokens = metadata.any? ? TokenUtils.estimate_tokens(JSON.generate(metadata)) : 0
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

    # Extractor instances are reused across a single incremental run, the way
    # full extraction uses one instance per type. Several of them do real
    # setup work in `initialize` (route-helper maps, routes maps), so a fresh
    # instance per file would make an N-file change N times more expensive.
    #
    # @param key [Symbol] key into {EXTRACTORS}
    # @return [Object, nil] the memoized extractor instance
    def extractor_for(key)
      @incremental_extractors ||= {}
      return @incremental_extractors[key] if @incremental_extractors.key?(key)

      @incremental_extractors[key] = EXTRACTORS[key]&.new&.then { |extractor| share_source_collector(extractor) }
    rescue StandardError => e
      (@failed_consumers ||= Set.new).add(key)
      @source_inputs&.unverified("extractor:#{key}")
      Rails.logger.warn "[Woods] Could not build #{key} extractor: #{IndexFile.failure_detail(e)}"
      @incremental_extractors[key] = nil
    end

    # One parser per run, shared by the PORO extractor and the source-reference
    # pass, so a file both read is parsed once.
    #
    # @return [SourceReferences::MemoCollector]
    def source_collector
      @source_collector ||= SourceReferences::MemoCollector.new
    end

    def share_source_collector(extractor)
      extractor.collector = source_collector if extractor.respond_to?(:collector=)
      extractor.concern_classification = concern_classification if extractor.respond_to?(:concern_classification=)
      extractor
    end

    # One concern classification per run, shared by the concern, PORO and
    # library extractors and by module reconciliation, so every reader sees
    # the same mixin and promoted-module sets (#996).
    #
    # @return [Extractors::ConcernClassification]
    def concern_classification
      @concern_classification ||= Extractors::ConcernClassification.new(collector: source_collector)
    end

    # ActiveRecord model names, needed by PoroExtractor to tell a plain class
    # under app/models apart from a persisted model. Computed once per run.
    #
    # @return [Set<String>]
    def active_record_names
      @active_record_names ||=
        if defined?(ActiveRecord::Base)
          ActiveRecord::Base.descendants.filter_map(&:name).to_set
        else
          Set.new
        end
    end

    # Runtime metadata can depend on Ruby outside a class's definition or its
    # recorded graph edges (for example, queue_as Settings::QUEUE). A Ruby edit
    # therefore refreshes both complete hybrid inventories after Rails reload.
    # Non-Ruby batches retain the narrower pre-change graph selection.
    #
    # Component edges are resolved against the loaded constant tables, so they
    # re-run with a Ruby edit only when {RenderScope} finds the edit touched a
    # constant they resolve (or cannot read the edit).
    def hybrid_discovery_keys(change_set, affected_ids, scope: render_scope(change_set))
      paths = change_set.absolute_paths
      keys = if paths.any? { |path| path.end_with?('.rb') }
               HYBRID_DISCOVERY_EXTRACTORS.to_set.merge(scope.components? ? RUNTIME_RESOLVED_EXTRACTORS : [])
             else
               affected_ids.flat_map { |id| @dependency_graph.node_types(id) }
                           .filter_map { |type| TYPE_TO_EXTRACTOR_KEY[type] }
                           .intersection(HYBRID_DISCOVERY_EXTRACTORS).to_set
             end
      keys.add(:view_components) if paths.any? { |path| sidecar_template?(path) }
      keys
    end

    # @param change_set [ChangeSet]
    # @return [RenderScope]
    def render_scope(change_set)
      RenderScope.new(
        change_set: change_set, graph: @dependency_graph,
        read_unit: ->(identifier, type) { read_published_unit(identifier, type) },
        units_of: ->(types) { types.flat_map { |type| published_units_of(type) } },
        ancestor_names: ->(types) { family_ancestor_names(types) }
      )
    end

    # @return [Hash, nil] the published unit, nil when absent or unreadable
    def read_published_unit(identifier, type)
      key = TYPE_TO_EXTRACTOR_KEY[type]
      return nil unless key

      text = IndexFile.read_if_present(payload_dir, File.join(key.to_s, collision_safe_filename(identifier)))
      text && Woods::IndexFile.parse_json(text, File.join(key.to_s, collision_safe_filename(identifier)), expect: Hash)
    rescue JSON::ParserError, SystemCallError, EncodingError, IndexFile::Refused
      nil
    end

    # @return [Array<Hash>] every published unit of a type
    # @raise [JSON::ParserError, IOError] when one cannot be read, or the
    #   index read refuses it ({IndexFile})
    def published_units_of(type)
      key = TYPE_TO_EXTRACTOR_KEY.fetch(type).to_s
      directory = IndexFile.directory(payload_dir, key)
      return [] unless directory

      directory.children.sort.filter_map do |file|
        next unless file.extname == '.json' && file.basename.to_s != '_index.json'

        data = Woods::IndexFile.parse_json(IndexFile.read(payload_dir, File.join(key, file.basename.to_s)),
                                           File.join(key, file.basename.to_s), expect: Hash)
        data if data['type'].to_s == type.to_s
      end
    end

    # Names of the ancestors of the classes the families discover, since a
    # constant resolves through them.
    def family_ancestor_names(types)
      types.flat_map do |type|
        extractor = extractor_for(TYPE_TO_EXTRACTOR_KEY.fetch(type))
        next [] unless extractor.respond_to?(:discoverable_classes)

        extractor.discoverable_classes.flat_map { |klass| klass.ancestors.filter_map(&:name) }
      end.uniq
    end

    # Keep unresolved renders eligible on any Ruby edit, and select resolved
    # renders per controller using touched constants and qualified ancestors.
    # @param change_set [ChangeSet]
    # @return [Array<String>] controller identifiers needing render resolution
    def render_retarget_ids(change_set, scope: render_scope(change_set))
      return [] unless change_set.absolute_paths.any? { |path| path.end_with?('.rb') }

      unresolved = @dependency_graph.units_of_type(:controller).select do |id|
        @dependency_graph.node(id, type: :controller)&.dig(:unresolved_render_count).to_i.positive?
      end
      unresolved | scope.controller_ids(ancestors_of: method(:controller_ancestor_names))
    end

    # A reference resolves by name against the loaded constants, so a constant
    # added, removed or redefined anywhere can move what an untouched unit's
    # reference names: a job nested under the referring class shadows the
    # top-level one. The graph before the run holds no edge to the new
    # constant, so the units naming a touched constant are added by name.
    # A class that includes, extends or inherits a selected unit runs its code
    # and records what it resolves (a concern's callback enqueues on the
    # model), though its own source does not hold the reference.
    # @param scope [RenderScope]
    # @return [Array<String>] identifiers of units to re-extract
    def reference_retarget_ids(scope)
      leaves = scope.touched_leaves
      leaves.empty? ? [] : structural_consumers(source_reference_owners_naming(leaves))
    end

    # +seeds+ and every unit that reaches one through {STRUCTURAL_VIAS} edges
    # alone, in the pre-change graph. A graph read from JSON keys a via as a
    # String, a registered unit as a Symbol.
    # @param seeds [Array<String>] identifiers
    # @return [Array<String>]
    def structural_consumers(seeds)
      vias = STRUCTURAL_VIAS + STRUCTURAL_VIAS.map(&:to_sym)
      reached = seeds.to_set
      queue = seeds.dup
      while (current = queue.shift)
        @dependency_graph.dependents_of(current, via: vias).each { |dep| queue << dep if reached.add?(dep) }
      end
      reached.to_a
    end

    # @param identifier [String] controller constant name
    # @return [Array<String>] qualified names in its current lookup ancestry
    def controller_ancestor_names(identifier)
      klass = identifier.safe_constantize
      klass ? klass.ancestors.filter_map(&:name) : [identifier]
    end

    # A view component's render edges are read from its sidecar templates too,
    # and the graph records only the component's Ruby file. A template is a
    # sidecar when a Ruby file of the same name sits beside it, or names the
    # directory it is in.
    def sidecar_template?(path)
      return false unless Extractors::TemplateExtensions::DETECTED.any? { |extension| path.end_with?(extension) }

      directory = File.dirname(path)
      File.exist?(File.join(directory, "#{File.basename(path)[/\A[^.]+/]}.rb")) || File.exist?("#{directory}.rb")
    end

    # Re-extract every file-based unit defined by the changed paths that still
    # exist on disk, and prune the ones those paths no longer define.
    #
    # This is the fix for #164 gap 1 (a path the index has never seen routed
    # nowhere, so new files were silently ignored) and the per-path half of
    # gap 3 (a file defining several units could only ever resolve to one
    # identifier). Rake tasks need the wholesale path because definitions
    # of one task can span several files.
    # Reconciling the whole path removes definitions deleted from a surviving
    # file rather than leaving them behind.
    #
    # Removal is scoped to the unit types the matching rules could have
    # produced, so a class-based unit sharing the path (the `User` model unit
    # for `app/models/user.rb`) is never collaterally deleted here.
    #
    # @param change_set [ChangeSet]
    # @param affected_types [Set<Symbol>] out-param of touched extractor keys
    # @return [Set<String>] identifiers written or removed
    def reconcile_changed_paths(change_set, affected_types)
      batches = collect_changed_path_batches(change_set)
      touched = Set.new

      with_changed_path_ownership(batches) do
        batches.each do |absolute_path, rules, entries|
          produced = Set.new
          entries.each do |rule, units|
            next unless units

            produced.merge(units.map { |unit| [unit.identifier, unit.type] })
            touched.merge(register_and_write(rule.extractor_key, units, affected_types))
            unless source_consumer_failed?(rule.extractor_key)
              @source_inputs&.consume_file(rule.extractor_key, absolute_path)
            end
          end

          next if entries.any? { |_rule, units| units.nil? }

          touched.merge(prune_path_leftovers(absolute_path, rules, produced, affected_types))
        end
      end
      touched
    end

    # Collect every path before verifying ownership or mutating the graph.
    # An empty successful result can release an owner; a failed/skipped rule
    # provides no such evidence. Keep (identifier, type) pairs independent.
    def collect_changed_path_batches(change_set)
      dispatcher = PathDispatcher.new
      change_set.existing_paths.filter_map do |absolute_path|
        rules = dispatcher.file_rules_for(change_set.relativize(absolute_path))
        rules = rules.reject { |rule| rule.extractor_key == :libs }
        rules = rules.reject { |rule| @hybrid_discovery_keys&.include?(rule.extractor_key) }
        next if rules.empty?

        entries = rules.map do |rule|
          units = extract_with_rule(rule, absolute_path)
          [rule, units && authoritative_module_units(units)]
        end
        [absolute_path, rules, entries]
      end
    end

    # Run one {PathDispatcher::Rule} against one file.
    #
    # @param rule [PathDispatcher::Rule]
    # @param absolute_path [String]
    # @return [Array<ExtractedUnit>, nil] the units the path defines, or nil
    #   when the attempt says nothing about what it defines (see the rescue)
    def extract_with_rule(rule, absolute_path)
      extractor = extractor_for(rule.extractor_key)
      # nil, not [] — the same distinction the rescue below defends (#198).
      # {#extractor_for} rescues a raising *constructor* and memoizes nil, and
      # nil fails the respond_to? guard — so a failed construction used to fall
      # through to the [] "this path defines nothing any more" answer, and one
      # broken constructor licensed pruning every previously-registered unit
      # on every changed path of that type, with the generation bumped over
      # the loss. Construction failure tells us nothing about the path; only
      # a completed supported extraction can establish the path's identities.
      if extractor.nil?
        source_consumer_failed?(rule.extractor_key, extractor)
        return nil
      end
      return nil unless extractor.respond_to?(rule.method_name)

      result = checked_extraction(rule.extractor_key, extractor) do
        if rule.extractor_key == :poros
          # PoroExtractor needs the AR name set to reject persisted models;
          # its default is an empty set, which would misfile every model
          # under app/models as a PORO on the incremental path.
          extractor.public_send(rule.method_name, absolute_path, ar_names: active_record_names)
        else
          extractor.public_send(rule.method_name, absolute_path)
        end
      end
      return nil if result.nil? && SourceInputs::ConsumerErrors.failed?(extractor)

      Array(result).compact
    rescue StandardError => e
      @source_inputs&.unverified("extractor:#{rule.extractor_key}")
      Rails.logger.warn "[Woods] #{rule.extractor_key} re-extraction of #{absolute_path} failed: " \
                        "#{IndexFile.failure_detail(e)}"
      # `nil`, not `[]`. The caller treats an empty result as "this path defines
      # nothing any more" and prunes the units previously registered to it — so
      # returning [] here turns a *transient* failure (a watcher batch catching
      # an editor mid-write, an encoding hiccup) into silent deletion of a
      # perfectly good unit, which nothing restores until that file is next
      # touched. "Extraction raised" and "extracted successfully, defines
      # nothing" are different answers and only the second licenses a prune.
      nil
    end

    # Remove units the graph still attributes to a path that the path no
    # longer produces — but only for the types the matching rules cover.
    #
    # @param absolute_path [String]
    # @param rules [Array<PathDispatcher::Rule>]
    # @param produced [Set<Array(String, Symbol)>] (identifier, type) pairs
    #   just extracted from the path
    # @param affected_types [Set<Symbol>]
    # @return [Set<String>] identifiers removed
    def prune_path_leftovers(absolute_path, rules, produced, affected_types)
      covered_keys = rules.to_set(&:extractor_key)
      removed = Set.new

      @dependency_graph.units_for_path(absolute_path).each do |identifier, node_type|
        next if produced.include?([identifier, node_type])
        next unless covered_keys.include?(TYPE_TO_EXTRACTOR_KEY[node_type])
        next if retain_partial_module?(identifier, node_type)

        removed.add(identifier) if remove_unit(identifier, affected_types, type: node_type)
      end

      removed
    end

    # Reconcile class-based types against their runtime discovery sets.
    #
    # Models, controllers, mailers, components and channels are discovered by
    # walking descendants, not by globbing files, so a class added since the
    # last extraction is invisible to any path-based dispatch. Comparing each
    # extractor's `discoverable_classes` against the identifiers already in
    # the graph finds exactly those additions, using the same discovery code
    # a full extraction uses.
    #
    # Removals are handled here too, but only against a *complete* discovery
    # set — see {#stale_class_based_units} for why that qualifier carries the
    # whole safety argument.
    #
    # @param affected_types [Set<Symbol>]
    # @return [Set<String>] identifiers added or removed
    def reconcile_class_based_types(affected_types, except: nil)
      touched = Set.new
      excluded = except&.to_set || Set.new
      extractors = CLASS_BASED_DISCOVERY.each_key.with_object({}) { |key, map| map[key] = extractor_for(key) }

      CLASS_BASED_DISCOVERY.each do |key, spec|
        extractor = extractors[key]
        next unless extractor.respond_to?(:discoverable_classes)

        discovered = extractor.discoverable_classes.reject { |k| k.name.nil? }
        known = Array(spec[:types] || spec[:type])
                .flat_map { |type| @dependency_graph.units_of_type(type) }.to_set

        if key == :graphql
          touched.merge(reconcile_graphql_classification(extractor, discovered, excluded, affected_types))
        end
        touched.merge(add_discovered_classes(key, spec, discovered, known, excluded, affected_types))
        next if spec[:reconcile_removals] == false

        touched.merge(remove_stale_classes(spec, discovered, known, affected_types))
      end

      touched
    end

    # A new schema can promote an unchanged object to a query root. All four
    # GraphQL kinds share one payload filename, so withdraw the old typed owner
    # before writing its replacement. An incomplete inventory cannot demote it.
    def reconcile_graphql_classification(extractor, discovered, excluded, affected_types)
      unless extractor.runtime_discovery_complete?
        (@failed_consumers ||= Set.new).add(:graphql)
        return Set.new
      end
      return Set.new unless @eager_load_complete

      discovered.each_with_object(Set.new) do |klass, touched|
        next if excluded.include?(klass.name)

        previous = @dependency_graph.node_types(klass.name) & GRAPHQL_TYPES
        expected = extractor.runtime_unit_type(klass)
        next if previous.empty? || !expected || previous == [expected]

        unit = extractor.extract_from_runtime_type(klass)
        @reconcile_discovery_ran = true
        source_consumer_failed?(:graphql, extractor)
        next unless unit

        touched.merge(register_and_write(:graphql, [unit], affected_types))
      end
    end

    # Pruned class-based identifiers the tree still governs, and that the
    # second reconciliation pass may therefore re-add.
    #
    # The class-based *move* shape — the file moved, the constant did not
    # (M1) — prunes the unit for the vanished old path while the class stays
    # in the discovery set; the move target is a changed file the active
    # loader governs for exactly that constant, so re-adding produces the
    # unit a full extraction produces. The *deletion* shape must stay
    # pruned: without a reload a constant outlives the file that defined
    # it, so liveness alone proves nothing.
    #
    # Identity is loader-derived, not textual: {SourceNesting#
    # governed_class_name} returns the constant path the active Zeitwerk
    # loader expects the changed file to define (its inflector, ignores,
    # and root namespaces decide, via +cpath_expected_at+), gated on the
    # file actually declaring it. A loader non-claim — an unmanaged or
    # declined path — is authoritative and re-adds nothing, exactly the
    # governed-naming contract. That kills the two resurrection shapes a
    # demodulized class-name regex allowed: a changed file declaring
    # `Public::User` no longer resurrects a pruned `Admin::User`, and a
    # file whose comments or string literals mention `class User` no
    # longer resurrects anything.
    #
    # @param pruned [Set<String>] identifiers removed by {#prune_vanished_units}
    # @param change_set [ChangeSet]
    # @return [Set<String>] identifiers safe to re-add this run
    def readdable_pruned_classes(pruned, change_set)
      readdable = Set.new
      return readdable if pruned.empty?

      claimed = changed_governed_names(change_set)
      return readdable if claimed.empty?

      CLASS_BASED_DISCOVERY.each_key do |key|
        extractor = extractor_for(key)
        next unless extractor.respond_to?(:discoverable_classes)

        extractor.discoverable_classes.each do |klass|
          next if klass.name.nil? || !pruned.include?(klass.name)

          readdable.add(klass.name) if claimed.include?(klass.name)
        end
      end

      readdable
    rescue StandardError => e
      # A failure here must not turn a deletion into a resurrection: the
      # empty set keeps every pruned identifier excluded, which is the
      # pre-M1 behavior.
      Rails.logger.warn "[Woods] Could not determine re-addable pruned classes: #{IndexFile.failure_detail(e)}"
      Set.new
    end

    # Governed constant names of the change set's still-existing Ruby
    # files. The shared governed-naming helper consults the active Zeitwerk
    # loader and returns nil for anything it does not claim, so unmanaged
    # paths (anything outside the loader's roots, under an old Zeitwerk
    # without +cpath_expected_at+, or a declined file) contribute nothing.
    #
    # @param change_set [ChangeSet]
    # @return [Set<String>] governed constant names of changed files
    def changed_governed_names(change_set)
      change_set.existing_paths.filter_map do |path|
        path = path.to_s
        next unless path.end_with?('.rb')

        governed_class_name(path, SourceFile.read(path))
      end.compact.to_set
    end

    def add_discovered_classes(key, spec, discovered, known, excluded, affected_types)
      new_classes = discovered.reject { |k| known.include?(k.name) || excluded.include?(k.name) }
      return Set.new if new_classes.empty?

      @reconcile_discovery_ran = true

      units = timing_collector.time(key) do
        new_classes.filter_map do |klass|
          extractor_for(key).public_send(spec[:method], klass)
        rescue StandardError => e
          @source_inputs&.unverified("extractor:#{key}")
          Rails.logger.warn "[Woods] #{key} extraction of #{klass} failed: #{IndexFile.failure_detail(e)}"
          nil
        end
      end

      source_consumer_failed?(key)
      register_and_write(key, units, affected_types)
    end

    def remove_stale_classes(spec, discovered, known, affected_types)
      stale = stale_class_based_units(spec[:type], discovered, known)
      return Set.new if stale.empty?

      Rails.logger.info "[Woods] removing #{stale.size} #{spec[:type]} unit(s) whose class no longer exists"
      stale.each_with_object(Set.new) do |identifier, removed|
        note_pruned_resolvable(identifier, spec[:type])
        removed.add(identifier) if remove_unit(identifier, affected_types, type: spec[:type])
      end
    end

    def note_pruned_resolvable(identifier, type)
      klass = resolvable_constant(identifier)
      return unless klass

      reason = 'still resolves in this process but is no longer discovered by the runtime' \
               "#{once_owned_detail(identifier)}"
      Rails.logger.warn "[Woods] pruned #{type} unit #{identifier}: #{reason}"
      pruned_resolvable_classes << { identifier: identifier, type: type, reason: reason }
    end

    def resolvable_constant(identifier)
      Object.const_get(identifier)
    rescue StandardError, ScriptError
      nil
    end

    # Names the once loader when it owns the pruned class's file; the main
    # loader never reloads that constant, so only a restart brings it back.
    def once_owned_detail(identifier)
      path = Object.const_source_location(identifier)&.first
      return '' unless path && once_owned_path?(path)

      '; once-owned subclass of a base the main loader reloaded, so no reload restores it ' \
        '(a fresh process still defines it; restart to restore)'
    end

    def once_owned_path?(path)
      return false unless Rails.respond_to?(:autoloaders) && Rails.autoloaders.respond_to?(:once)

      once = Rails.autoloaders.once
      return !once.cpath_expected_at(path).nil? if once.respond_to?(:cpath_expected_at)

      Array(Rails.application.config.autoload_once_paths).map(&:to_s)
                                                         .any? { |dir| path.start_with?("#{dir}#{File::SEPARATOR}") }
    rescue StandardError
      false
    end

    # Class-based units the graph still holds that a full extraction would not
    # produce.
    #
    # {#prune_vanished_units} keys on the source file being gone, which cannot
    # see this case: a class removed from a file that still exists leaves no
    # missing path, and class-based units register a *convention* path derived
    # from the constant name, so a class defined somewhere unconventional was
    # never attributed to the file it actually lived in. Two models in one
    # `.rb`, one of them deleted, and the survivor's own re-extraction says
    # nothing about the other. Nothing else in the run removes it, so it
    # outlives every subsequent incremental — a permanent divergence from a
    # full run, not a transient one.
    #
    # For all six class-based extractors `extract_all` is literally
    # `discoverable_classes.map { ... }.compact`, so absence from that set is
    # exactly "a full extraction would not produce this" — the equivalence the
    # incremental path is held to.
    #
    # The `@eager_load_complete` gate is the whole safety argument, and it is
    # why this is not simply the inverse of the addition pass:
    #
    # * **A partial eager load.** The documented NameError fallback loads only
    #   `EXTRACTION_DIRECTORIES`, so descendants are known-incomplete and the
    #   difference here would be most of the app. Deleting by the type is far
    #   worse than a stale unit, so a partial load removes nothing.
    # * **A constant outliving its file.** A resident daemon that has not
    #   reloaded still holds a deleted class as a descendant, so it is *in* the
    #   set and not stale — which is correct for that process, and the
    #   subsequent reload is what makes it removable.
    #
    # @param type [Symbol] unit type
    # @param discovered [Array<Class>] the extractor's current discovery set
    # @param known [Set<String>] identifiers of that type already in the graph
    # @return [Array<String>] identifiers to remove
    def stale_class_based_units(type, discovered, known)
      return [] unless @eager_load_complete

      live = discovered.to_set(&:name)
      known.reject { |identifier| live.include?(identifier) }
           # Not redundant with `units_of_type`: an identifier can be listed in
           # this type's index while also naming a unit of another type, and
           # the caller removes by (identifier, type), so it has to be told
           # which node it is allowed to take.
           .select { |identifier| @dependency_graph.node_types(identifier).include?(type) }
    end

    # Re-run whole-app extractors whose trigger paths changed, replacing that
    # unit type wholesale.
    #
    # These extractors have no per-file entry point — a route unit is derived
    # from `Rails.application.routes`, the middleware unit from the live
    # stack, events from a two-pass scan of all of `app/`. Before this,
    # incremental runs skipped them entirely, so a routes-only change
    # triggered a run that re-extracted nothing while still rewriting the
    # manifest (#164 gap 4). In an already-booted process re-running them is
    # cheap, which is what makes wholesale replacement the right shape.
    #
    # @param change_set [ChangeSet]
    # @param affected_types [Set<Symbol>]
    # @return [Set<String>] identifiers written or removed
    def rerun_whole_app_extractors(change_set, affected_types)
      keys = PathDispatcher.new.whole_app_keys_for_all(change_set.relative_paths)
      # Helper edges resolve against a catalog that spans files, so a helper
      # source change re-runs the extractors that carry those edges.
      helper_keys = Extractors::HelperCatalog.consumer_keys_for(change_set.relative_paths)
      keys.merge(helper_keys)
      # The dispatch rules are configuration-blind (memoized per-process), so
      # the configuration gate applies here — a knob-off host must not re-run
      # an extractor whose units a full extraction of the same tree would not
      # produce. See {#skip_by_configuration?}.
      keys = keys.reject { |key| skip_by_configuration?(key) }.to_set
      return Set.new if keys.empty?

      keys += ROUTE_CONSUMER_EXTRACTORS if keys.include?(:routes)
      table_triggered = keys.include?(:database_tables)
      if table_triggered && @all_paths_cut_off &&
         change_set.relative_paths.none? { |p| Extractors::DatabaseTableExtractor.schema_trigger_path?(p) }
        @source_inputs&.adopt_new_paths(:database_tables)
        keys.delete(:database_tables)
        table_triggered = false
      end
      keys = table_rerun_keys(keys, change_set) if table_triggered
      if keys.include?(:js_modules) && Extractors::JsModuleRegistry.names_changed?(@published_js_names)
        keys += JS_NAME_CONSUMER_EXTRACTORS
      end
      # A routes re-run replaces every controller, and a flow document
      # carries the route itself, which no dependency edge connects to the
      # controller. Nothing about that is reachable by a graph walk, so the
      # run drops its flow scope and reassembles every touched controller.
      @flow_scope = nil if keys.include?(:routes) || helper_keys.include?(:controllers)
      prime_table_schema_cache(change_set) if keys.include?(:database_tables)
      # The replacements below rewrite the table units; nothing may read the
      # copy taken before them afterwards.
      @published_table_units = nil

      touched = keys.each_with_object(Set.new) do |key, acc|
        acc.merge(replace_type_wholesale(key, affected_types))
      end
      touched.merge(reconcile_model_table_edges(affected_types)) if table_triggered
      touched
    end

    # Which of the table family a trigger re-runs.
    #
    # A schema dump or migration can change anything, so the whole family
    # re-runs. A model edit can only change which tables exist (a `connects_to`
    # moves every identifier) and which models own them, and the live catalog
    # says whether it did: when it equals what the published table units
    # record, the table units and everything resolving names through the
    # catalog are what a full extraction would write again, and nothing re-runs.
    # Declared consumers read table identifiers only, never owners, so an
    # ownership move alone leaves them out.
    #
    # @param keys [Set<Symbol>] triggered extractor keys, including :database_tables
    # @param change_set [ChangeSet]
    # @return [Set<Symbol>] the keys to re-run
    def table_rerun_keys(keys, change_set)
      table_family = keys + TABLE_CONSUMER_EXTRACTORS
      schema = Extractors::DatabaseTableExtractor
      return table_family if change_set.relative_paths.any? { |path| schema.schema_trigger_path?(path) }

      published = published_table_ownership
      return table_family unless published

      current = Extractors::TableCatalog.from_runtime.ownership_facts
      if current == published
        # No schema trigger changed (checked above) and the live ownership
        # equals the published one, and table units are a function of exactly
        # those two. A re-run over today's files would write the units already
        # published, so recording today's files as the family's inputs is the
        # claim that re-run would make, not a guess (#1124).
        @source_inputs&.adopt_new_paths(:database_tables)
        return keys - [:database_tables]
      end
      return table_family if current.keys.sort != published.keys.sort

      keys + (TABLE_CONSUMER_EXTRACTORS - [:external_consumers])
    rescue StandardError => e
      # An unreadable catalog or index re-runs everything, as before.
      Rails.logger.warn "[Woods] Table ownership comparison failed (#{e.class}): #{IndexFile.failure_detail(e)}"
      table_family
    end

    # @return [Hash{String => Array<String>}, nil] table identifier => owning
    #   models as the published table units record them; nil when unreadable
    def published_table_ownership
      units = published_table_units
      return nil unless units

      units.to_h { |unit| [unit['identifier'], Array(unit.dig('metadata', 'models'))] }
    end

    # A model edit re-runs the table extractor for ownership: which model owns
    # each table. The schema itself only changes with a schema dump (a
    # restart) or a migration, and a migration path reads it live, so without
    # one the published table units already hold every column, index and
    # foreign key. Reading them back replaces four schema queries per table.
    #
    # @param change_set [ChangeSet]
    # @return [void]
    def prime_table_schema_cache(change_set)
      return if change_set.relative_paths.any? { |path| Extractors::DatabaseTableExtractor.schema_trigger_path?(path) }

      extractor = extractor_for(:database_tables)
      return unless extractor.is_a?(Extractors::DatabaseTableExtractor)

      units = published_table_units
      return unless units

      extractor.schema_cache = Extractors::DatabaseTableExtractor.schema_cache_from(units)
    end

    # @return [Array<Hash>, nil] the published table units, string-keyed; nil
    #   when there are none or one is unreadable
    #
    # Read once per whole-app re-run: the ownership comparison and the schema
    # cache both want every table unit, before any of them is replaced.
    def published_table_units
      return @published_table_units.first if @published_table_units

      @published_table_units = [read_published_table_units]
      @published_table_units.first
    end

    def read_published_table_units
      key = TYPE_TO_EXTRACTOR_KEY.fetch(:database_table).to_s
      directory = IndexFile.directory(payload_dir, key)
      return nil unless directory

      directory.children.sort.filter_map do |file|
        next unless file.extname == '.json' && file.basename.to_s != '_index.json'

        relative = File.join(key, file.basename.to_s)
        Woods::IndexFile.parse_json(IndexFile.read(payload_dir, relative), relative, expect: Hash)
      end
    rescue JSON::ParserError, SystemCallError, EncodingError, IndexFile::Refused
      nil
    end

    # Re-extract the models whose table edge no longer matches the live
    # schema: a loaded model whose table was just created, dropped or moved
    # to a qualified identifier. A model's columns and schema header move
    # with the same event, so the whole unit is re-derived.
    #
    # Only models whose edge disagrees are touched. Re-running every model
    # with the tables would make each `app/models` edit cost a full model
    # extraction.
    #
    # @param affected_types [Set<Symbol>]
    # @return [Set<String>] identifiers re-extracted
    def reconcile_model_table_edges(affected_types)
      extractor = extractor_for(:models)
      return Set.new unless extractor.respond_to?(:discoverable_classes)

      catalog = Extractors::TableCatalog.from_runtime
      classes = extractor.discoverable_classes.to_h { |klass| [klass.name, klass] }
      touched = @dependency_graph.units_of_type(:model).sort.each_with_object(Set.new) do |identifier, moved|
        klass = classes[identifier]
        next unless klass

        current = @dependency_graph.dependencies_of(identifier, via: :table, type: :model).sort
        next if current == Array(catalog.for_model(klass)&.identifier)

        moved.add(identifier) if re_extract_unit_of_type(identifier, :model, affected_types)
      end
      Rails.logger.info "[Woods] Model table edges reconciled: #{touched.size} model(s) re-extracted"
      touched
    end

    # Replace every unit an extractor owns with a fresh extraction.
    #
    # Units of the extractor's types that the fresh run no longer produces are
    # removed, which is what makes this a replacement rather than an upsert —
    # subject to the same eager-load gate the reconciler applies, see
    # {#remove_replaced_units}.
    #
    # A re-run that raises before mutation retains the previous units and
    # records a failed consumer. The batch guard then refuses publication even
    # if another extractor succeeded, so callers can retry the complete batch.
    # Failures AFTER replacement starts mutating state abort immediately:
    # {#register_and_write} registers the graph node before writing the unit
    # file, and {#remove_unit_of_type} rm_f's
    # the file before dropping the graph node, so a raise in either window
    # leaves the graph and the payload directory disagreeing. Swallowed, the run
    # went on to publish a generation whose dependency_graph.json held nodes
    # with no unit file — `dependencies`/`dependents` reported `found: true`
    # while lookup returned nil. The counter from {#note_wholesale_mutation}
    # turns any such failure into a re-raise: the run aborts before
    # {#publish_generation}, and the preceding generation stays resolved, the
    # same posture the flow family takes on the full path.
    #
    # Two counter rules make that decision sound. The marker is placed BEFORE
    # each mutation, because registration itself can fail mid-mutation (a
    # malformed dependency raises after the node is inserted) and a rm_f can
    # fail part-way; a marker placed after the fact would miss the window it
    # exists for, at the cost of a conservative abort when the marked mutation
    # then fails before changing anything. And the counter is reset BEFORE
    # `extract_all`, not after: {#register_and_write} is shared with the
    # reconcile paths that run earlier in the same pass, and one of those
    # leaving the counter positive must not misreport a later, mutation-free
    # failure as a half-written replacement. Only the current key's wholesale
    # pass contributes to the immediate-abort decision; either failure still
    # prevents the batch from publishing.
    #
    # @param key [Symbol] extractor key
    # @param affected_types [Set<Symbol>]
    # @return [Set<String>] identifiers written or removed
    # @raise [Woods::ExtractionError] when the replacement failed after
    #   mutating durable state
    def replace_type_wholesale(key, affected_types)
      return @library_replacement_touched if key == :libs && @library_replacement_touched

      extractor = extractor_for(key)
      if extractor.nil?
        source_consumer_failed?(key, extractor)
        return Set.new
      end
      return Set.new unless extractor.respond_to?(:extract_all)

      @wholesale_mutations = 0
      result = checked_extraction(key, extractor) { extractor.extract_all }
      return Set.new if SourceInputs::ConsumerErrors.failed?(extractor)

      units = authoritative_module_units(deduplicate_type_units(key, Array(result).compact))
      Rails.logger.info "[Woods] Re-ran #{key} wholesale: #{units.size} units"

      touched = with_replacement_ownership(key) { register_and_write(key, units, affected_types) }
      touched.merge(remove_replaced_units(key, units, affected_types))
      consume_module_aware_refresh(key, units) unless source_consumer_failed?(key, extractor)
      @library_replacement_touched = touched if key == :libs
      touched
    rescue IdentityCollisionError
      raise
    rescue StandardError => e
      if @wholesale_mutations.to_i.positive?
        raise Woods::ExtractionError, <<~MSG.tr("\n", ' ').strip, cause: IndexFile.failure_cause(e)
          Wholesale re-run of #{key} failed after this run had already
          registered, written, or removed #{@wholesale_mutations} unit
          artifact(s) (#{IndexFile.failure_summary(e)}). Continuing would publish a
          generation whose dependency graph disagrees with the unit files on
          disk, so the run aborts before publication and the previous
          generation stays resolved.
        MSG
      end

      (@failed_consumers ||= Set.new).add(key)
      @source_inputs&.unverified("extractor:#{key}")
      Rails.logger.error "[Woods] Wholesale re-run of #{key} failed: #{IndexFile.failure_detail(e)}"
      Set.new
    end

    # Record that the in-flight wholesale replacement is about to mutate state
    # a published generation would carry: a graph registration, a unit-file
    # write, or a unit-file removal. Callers mark BEFORE mutating — register
    # itself can raise mid-mutation (a malformed dependency raises after the
    # node is inserted), so a marker placed after the fact can miss the very
    # window it exists for. The cost is a conservative abort when the marked
    # mutation then fails before changing anything; that direction is safe.
    # {#replace_type_wholesale} resets the counter to 0 before `extract_all` —
    # so only the current key's wholesale pass contributes, never the earlier
    # reconcile passes that share {#register_and_write} — and re-raises from
    # its rescue when the count is non-zero. Increments from non-wholesale
    # callers of {#register_and_write} are inert outside that window: nothing
    # reads the counter between resets.
    #
    # @return [void]
    def note_wholesale_mutation
      @wholesale_mutations = @wholesale_mutations.to_i + 1
    end

    # The removal half of a wholesale replacement: drop every unit of `key`'s
    # types that the fresh run no longer produced.
    #
    # Gated exactly the way {#stale_class_based_units} is, and for the same
    # reason (#198): for the extractors in {CLASS_BASED_DISCOVERY},
    # `extract_all` is `discoverable_classes.map { ... }` — a function of the
    # runtime descendants — so on the documented NameError-fallback boot the
    # fresh set is known-partial and "absent from it" does not mean "deleted".
    # The reconciler's gate ("the whole safety argument") never protected this
    # path, and {ROUTE_CONSUMER_EXTRACTORS} routes four descendants-discovered
    # types through here on *every* routes change — so one routes edit on a
    # fallback boot mass-deleted most controller units. Registration above is
    # not gated: additions are safe against a partial set (the same asymmetry
    # {#reconcile_class_based_types} relies on); only removal needs the
    # complete one.
    #
    # File-derived whole-app types (routes, view_templates, events, ...) keep
    # unconditional removal — their `extract_all` globs files or introspects
    # structures that do not depend on eager loading, so their fresh set is
    # authoritative on any boot.
    #
    # The skip is warned, not silent: until a run with a clean boot removes
    # them, the type may hold stale units, and an operator chasing a ghost
    # unit needs to know which run declined to delete it and why.
    #
    # `fresh` is computed PER unit_type, not once for the whole extractor key
    # (#225). An identifier is not unique across types — a Scenic view and a
    # factory can both be named `reports` — so a single identifier-level
    # `fresh` set let a factories re-run's `database_view` deletion pass see
    # the surviving `factories` identifier as "still fresh" and skip removing
    # nothing, then later delete both nodes anyway once `remove_unit` was
    # called without `type:` (the same call also had to be fixed — see
    # below). A per-type set also covers a unit reclassified between two
    # types this same key owns (GraphQL's four): the old type's identifier is
    # absent from ITS OWN fresh set even though the identifier as a whole is
    # still "fresh" under the new type, so the stale old-type node is
    # correctly dropped instead of surviving because the identifier still
    # exists somewhere in the extractor's output.
    #
    # `remove_unit` is called WITH `type: unit_type` for the same reason:
    # `DependencyGraph#remove`'s own doc warns that a typeless removal fans
    # over every type registered under the identifier, so calling it here
    # without `type:` deleted the sibling type's node and JSON file too —
    # reproduced live as a factories re-run deleting a same-named Scenic-view
    # unit.
    #
    # @param key [Symbol] extractor key
    # @param units [Array<ExtractedUnit>] the fresh extraction
    # @param affected_types [Set<Symbol>]
    # @return [Set<String>] identifiers removed
    def remove_replaced_units(key, units, affected_types)
      unless replacement_discovery_complete?(key)
        Rails.logger.warn(
          "[Woods] Skipping stale-unit removal for #{key}: the eager load was incomplete, " \
          'so its discovery set is known-partial — the type may hold stale units until a clean boot'
        )
        return Set.new
      end

      EXTRACTOR_KEY_TO_TYPES.fetch(key, []).each_with_object(Set.new) do |unit_type, removed|
        fresh = units.select { |u| u.type == unit_type }.to_set(&:identifier)
        (@dependency_graph.units_of_type(unit_type) - fresh.to_a).each do |stale|
          next if retain_partial_module?(stale, unit_type)

          removed.add(stale) if remove_unit(stale, affected_types, type: unit_type)
        end
      end
    end

    # Prune units whose source file no longer exists (#164 gap 2).
    #
    # Two inputs, with deliberately different authority:
    #
    # * **The change set.** A path the caller reports as changed which is no
    #   longer on disk is authoritative — every unit the graph attributes to
    #   it goes, whatever its type. This is the path that handles a deleted
    #   model or controller, and the old side of a rename (git's
    #   `--no-renames` semantics).
    # * **A sweep** over registered paths, for callers whose change set is
    #   incomplete: a git diff that omits deletions, a watcher that missed an
    #   unlink, a branch switch. The sweep is a heuristic, so it is bounded
    #   twice — see {#sweep_candidates} and the class-based exclusion below.
    #
    # Only paths under `Rails.root` are considered either way. Framework
    # units point at gem paths, and an index restored from a CI artifact can
    # carry paths produced under a different root; neither is a deletion.
    #
    # @param change_set [ChangeSet]
    # @param affected_types [Set<Symbol>]
    # @return [Set<String>] identifiers removed
    def prune_vanished_units(change_set, affected_types)
      removed = prune_paths(change_set.missing_paths, affected_types, class_based: true)
      removed.merge(prune_paths(sweep_candidates(change_set), affected_types, class_based: false))

      Rails.logger.info "[Woods] Pruned #{removed.size} unit(s) whose source file is gone" if removed.any?
      removed
    end

    # Registered paths that have vanished and that the sweep is allowed to act
    # on: under Rails.root, gone from disk, and claimed by a file dispatch
    # rule.
    #
    # The file-rule bound exists because some units point at a *nominal* path
    # rather than a source file — `BehavioralProfile` names
    # `config/application.rb`, which no rule claims — and sweeping those would
    # delete units a full extraction still produces.
    #
    # @param change_set [ChangeSet]
    # @return [Array<String>] absolute paths
    def sweep_candidates(change_set)
      root_prefix = "#{Rails.root}/"
      dispatcher = PathDispatcher.new
      already_named = change_set.missing_paths.to_set

      @dependency_graph.registered_paths.reject do |path|
        already_named.include?(path) ||
          !path.to_s.start_with?(root_prefix) ||
          File.exist?(path) ||
          dispatcher.file_rules_for(change_set.relativize(path)).empty?
      end
    end

    # Remove every unit the graph attributes to each of `paths`.
    #
    # @param paths [Enumerable<String>] absolute paths believed to be gone
    # @param affected_types [Set<Symbol>]
    # @param class_based [Boolean] whether class-based units may be pruned
    # @return [Set<String>] identifiers removed
    def prune_paths(paths, affected_types, class_based:)
      root_prefix = "#{Rails.root}/"

      paths.each_with_object(Set.new) do |path, removed|
        next unless path.to_s.start_with?(root_prefix)
        next if File.exist?(path)

        @dependency_graph.units_for_path(path).each do |identifier, type|
          next if !class_based && convention_path_unit?(type)
          next if aliased_document_retained?(identifier, type, path, removed, affected_types)
          next if sidecar_of_surviving_component?(identifier, type, path)

          removed.add(identifier) if remove_unit(identifier, affected_types, type: type)
        end
        @source_inputs&.consume_deleted(path)
      end
    end

    # A deleted sidecar template is not the end of its view component: the
    # component's Ruby file still defines it. The template is registered under
    # the component, so a path-keyed prune would otherwise find the component.
    # Hybrid discovery re-extracts the component without the template.
    #
    # @return [Boolean]
    def sidecar_of_surviving_component?(identifier, type, vanished)
      return false unless type == :view_component

      primary = @dependency_graph.node(identifier, type: type)&.dig(:file_path)
      !primary.nil? && primary != vanished && File.exist?(primary)
    end

    # Does this unit's `file_path` name a *convention* that need not exist?
    #
    # The sweep deletes units whose file is gone, which is wrong for anything
    # that derives its path from a constant name rather than from a file it was
    # read out of. Class-based types have always been excluded for that reason.
    #
    # Today the predicate keys on {CLASS_BASED} and nothing else (L4): the six
    # class-based families — models, controllers, components, view components,
    # mailers, channels. GRAPHQL_TYPES are deliberately NOT spared. An earlier
    # version of this comment narrated GraphQL units being spared through a
    # `source_file_for_class` convention-path fallback, but that fallback now
    # returns nil rather than fabricating a convention path
    # (`graphql_extractor.rb`), a runtime-defined GraphQL unit registers no
    # path at all ({DependencyGraph#register} skips nil), and the static file
    # pass records the real file it read — so the sweep's own bounds decide,
    # and this predicate has no say in GraphQL either way.
    #
    # The original case: on Rails < 7.1 `ActiveRecord::SchemaMigration` and
    # `InternalMetadata` are real `ActiveRecord::Base` descendants a full
    # extraction emits with `app/models/active_record/schema_migration.rb` as
    # their path — a file no application has, and one the PORO rule *does*
    # claim, so the sweep's file-rule bound doesn't cover it and this check has
    # to. Deleting such a unit requires the caller to name the path; the sweep
    # never infers it.
    #
    # KNOWN COST (B-070 / #171): this keys on unit *type*, but the property is
    # per-unit — CLASS_BASED is also true of units whose recorded path has
    # since been moved elsewhere, which is exactly the move shape
    # {#readdable_pruned_classes} exists to re-add in the same run. For
    # deletions the cost stays: a class-based unit whose file is gone survives
    # an unnamed-path sweep. Named-path deletion still works, so
    # `woods:incremental` on a git diff is unaffected; the exposed caller is the
    # daemon's catch-up, which runs an empty change set precisely because
    # deletions leave no mtime.
    #
    # Two obvious fixes were tried and **both are wrong** — do not re-attempt
    # them without reading this:
    #
    # 1. *Compare the recorded path against the convention path derived from the
    #    constant.* `Types::ForgottenType` conventionally lives at
    #    `app/graphql/types/forgotten_type.rb`, which IS its convention path — so
    #    a conventionally-named file-defined type is indistinguishable from a
    #    runtime-defined one, and the common case stays spared. Disproven by
    #    `spec/integration/incremental_equivalence_spec.rb`'s pending example.
    # 2. *Let the sweep prune GraphQL and rely on the reconciler's addition half
    #    to re-add whatever the schema still holds.* This is what `except: pruned`
    #    exists to prevent (see the comment at its call site): without a reload a
    #    constant outlives its deleted file, and the re-add resurrects the deleted
    #    unit against a path that no longer exists — permanently, since the sweep
    #    then spares it.
    #
    # What would actually work is provenance: record at extraction time whether a
    # source file existed for the unit and spare only the units that never had
    # one. That needs the graph node to carry the flag, so it is a serialization
    # change rather than a predicate tweak.
    #
    # @param type [Symbol, nil] the unit type the caller is about to remove
    # @return [Boolean]
    def convention_path_unit?(type)
      CLASS_BASED.key?(type)
    end

    # Register a batch of freshly-extracted units and write their JSON.
    #
    # Registration happens BEFORE path normalization — the graph's file map
    # stores absolute paths (that is what changed files are matched against),
    # exactly as full extraction registers in Phase 1 and only normalizes in
    # Phase 4.5. Unit JSON carries the relative path.
    #
    # @param extractor_key [Symbol]
    # @param units [Array<ExtractedUnit>]
    # @param affected_types [Set<Symbol>]
    # @return [Set<String>] identifiers written
    def register_and_write(extractor_key, units, affected_types)
      units = authoritative_module_units(deduplicate_type_units(extractor_key, Array(units).compact))
      return Set.new if units.empty?

      verify_identity_claims!(units)
      withdraw_previous_graphql_kinds(units, affected_types) if extractor_key == :graphql
      type_dir = payload_dir.join(extractor_key.to_s)
      FileUtils.mkdir_p(type_dir)

      units.each_with_object(Set.new) do |unit, written|
        annotate_package(unit)
        ContainerAttribution.annotate(unit)
        SourceSize.record(unit, root: Rails.root.to_s)
        unless source_consumer_failed?(extractor_key)
          SourceContributors.paths(unit).each { |path| @source_inputs&.consume_unit(extractor_key, path) }
        end
        (@source_reference_refreshed ||= Set.new).add([unit.type.to_s, unit.identifier])
        # Before the unchanged check: the unit on disk carries its map, and
        # the map depends on the file as it is now, not only on the unit.
        SourceLineMap.record(unit, root: Rails.root.to_s)
        next if unchanged_registered_unit?(type_dir, unit)

        # After it: these three walk the source with Prism and derive only
        # from what the check already compared, so an unchanged unit keeps
        # the tables its published JSON carries.
        MethodTable.record(unit)
        CallbackSites.record(unit)
        Extractors::TestExamples.record(unit)

        affected_types&.add(extractor_key)
        mark_dependents_dirty(unit.identifier)
        # Marked BEFORE registration: DependencyGraph#register inserts the
        # node before it iterates the unit's dependencies, so a malformed
        # dependency raises with the graph already mutated — a marker placed
        # after the call would never run, and the phantom would ship. The
        # cost of this ordering is a conservative abort when registration
        # fails before mutating anything; that is the safe direction to err
        # in. See {#note_wholesale_mutation}.
        note_wholesale_mutation
        @dependency_graph.register(unit)
        mark_dependents_dirty(unit.identifier)

        unit.file_path = normalize_file_path(unit.file_path)
        # Keyed by relative path, which is how GitCapture#file_facts keys its result.
        (@incremental_written ||= {})[unit.identifier] = unit.file_path

        write_unit_file(type_dir.join(collision_safe_filename(unit.identifier)), unit)
        written.add(unit.identifier)
      end
    end

    # Only an identical extraction permits skipping graph and enrichment work:
    # the published unit and the fresh one agree in {ExtractedForm}, which
    # leaves out what the second pass adds after registration (`dependents`,
    # Git facts, source-reference edges and spans). A fresh unit carries none of those,
    # so compared whole it never matched a published unit that had even one
    # dependent. Changed source, metadata or extractor edges keep the ordinary
    # registration path; identity checks already ran.
    #
    # The comparison is in {ExtractedForm.before_tables}: the method table,
    # test examples and declaration sites are derived from what that form
    # holds, so the fresh unit need not carry them yet.
    #
    # A controller's `metadata.flow_paths` is left out too when the run's
    # flow refresh reconciles it ({#flow_annotation_reconciled?}). The fresh
    # unit never carries it at this point, so keeping it in made every
    # flow-bearing controller in the radius look changed (#994). A retained
    # controller is handed to the flow refresh instead, which reassembles or
    # carries its flows and rewrites the unit only if the annotation differs.
    def unchanged_registered_unit?(type_dir, unit)
      return false unless @dependency_graph.node(unit.identifier, type: unit.type)

      reconciled = flow_annotation_reconciled?(unit)
      normalized = unit.dup
      normalized.file_path = normalize_file_path(unit.file_path)
      fresh = extracted_form_for_comparison(JSON.parse(JSON.generate(normalized.to_h)), reconciled)
      path = type_dir.join(collision_safe_filename(unit.identifier))
      return false unless fresh == published_extracted_form(path, unit, reconciled: reconciled)

      retain_unit(unit)
      (@flow_retained_controllers ||= Set.new).add(unit.identifier) if reconciled
      true
    end

    # Whether the run's flow refresh owns this unit's flow annotation, so the
    # unchanged check may leave it out. True only for a controller, with flow
    # precomputation on and a published flow family for the refresh to
    # reconcile against ({#refresh_incremental_flows} skips without one).
    # Anything else keeps the annotation in the comparison, as before #994.
    #
    # @param unit [ExtractedUnit]
    # @return [Boolean]
    def flow_annotation_reconciled?(unit)
      return false unless unit.type.to_s == 'controller' && Woods.configuration.precompute_flows

      @flow_family_published = flow_family_present? if @flow_family_published.nil?
      @flow_family_published
    end

    # @param data [Hash] string-keyed unit JSON
    # @param reconciled [Boolean] from {#flow_annotation_reconciled?}
    # @param reference_edges [Array<Hash>]
    # @return [String, nil] {ExtractedForm.before_tables}, without the flow
    #   annotation when the flow refresh reconciles it
    def extracted_form_for_comparison(data, reconciled, reference_edges: [])
      data = ExtractedForm.without_flow_annotation(data) if reconciled
      ExtractedForm.before_tables(data, reference_edges: reference_edges)
    end

    # @param path [Pathname, String] a path built under {#payload_dir}
    # @return [String] the path relative to it, for {IndexFile}
    def payload_relative(path)
      Pathname.new(path.to_s).relative_path_from(Pathname.new(payload_dir.to_s)).to_s
    end

    # @return [String, nil] the published unit's {ExtractedForm.before_tables};
    #   nil when the file is missing, unreadable, or disagrees with its
    #   reference ownership
    def published_extracted_form(path, unit, reconciled: false)
      text = IndexFile.read_if_present(payload_dir, payload_relative(path))
      return nil unless text

      key = [unit.type.to_s, unit.identifier]
      published = Woods::IndexFile.parse_json(text, payload_relative(path), expect: Hash)
      extracted_form_for_comparison(published, reconciled, reference_edges: reference_additions[key])
    rescue StandardError
      nil
    end

    # Edges the previous source-reference pass added, by typed identity.
    #
    # @return [Hash{Array(String, String) => Array<Hash>}]
    def reference_additions
      @reference_additions ||= Array(@source_reference_baseline&.fetch('owners', nil)).to_h do |owner|
        [owner.values_at('type', 'identifier'), owner['added'] || []]
      end
    end

    # A unit re-extracted to the same extracted form keeps its published
    # JSON. Its Git facts can still have moved when its own source is part of
    # this change (a commit that edits the file without altering the unit), so
    # those are rechecked in the second pass. A targeted refresh has no change
    # set and rechecks every retained unit.
    #
    # @param unit [ExtractedUnit]
    # @return [void]
    def retain_unit(unit)
      (@retained_units ||= Set.new).add([unit.type.to_s, unit.identifier])
      changed = @changed_source_paths
      return unless changed.nil? || SourceContributors.paths(unit).any? { |path| changed.include?(path.to_s) }

      git_capture.request_recheck(unit.identifier)
    end

    # GraphQL kinds share a payload filename. Validate retained source ownership
    # for the whole batch, then remove old kinds before any replacement write.
    # This covers discovery, changed-file dispatch, and targeted refresh alike.
    def withdraw_previous_graphql_kinds(units, affected_types)
      replacements = units.flat_map do |unit|
        current = identity_source(unit.file_path)
        GRAPHQL_TYPES.each do |type|
          key = [type, unit.identifier]
          next unless @identity_claims.key?(key) && @identity_claims[key] != current

          reject_identity_collision!(unit, @identity_claims[key])
        end
        previous = (@dependency_graph.node_types(unit.identifier) & GRAPHQL_TYPES) - [unit.type]
        previous.map do |type|
          prior = identity_source(@dependency_graph.node(unit.identifier, type: type)[:file_path])
          unless Array(@authoritative_replacement_types).include?(unit.type) ||
                 prior == current || confirmed_source_move?(prior, current)
            reject_identity_collision!(unit, prior)
          end
          [unit.identifier, type]
        end
      end
      if replacements.any? && !@eager_load_complete
        (@failed_consumers ||= Set.new).add(:graphql)
        raise Woods::ExtractionError,
              'GraphQL classification changed during an incomplete eager load; retry after a complete application boot'
      end

      replacements.each { |identifier, type| remove_unit(identifier, affected_types, type: type) }
    end

    # Remove a unit from the graph and delete its JSON from the index.
    #
    # Callers that know which type they mean must say so. An identifier can
    # name units of several types (a Scenic view `reports` and a factory
    # `reports`), each with its own `<extractor_key>/<identifier>.json`, and
    # removing the identifier wholesale takes the sibling with it.
    #
    # @param identifier [String]
    # @param affected_types [Set<Symbol>]
    # @param type [Symbol, nil] remove only this type; without it, every type
    #   registered under the identifier
    # @return [String, nil] the identifier when it existed and was removed
    def remove_unit(identifier, affected_types, type: nil)
      types = type ? [type] : @dependency_graph.node_types(identifier)
      types = types.select { |t| @dependency_graph.node(identifier, type: t) }
      return nil if types.empty?

      # Before the removals: this reads the identifier's forward edges, which
      # go with the nodes.
      mark_dependents_dirty(identifier)

      types.each { |t| remove_unit_of_type(identifier, t, affected_types) }
      Rails.logger.debug { "[Woods] Removed #{identifier}" }
      identifier
    end

    # @param identifier [String]
    # @param type [Symbol]
    # @param affected_types [Set<Symbol>]
    # @return [void]
    def remove_unit_of_type(identifier, type, affected_types)
      extractor_key = TYPE_TO_EXTRACTOR_KEY[type]

      if extractor_key
        affected_types&.add(extractor_key)
        path = writable_payload_directory(extractor_key.to_s, create: false).join(collision_safe_filename(identifier))
        # Marked BEFORE the removal, same ordering as the write half: a
        # rm_f that fails part-way (or a failure immediately after it) must
        # not leave the counter at zero while the file is already gone. See
        # {#note_wholesale_mutation}.
        note_wholesale_mutation
        FileUtils.rm_f(path)
      end

      @dependency_graph.remove(identifier, type: type)
    end

    # Record that a unit's edges changed, so every target it points at (and
    # the unit itself) has its `dependents` list rewritten at the end of the
    # run.
    #
    # @param identifier [String]
    # @return [void]
    def mark_dependents_dirty(identifier)
      @dependents_dirty ||= Set.new
      @dependents_dirty.add(identifier)
      @dependency_graph.dependencies_of(identifier).each { |target| @dependents_dirty.add(target) }
    end

    # Second pass over the unit JSON an incremental run touched, mirroring the
    # two full-extraction phases that operate on already-extracted units:
    # {#resolve_dependents} (Phase 2) and {#enrich_with_git_data} (Phase 4).
    #
    # Both were full-extraction-only, so incremental runs left `dependents`
    # and `metadata.git` frozen at whatever the last full run wrote —
    # divergence that compounds run over run in an incremental CI chain.
    #
    # Retained units ({#retain_unit}) join the Git half only. One whose Git
    # facts moved is reported back, because nothing else marks it touched.
    #
    # @param affected_types [Set<Symbol>]
    # @return [Set<String>] retained identifiers whose Git facts were rewritten
    def finalize_incremental_unit_json(affected_types)
      dependents_dirty = @dependents_dirty || Set.new
      rechecked = git_capture.rechecks - (@incremental_written || {}).keys
      git_dirty = (@incremental_written || {}).keys.to_set | rechecked
      git_data = profile_phase('git enrichment') { incremental_git_data(git_dirty.to_a) }

      profile_phase('unit finalization') do
        (dependents_dirty | git_dirty).each_with_object(Set.new) do |identifier, moved|
          if rechecked.include?(identifier) && !dependents_dirty.include?(identifier)
            moved.add(identifier) if refresh_retained_git(identifier, affected_types, git_data).positive?
          else
            rewrite_unit_json(identifier, affected_types, refresh_dependents: dependents_dirty.include?(identifier),
                                                          git_data: git_dirty.include?(identifier) ? git_data : nil)
          end
        end
      end
    end

    # Read one unit's JSON, apply the second-pass patches, and write it back
    # only if something actually changed.
    #
    # @param identifier [String]
    # @param affected_types [Set<Symbol>]
    # @param refresh_dependents [Boolean]
    # @param git_data [Hash{String => Hash}, nil] batch git data keyed by
    #   relative path (per {Extraction::GitCapture#file_facts}), or nil when this identifier
    #   isn't git-dirty this run
    # @return [void]
    def rewrite_unit_json(identifier, affected_types, refresh_dependents:, git_data:)
      @dependency_graph.node_types(identifier).each do |type|
        rewrite_unit_json_of_type(identifier, type, affected_types,
                                  refresh_dependents: refresh_dependents, git_data: git_data)
      end
    end

    # The Git half of {#rewrite_unit_json} for a retained unit ({#retain_unit}).
    #
    # @param identifier [String]
    # @param affected_types [Set<Symbol>]
    # @param git_data [Hash{String => Hash}]
    # @return [Integer] how many of the identifier's unit files were rewritten
    def refresh_retained_git(identifier, affected_types, git_data)
      @dependency_graph.node_types(identifier).count do |type|
        rewrite_unit_json_of_type(identifier, type, affected_types, refresh_dependents: false, git_data: git_data)
      end
    end

    # One (identifier, type) pair's JSON. The `dependents` list is a property
    # of the identifier, not of the type, so every file the identifier owns
    # gets the same refreshed list — which is what a full extraction writes.
    #
    # Git metadata is NOT a property of the identifier (#225): a colliding
    # identifier's types each have their own `file_path` (a Scenic view and a
    # factory both named `reports` live in different files with different
    # histories), so this resolves git data against THIS type's own node
    # rather than a single pre-resolved hash shared across every type — the
    # previous shape let one type's commit history land in every colliding
    # type's `metadata.git`, keyed by whichever type {#register_and_write}
    # happened to touch last for that identifier.
    #
    # @param identifier [String]
    # @param type [Symbol]
    # @param affected_types [Set<Symbol>]
    # @param refresh_dependents [Boolean]
    # @param git_data [Hash{String => Hash}, nil]
    # @return [Boolean] whether the unit file was rewritten
    def rewrite_unit_json_of_type(identifier, type, affected_types, refresh_dependents:, git_data:)
      extractor_key = TYPE_TO_EXTRACTOR_KEY[type]
      return false unless extractor_key

      path = payload_dir.join(extractor_key.to_s, collision_safe_filename(identifier))
      text = IndexFile.read_if_present(payload_dir, File.join(extractor_key.to_s, path.basename.to_s))
      return false unless text

      data = Woods::IndexFile.parse_json(text, File.join(extractor_key.to_s, path.basename.to_s), expect: Hash)
      # Serialized comparison, not `data.dup`: the git patch mutates the
      # nested metadata hash in place, which a shallow copy would follow.
      before = JSON.generate(data)

      if refresh_dependents
        detail = @dependency_graph.dependents_detail(identifier)
        data['dependents'] = detail.map do |d|
          { 'type' => d[:type].to_s, 'identifier' => d[:identifier], 'via' => d[:via]&.to_s }
        end
      end

      git = git_data && git_for_type(identifier, type, git_data)
      if git_data && !git_data.empty? && SourceContributors.multiple?(data)
        SourceContributors.annotate_git(data, git_data)
        sources = SourceContributors.git_source_count(data)
        @dependency_graph.annotate(identifier, type: type, commit_count: nil, change_frequency: nil,
                                               git_sources: sources)
        git_capture.note_refreshed(identifier, type) if sources.positive?
      elsif git
        (data['metadata'] ||= {})['git'] = JSON.parse(JSON.generate(git))
        annotate_node_from_git(identifier, type, git)
        git_capture.note_refreshed(identifier, type)
      end

      return false if JSON.generate(data) == before

      AtomicFile.write(path, json_serialize(data), durable: payload_writes_durable?)
      affected_types&.add(extractor_key)
      true
    rescue JSON::ParserError => e
      Rails.logger.warn "[Woods] Could not finalize #{payload_relative(path)}: #{e.class}"
      false
    end

    # This (identifier, type) pair's own git data, looked up by its own
    # `file_path` rather than by identifier — see {#rewrite_unit_json_of_type}.
    #
    # @param identifier [String]
    # @param type [Symbol]
    # @param git_data [Hash{String => Hash}] keyed by relative path
    # @return [Hash, nil]
    def git_for_type(identifier, type, git_data)
      node = @dependency_graph.node(identifier, type: type)
      return nil unless node && node[:file_path]

      git_data[normalize_file_path(node[:file_path])]
    end

    # Mirror of {#annotate_graph_with_git_data} for one incrementally
    # patched unit. Git data arrives symbol-keyed from
    # {Extraction::GitCapture#file_facts} and string-keyed when a caller hands
    # in parsed JSON; both are accepted.
    #
    # Unlike {#annotate_graph_with_git_data}, a missing key is never forwarded
    # as an explicit `nil`: {DependencyGraph#annotate} treats `nil` as
    # "clear this attribute", and this batch's git data can be missing one of
    # the two keys without meaning the other's last-known value is gone.
    #
    # @param identifier [String]
    # @param type [Symbol]
    # @param git [Hash]
    # @return [void]
    def annotate_node_from_git(identifier, type, git)
      attributes = {
        commit_count: git[:commit_count] || git['commit_count'],
        change_frequency: git[:change_frequency] || git['change_frequency']
      }.compact
      return if attributes.empty?

      @dependency_graph.annotate(identifier, type: type, **attributes)
    end

    # Batch-fetch git metadata for the units written by this run, in a single
    # history walk, keyed by Rails.root-relative path the way
    # {Extraction::GitCapture#file_facts} returns it.
    #
    # @param identifiers [Array<String>]
    # @return [Hash{String => Hash}]
    def incremental_git_data(identifiers)
      join_git_warm_thread!
      return {} if identifiers.empty? || !git_available?

      root = "#{Rails.root}/"
      paths = identifiers.flat_map do |identifier|
        @dependency_graph.nodes_for(identifier).flat_map do |node|
          next [] if %i[rails_source gem_source].include?(node[:type])

          (node[:source_paths] || Array(node[:file_path])).select { |path| git_enrichable_path?(path, root) }
        end
      end

      git_capture.file_facts(paths.uniq)
    rescue StandardError => e
      Rails.logger.warn "[Woods] Incremental git enrichment failed: #{IndexFile.failure_detail(e)}"
      {}
    end

    # Re-extract a single known unit, identified by its graph node.
    #
    # Used for the transitive half of the blast radius — units whose own file
    # did not change but which depend on something that did. Files that *did*
    # change go through {#reconcile_changed_paths} instead, which reconciles
    # the whole path rather than one identifier.
    #
    # @param unit_id [String]
    # @param affected_types [Set<Symbol>, nil]
    # @return [String, nil] the identifier when it was re-extracted and written
    def re_extract_unit(unit_id, affected_types: nil)
      # Framework source only changes on version updates
      if unit_id.start_with?('rails/') || unit_id.start_with?('gems/')
        Rails.logger.debug { "[Woods] Skipping framework re-extraction for #{unit_id}" }
        return nil
      end

      # An identifier can name units of several types, each with its own
      # extractor and its own file; re-extracting one and calling it done would
      # leave the others frozen at the pre-change extraction.
      types = @dependency_graph.node_types(unit_id)
      return nil if types.empty?

      re_extracted = types.count { |type| re_extract_unit_of_type(unit_id, type, affected_types) }
      return nil if re_extracted.zero?

      Rails.logger.info "[Woods] Re-extracted #{unit_id}"
      unit_id
    end

    # @param unit_id [String]
    # @param type [Symbol]
    # @param affected_types [Set<Symbol>, nil]
    # @return [String, nil] the identifier when this type was re-extracted and written
    def re_extract_unit_of_type(unit_id, type, affected_types)
      if type == :lib
        touched = replace_type_wholesale(:libs, affected_types)
        return touched.include?(unit_id) ? unit_id : nil
      end

      node = @dependency_graph.node(unit_id, type: type)
      file_path = node && node[:file_path]

      # A vanished file is not re-extractable; {#prune_vanished_units} owns it.
      return nil unless file_path && File.exist?(file_path)

      extractor_key = TYPE_TO_EXTRACTOR_KEY[type]
      return nil unless extractor_key
      return nil if @hybrid_discovery_keys&.include?(extractor_key)

      extractor = extractor_for(extractor_key)
      if extractor.nil?
        source_consumer_failed?(extractor_key, extractor)
        return nil
      end

      # File-based extractors can return several units from one file;
      # class-based extractors return one.
      result = checked_extraction(extractor_key, extractor) do
        re_extracted_units(extractor, type, unit_id, file_path, extractor_key)
      end
      units = Array(result).compact
      return nil if units.empty?

      written = register_and_write(extractor_key, units, affected_types)
      unit_id if written.include?(unit_id)
    end

    # Dispatch one re-extraction to the right extractor entry point.
    #
    # @return [ExtractedUnit, Array<ExtractedUnit>, nil]
    def re_extracted_units(extractor, type, unit_id, file_path, extractor_key)
      if type == :configuration && unit_id == 'BehavioralProfile'
        extractor.extract_behavioral_profile
      elsif (method = CLASS_BASED[type])
        klass = constant_for_identifier(unit_id)
        klass && extractor.public_send(method, klass)
      elsif runtime_model_mixin_file?(extractor, type, file_path)
        extractor.extract_model_mixin_file(file_path)
      elsif (method = FILE_BASED[type])
        units = Array(extract_file_based_unit(extractor, method, file_path, extractor_key)).compact
        return units unless CLASS_DISCOVERED_FALLBACK.key?(type)
        return units if units.any? { |unit| unit.identifier == unit_id }

        re_extract_by_class(extractor, type, unit_id)
      elsif GRAPHQL_TYPES.include?(type)
        extractor.extract_graphql_file(file_path)
      end
    end

    # Re-extract a unit the full path discovered by class, not by file.
    #
    # Jobs are found two ways ({Extractors::JobExtractor#extract_all}): a scan
    # of the job directories, then a descendant walk for every job class the
    # scan did not name. A class-discovered job can live in a file whose
    # governed constant is not the job — a job nested inside a model — so
    # re-deriving it from that file names the enclosing class instead, and
    # registered a second job unit under the PORO's identifier that no full
    # extraction emits: the wrapper-naming collision, reached incrementally.
    # When the file entry point does not reproduce the unit, the full path
    # found it by class; do the same, and register nothing the file scan
    # would not have produced there either.
    #
    # Only a class the extractor itself would discover qualifies. A stale
    # pre-2.0 wrapper identifier can still constantize (to the wrapper class),
    # and re-extracting *that* by class would pin the stale unit with fresh
    # metadata; it stays as it is until a full extraction replaces it.
    #
    # @return [ExtractedUnit, nil]
    def re_extract_by_class(extractor, type, unit_id)
      klass = constant_for_identifier(unit_id)
      return nil unless klass && extractor.discoverable_classes.include?(klass)

      extractor.public_send(CLASS_DISCOVERED_FALLBACK[type], klass)
    end

    # @param unit_id [String]
    # @return [Class, nil] the constant an identifier names, when it names one
    def constant_for_identifier(unit_id)
      return nil unless unit_id.match?(/\A[A-Z][A-Za-z0-9_:]*\z/)

      begin
        unit_id.constantize
      rescue StandardError
        nil
      end
    end

    # Invoke a file-based extraction method, supplying the extra arguments
    # the handful of non-uniform signatures need.
    #
    # @return [ExtractedUnit, Array<ExtractedUnit>, nil]
    def extract_file_based_unit(extractor, method, file_path, extractor_key)
      if extractor_key == :poros
        extractor.public_send(method, file_path, ar_names: active_record_names)
      else
        extractor.public_send(method, file_path)
      end
    end
  end
end
