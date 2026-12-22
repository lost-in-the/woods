# frozen_string_literal: true

require 'set'
require_relative 'graphql_document_paths'
require_relative 'git_source_filter'
# The Git filter asks the configuration extractors which paths they own, and a
# resident process (the watch daemon, a rake task) loads this file without them.
require_relative 'extractors/config_file_extractor'
require_relative 'extractors/configuration_extractor'
require_relative 'javascript_paths'
require_relative 'extractors/doc_extractor'

module Woods
  # Resolves a changed file path to the extraction work it implies.
  #
  # The incremental path used to route changes purely through
  # {DependencyGraph#affected_by}, which resolves a path via the graph's
  # file map — a map populated only from *already-registered* units. A file
  # that did not exist at the last extraction therefore routed nowhere and
  # was silently ignored (#164, gap 1). This class supplies the missing
  # direction: path → extractor, for files the index has never seen.
  #
  # Two rule sets:
  #
  # * {.file_rules} — file-based extractors, whose per-file method can be
  #   pointed straight at the new path.
  # * {.whole_app_rules} — extractors needing the complete runtime or source
  #   set (routes, middleware, merged Rake tasks, scheduled jobs, etc.). Their
  #   trigger paths map to a wholesale re-run of that extractor.
  #
  # Class-based extractors (models, controllers, mailers, components,
  # channels) are deliberately *absent* here. They are reconciled against
  # their own runtime discovery sets instead (see
  # {Extractor#reconcile_class_based_types}), which is exact by construction
  # and needs no path-to-constant guessing.
  #
  # Rules are built lazily and memoized: they reference the directory
  # constants owned by each extractor, so a directory added to (say)
  # +ServiceExtractor::SERVICE_DIRECTORIES+ flows into dispatch without a
  # second edit here.
  #
  # @example
  #   Woods::PathDispatcher.new.file_rules_for('app/services/checkout.rb')
  #   # => [#<Rule extractor_key=:services method_name=:extract_service_file ...>]
  #
  class PathDispatcher # rubocop:disable Metrics/ClassLength
    # A single path → extraction mapping.
    #
    # @!attribute extractor_key
    #   @return [Symbol] key into {Extractor::EXTRACTORS}
    # @!attribute method_name
    #   @return [Symbol] per-file extraction method (file rules only)
    # @!attribute dirs
    #   @return [Array<String>] Rails.root-relative directory prefixes
    # @!attribute extensions
    #   @return [Array<String>, nil] required filename suffixes (nil = any)
    # @!attribute exclude
    #   @return [Array<String>, nil] path substrings that disqualify a match
    # @!attribute require_segment
    #   @return [String, nil] path substring that must be present
    # @!attribute recursive
    #   @return [Boolean] false to match only files directly inside +dirs+
    # @!attribute exact_paths
    #   @return [Array<String>, nil] exact relative paths that match
    # @!attribute basenames
    #   @return [Array<String>, nil] file basenames that match anywhere under Rails.root (honors +exclude+)
    # @!attribute matcher
    #   @return [Symbol, nil] name of a {PathDispatcher} predicate that replaces
    #     every other attribute when set. A name, never a Proc: rules are
    #     serialized into the source-capture fingerprint, which must be equal
    #     across processes.
    Rule = Struct.new(
      :extractor_key, :method_name, :dirs, :extensions, :exclude,
      :require_segment, :recursive, :exact_paths, :basenames, :matcher,
      keyword_init: true
    ) do
      # @param relative_path [String] Rails.root-relative path
      # @return [Boolean]
      def matches?(relative_path)
        return PathDispatcher.public_send(matcher, relative_path) if matcher
        return true if exact_paths&.include?(relative_path)
        return basename_match?(relative_path) if basenames

        filters_pass?(relative_path) && under_a_directory?(relative_path)
      end

      private

      def basename_match?(relative_path)
        basenames.include?(File.basename(relative_path)) && !excluded?(relative_path)
      end

      def excluded?(relative_path)
        exclude&.any? { |segment| relative_path.include?(segment) }
      end

      def filters_pass?(relative_path)
        (extensions.nil? || extensions.any? { |ext| relative_path.end_with?(ext) }) && !excluded?(relative_path) &&
          (require_segment.nil? || relative_path.include?(require_segment))
      end

      # Prefix tests without building a "dir/" string per rule and path: a
      # source check asks every rule about every file.
      def under_a_directory?(relative_path)
        dirs&.any? do |dir|
          next false unless dir == '.' || PathDispatcher.under_directory?(relative_path, dir)

          recursive == false ? File.dirname(relative_path) == dir : true
        end
      end
    end

    # File rules that scan a path without owning the constants it declares:
    # the PORO sweep itself, the runtime model-mixin guard (it matches every
    # app/lib file and claims only live includes), and the cache-usage scan.
    NON_CLAIMING_RULES = [%i[poros extract_poro_units], %i[concerns extract_model_mixin_file],
                          %i[caching extract_caching_file]].freeze
    NON_CLAIMING_RULE_SET = Set.new(NON_CLAIMING_RULES).freeze
    private_constant :NON_CLAIMING_RULE_SET

    # Never swept, whatever +unclaimed_ruby_paths+ says.
    UNSWEPT_PREFIXES = %w[app/assets/ app/javascript/].freeze

    # Fixed glob flags: `**/` spans directories, `{a,b}` alternation works.
    GLOB_FLAGS = File::FNM_PATHNAME | File::FNM_EXTGLOB

    # Extractors whose directory constants the rules name. Loaded when the
    # rules are built, not at require time, so a process that loads only
    # the dispatcher (one extractor's specs, a resident daemon) still builds
    # them.
    RULE_EXTRACTORS = %w[
      caching_extractor config_file_extractor configuration_extractor database_table_extractor
      decorator_extractor event_extractor external_consumer_extractor factory_extractor graphql_extractor
      i18n_extractor job_extractor lib_extractor manager_extractor package_extractor policy_extractor
      pundit_extractor rake_task_extractor scheduled_job_extractor serializer_extractor service_extractor
      state_machine_extractor test_support_catalog validator_extractor view_template_extractor
    ].freeze

    class << self
      # Is +path+ inside +dir+ (both root-relative)? The same test as
      # +path.start_with?(dir + '/')+, without allocating the prefix.
      #
      # @param path [String]
      # @param dir [String]
      # @return [Boolean]
      def under_directory?(path, dir)
        path.start_with?(dir) && path.getbyte(dir.bytesize) == 47 # '/'
      end

      # Paths introduced by configuration-source discovery, including generators.
      # @param path [String] root-relative path
      # @return [Boolean]
      def configuration_source_path?(path)
        Extractors::ConfigFileExtractor.config_file_path?(path) ||
          Extractors::ConfigurationExtractor.configuration_path?(path) ||
          path.match?(%r{\Aconfig/routes(?:\.rb|/.*\.rb)\z}) ||
          (path.start_with?('lib/') && path.include?('/generators/') && path.end_with?('.rb'))
      end

      # Whether +rule+ claims ownership of files it matches.
      #
      # @param rule [Rule]
      # @return [Boolean]
      def claiming_rule?(rule)
        !NON_CLAIMING_RULE_SET.include?([rule.extractor_key, rule.method_name])
      end

      # File rules that claim ownership, cached against the current {.file_rules}
      # object so test stubs on {.file_rules} never observe stale data.
      #
      # @return [Array<Rule>]
      def claiming_file_rules
        rules = file_rules
        if @claiming_file_rules_source_id != rules.object_id
          @claiming_file_rules = rules.select { |rule| claiming_rule?(rule) }.freeze
          @claiming_file_rules_source_id = rules.object_id
        end
        @claiming_file_rules
      end

      # The extractor whose file rule owns +relative_path+, ignoring scans in
      # {NON_CLAIMING_RULES}. Static: it never consults extraction output.
      #
      # @param relative_path [String] Rails.root-relative path
      # @return [Symbol, nil]
      def claiming_key_for(relative_path)
        claiming_file_rules.find { |rule| rule.matches?(relative_path) }&.extractor_key
      end

      # Every extractor whose file rule owns +relative_path+, in rule order.
      #
      # @param relative_path [String] Rails.root-relative path
      # @return [Array<Symbol>]
      def claiming_keys_for(relative_path)
        claiming_file_rules.filter_map do |rule|
          rule.extractor_key if rule.matches?(relative_path)
        end.uniq
      end

      # Is this a Ruby file the PORO extractor sweeps because nothing owns it?
      #
      # @param relative_path [String] Rails.root-relative path
      # @return [Boolean]
      def unclaimed?(relative_path)
        sweepable?(relative_path) && claiming_key_for(relative_path).nil?
      end

      # Is this owned Ruby under the sweep globs? When its owners emit no unit
      # for it, the PORO extractor takes it (owner fallback).
      #
      # @param relative_path [String] Rails.root-relative path
      # @return [Boolean]
      def fallback_candidate?(relative_path)
        sweepable?(relative_path) && !claiming_key_for(relative_path).nil?
      end

      # The PORO extractor's surface: app/models outside concerns, plus every
      # unclaimed path. Callers that already evaluated claiming file rules for
      # +relative_path+ can pass +claimed:+ to avoid scanning them twice.
      #
      # @param relative_path [String] Rails.root-relative path
      # @param claimed [Boolean, nil] precomputed claiming-rule match result
      # @return [Boolean]
      def poro_path?(relative_path, claimed: nil)
        model_path = relative_path.start_with?('app/models/') && relative_path.end_with?('.rb') &&
                     !relative_path.include?('/concerns/')
        return true if model_path
        return sweepable?(relative_path) && !claimed unless claimed.nil?

        unclaimed?(relative_path)
      end

      # Is this a client GraphQL operation document under the configured roots?
      #
      # @param relative_path [String] Rails.root-relative path
      # @return [Boolean]
      def graphql_document_path?(relative_path)
        GraphQLDocumentPaths.match?(relative_path)
      end

      # Is this a YAML file ConfigFileExtractor indexes, under the configured globs?
      #
      # @param relative_path [String] Rails.root-relative path
      # @return [Boolean]
      def config_file_path?(relative_path)
        Woods::Extractors::ConfigFileExtractor.config_file_path?(relative_path)
      end

      # Can this path change the table set or a table's owning model?
      #
      # @param relative_path [String] Rails.root-relative path
      # @return [Boolean]
      def database_schema_path?(relative_path)
        Woods::Extractors::DatabaseTableExtractor.trigger_path?(relative_path)
      end

      # Is this the declared external consumers file?
      #
      # @param relative_path [String] Rails.root-relative path
      # @return [Boolean]
      def external_consumers_path?(relative_path)
        Woods::Extractors::ExternalConsumerExtractor.trigger_path?(relative_path)
      end

      # A file the test support extractor indexes: under the configured
      # globs, or in a factory directory (a factory file that declares no
      # factory is test support).
      #
      # @param relative_path [String] Rails.root-relative path
      # @return [Boolean]
      def test_support_source?(relative_path)
        test_support_definitions?(relative_path) ||
          (relative_path.end_with?('.rb') &&
            Woods::Extractors::FactoryExtractor::FACTORY_DIRECTORIES.any? do |dir|
              relative_path.start_with?("#{dir}/")
            end)
      end

      # A file whose names test mappings resolve references against. Factory
      # directories are excluded: nothing refers to them by name.
      #
      # @param relative_path [String] Rails.root-relative path
      # @return [Boolean]
      def test_support_definitions?(relative_path)
        Woods::Extractors::TestSupportCatalog.support_path?(relative_path)
      end

      # Is this a JavaScript/TypeScript module the js_module extractor indexes?
      # Reads the configured globs at call time.
      #
      # @param relative_path [String] Rails.root-relative path
      # @return [Boolean]
      def js_module_path?(relative_path)
        JavascriptPaths.source?(relative_path)
      end

      # Documentation is matched by the configured globs at call time. The
      # rule's own fields stay fixed: they describe the default roots to the
      # generated hook predicate and keep the rule fingerprint config-free.
      #
      # @param relative_path [String] Rails.root-relative path
      # @return [Boolean]
      def doc_path?(relative_path)
        Woods::Extractors::DocExtractor.doc_path?(relative_path)
      end

      # Runtime-discovered classes have no per-file extractor method.
      def runtime_rules
        @runtime_rules ||= [Rule.new(dirs: %w[app], extensions: %w[.rb])].freeze
      end

      # Rules for extractors with a per-file entry point.
      #
      # @return [Array<Rule>]
      def file_rules
        @file_rules ||= build_file_rules.freeze
      end

      # Rules for extractors that must be re-run wholesale.
      #
      # Memoized per configured +event_paths+ and +rake_task_paths+: those
      # rules' +dirs+ come from configuration, which can change or be replaced
      # after the first call. Keying on the value keeps every rule plain
      # serializable data.
      #
      # @return [Array<Rule>]
      def whole_app_rules
        roots = [event_roots, Woods::Extractors::RakeTaskPaths.configured, JavascriptPaths.globs]
        @whole_app_rules = nil unless @whole_app_rules_event_roots == roots
        @whole_app_rules_event_roots = roots
        require_rule_extractors
        @whole_app_rules ||= build_whole_app_rules.freeze
      end

      # Drop memoized rules. Used by specs that stub extractor constants.
      #
      # @return [void]
      def reset!
        @file_rules = nil
        @claiming_file_rules = nil
        @claiming_file_rules_source_id = nil
        @whole_app_rules = nil
        @whole_app_rules_event_roots = nil
      end

      private

      def event_roots
        Woods.configuration&.event_paths || Woods::Extractors::EventExtractor::APP_DIRECTORIES
      end

      def sweepable?(relative_path)
        relative_path.end_with?('.rb') &&
          UNSWEPT_PREFIXES.none? { |prefix| relative_path.start_with?(prefix) } &&
          unclaimed_globs.any? { |glob| File.fnmatch?(glob, relative_path, GLOB_FLAGS) }
      end

      def unclaimed_globs
        Woods.configuration&.unclaimed_ruby_paths || []
      end

      def build_file_rules
        require_rule_extractors
        plain_ruby_rules + configuration_rules + specialized_rules + caching_rules
      end

      def require_rule_extractors
        RULE_EXTRACTORS.each { |name| require_relative "extractors/#{name}" }
      end

      # Ruby and YAML configuration sources.
      def configuration_rules
        ex = Woods::Extractors

        [
          # Initializers and environments, plus the boot, seed, deploy and root
          # files ConfigurationExtractor names exactly.
          file_rule(:configurations, :extract_configuration_file,
                    ex::ConfigurationExtractor::DIRECTORY_TYPES.keys,
                    exact_paths: ex::ConfigurationExtractor::SOURCE_FILES),
          # YAML under the configured globs. The matcher reads them at call
          # time; the static attributes describe the defaults, for projections
          # that cannot call it.
          file_rule(:config_files, :extract_config_file, ex::ConfigFileExtractor::DEFAULT_ROOTS,
                    extensions: ex::ConfigFileExtractor::DEFAULT_EXTENSIONS,
                    exclude: ex::ConfigFileExtractor::PROJECTED_EXCLUSIONS, matcher: :config_file_path?)
        ]
      end

      # Extractors that glob `**/*.rb` under directories they own.
      def plain_ruby_rules
        ex = Woods::Extractors

        [
          [:services, :extract_service_file, ex::ServiceExtractor::SERVICE_DIRECTORIES],
          [:jobs, :extract_job_file, ex::JobExtractor::JOB_DIRECTORIES],
          [:serializers, :extract_serializer_file, ex::SerializerExtractor::SERIALIZER_DIRECTORIES],
          [:managers, :extract_manager_file, ex::ManagerExtractor::MANAGER_DIRECTORIES],
          [:policies, :extract_policy_file, ex::PolicyExtractor::POLICY_DIRECTORIES],
          [:validators, :extract_validator_file, ex::ValidatorExtractor::VALIDATOR_DIRECTORIES],
          [:pundit_policies, :extract_pundit_file, ex::PunditExtractor::PUNDIT_DIRECTORIES],
          [:decorators, :extract_decorator_file, ex::DecoratorExtractor::DECORATOR_DIRECTORIES]
        ].map { |key, method_name, dirs| file_rule(key, method_name, dirs) }
      end

      # Extractors with a narrower or wider surface than "*.rb under my dirs".
      def specialized_rules
        ex = Woods::Extractors

        [
          # ConcernExtractor globs app/**/concerns, not just the two canonical
          # directories — match any .rb under app/ inside a concerns/ segment.
          file_rule(:concerns, :extract_concern_file, %w[app], require_segment: '/concerns/'),
          # Elsewhere a module is a concern by its runtime answer (a model
          # mixes it in, or it extends ActiveSupport::Concern, #996), not its
          # path. Every such file also routes to its path owner (PORO, or the
          # wholesale lib re-run), and module reconciliation moves the unit.
          file_rule(:concerns, :extract_model_mixin_file, %w[app lib], exclude: %w[/concerns/]),
          # GraphQL types sit outside FILE_BASED (they share one extractor
          # method across four unit types via GRAPHQL_TYPES), which is exactly
          # why the FILE_BASED-driven coverage guard never noticed they had no
          # rule: a *new* type/mutation/resolver routed nowhere and never
          # entered the index — the same failure #164 gap 1 exists to close.
          file_rule(:graphql, :extract_graphql_file,
                    [ex::GraphQLExtractor::GRAPHQL_DIRECTORY], extensions: %w[.rb]),
          file_rule(:i18n, :extract_i18n_file, ex::I18nExtractor::I18N_DIRECTORIES, extensions: %w[.yml]),
          file_rule(:view_templates, :extract_view_template_file,
                    ex::ViewTemplateExtractor::VIEW_DIRECTORIES, extensions: view_template_extensions),
          file_rule(:migrations, :extract_migration_file, %w[db/migrate], recursive: false),
          # POROs are app/models classes that are *not* ActiveRecord models,
          # plus Ruby no other rule owns (#672). The matcher reads the
          # configured globs at call time, so a memoized rule never goes stale.
          file_rule(:poros, :extract_poro_units, %w[app], matcher: :poro_path?),
          file_rule(:libs, :extract_lib_file, %w[lib], exclude: ex::LibExtractor::EXCLUDED_SEGMENTS),
          file_rule(:test_mappings, :extract_test_file, %w[spec], extensions: %w[_spec.rb]),
          file_rule(:test_mappings, :extract_test_file, %w[test], extensions: %w[_test.rb]),
          file_rule(:docs, :extract_doc_file, ex::DocExtractor::DEFAULT_ROOT_DIRECTORIES,
                    exact_paths: ex::DocExtractor::DEFAULT_ROOT_FILES, extensions: %w[.md], matcher: :doc_path?)
        ]
      end

      # CachingExtractor scans three separate globs with different extensions.
      def caching_rules
        Woods::Extractors::CachingExtractor::SCAN_PATTERNS.map do |_file_type, pattern|
          dir, glob = pattern.split('/**/', 2)
          file_rule(:caching, :extract_caching_file, [dir], extensions: [glob.delete_prefix('*')])
        end
      end

      def view_template_extensions
        Woods::Extractors::ViewTemplateExtractor::ENGINES.flat_map { |k| k.new.extensions }.uniq
      end

      def aggregate_source_rules
        [whole_app_rule(:libs, %w[lib], extensions: %w[.rb], exclude: Woods::Extractors::LibExtractor::EXCLUDED_SEGMENTS),
         *Woods::Extractors::RakeTaskPaths.rule_attributes.map { |rule| whole_app_rule(:rake_tasks, **rule) }]
      end

      # Schedule files by name, any Ruby config source that can register
      # Sidekiq periodic jobs, and the job directories: whether a scheduled
      # entry's class is loaded (`job_class_resolved`) changes with them.
      def scheduled_job_rule
        schedules = Woods::Extractors::ScheduledJobExtractor
        exact_paths = schedules::SCHEDULE_FILES.keys + schedules::PERIODIC_SOURCE_FILES
        directories = schedules::PERIODIC_SOURCE_DIRECTORIES + Woods::Extractors::JobExtractor::JOB_DIRECTORIES
        whole_app_rule(:scheduled_jobs, directories, extensions: %w[.rb], exact_paths: exact_paths)
      end

      # Operation documents resolve their selections against the booted
      # schema, so a server-side change re-runs them as well. The document rule
      # names its matcher: the roots are configuration, read at call time. Its
      # dirs and extensions are the defaults, for the generated hook predicate.
      def graphql_operation_rules
        [whole_app_rule(:graphql_operations, [Woods::Extractors::GraphQLExtractor::GRAPHQL_DIRECTORY],
                        extensions: %w[.rb]),
         whole_app_rule(:graphql_operations, %w[app/javascript app/frontend],
                        extensions: %w[.graphql .gql], exclude: [GraphQLDocumentPaths::EXCLUDED_SEGMENT],
                        matcher: :graphql_document_path?)]
      end

      # Named predicates, read at call time: the schema-dump globs live with
      # the table extractor, and the consumers file is configuration. The
      # directories and exact paths restate the table predicate for the shell
      # hook projection, which cannot call it.
      def schema_unit_rules
        [whole_app_rule(:database_tables, %w[db/migrate app/models],
                        extensions: %w[.rb], exact_paths: %w[db/schema.rb db/structure.sql],
                        matcher: :database_schema_path?),
         whole_app_rule(:external_consumers, [], matcher: :external_consumers_path?)]
      end

      # A relative partial resolves through the controllers that reach its
      # template, so any template, controller, or mailer change can move an
      # edge of a template nobody edited.
      def view_template_rules
        views = Woods::Extractors::ViewTemplateExtractor
        [whole_app_rule(:view_templates, views::VIEW_DIRECTORIES, extensions: view_template_extensions),
         whole_app_rule(:view_templates, views::OWNER_DIRECTORIES, extensions: %w[.rb])]
      end

      # Families read from model and schema directories by their own globs.
      # A state machine callback's columns written come from the model's
      # columns, so a schema change re-runs the family as well (#796).
      def model_adjacent_rules
        [whole_app_rule(:state_machines, Woods::Extractors::StateMachineExtractor::MODEL_DIRECTORIES,
                        extensions: %w[.rb]),
         whole_app_rule(:state_machines, %w[db/migrate app/models],
                        extensions: %w[.rb], exact_paths: %w[db/schema.rb db/structure.sql],
                        matcher: :database_schema_path?),
         whole_app_rule(:factories, Woods::Extractors::FactoryExtractor::FACTORY_DIRECTORIES,
                        extensions: %w[.rb]),
         whole_app_rule(:database_views, %w[db/views], extensions: %w[.sql])]
      end

      # Test support is resolved by name across files, so a support change
      # re-runs the support units and the test mappings that refer to them;
      # a rake change re-runs the test mappings that describe tasks. The
      # matchers read the configured globs at call time. The directories and
      # exact paths are the default locations: a static projection for the
      # hook predicate, which cannot call a matcher.
      def test_support_rules
        helpers = %w[spec/spec_helper.rb spec/rails_helper.rb test/test_helper.rb]
        dirs = %w[spec/support spec/lib test/support test/lib]
        factories = Woods::Extractors::FactoryExtractor::FACTORY_DIRECTORIES
        [whole_app_rule(:test_support, dirs + factories, extensions: %w[.rb], exact_paths: helpers,
                                                         matcher: :test_support_source?),
         whole_app_rule(:test_mappings, dirs, extensions: %w[.rb], exact_paths: helpers,
                                              matcher: :test_support_definitions?),
         *Woods::Extractors::RakeTaskPaths.rule_attributes.map { |rule| whole_app_rule(:test_mappings, **rule) }]
      end

      def build_whole_app_rules
        [
          # A task may combine definitions from several files; any change or
          # deletion must reconcile the complete task set, not its primary file.
          *aggregate_source_rules,
          whole_app_rule(:routes, %w[config/routes], exact_paths: %w[config/routes.rb]),
          whole_app_rule(:engines, %w[config/routes], exact_paths: %w[config/routes.rb Gemfile.lock]),
          whole_app_rule(:middleware, %w[config/initializers config/environments],
                         exact_paths: %w[config/application.rb Gemfile.lock]),
          scheduled_job_rule,
          *model_adjacent_rules,
          *graphql_operation_rules,
          *schema_unit_rules,
          *test_support_rules,
          *view_template_rules,
          # A module's registered names come from other files, so any module
          # change re-runs the type.
          *js_module_rules,
          # EventExtractor is a two-pass scan over its configured roots
          # (`event_paths`, default app/): any Ruby change under one can add
          # or remove a publish/subscribe site.
          whole_app_rule(:events, event_roots, extensions: %w[.rb]),
          # Framework/gem sources are a function of the installed dependency
          # set, so the lockfile is their one honest trigger (#169). The
          # `include_framework_sources` gate lives in the extractor
          # (Extractor#skip_by_configuration?), not here: rules are memoized
          # per-process while configuration can change, and `relevant?` is
          # correct either way because Gemfile.lock already triggers
          # :engines and :middleware.
          whole_app_rule(:rails_source, [], exact_paths: %w[Gemfile.lock]),
          # Packwerk boundaries: a package.yml anywhere re-runs the package
          # extractor wholesale (#280). Vendored and generated trees are the
          # same ones packwerk excludes by default.
          whole_app_rule(:packages, [],
                         basenames: [Woods::Extractors::PackageExtractor::PACKAGE_FILE,
                                     Woods::Extractors::PackageExtractor::PACKWERK_CONFIG],
                         exclude: %w[node_modules/ vendor/ tmp/ bin/ script/])
        ]
      end

      # One rule per configured glob. The matcher is authoritative; each
      # rule's directory and extensions describe its glob for the hook
      # projection, which has no Ruby.
      def js_module_rules
        JavascriptPaths.shapes.map do |directory, extensions, tests|
          exclude = JavascriptPaths.excluded_fragments + (tests ? [] : JavascriptPaths.test_fragments)
          whole_app_rule(:js_modules, [directory], extensions: extensions, exclude: exclude,
                                                   matcher: :js_module_path?)
        end
      end

      # File-based extractors glob `**/*.rb` unless they say otherwise, so
      # that is the default extension filter here too.
      def file_rule(key, method_name, dirs, **opts)
        opts[:extensions] ||= %w[.rb]
        Rule.new(extractor_key: key, method_name: method_name, dirs: Array(dirs), **opts)
      end

      def whole_app_rule(key, dirs = [], **opts)
        Rule.new(extractor_key: key, method_name: nil, dirs: Array(opts.delete(:dirs) || dirs), **opts)
      end
    end

    # @param root [String, Pathname, nil] application root (Rails.root by default)
    def initialize(root: nil)
      root ||= Rails.root if defined?(Rails) && Rails.respond_to?(:root)
      @git_filter = GitSourceFilter.new(root: root)
    end

    # @param path [String] root-relative path
    # @return [Boolean] whether a configuration source is excluded by Git
    def git_excluded?(path)
      self.class.configuration_source_path?(path) && !@git_filter.skip_reason(path).nil?
    end

    # File-based rules matching a path.
    #
    # @param relative_path [String] Rails.root-relative path
    # @return [Array<Rule>]
    def file_rules_for(relative_path)
      return [] if git_excluded?(relative_path)

      self.class.file_rules.select { |rule| rule.matches?(relative_path) }
    end

    # Extractor keys whose whole-app re-run is triggered by a path.
    #
    # @param relative_path [String] Rails.root-relative path
    # @return [Array<Symbol>]
    def whole_app_keys_for(relative_path)
      return [] if git_excluded?(relative_path)

      self.class.whole_app_rules
          .select { |rule| rule.matches?(relative_path) }
          .map(&:extractor_key).uniq
    end

    # Does this path imply any extraction work at all?
    #
    # Used to filter a raw git diff down to paths worth handing to
    # {Extractor#extract_changed}. It is deliberately derived from the rules
    # rather than from a second hand-maintained pattern list — the two would
    # drift, and a path the filter drops is a path that never reaches the
    # index no matter how good the dispatch behind it is.
    #
    # Paths under `app/` are relevant even without a rule match: class-based
    # types are discovered from runtime descendants, not from the path.
    #
    # @param relative_path [String] Rails.root-relative path
    # @return [Boolean]
    def relevant?(relative_path)
      return false if git_excluded?(relative_path)

      return true if self.class.runtime_rules.any? { |rule| rule.matches?(relative_path) }

      file_rules_for(relative_path).any? || whole_app_keys_for(relative_path).any?
    end

    # Extractor keys whose whole-app re-run is triggered by any path in a set.
    #
    # @param relative_paths [Enumerable<String>]
    # @return [Set<Symbol>]
    def whole_app_keys_for_all(relative_paths)
      relative_paths.each_with_object(Set.new) do |path, keys|
        whole_app_keys_for(path).each { |key| keys.add(key) }
      end
    end
  end
end
