# frozen_string_literal: true

require_relative '../source_file'
require_relative '../source_inputs/consumer_errors'

require 'digest'
require_relative '../ast/parser'
require_relative 'shared_utility_methods'
require_relative 'shared_dependency_scanner'
require_relative 'callback_analyzer'
require_relative 'constant_paths'
require_relative 'table_catalog'
require_relative 'method_effects'
require_relative 'model_unit_memo'

module Woods
  module Extractors
    # ModelExtractor handles ActiveRecord model extraction with:
    # - Inline concern resolution (concerns are embedded, not referenced)
    # - Full callback chain extraction
    # - Association mapping with target models
    # - Schema information as header comments
    # - Automatic chunking for large models
    #
    # This is typically the most important extractor as models represent
    # the core domain and have the most implicit behavior (callbacks, validations, etc.)
    #
    # @example
    #   extractor = ModelExtractor.new
    #   units = extractor.extract_all
    #   user_unit = units.find { |u| u.identifier == "User" }
    #
    class ModelExtractor
      include SharedUtilityMethods
      include SharedDependencyScanner

      # Single combined regex for filtering AR-generated internal methods.
      # Replaces 5 separate patterns with one alternation for O(1) matching.
      AR_INTERNAL_METHOD_PATTERN = /\A(?:
        _                                         | # _run_save_callbacks, _validators, etc.
        autosave_associated_records_for_           | # autosave_associated_records_for_comments
        validate_associated_records_for_           | # validate_associated_records_for_comments
        (?:after|before)_(?:add|remove)_for_         # collection callbacks
      )/x

      # A public attribute writer: +title=+, not +_internal=+, +[]=+ or +==+.
      ATTRIBUTE_WRITER_PATTERN = /\A[a-z]\w*=\z/

      # Rails exposes one chain per event; each entry supplies its own kind.
      # before_commit is itself an event, unlike before_save and after_commit.
      # Rails files whose generated lambdas carry a callback's `on:` scope,
      # and the local each one closes over (W-5): `after_commit ..., on:` in
      # Active Record's transactions, `before_validation ..., on:` in Active
      # Model's validation callbacks.
      GENERATED_ON_SCOPES = {
        %r{/active_record/transactions\.rb\z} => :fire_on,
        %r{/active_model/validations/callbacks\.rb\z} => :options
      }.freeze

      CALLBACK_EVENTS = %i[
        validation save create update destroy commit rollback before_commit initialize find touch
      ].freeze

      # Stands in for a schema header section whose read failed.
      UNKNOWN_SCHEMA_SECTION = 'unknown (could not be read)'

      # Warnings collected during extraction (skipped associations, failed models)
      attr_reader :warnings

      # @param table_catalog [TableCatalog, nil] defaults to the running application's tables
      # @param memo [ModelUnitMemo, nil] optional content-addressed unit memo (WDS-269)
      def initialize(table_catalog: nil, memo: nil)
        @concern_cache = {}
        @table_schema_cache = {}.compare_by_identity
        @non_app_const_cache = {}
        @defined_in_app_cache = {}
        @builtin_singleton_modules = nil
        @warnings = []
        @table_catalog = table_catalog
        @memo = memo
      end

      # Extract all ActiveRecord models in the application
      #
      # @return [Array<ExtractedUnit>] List of model units
      def extract_all
        discoverable_classes.map { |model| extract_model(model) }.compact
      end

      # The model classes this extractor would extract from the running app.
      #
      # Shared with the incremental path, which reconciles this set against
      # the identifiers already in the dependency graph to spot classes added
      # since the last extraction (#164). Keeping discovery in one method is
      # what makes that reconciliation exact rather than a re-guess.
      #
      # @return [Array<Class>]
      def discoverable_classes
        ActiveRecord::Base.descendants
                          .reject { |m| m.name.nil? } # Skip anonymous classes
                          .reject { |m| abstract_class?(m) && !app_owned_abstract_class?(m) }
                          .reject { |m| habtm_join_model?(m) }
      end

      # Extract a single model
      #
      # @param model [Class] The ActiveRecord model class
      # @return [ExtractedUnit] The extracted unit
      def extract_model(model)
        unit = ExtractedUnit.new(
          type: :model,
          identifier: model.name,
          file_path: source_file_for(model)
        )

        source_path = unit.file_path
        source = source_path && File.exist?(source_path) ? SourceFile.read(source_path) : nil

        unit.namespace = model.module_parent.name unless model.module_parent == Object
        included_modules = extract_included_modules(model)
        concern_sources = source ? included_modules.filter_map { |mod| concern_source(mod) } : []
        abstract = abstract_class?(model)
        table_exists = abstract ? false : model.table_exists?
        columns = table_exists ? model.columns : []
        schema = table_exists ? table_schema(model) : { indexes: [], foreign_keys: [] }

        warnings_before = @warnings.size
        memo_digest = compute_memo_digest(
          model, source_path: source_path, source: source, namespace: unit.namespace,
                 included_modules: included_modules, concern_sources: concern_sources,
                 abstract: abstract, table_exists: table_exists, columns: columns, schema: schema
        )
        if memo_digest && (cached = @memo.fetch(model.name, memo_digest, file_path: source_path))
          return cached
        end

        inlined_source, inlined_concerns = build_model_source_with_concerns(
          model, source, concern_sources: concern_sources
        )
        unit.source_code = build_composite_source(
          model, inlined_source,
          table_exists: table_exists, columns: columns,
          indexes: schema[:indexes], foreign_keys: schema[:foreign_keys]
        )
        unit.metadata = extract_metadata(
          model, source,
          inlined_concerns: inlined_concerns,
          table_exists: table_exists, columns: columns, foreign_keys: schema[:foreign_keys],
          abstract: abstract
        )
        unit.dependencies = extract_dependencies(model, source, included_modules: included_modules)

        # Enrich callbacks with side-effect analysis. The analyzer parses real
        # Ruby, so it gets the raw analysis composite — the display composite
        # comments concern bodies out, which Prism cannot see.
        if source && unit.metadata[:callbacks]&.any?
          analysis_source, segments = build_analysis_source(
            model, source, source_path, concern_sources: concern_sources
          )
          enrich_callbacks_with_side_effects(unit, source, analysis_source: analysis_source, segments: segments,
                                                           model: model)
        end
        MethodEffects.apply(unit, source, column_names: unit.metadata[:column_names])

        # Build semantic chunks for all models (summary, associations, callbacks, validations)
        unit.chunks = build_chunks(unit)

        @memo.store(model.name, memo_digest, unit) if memo_digest && @warnings.size == warnings_before

        unit
      rescue StandardError => e
        @warnings << "Failed to extract model #{model.name}: #{e.message}"
        log_schema_read_failure(model, "Failed to extract model #{model.name}: #{e.message}")
        nil
      end

      private

      # Is this an abstract AR base class? Guarded exactly like
      # {Woods::ModelNameCache#abstract_model?}: a descendant that raises on
      # the call (a half-loaded class under the NameError fallback) is kept
      # rather than dropped. An unguarded `.reject(&:abstract_class?)` here
      # let that raise escape {#discoverable_classes} and abort the whole
      # models phase (L1); per-class extraction failures are already handled
      # by {#extract_model}'s own rescue.
      #
      # @param klass [Class]
      # @return [Boolean] true when the class is an abstract AR base class
      def abstract_class?(klass)
        klass.respond_to?(:abstract_class?) && klass.abstract_class?
      rescue StandardError
        false
      end

      # True when an abstract ActiveRecord base (e.g. ApplicationRecord or a
      # custom multi-DB base) is a live constant defined under Rails.root.
      # Skips gem-owned abstract bases (ActiveStorage::Record, etc.) and stale
      # unreferenced class objects removed via remove_const.
      #
      # @param klass [Class]
      # @return [Boolean]
      def app_owned_abstract_class?(klass)
        return false unless live_model_constant?(klass)

        !resolve_app_model_path(klass).nil?
      rescue StandardError
        false
      end

      def live_model_constant?(klass)
        name = klass.name
        return false if name.nil? || name.empty?

        Object.const_get("::#{name}").equal?(klass)
      rescue NameError
        false
      end

      def resolve_app_model_path(klass)
        return nil unless defined?(Rails) && Rails.respond_to?(:root) && Rails.root

        app_root = Rails.root.to_s
        defined_at = SourceOrigin.constant_definition_path(klass)
        if defined_at
          return defined_at if File.file?(defined_at) && app_source?(defined_at, app_root)

          return nil
        end

        convention = Rails.root.join("app/models/#{klass.name.underscore}.rb").to_s
        return convention if File.file?(convention) && app_source?(convention, app_root)

        reflected = resolve_source_location(klass, app_root: app_root, fallback: nil)
        reflected if reflected && File.file?(reflected) && app_source?(reflected, app_root)
      end

      # Find the source file for a model, handling STI and namespacing.
      #
      # Uses convention path first (most reliable for models), then falls
      # back to introspection via {#resolve_source_location}, which prefers
      # app-owned locations and keeps a gem-owned class (an engine model) at
      # its real gem path rather than a synthesized app path.
      def source_file_for(model)
        convention_path = Rails.root.join("app/models/#{model.name.underscore}.rb").to_s
        return convention_path if File.exist?(convention_path)

        resolve_source_location(model, app_root: Rails.root.to_s, fallback: convention_path)
      end

      # Detect Rails-generated HABTM join models (e.g., Product::HABTM_Categories)
      #
      # @param model [Class] The ActiveRecord model class
      # @return [Boolean] true if the model is an auto-generated HABTM join class
      def habtm_join_model?(model)
        model.name.demodulize.start_with?('HABTM_')
      end

      # Build composite source with schema header and the concern-inlined
      # model source.
      #
      # @param model [Class] The ActiveRecord model class
      # @param inlined_source [String] Model source with concerns already
      #   inlined (see {#build_model_source_with_concerns})
      # @param foreign_keys [Array, nil] the table's foreign keys (see {#table_foreign_keys})
      # @return [String]
      def build_composite_source(model, inlined_source, table_exists: nil, columns: nil,
                                 indexes: :unfetched, foreign_keys: :unfetched)
        schema_comment = build_schema_comment(
          model, table_exists: table_exists, columns: columns, indexes: indexes, foreign_keys: foreign_keys
        )
        [schema_comment, inlined_source].compact.join("\n\n")
      end

      # Generate schema comment block with columns, indexes, and foreign keys
      def build_schema_comment(model, table_exists: nil, columns: nil, indexes: :unfetched, foreign_keys: :unfetched)
        exists = table_exists.nil? ? model.table_exists? : table_exists
        return nil unless exists

        parts = []
        parts << '# == Schema Information'
        parts << '#'
        parts << "# Table: #{model.table_name}"
        parts << '#'
        parts << '# Columns:'
        parts.concat(format_columns_comment(model, columns: columns))
        parts << '#'

        index_lines = format_indexes_comment(model, indexes: indexes)
        if index_lines.nil?
          parts << "# Indexes: #{UNKNOWN_SCHEMA_SECTION}"
          parts << '#'
        elsif index_lines.any?
          parts << '# Indexes:'
          parts.concat(index_lines)
          parts << '#'
        end

        resolved_fks = foreign_keys == :unfetched ? table_foreign_keys(model) : foreign_keys
        foreign_key_lines = format_foreign_keys_comment(resolved_fks)
        if foreign_key_lines.nil?
          parts << "# Foreign Keys: #{UNKNOWN_SCHEMA_SECTION}"
        elsif foreign_key_lines.any?
          parts << '# Foreign Keys:'
          parts.concat(foreign_key_lines)
        end

        parts.join("\n")
      end

      def format_columns_comment(model, columns: nil)
        (columns || model.columns).map do |col|
          type_info = col.type.to_s
          type_info += "(#{col.limit})" if col.limit
          constraints = []
          constraints << 'NOT NULL' unless col.null
          constraints << "DEFAULT #{col.default.inspect}" if col.default
          constraints << 'PRIMARY KEY' if col.name == model.primary_key
          "#   #{col.name.ljust(25)} #{type_info.ljust(15)} #{constraints.join(' ')}"
        end
      end

      # @return [Array<String>, nil] nil when the indexes could not be read
      def format_indexes_comment(model, indexes: :unfetched)
        raw_indexes = indexes == :unfetched ? read_table_schema(model, :indexes) : indexes
        return nil if raw_indexes.nil?

        raw_indexes.map do |idx|
          unique = idx.unique ? ' (unique)' : ''
          "#   #{idx.name}: [#{idx.columns.join(', ')}]#{unique}"
        end
      rescue StandardError
        nil
      end

      # @param foreign_keys [Array, nil] see {#table_foreign_keys}
      # @return [Array<String>, nil] nil when the foreign keys could not be read
      def format_foreign_keys_comment(foreign_keys)
        foreign_keys&.map do |fk|
          "#   #{fk.from_table}.#{fk.column} → #{fk.to_table}"
        end
      rescue StandardError
        nil
      end

      # The table's foreign keys, read once per model: the schema header and
      # +metadata[:foreign_keys]+ are both built from this one answer.
      #
      # @param model [Class]
      # @return [Array, nil] the adapter's foreign keys, [] when the table
      #   does not exist, nil when the read failed
      def table_foreign_keys(model)
        return [] unless model.table_exists?

        read_table_schema(model, :foreign_keys)
      rescue StandardError => e
        log_schema_read_failure(model, "Failed to check the table of #{model.name}: #{e.message}")
        nil
      end

      # One schema read of the model's table, from the model's own connection
      # pool, which follows +connects_to+ and +establish_connection+ up the
      # class tree. The connection goes back to the pool after the read:
      # +model.connection+ would keep it leased to this thread for the
      # thread's life, and a worker thread holding a small pool's only
      # connection starves every other worker that needs that database.
      #
      # @param model [Class]
      # @param kind [Symbol] +:indexes+ or +:foreign_keys+
      # @return [Array, nil] what the connection returns for the table; nil
      #   when the read failed, which {#log_schema_read_failure} records
      def read_table_schema(model, kind)
        model.connection_pool.with_connection { |connection| connection.public_send(kind, model.table_name) }
      rescue StandardError => e
        log_schema_read_failure(model, "Failed to read #{kind} for #{model.name}: #{e.message}")
        nil
      end

      # Record the read being rescued, so a full run refuses a read that
      # failed on a database it otherwise read
      # ({SourceInputs::ConsumerErrors.schema_failed?}). The pool the error
      # carries wins; the model's own pool stands in when it carries none.
      #
      # @param model [Class]
      # @param message [String]
      # @param pool [Object, nil] the pool already resolved by the caller, or nil
      #   to fall back to {#model_pool}
      # @return [void]
      def log_schema_read_failure(model, message, pool: nil)
        SourceInputs::ConsumerErrors.log(self, message, pool: pool || model_pool(model))
      end

      # @return [Object, nil] the model's connection pool, nil when it has none
      def model_pool(model)
        model.connection_pool
      rescue StandardError
        nil
      end

      # Read both indexes and foreign keys in one connection-pool checkout and
      # cache per +[connection_pool, table_name]+ for this extractor instance.
      # Independent rescues keep one failing section from hiding the other, and
      # failed reads are recorded via {#log_schema_read_failure} and not cached.
      def table_schema(model)
        pool = model.connection_pool
        table_name = model.table_name
        pool_cache = ((@table_schema_cache ||= {}.compare_by_identity)[pool] ||= {})
        return pool_cache[table_name] if pool_cache.key?(table_name)

        result = pool.with_connection do |connection|
          {
            indexes: safe_schema_read(model, connection, :indexes, table_name, pool: pool),
            foreign_keys: safe_schema_read(model, connection, :foreign_keys, table_name, pool: pool)
          }
        end
        pool_cache[table_name] = result unless result[:indexes].nil? || result[:foreign_keys].nil?
        result
      rescue StandardError => e
        log_schema_read_failure(model, "Failed to read schema for #{model.name}: #{e.message}", pool: pool)
        { indexes: nil, foreign_keys: nil }
      end

      def safe_schema_read(model, connection, kind, table_name, pool: nil)
        connection.public_send(kind, table_name)
      rescue StandardError => e
        log_schema_read_failure(model, "Failed to read #{kind} for #{model.name}: #{e.message}", pool: pool)
        nil
      end

      # Read model source and inline all included concerns.
      #
      # Concern code is inserted as '# '-prefixed comment lines right after
      # the model's class declaration, matching both nested (+class Book+)
      # and compact (+class Library::Book+) declaration styles. When no
      # declaration line can be found in unconventional source, the block is
      # appended at the end instead of being silently discarded, and a
      # warning naming the model is recorded.
      #
      # @param model [Class] The ActiveRecord model class
      # @param source [String, nil] Pre-read model source (read from disk when nil)
      # @return [Array(String, Array<String>)] The concern-inlined source and
      #   the full names of the concerns actually inlined into it — the same
      #   string as each concern unit's identifier and its +:include+ edge.
      #   Returning the pair keeps metadata[:inlined_concerns] truthful —
      #   it is derived from the insertion result, never recomputed
      #   independently of what the composite source carries.
      def build_model_source_with_concerns(model, source = nil, concern_sources: nil)
        if source.nil?
          source_path = source_file_for(model)
          return ['', []] unless source_path && File.exist?(source_path)

          source = SourceFile.read(source_path)
        end

        concern_sources ||= resolved_concern_sources(model)
        return [source, []] if concern_sources.empty?

        [insert_concern_block(model, source, build_concern_block(concern_sources)),
         concern_sources.map(&:first)]
      end

      # Resolve [name, code] pairs for every concern included in the model
      # whose source file can be located.
      #
      # @param model [Class] The ActiveRecord model class
      # @return [Array<Array(String, String)>]
      def resolved_concern_sources(model)
        extract_included_modules(model).filter_map { |mod| concern_source(mod) }
      end

      # Render concern sources as a '#'-commented display block showing
      # what's mixed in.
      #
      # @param concern_sources [Array<Array(String, String)>] [name, code] pairs
      # @return [String]
      def build_concern_block(concern_sources)
        concern_sources.map do |name, code|
          indented = code.lines.map { |l| "  # #{l.rstrip}" }.join("\n")
          <<~CONCERN
            # ┌─────────────────────────────────────────────────────────────────────┐
            # │ Included from: #{name.ljust(54)}│
            # └─────────────────────────────────────────────────────────────────────┘
            #{indented}
            # ─────────────────────────── End #{name} ───────────────────────────
          CONCERN
        end.join("\n\n")
      end

      # Insert the concern block after the model's class declaration line.
      #
      # Falls back to appending at end-of-source (recording a warning) when
      # no declaration matches — dropping the block silently would leave
      # source_code contradicting metadata[:inlined_concerns].
      #
      # @param model [Class] The ActiveRecord model class
      # @param source [String] The model source
      # @param concern_block [String] Commented concern block to insert
      # @return [String]
      def insert_concern_block(model, source, concern_block)
        pattern = class_declaration_pattern(model)
        return source.sub(pattern) { "#{::Regexp.last_match(1)}\n\n#{concern_block}" } if source.match?(pattern)

        @warnings << "[#{model.name}] No class declaration matched for concern inlining; " \
                     'appending inlined concern block at end of source'
        "#{source.chomp}\n\n#{concern_block}"
      end

      # Regexp matching the model's class declaration in either nested
      # (+class Book+) or compact (+class Library::Book+) style. The word
      # boundary stops +class BookmarkError+ from claiming model Book's
      # concern block; the +(?!::)+ lookahead stops a nested
      # +class Book::Error+ from claiming it either.
      #
      # @param model [Class] The ActiveRecord model class
      # @return [Regexp]
      def class_declaration_pattern(model)
        /(class\s+(?:[\w:]+::)?#{Regexp.escape(model.name.demodulize)}\b(?!::).*$)/
      end

      # Get modules included specifically in this model (not inherited)
      def extract_included_modules(model)
        app_root = Rails.root.to_s
        parent_prefix = "#{model.module_parent}::"
        model.included_modules.select do |mod|
          next false unless mod.name
          next false if non_app_const_location?(mod, app_root)

          # Include if it's in app/models/concerns or app/controllers/concerns
          mod.name.include?('Concerns') ||
            # Or if it's namespaced under the model's parent
            mod.name.start_with?(parent_prefix) ||
            # Or if it's defined within the application
            defined_in_app?(mod)
        end
      end

      # Get modules extended specifically in this model (not inherited).
      #
      # Extended modules live on the singleton class and add class-level methods.
      # Ruby builtins (Kernel, PP, etc.) are filtered out by comparing against
      # Object.singleton_class.included_modules.
      #
      # @param model [Class] The ActiveRecord model class
      # @return [Array<Module>] App-defined modules extended by this model
      def extract_extended_modules(model)
        app_root = Rails.root.to_s
        parent_prefix = "#{model.module_parent}::"
        builtin_modules = (@builtin_singleton_modules ||=
                             Object.singleton_class.included_modules.filter_map(&:name).to_set)

        model.singleton_class.included_modules.select do |mod|
          next false unless mod.name
          next false if builtin_modules.include?(mod.name)
          next false if non_app_const_location?(mod, app_root)

          # Include if it's in app/models/concerns or app/controllers/concerns
          mod.name.include?('Concerns') ||
            # Or if it's namespaced under the model's parent
            mod.name.start_with?(parent_prefix) ||
            # Or if it's defined within the application
            defined_in_app?(mod)
        end
      end

      def non_app_const_location?(mod, app_root)
        return false unless Object.respond_to?(:const_source_location)

        cache = ((@non_app_const_cache ||= {})[app_root] ||= {}.compare_by_identity)
        return cache[mod] if cache.key?(mod)

        loc = Object.const_source_location(mod.name)
        cache[mod] = !!(loc && !app_source?(loc.first, app_root))
      end

      # Check if a module is defined within the Rails application
      #
      # @param mod [Module] The module to check
      # @return [Boolean] true if the module is defined within Rails.root
      def defined_in_app?(mod)
        app_root = Rails.root.to_s
        cache = ((@defined_in_app_cache ||= {})[app_root] ||= {}.compare_by_identity)
        return cache[mod] if cache.key?(mod)

        cache[mod] = compute_defined_in_app?(mod, app_root)
      rescue StandardError
        false
      end

      def compute_defined_in_app?(mod, app_root)
        # Fast path: const_source_location is cheaper than iterating methods
        if mod.respond_to?(:const_source_location) || Object.respond_to?(:const_source_location)
          loc = Object.const_source_location(mod.name)
          return app_source?(loc.first, app_root) if loc
        end

        # Slow path: check instance method source locations
        mod.instance_methods(false).any? do |method|
          loc = mod.instance_method(method).source_location&.first
          app_source?(loc, app_root)
        end
      end

      # Get the source code for a concern, with caching
      def concern_source(mod)
        return @concern_cache[mod.name] if @concern_cache.key?(mod.name)

        path = concern_path_for(mod)
        return nil unless path && File.exist?(path)

        @concern_cache[mod.name] = [mod.name, SourceFile.read(path), path]
      end

      # Find the file path for a concern
      def concern_path_for(mod)
        reflected = resolve_source_location(mod, app_root: Rails.root.to_s, fallback: nil)
        return reflected if app_source?(reflected, "#{Rails.root}/") && File.file?(reflected)

        possible_paths = [
          Rails.root.join("app/models/concerns/#{mod.name.underscore}.rb"),
          Rails.root.join("app/controllers/concerns/#{mod.name.underscore}.rb"),
          Rails.root.join("lib/#{mod.name.underscore}.rb")
        ]
        possible_paths.find { |p| File.exist?(p) }
      end

      # ──────────────────────────────────────────────────────────────────────
      # Metadata Extraction
      # ──────────────────────────────────────────────────────────────────────

      # Extract comprehensive metadata for retrieval and filtering
      #
      # @param model [Class] The ActiveRecord model class
      # @param source [String, nil] The model source code
      # @param inlined_concerns [Array<String>, nil] Full names of the
      #   concerns actually inlined into the unit's source_code (from
      #   {#build_model_source_with_concerns}). When nil, derived by running
      #   the same inlining — the metadata must never claim a concern the
      #   composite source does not carry.
      # @param foreign_keys [Array, nil] the table's foreign keys, as the
      #   schema header saw them (see {#table_foreign_keys})
      # @return [Hash]
      def extract_metadata(model, source = nil, inlined_concerns: nil,
                           table_exists: nil, columns: nil, foreign_keys: :unfetched, abstract: nil)
        is_abstract = abstract.nil? ? abstract_class?(model) : abstract
        callbacks = extract_callbacks(model)
        exists = if is_abstract
                   false
                 elsif table_exists.nil?
                   model.table_exists?
                 else
                   table_exists
                 end
        resolved_columns = if exists
                             columns || model.columns
                           else
                             []
                           end
        resolved_fks = if is_abstract
                         []
                       elsif foreign_keys == :unfetched
                         table_foreign_keys(model)
                       else
                         foreign_keys
                       end
        meta = {
          # Core identifiers
          table_name: is_abstract ? nil : model.table_name,
          primary_key: is_abstract ? nil : model.primary_key,
          database: database_name_for(model),
          # Who defines the class, from the file that first defines its
          # constant (#995). A gem model the application reopens stays
          # +gem+ while file_path names the application file.
          origin: SourceOrigin.constant_origin(model),

          # Relationships and behaviors
          associations: extract_associations(model),
          polymorphic_interfaces: extract_polymorphic_interfaces(model),
          validations: extract_validations(model),
          callbacks: callbacks,
          scopes: extract_scopes(model, source),
          enums: extract_enums(model),
          inlined_concerns: inlined_concerns || build_model_source_with_concerns(model, source).last,

          # Inheritance
          sti_column: is_abstract ? nil : model.inheritance_column,
          is_sti_base: is_abstract ? false : sti_base?(model, table_exists: exists),
          is_sti_child: is_abstract ? false : sti_child?(model),
          parent_class: model.superclass.name,

          # Metrics for retrieval ranking
          loc: count_loc(model, source),
          callback_count: callbacks.length,
          association_count: model.reflect_on_all_associations.size,
          validation_count: model._validators.values.flatten.size,

          # Schema info
          table_exists: exists,
          column_count: resolved_columns.size,
          column_names: exists ? model.column_names : [],
          columns: resolved_columns.map do |col|
            { 'name' => col.name, 'type' => col.sql_type, 'null' => col.null, 'default' => col.default }
          end,

          # Schema loading can define methods (including Rails' optimized
          # constructor). Reflect only after the schema reads above so a cold
          # full extraction and a warmed incremental run see the same API.
          class_methods: model.methods(false).sort,
          instance_methods: filter_instance_methods(model.instance_methods(false)).sort,
          attribute_writers: extract_attribute_writers(model, table_exists: exists),

          # Foreign keys as the connection reports them. The target table's
          # database is a graph-level concern, resolved by the
          # cross_database_edges report, not stored per model here (#280).
          foreign_keys: is_abstract ? [] : extract_foreign_keys(model, resolved_fks),

          # ActiveStorage / ActionText
          active_storage_attachments: extract_active_storage_attachments(source),
          action_text_fields: extract_action_text_fields(source),
          variant_definitions: extract_variant_definitions(source),

          # Multi-database topology
          database_roles: extract_database_roles(source),
          shard_config: extract_shard_config(source)
        }
        meta[:abstract_class] = true if is_abstract
        meta
      end

      # Extract ActiveStorage attachment declarations from source.
      #
      # Scans for +has_one_attached+ and +has_many_attached+ declarations.
      #
      # @param source [String, nil] The model source code
      # @return [Array<Hash>] Attachment declarations with :name and :type
      def extract_active_storage_attachments(source)
        return [] unless source

        attachments = []
        source.scan(/has_one_attached\s+:(\w+)/) { |m| attachments << { name: m.first, type: :has_one_attached } }
        source.scan(/has_many_attached\s+:(\w+)/) { |m| attachments << { name: m.first, type: :has_many_attached } }
        attachments
      end

      # Extract ActionText rich text field declarations from source.
      #
      # Scans for +has_rich_text+ declarations.
      #
      # @param source [String, nil] The model source code
      # @return [Array<String>] Rich text field names
      def extract_action_text_fields(source)
        return [] unless source

        source.scan(/has_rich_text\s+:(\w+)/).flatten
      end

      # Extract ActiveStorage variant definitions from source.
      #
      # Scans for +variant+ declarations inside +with_attached+ blocks.
      #
      # @param source [String, nil] The model source code
      # @return [Array<Hash>] Variant declarations with :name and :options
      def extract_variant_definitions(source)
        return [] unless source

        source.scan(/variant\s+:(\w+),\s*(.+)/).map do |name, options|
          { name: name, options: options.strip }
        end
      end

      # Extract database role configuration from connects_to database: { ... }.
      #
      # Parses +connects_to database:+ declarations and returns a hash of
      # role names to database keys (e.g. +{ writing: :primary, reading: :replica }+).
      #
      # @param source [String, nil] The model source code
      # @return [Hash, nil] Database role map or nil when not configured
      def extract_database_roles(source)
        return nil unless source

        match = source.match(/connects_to\s+database:\s*\{([^}]+)\}/)
        return nil unless match

        parse_role_hash(match[1])
      end

      # Extract shard configuration from connects_to shards: { ... }.
      #
      # Parses +connects_to shards:+ declarations and returns a hash of
      # shard names to their nested database role maps.
      # Uses a nested-brace-aware pattern to capture the full shard hash.
      #
      # @param source [String, nil] The model source code
      # @return [Hash, nil] Shard config map or nil when not configured
      def extract_shard_config(source)
        return nil unless source

        # Pattern handles one level of inner braces: { shard: { role: :db }, ... }
        match = source.match(/connects_to\s+shards:\s*\{((?:[^{}]|\{[^}]*\})*)\}/)
        return nil unless match

        shards = {}
        match[1].scan(/(\w+):\s*\{([^}]+)\}/) do |shard_name, roles_str|
          shards[shard_name.to_sym] = parse_role_hash(roles_str)
        end
        shards.empty? ? nil : shards
      end

      # Parse a key: :value hash string into a symbol-keyed hash.
      #
      # @param hash_str [String] Contents of a Ruby hash literal
      # @return [Hash] Parsed key-value pairs as symbol keys
      def parse_role_hash(hash_str)
        result = {}
        hash_str.scan(/(\w+):\s*:(\w+)/) do |key, value|
          result[key.to_sym] = value.to_sym
        end
        result
      end

      # Extract all associations with full details.
      # An association that raises while its metadata entry is built here (a
      # missing class_name, or an option Active Record refuses to resolve) is
      # skipped with a warning instead of failing {#extract_model}. Other
      # passes over associations (dependencies, polymorphic interfaces) keep
      # their own handling.
      #
      # `from_db` and `to_db` name the database each side resolves to (nil on
      # Rails 6.0, where `connection_db_config` does not exist, and nil on
      # the target side for a polymorphic or unresolvable class). `through_db`
      # names the database a has_many :through join model resolves to (#280),
      # nil for a plain association.
      # `disable_joins` is the Rails 7.0+ option read from the reflection.
      def extract_associations(model)
        from_db = database_name_for(model)
        model.reflect_on_all_associations.filter_map do |assoc|
          {
            name: assoc.name,
            type: assoc.macro, # :belongs_to, :has_many, :has_one, :has_and_belongs_to_many
            target: association_target(model, assoc),
            options: extract_association_options(assoc),
            through: assoc.options[:through],
            through_db: through_association_database(assoc),
            polymorphic: assoc.polymorphic?,
            foreign_key: assoc.foreign_key,
            inverse_of: association_inverse_name(assoc),
            from_db: from_db,
            to_db: association_target_database(assoc),
            disable_joins: assoc.options[:disable_joins] == true
          }
        rescue StandardError => e
          @warnings << "[#{model.name}] Skipping broken association #{assoc.name}: #{e.message}"
          nil
        end
      end

      # The inverse an association names. Active Record cannot compute the
      # inverse of a polymorphic belongs_to (it would need the target class)
      # and raises, so that side reports the declared +inverse_of:+ option.
      #
      # @param assoc [ActiveRecord::Reflection::AssociationReflection]
      # @return [Symbol, nil]
      def association_inverse_name(assoc)
        return assoc.inverse_of&.name unless assoc.polymorphic?

        # `inverse_of: false` opts out, so only a name counts.
        declared = assoc.options[:inverse_of]
        return nil unless declared.is_a?(Symbol) || declared.is_a?(String)

        declared.to_sym
      end

      def extract_association_options(assoc)
        assoc.options.slice(
          :dependent, :through, :source, :source_type,
          :foreign_key, :primary_key, :inverse_of,
          :counter_cache, :touch, :optional, :required,
          :class_name, :as, :foreign_type, :disable_joins
        )
      end

      # Extract all validations
      def extract_validations(model)
        model._validators.flat_map do |attribute, validators|
          validators.map do |v|
            entry = {
              attribute: attribute,
              type: v.class.name.demodulize.underscore.sub(/_validator$/, ''),
              options: v.options.except(:if, :unless, :on).transform_values { |value| stable_filter(value) },
              conditions: format_validation_conditions(v)
            }
            entry[:implicit_belongs_to] = true if implicit_belongs_to_validator?(model, v)
            entry
          end
        end
      end

      # Extract all callbacks with their full chain
      def extract_callbacks(model)
        CALLBACK_EVENTS.flat_map do |event|
          callbacks = model.send("_#{event}_callbacks")
          callbacks.map do |cb|
            {
              type: event == :before_commit ? :before_commit : :"#{cb.kind}_#{event}",
              filter: callback_filter_label(cb),
              origin: callback_origin(model, cb), # app, framework, gem or unknown (LOS-128)
              kind: cb.kind, # :before, :after, :around
              conditions: format_callback_conditions(cb)
            }
          end
        rescue StandardError
          # Widen beyond NoMethodError per CLAUDE.md — callback-chain
          # introspection can raise a variety of errors across Rails
          # versions (NameError, TypeError, LoadError for missing
          # concerns), and silently swallowing only NoMethodError left
          # the rest to crash extraction.
          []
        end.compact
      end

      # Extract scopes with their source if available.
      # Parses the full source to find each +scope+ call and the class body
      # it is written in, falling back to regex line-scanning on parse
      # failure.
      #
      # A scope written in another class's body (a model nested in this
      # file) is that class's and is left out, when the file declares the
      # model under its own name. Each entry's +confidence+
      # uses the source-reference vocabulary: +verified+ when the scope is
      # declared in the model's own class body and the live class answers
      # its name as an Active Record scope ({#live_scope?}); +static+ for
      # every other declaration: dead code, a method body that never ran,
      # an unknown owner, the regex fallback, or no model to ask. The live
      # check cannot tell which call defined the name.
      #
      # @param model [Class, nil]
      # @param source [String, nil]
      # @return [Array<Hash>] `{ name:, source:, confidence: }`
      def extract_scopes(model, source = nil)
        if source.nil?
          source_path = source_file_for(model)
          return [] unless source_path && File.exist?(source_path)

          source = SourceFile.read(source_path)
        end
        return [] unless source.match?(/\bscope\b/)

        begin
          parsed = Woods::ParseCache.parse(source)
          if parsed.success?
            extract_scopes_from_ast(parsed.value, source, model)
          else
            extract_scopes_by_regex(source.lines)
          end
        rescue StandardError
          extract_scopes_by_regex(source.lines)
        end
      end

      # Extract scopes using Prism node spans for accurate boundaries and
      # the lexical owner of each call (the innermost class or module whose
      # body holds it).
      #
      # @param root [Prism::Node] Parsed program
      # @param source [String] the source +root+ was parsed from
      # @param model [Class, nil]
      # @return [Array<Hash>]
      def extract_scopes_from_ast(root, source, model)
        calls = scope_calls(root)
        return [] if calls.empty?

        lines = source.lines
        owners = SourceNesting.lexical_scopes(source) || []
        # A declaration spelled differently from Ruby's name (`class Shop::Order`
        # inside `module Shop`) cannot be told apart from another class.
        declared = model && owners.any? { |_, _, owner| owner == model.name }
        calls.filter_map do |call|
          name = call.arguments&.arguments&.first&.slice&.delete_prefix(':')&.strip
          next if name.nil? || name.empty?

          offset = call.location.start_offset
          owner = owners.select { |start, finish, _| start <= offset && offset < finish }.last&.last
          next if declared && owner && owner != model.name

          last_line = call.block.is_a?(Prism::BlockNode) ? call.location.start_line : call.location.end_line
          verified = model && owner == model.name && live_scope?(model, name)
          { name: name, source: lines[(call.location.start_line - 1)..(last_line - 1)].join,
            confidence: verified ? 'verified' : 'static' }
        end
      end

      # Every call named +scope+, in source order.
      #
      # @param root [Prism::Node]
      # @return [Array<Prism::CallNode>]
      def scope_calls(root)
        calls = []
        pending = [root]
        while (node = pending.pop)
          calls << node if node.is_a?(Prism::CallNode) && node.name == :scope
          pending.concat(node.compact_child_nodes.reverse)
        end
        calls
      end

      # Where Active Record defines a scope's class method; an enum's value
      # scopes share it.
      SCOPE_DEFINITION_SITE = %r{/active_record/scoping/named\.rb\z}
      private_constant :SCOPE_DEFINITION_SITE

      # Whether the live class answers +name+ as a scope of its own: a class
      # method defined on the model's singleton class at Active Record's
      # scope definition site, and not one an enum generated. Nothing is
      # called. A class method of the same name, or a scope inherited from a
      # parent, is not the declaration's.
      #
      # @param model [Class]
      # @param name [String]
      # @return [Boolean]
      def live_scope?(model, name)
        scope_site?(model, name) && !enum_scope?(model, name)
      end

      # @param model [Class]
      # @param name [String]
      # @return [Boolean] true when +name+ is a scope Active Record defined on +model+ itself
      def scope_site?(model, name)
        method = model.method(name)
        method.owner == model.singleton_class && SCOPE_DEFINITION_SITE.match?(method.source_location&.first.to_s)
      rescue NameError
        false
      end

      # Whether an enum generated the scope +name+. An enum defines the
      # scopes +V+ and +not_V+ for every value, +V+ carrying its prefix and
      # suffix, or none of them (+scopes: false+). So +name+ is the enum's
      # only when the whole family it belongs to answers as scopes; an
      # explicit scope beside a scopeless enum leaves the family incomplete.
      # From Rails 6.1 a value that is not a Ruby name also defines its
      # method-friendly alias (+in-progress+ defines +in_progress+), so the
      # aliases form a family too.
      #
      # @param model [Class]
      # @param name [String]
      # @return [Boolean]
      def enum_scope?(model, name)
        return false unless model.respond_to?(:defined_enums)

        values = [name, name.delete_prefix('not_')].uniq
        model.defined_enums.each_value.any? do |mapping|
          labels = mapping.keys.map(&:to_s)
          [labels, labels.map { |label| label.gsub(ENUM_ALIAS_CHARACTERS, '_') }.uniq].uniq.any? do |spellings|
            enum_families(values, spellings).any? do |family|
              family.all? { |value| scope_site?(model, value) && scope_site?(model, "not_#{value}") }
            end
          end
        end
      end

      # The characters Active Record replaces with +_+ in an enum value's
      # method-friendly alias.
      ENUM_ALIAS_CHARACTERS = /[\W&&[:ascii:]]+/
      private_constant :ENUM_ALIAS_CHARACTERS

      # The value names an enum with +labels+ would give its scopes, for
      # each prefix and suffix under which one of +values+ is such a name.
      #
      # @param values [Array<String>]
      # @param labels [Array<String>]
      # @return [Array<Array<String>>]
      def enum_families(values, labels)
        values.product(labels).flat_map do |value, label|
          (0..(value.length - label.length)).select { |at| value[at, label.length] == label }.map do |at|
            prefix = value[0, at]
            suffix = value[(at + label.length)..]
            labels.map { |other| "#{prefix}#{other}#{suffix}" }
          end
        end.uniq
      end

      # Fallback: extract scopes by regex when AST parsing fails. A line scan
      # cannot see which class a scope belongs to, so none is verified.
      #
      # @param lines [Array<String>] Source lines
      # @return [Array<Hash>]
      def extract_scopes_by_regex(lines)
        scopes = []
        lines.each do |line|
          if line =~ /\A\s*scope\s+:(\w+)/
            scopes << { name: ::Regexp.last_match(1), source: line, confidence: 'static' }
          end
        end
        scopes
      end

      # Extract enum definitions
      def extract_enums(model)
        return {} unless model.respond_to?(:defined_enums)

        model.defined_enums.transform_values(&:to_h)
      end

      # ──────────────────────────────────────────────────────────────────────
      # Dependency Extraction
      # ──────────────────────────────────────────────────────────────────────

      # Extract what this model depends on.
      #
      # Association reflections normally become a +:model+ edge labeled with
      # the association macro. Polymorphic associations are the exception:
      # `belongs_to :commentable, polymorphic: true` names an *interface*,
      # not a model — +AssociationReflection#class_name+ camelizes the
      # association name ("Commentable") without constantizing it, so the
      # NameError rescue never fires and the edge pointed at a nonexistent
      # node, or worse, at an unrelated real constant (an app's Commentable
      # concern) mislabeled as a +:belongs_to+ model edge (#199). The
      # interface name lives in +metadata[:polymorphic_interfaces]+; an edge
      # is emitted only when the application defines a constant of that name, and carries
      # +via: :polymorphic_interface+ instead of the macro so it stays
      # distinguishable from a resolvable model reference.
      def extract_dependencies(model, source = nil, included_modules: nil)
        # Associations point to other models. `through`, `through_db`, and
        # `disable_joins` ride on the edge so the graph can report a
        # has_many :through that crosses databases without disable_joins,
        # or whose join model itself sits on a third database (#280).
        deps = model.reflect_on_all_associations.filter_map do |assoc|
          polymorphic = polymorphic_reflection?(assoc)
          target = association_target(model, assoc)
          next if polymorphic && !application_constant?(target)

          dep = { type: :model, target: target, via: polymorphic ? :polymorphic_interface : assoc.macro }
          if assoc.options[:through]
            dep[:through] = assoc.options[:through].to_s
            through_db = through_association_database(assoc)
            dep[:through_db] = through_db if through_db
          end
          dep[:disable_joins] = true if assoc.options[:disable_joins] == true
          dep
        rescue NameError => e
          @warnings << "[#{model.name}] Skipping broken association dep #{assoc.name}: #{e.message}"
          nil
        end

        deps.concat(through_chain_dependencies(model, deps))

        # The table unit this model reads, when concrete and the live schema has it.
        unless abstract_class?(model)
          table = (@table_catalog ||= TableCatalog.from_runtime(consumer: self)).for_model(model)
          deps << { type: :database_table, target: table.identifier, via: :table } if table
        end

        # Included concerns add instance-level behavior
        (included_modules || extract_included_modules(model)).each do |mod|
          deps << { type: :concern, target: mod.name, via: :include }
        end

        # Extended modules add class-level behavior (not inlined into source)
        # A `ClassMethods` module is part of the mixin that declares it; the
        # edge names that mixin, which is the unit that holds its source.
        extract_extended_modules(model).each do |mod|
          deps << { type: :concern, target: ConstantPaths.mixin_owner(mod.name), via: :extend }
        end

        # Parse source for service/mailer/job references
        if source.nil?
          source_path = source_file_for(model)
          source = SourceFile.read(source_path) if source_path && File.exist?(source_path)
        end

        if source
          deps.concat(scan_service_dependencies(source))
          deps.concat(scan_mailer_dependencies(source))
          deps.concat(scan_job_dependencies(source))
          deps.concat(scan_config_dependencies(source))

          # Other models (direct references in code, not already captured via association)
          scan_model_dependencies(source).each do |dep|
            next if dep[:target] == model.name

            deps << dep
          end
        end

        with_inheritance(consolidate_dependencies(deps), inheritance_dependency(model))
      end

      # The class an association points at, as a unit identifier.
      #
      # +class_name+ is the written string: Rails resolves `"PlanLink"` on
      # `Pricing::Model` to +Pricing::PlanLink+, and only the resolved name is
      # a unit. The reflection's own class is the runtime truth; a lexical
      # lookup from the owner's namespace stands in when it cannot be
      # computed, and the written name when nothing resolves. A polymorphic
      # name is an interface and stays as written.
      #
      # @param model [Class]
      # @param assoc [ActiveRecord::Reflection::AbstractReflection]
      # @return [String]
      def association_target(model, assoc)
        written = assoc.class_name
        return ConstantPaths.normalize(written) if polymorphic_reflection?(assoc)

        reflected_class_name(assoc) || ConstantPaths.resolve(written, owner_nesting(model)).target
      end

      # A through association's published metadata (its foreign key, its
      # target) is read from the reflections along its chain, so the model
      # depends on every model that chain passes through, not only the ones
      # it names: `has_many :parts, through: :bridges`, where Bridge's own
      # `:parts` runs through Link, reads Link's `belongs_to`. One edge per
      # chain model the model does not already reach lets a one-hop walk (the
      # `:structural` blast radius) re-extract it when Link changes (#961).
      #
      # @return [Array<Hash>] `:through_chain` edges
      def through_chain_dependencies(model, deps)
        reached = deps.to_set { |dep| dep[:target] }
        model.reflect_on_all_associations.select { |assoc| assoc.options[:through] }
             .flat_map { |assoc| through_chain_models(assoc) }.uniq
             .reject { |name| name == model.name || reached.include?(name) }
             .map { |name| { type: :model, target: name, via: :through_chain } }
      end

      # @return [Array<String>] the owners and targets of a through
      #   association's reflection chain; empty when it cannot be reflected on
      def through_chain_models(assoc)
        return [] unless assoc.respond_to?(:chain)

        assoc.chain.flat_map { |reflection| [reflection.active_record, reflection.klass] }
             .filter_map { |klass| klass.name if klass.respond_to?(:name) && !klass.name.to_s.empty? }
      rescue StandardError, LoadError
        []
      end

      # @return [String, nil] the name of the class the reflection computes
      def reflected_class_name(assoc)
        klass = assoc.klass if assoc.respond_to?(:klass)
        name = klass.name if klass.respond_to?(:name)
        name unless name.to_s.empty?
      rescue StandardError, LoadError
        nil
      end

      # @return [Array<String>] the model and its namespaces, innermost first
      def owner_nesting(model)
        parts = model.name.to_s.split('::')
        parts.size.downto(1).map { |length| parts.first(length).join('::') }
      end

      # Interface names the model takes part in: each polymorphic
      # +belongs_to+, and each +as:+ a +has_one+ or +has_many+ declares.
      #
      # @param model [Class]
      # @return [Array<String>] sorted, unique
      def extract_polymorphic_interfaces(model)
        model.reflect_on_all_associations.flat_map do |assoc|
          [(assoc.name if polymorphic_reflection?(assoc)), assoc.options[:as]]
        end.compact.map(&:to_s).uniq.sort
      end

      # Whether the application itself defines a class or module of this name.
      # A gem that happens to define the interface name is not a unit.
      #
      # @param name [String]
      # @return [Boolean]
      def application_constant?(name)
        resolution = ConstantPaths.resolve("::#{name}")
        resolution.status == :resolved && app_source?(resolution.source_file, Rails.root.to_s)
      end

      # Whether an association reflection declares a polymorphic interface.
      #
      # Guarded with +respond_to?+ because not every reflection type across
      # Rails versions exposes +#polymorphic?+ — a reflection without it is
      # treated as a plain (non-polymorphic) association.
      #
      # @param assoc [ActiveRecord::Reflection::AbstractReflection]
      # @return [Boolean]
      def polymorphic_reflection?(assoc)
        return true if assoc.respond_to?(:polymorphic?) && assoc.polymorphic?

        assoc.respond_to?(:source_reflection) && polymorphic_source?(assoc)
      end

      # A `through` association whose source association is polymorphic has
      # no single target class either: `has_one :referrer, through:
      # :account_referral, source: :referrer` over a polymorphic `belongs_to
      # :referrer` names an interface. A `source_type:` option picks one
      # concrete class out of that interface, so the association is ordinary.
      #
      # @param assoc [ActiveRecord::Reflection::ThroughReflection]
      # @return [Boolean]
      def polymorphic_source?(assoc)
        return false if assoc.options[:source_type]

        source = assoc.source_reflection
        !source.nil? && !source.equal?(assoc) && polymorphic_reflection?(source)
      rescue StandardError
        false
      end

      # The database a class resolves to, by runtime reflection.
      #
      # `connection_db_config` (Rails 6.1+) climbs to the abstract class that
      # declared `connects_to`, so a concrete model that inherits its
      # connection answers with the inherited database. This is what a
      # regex over `connects_to database:` in the source could never see.
      # Rails 6.0 has no `connection_db_config`; the answer degrades to nil.
      #
      # @param klass [Class]
      # @return [String, nil]
      def database_name_for(klass)
        return nil unless klass.respond_to?(:connection_db_config)

        config = klass.connection_db_config
        config.respond_to?(:name) ? config.name.to_s : nil
      rescue StandardError
        nil
      end

      # The database an association's target resolves to. Nil for a
      # polymorphic interface (no single class) and for a target that does
      # not constantize.
      #
      # @param assoc [ActiveRecord::Reflection::AbstractReflection]
      # @return [String, nil]
      def association_target_database(assoc)
        return nil if polymorphic_reflection?(assoc)

        database_name_for(assoc.klass)
      rescue StandardError
        nil
      end

      # The database a has_many :through association's join model resolves
      # to. Nil for a plain association, when the through reflection cannot
      # resolve its class, and on Rails 6.0 (no connection_db_config).
      #
      # @param assoc [ActiveRecord::Reflection::AbstractReflection]
      # @return [String, nil]
      def through_association_database(assoc)
        return nil unless assoc.options[:through]

        database_name_for(assoc.through_reflection.klass)
      rescue StandardError
        nil
      end

      # Foreign keys declared on the model's table, as the connection
      # reports them. The target table's database is intentionally not
      # resolved here, that is left to the graph-level cross_database_edges
      # report, which resolves it from table owners.
      #
      # @param model [Class]
      # @param foreign_keys [Array, nil] see {#table_foreign_keys}; a failed
      #   read (nil) publishes no foreign keys
      # @return [Array<Hash>] `{ from_table:, to_table:, column: }`
      def extract_foreign_keys(model, foreign_keys = table_foreign_keys(model))
        Array(foreign_keys).map do |fk|
          { from_table: fk.from_table.to_s, to_table: fk.to_table.to_s, column: fk.column.to_s }
        end
      rescue StandardError
        []
      end

      # Build a parse-friendly composite for callback side-effect analysis.
      #
      # The displayed source_code inlines concern code as comment lines — a
      # deliberate presentation choice — but Prism cannot see commented
      # code, so the standard idiom (a concern's +included do+ registering a
      # callback whose method is defined in the concern body) was invisible
      # to CallbackAnalyzer. This composite concatenates the raw model
      # source with each concern's raw module source: top-level modules
      # parse fine and the analyzer's method search walks the whole tree.
      #
      # @param model [Class] The ActiveRecord model class
      # @param source [String, nil] The raw model source
      # @param source_path [String, nil] The model's absolute source path
      # @return [Array(String, Array<Hash>)] the concatenated raw sources and
      #   the `{ start:, length:, file:, path: }` segment each part occupies,
      #   so an operation line can be reported in its own file and a method's
      #   source location placed in the composite; `[nil, nil]` when there is
      #   no model source
      def build_analysis_source(model, source, source_path = nil, concern_sources: nil)
        return [source, nil] unless source

        concerns = concern_sources || resolved_concern_sources(model)
        parts = [[source, source_path]] + concerns.map { |_name, code, path| [code, path] }
        start = 1
        segments = parts.map do |code, path|
          length = code.count("\n") + (code.end_with?("\n") ? 0 : 1)
          segment = { start: start, length: length, file: app_relative_path(path), path: path }
          # The "\n\n" join leaves two blank lines after a part ending in a
          # newline and one after a part that does not.
          start += length + (code.end_with?("\n") ? 2 : 1)
          segment
        end
        [parts.map(&:first).join("\n\n"), segments]
      end

      # @param path [String, nil] an absolute source path
      # @return [String, nil] +path+ relative to the application root, or nil
      #   when it is not under the root
      def app_relative_path(path)
        root = "#{Rails.root}/"
        path.is_a?(String) && path.start_with?(root) ? path.delete_prefix(root) : nil
      end

      # Enrich callback metadata with side-effect analysis.
      #
      # Uses CallbackAnalyzer to find each callback's method body and
      # classify its side effects (column writes, job enqueues, etc.). With
      # the model and an analysis source, the body read is the one the model
      # dispatches to, never the first definition of the name.
      # The analyzer parses real Ruby, so callers should hand it a
      # parse-friendly +analysis_source+ (raw model + raw concern code, see
      # {#build_analysis_source}) rather than the display composite whose
      # concern bodies are commented out. Falls back to +unit.source_code+
      # when no analysis source is given.
      #
      # @param unit [ExtractedUnit] The model unit with metadata[:callbacks] set
      # @param source [String, nil] The model source code
      # @param analysis_source [String, nil] Parse-friendly composite source
      # @param segments [Array<Hash>, nil] where each part of
      #   +analysis_source+ came from (see {#build_analysis_source})
      # @param model [Class, nil] the model the callbacks run on
      def enrich_callbacks_with_side_effects(unit, source, analysis_source: nil, segments: nil, model: nil)
        return unless source && unit.metadata[:callbacks]&.any?

        analyzer = CallbackAnalyzer.new(
          source_code: analysis_source || unit.source_code,
          column_names: unit.metadata[:column_names] || [],
          segments: analysis_source ? segments : nil,
          model: analysis_source ? model : nil
        )

        unit.metadata[:callbacks] = unit.metadata[:callbacks].map do |cb|
          analyzer.analyze(cb)
        end
      end

      # ──────────────────────────────────────────────────────────────────────
      # Chunking (for large models)
      # ──────────────────────────────────────────────────────────────────────

      # Build semantic chunks for large models
      def build_chunks(unit)
        chunks = []

        add_chunk(chunks, :summary, unit, build_summary_chunk(unit), :overview)
        if unit.metadata[:associations].any?
          add_chunk(chunks, :associations, unit, build_associations_chunk(unit), :relationships)
        end
        add_chunk(chunks, :callbacks, unit, build_callbacks_chunk(unit), :behavior) if unit.metadata[:callbacks].any?
        if unit.metadata[:callbacks]&.any? { |cb| cb[:side_effects] }
          add_chunk(chunks, :callback_effects, unit, build_callback_effects_chunk(unit), :behavior_analysis)
        end
        if unit.metadata[:validations].any?
          add_chunk(chunks, :validations, unit, build_validations_chunk(unit), :constraints)
        end

        chunks
      end

      def add_chunk(chunks, type, unit, content, purpose)
        return if content.nil? || content.empty?

        chunks << {
          chunk_type: type,
          identifier: "#{unit.identifier}:#{type}",
          content: content,
          content_hash: Digest::SHA256.hexdigest(content),
          metadata: { parent: unit.identifier, purpose: purpose }
        }
      end

      def build_summary_chunk(unit)
        meta = unit.metadata

        <<~SUMMARY
          # #{unit.identifier} - Model Summary

          Table: #{meta[:table_name]}
          Primary Key: #{meta[:primary_key]}
          Columns: #{meta[:column_names].join(', ')}

          ## Associations (#{meta[:associations].size})
          #{meta[:associations].map { |a| "- #{a[:type]} :#{a[:name]} → #{a[:target]}" }.join("\n")}

          ## Key Behaviors
          - Callbacks: #{meta[:callback_count]}
          - Validations: #{meta[:validation_count]}
          - Scopes: #{meta[:scopes].size}

          ## Instance Methods
          #{meta[:instance_methods].first(10).join(', ')}#{'...' if meta[:instance_methods].size > 10}
        SUMMARY
      end

      def build_associations_chunk(unit)
        meta = unit.metadata

        lines = meta[:associations].map do |a|
          opts = a[:options].map { |k, v| "#{k}: #{v}" }.join(', ')
          "#{a[:type]} :#{a[:name]}, class: #{a[:target]}#{", #{opts}" unless opts.empty?}"
        end

        <<~ASSOC
          # #{unit.identifier} - Associations

          #{lines.join("\n")}
        ASSOC
      end

      def build_callbacks_chunk(unit)
        meta = unit.metadata

        grouped = meta[:callbacks].group_by { |c| c[:type] }

        sections = grouped.map do |type, callbacks|
          callback_lines = callbacks.map { |c| format_callback_line(c) }
          "#{type}:\n#{callback_lines.join("\n")}"
        end

        <<~CALLBACKS
          # #{unit.identifier} - Callbacks

          #{sections.join("\n\n")}
        CALLBACKS
      end

      # Format a single callback line with optional side-effect annotations.
      #
      # @param callback [Hash] Callback hash, optionally with :side_effects
      # @return [String]
      def format_callback_line(callback)
        line = "  #{callback[:filter]}"

        effects = callback[:side_effects]
        return line unless effects

        annotations = []
        annotations << "writes: #{effects[:columns_written].join(', ')}" if effects[:columns_written]&.any?
        annotations << "enqueues: #{effects[:jobs_enqueued].join(', ')}" if effects[:jobs_enqueued]&.any?
        annotations << "calls: #{effects[:services_called].join(', ')}" if effects[:services_called]&.any?
        annotations << "mails: #{effects[:mailers_triggered].join(', ')}" if effects[:mailers_triggered]&.any?
        annotations << "reads: #{effects[:database_reads].join(', ')}" if effects[:database_reads]&.any?

        return line if annotations.empty?

        "#{line} [#{annotations.join('; ')}]"
      end

      # Build a narrative chunk summarizing callback side effects by lifecycle phase.
      #
      # Groups callbacks with detected side effects by lifecycle event and
      # produces a numbered, human-readable summary of what each callback does.
      #
      # @param unit [ExtractedUnit]
      # @return [String]
      def build_callback_effects_chunk(unit)
        callbacks_with_effects = unit.metadata[:callbacks].select do |cb|
          effects = cb[:side_effects]
          effects && (
            effects[:columns_written]&.any? ||
            effects[:jobs_enqueued]&.any? ||
            effects[:services_called]&.any? ||
            effects[:mailers_triggered]&.any? ||
            effects[:database_reads]&.any?
          )
        end

        return '' if callbacks_with_effects.empty?

        grouped = callbacks_with_effects.group_by { |cb| callback_lifecycle_group(cb[:type]) }

        sections = grouped.map do |group_name, callbacks|
          lines = callbacks.map { |cb| describe_callback_effects(cb) }
          "## #{group_name}\n#{lines.join("\n")}"
        end

        <<~EFFECTS
          # #{unit.identifier} - Callback Side Effects

          #{sections.join("\n\n")}
        EFFECTS
      end

      # Map a callback type to a lifecycle group name.
      #
      # @param type [Symbol]
      # @return [String]
      def callback_lifecycle_group(type)
        case type
        when :before_validation, :after_validation
          'Validation'
        when :before_save, :after_save, :around_save
          'Save Lifecycle'
        when :before_create, :after_create, :around_create
          'Create Lifecycle'
        when :before_update, :after_update, :around_update
          'Update Lifecycle'
        when :before_destroy, :after_destroy, :around_destroy
          'Destroy Lifecycle'
        when :after_commit, :after_rollback
          'After Commit'
        when :after_initialize, :after_find, :after_touch
          'Initialization'
        else
          'Other'
        end
      end

      # Describe a single callback's side effects in natural language.
      #
      # @param callback [Hash]
      # @return [String]
      def describe_callback_effects(callback)
        effects = callback[:side_effects]
        parts = []
        parts << "writes #{effects[:columns_written].join(', ')}" if effects[:columns_written]&.any?
        parts << "enqueues #{effects[:jobs_enqueued].join(', ')}" if effects[:jobs_enqueued]&.any?
        parts << "calls #{effects[:services_called].join(', ')}" if effects[:services_called]&.any?
        parts << "triggers #{effects[:mailers_triggered].join(', ')}" if effects[:mailers_triggered]&.any?
        parts << "reads via #{effects[:database_reads].join(', ')}" if effects[:database_reads]&.any?

        "- #{callback[:kind]} #{callback[:type]}: #{callback[:filter]} → #{parts.join(', ')}"
      end

      def build_validations_chunk(unit)
        meta = unit.metadata

        grouped = meta[:validations].group_by { |v| v[:attribute] }

        sections = grouped.map do |attr, validations|
          types = validations.map { |v| v[:type] }.join(', ')
          "#{attr}: #{types}"
        end

        <<~VALIDATIONS
          # #{unit.identifier} - Validations

          #{sections.join("\n")}
        VALIDATIONS
      end

      # ──────────────────────────────────────────────────────────────────────
      # Condition & Filter Helpers
      # ──────────────────────────────────────────────────────────────────────

      # Build conditions hash from validator options, converting Procs to labels
      #
      # @param validator [ActiveModel::Validator]
      # @return [Hash]
      def format_validation_conditions(validator)
        conditions = {}
        conditions[:if] = Array(validator.options[:if]).map { |c| condition_label(c) } if validator.options[:if]
        if validator.options[:unless]
          conditions[:unless] = Array(validator.options[:unless]).map do |c|
            condition_label(c)
          end
        end
        conditions[:on] = validator.options[:on] if validator.options[:on]
        conditions
      end

      # Build conditions hash from callback ivars (not .options, which doesn't exist)
      #
      # @param callback [ActiveSupport::Callbacks::Callback]
      # @return [Hash]
      def format_callback_conditions(callback)
        conditions = {}
        scopes = []

        if callback.instance_variable_defined?(:@if)
          if_conds = Array(callback.instance_variable_get(:@if)).reject do |condition|
            scope = generated_on_scope(condition)
            scopes.concat(scope) if scope
            scope
          end
          conditions[:if] = if_conds.map { |c| condition_label(c) } if if_conds.any?
        end

        if callback.instance_variable_defined?(:@unless)
          unless_conds = Array(callback.instance_variable_get(:@unless))
          conditions[:unless] = unless_conds.map { |c| condition_label(c) } if unless_conds.any?
        end

        conditions[:on] = scopes.map(&:to_s).uniq if scopes.any?
        conditions
      end

      # The `on:` actions a Rails-generated condition encodes, read from the
      # lambda's captured local without calling it; nil for any other
      # condition, an application lambda included.
      #
      # @param condition [Object] one entry of a callback's @if
      # @return [Array<Symbol>, nil]
      def generated_on_scope(condition)
        return nil unless condition.is_a?(Proc)

        file = condition.source_location&.first.to_s
        local = GENERATED_ON_SCOPES.find { |pattern, _| file.match?(pattern) }&.last
        return nil unless local && condition.binding.local_variable_defined?(local)

        value = condition.binding.local_variable_get(local)
        value = value[:on] if local == :options && value.is_a?(Hash)
        scope = Array(value).map(&:to_sym)
        scope.empty? ? nil : scope
      rescue StandardError
        nil
      end

      # Detect Rails-generated implicit belongs_to presence validators.
      #
      # `belongs_to` (with belongs_to_required_by_default, Rails 5+)
      # registers an ActiveRecord PresenceValidator on the association
      # attribute. Reflection offers no declaration provenance — the
      # validator class and its #validate source_location are identical for
      # an explicit `validates :assoc, presence: true` — so this flags any
      # AR presence validator whose attributes are all belongs_to
      # association names. (The previous source_location heuristic matched
      # EVERY AR presence validator, since PresenceValidator#validate is
      # always defined in the gem, never under Rails.root.)
      #
      # @param model [Class] The ActiveRecord model class
      # @param validator [ActiveModel::Validator]
      # @return [Boolean]
      def implicit_belongs_to_validator?(model, validator)
        return false unless defined?(ActiveRecord::Validations::PresenceValidator)
        return false unless validator.is_a?(ActiveRecord::Validations::PresenceValidator)

        belongs_to_names = model.reflect_on_all_associations(:belongs_to).map { |r| r.name.to_sym }
        return false if belongs_to_names.empty?

        attributes = validator.respond_to?(:attributes) ? Array(validator.attributes) : []
        attributes.any? && attributes.all? { |a| belongs_to_names.include?(a.to_sym) }
      rescue StandardError
        false
      end

      # Every attribute an instance accepts through a public writer, by name
      # (woods#797): writers the class, its concerns and any other module
      # define (association and collection-id writers, nested attributes,
      # +has_secure_password+, store accessors, +attr_accessor+), plus the
      # attribute names and aliases whose writers Rails generates lazily.
      # Writers +ActiveRecord::Base+ itself defines (+attributes=+, +id=+) are
      # left out, as are internal +_+-prefixed and operator writers.
      #
      # Attribute names count whether or not their methods are generated yet,
      # so a cold run and a warmed one publish the same list.
      #
      # @param model [Class] The ActiveRecord model class
      # @return [Array<String>] Sorted writer names, without the trailing +=+
      def extract_attribute_writers(model, table_exists: nil)
        framework = defined?(ActiveRecord::Base) ? ActiveRecord::Base.public_instance_methods : []
        names = (model.public_instance_methods - framework).filter_map do |method_name|
          method_name.to_s.delete_suffix('=') if ATTRIBUTE_WRITER_PATTERN.match?(method_name.to_s)
        end
        exists = table_exists.nil? ? model.table_exists? : table_exists
        if exists
          names.concat(model.attribute_names.map(&:to_s))
          names.concat(model.attribute_aliases.keys.map(&:to_s)) if model.respond_to?(:attribute_aliases)
        end
        names.uniq.sort
      end

      # Filter out ActiveRecord-internal generated instance methods
      #
      # @param methods [Array<Symbol>]
      # @return [Array<Symbol>]
      def filter_instance_methods(methods)
        methods.reject do |method_name|
          AR_INTERNAL_METHOD_PATTERN.match?(method_name.to_s)
        end
      end

      # Rails answers descends_from_active_record? from the inheritance column,
      # so the call raises for a model whose table is absent (a framework
      # model the application never installed). The class tree still
      # answers it: a model descends from Active Record when its parent is
      # Base or abstract, and is otherwise an STI child of that parent.
      #
      # @param model [Class]
      # @return [Boolean]
      def descends_from_active_record?(model)
        model.descends_from_active_record?
      rescue StandardError
        raise if table_present?(model)

        parent = model.superclass
        parent == ActiveRecord::Base || (parent.respond_to?(:abstract_class?) && parent.abstract_class?)
      end

      def table_present?(model)
        model.table_exists?
      rescue StandardError
        false
      end

      # True STI base detection: requires both descends_from_active_record? AND
      # the inheritance column actually exists in the table
      #
      # @param model [Class]
      # @return [Boolean]
      def sti_base?(model, table_exists: nil)
        return false unless descends_from_active_record?(model)

        exists = table_exists.nil? ? model.table_exists? : table_exists
        return false unless exists

        model.column_names.include?(model.inheritance_column)
      end

      # Detect STI child classes (superclass is a concrete AR model, not AR::Base)
      #
      # @param model [Class]
      # @return [Boolean]
      def sti_child?(model)
        return false if descends_from_active_record?(model)

        model.superclass < ActiveRecord::Base && model.superclass != ActiveRecord::Base
      end

      # ──────────────────────────────────────────────────────────────────────
      # Helper methods
      # ──────────────────────────────────────────────────────────────────────

      def count_loc(model, source = nil)
        if source
          source.lines.count { |l| l.strip.present? && !l.strip.start_with?('#') }
        else
          path = source_file_for(model)
          return 0 unless path && File.exist?(path)

          SourceFile.readlines(path).count { |l| l.strip.present? && !l.strip.start_with?('#') }
        end
      end

      # Build a content-addressed digest of every source, concern, schema, and
      # live-reflection input that determines {#extract_model}'s output (WDS-269).
      # Returns nil when memoization is disabled, schema reads failed, any
      # association raises NameError, or an input is not JSON-representable.
      def compute_memo_digest(model, source_path:, source:, namespace:, included_modules:,
                              concern_sources:, abstract:, table_exists:, columns:, schema:)
        return nil unless @memo && !schema[:indexes].nil? && !schema[:foreign_keys].nil?

        assoc_facts = memo_association_facts(model)
        return nil unless assoc_facts

        callbacks = extract_callbacks(model)
        payload = [
          model.name,
          app_relative_path(source_path) || source_path,
          namespace,
          model.superclass.name,
          SourceOrigin.constant_origin(model),
          inheritance_dependency(model),
          source ? Digest::SHA256.hexdigest(source) : nil,
          concern_sources.map { |n, code, path| [n, Digest::SHA256.hexdigest(code), app_relative_path(path) || path] },
          included_modules.map(&:name),
          extract_extended_modules(model).map(&:name),
          memo_schema_facts(model, abstract: abstract, table_exists: table_exists, columns: columns, schema: schema),
          memo_runtime_facts(model, abstract: abstract, table_exists: table_exists, callbacks: callbacks),
          assoc_facts
        ]
        ModelUnitMemo.digest_inputs(payload)
      rescue ModelUnitMemo::UnserializableValue
        nil
      end

      def memo_schema_facts(model, abstract:, table_exists:, columns:, schema:)
        table_id = if abstract
                     nil
                   else
                     (@table_catalog ||= TableCatalog.from_runtime(consumer: self)).for_model(model)&.identifier
                   end
        [
          abstract,
          table_exists,
          abstract ? nil : model.table_name,
          abstract ? nil : model.primary_key,
          database_name_for(model),
          table_id,
          table_exists ? model.column_names : [],
          columns.map { |c| [c.name, c.type.to_s, c.sql_type, c.limit, c.null, c.default] },
          schema[:indexes].map { |i| [i.name, i.columns, i.unique] },
          schema[:foreign_keys].map do |fk|
            [fk.from_table, fk.column, fk.to_table, fk.primary_key, fk.name, fk.on_delete, fk.on_update]
          end
        ]
      end

      def memo_runtime_facts(model, abstract:, table_exists:, callbacks:)
        [
          abstract ? nil : model.inheritance_column,
          abstract ? false : sti_base?(model, table_exists: table_exists),
          abstract ? false : sti_child?(model),
          callbacks,
          memo_callback_dispatch(model, callbacks),
          extract_validations(model),
          extract_enums(model),
          extract_polymorphic_interfaces(model),
          model.methods(false).sort,
          filter_instance_methods(model.instance_methods(false)).sort,
          extract_attribute_writers(model, table_exists: table_exists),
          model.ancestors.map(&:name)
        ]
      end

      def memo_association_facts(model)
        model.reflect_on_all_associations.map do |assoc|
          polymorphic = polymorphic_reflection?(assoc)
          target = association_target(model, assoc)
          through = assoc.options[:through]&.to_s
          [
            assoc.macro, assoc.name, target, polymorphic,
            polymorphic ? application_constant?(target) : nil,
            assoc.options.except(:through).each_with_object({}) do |(k, v), out|
              out[k.to_s] = stable_option_digest_value(v)
            end,
            through,
            through ? through_association_database(assoc) : nil,
            through ? through_chain_models(assoc) : nil
          ]
        end
      rescue NameError
        nil
      end

      def stable_option_digest_value(value)
        case value
        when Proc
          ['proc', value.source_location]
        when Array
          value.map { |item| stable_option_digest_value(item) }
        when Hash
          value.each_with_object({}) { |(k, v), out| out[k.to_s] = stable_option_digest_value(v) }
        when nil, true, false, Integer, Float, String, Symbol
          value
        else
          value.to_s
        end
      end

      def memo_callback_dispatch(model, callbacks)
        callbacks.map do |cb|
          filter = cb[:filter]
          next nil unless filter.is_a?(String) && filter.match?(/\A[a-zA-Z_]\w*[!?=]?\z/)
          next nil unless model.method_defined?(filter) || model.private_method_defined?(filter)

          chain = []
          method = model.instance_method(filter)
          while method
            chain << [method.owner.name, method.source_location]
            method = method.super_method
          end
          chain
        rescue NameError
          nil
        end
      end
    end
  end
end
