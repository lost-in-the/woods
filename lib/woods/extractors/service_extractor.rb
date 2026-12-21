# frozen_string_literal: true

require_relative '../source_file'
require_relative '../source_inputs/consumer_errors'

require_relative 'shared_utility_methods'
require_relative 'shared_dependency_scanner'
require_relative 'method_effects'
require_relative 'source_nesting'
require_relative 'state_access_scanner'

module Woods
  module Extractors
    # ServiceExtractor handles service object extraction.
    #
    # Service objects often contain the most important business logic.
    # Unlike models (which are discovered via ActiveRecord), services
    # are discovered by scanning conventional directories.
    #
    # We extract:
    # - Public interface (call/perform/execute methods)
    # - Dependencies (what models/services/jobs they use)
    # - Error classes (custom exceptions defined)
    # - Input/output patterns
    #
    # @example
    #   extractor = ServiceExtractor.new
    #   units = extractor.extract_all
    #   checkout = units.find { |u| u.identifier == "CheckoutService" }
    #
    class ServiceExtractor
      include SharedUtilityMethods
      include SharedDependencyScanner
      include SourceNesting

      # Directories to scan for service objects
      SERVICE_DIRECTORIES = %w[
        app/services
        app/interactors
        app/operations
        app/commands
        app/use_cases
      ].freeze

      def initialize
        @directories = SERVICE_DIRECTORIES.map { |d| Rails.root.join(d) }
                                          .select(&:directory?)
      end

      # Extract all service objects
      #
      # @return [Array<ExtractedUnit>] List of service units
      def extract_all
        find_files_in_directories(@directories).filter_map do |file|
          extract_service_file(file)
        end
      end

      # Extract a single service file
      #
      # @param file_path [String] Path to the service file
      # @return [ExtractedUnit, nil] The extracted unit or nil if not a service
      def extract_service_file(file_path)
        source = SourceFile.read(file_path)
        # Zeitwerk-governed naming first (G-1): a file under a managed
        # autoload path is named for the constant its path spells, so
        # `module Domain; class Container; class Parser` names the file's
        # Parser, not the wrapper. Position-aware nesting scan (#174) and the
        # path-based convention remain the fallbacks for unmanaged or
        # unconventional files.
        class_name = governed_class_name(file_path, source) ||
                     qualified_first_class_name(source) ||
                     extract_class_name(file_path, source, '(?:services|interactors|operations|commands|use_cases)')

        return nil unless class_name
        return nil if skip_file?(source)

        unit = ExtractedUnit.new(
          type: :service,
          identifier: class_name,
          file_path: file_path
        )

        unit.namespace = extract_namespace(class_name)
        unit.source_code = annotate_source(source, class_name)
        unit.metadata = extract_metadata(source, class_name, file_path)
        unit.dependencies = with_inheritance(extract_dependencies(source),
                                             inheritance_dependency(class_name, file_path: file_path))
        MethodEffects.apply(unit, source)

        unit
      rescue StandardError => e
        SourceInputs::ConsumerErrors.log(self, "Failed to extract service #{file_path}: #{e.message}")
        nil
      end

      private

      # ──────────────────────────────────────────────────────────────────────
      # Source Annotation
      # ──────────────────────────────────────────────────────────────────────

      # Add annotations to help with retrieval
      def annotate_source(source, class_name)
        entry_points = detect_entry_points(source)

        annotation = <<~ANNOTATION
          # ╔═══════════════════════════════════════════════════════════════════════╗
          # ║ Service: #{class_name.ljust(60)}║
          # ║ Entry Points: #{entry_points.join(', ').ljust(55)}║
          # ╚═══════════════════════════════════════════════════════════════════════╝

        ANNOTATION

        annotation + source
      end

      # ──────────────────────────────────────────────────────────────────────
      # Metadata Extraction
      # ──────────────────────────────────────────────────────────────────────

      def extract_metadata(source, _class_name, file_path)
        metadata = {
          # Entry points
          public_methods: extract_public_methods(source),
          entry_points: detect_entry_points(source),
          class_methods: extract_class_methods(source),

          # Patterns
          is_callable: source.match?(/def (self\.)?call\b/),
          is_interactor: source.match?(/include\s+Interactor/),
          uses_dry_monads: source.match?(/include\s+Dry::Monads/),

          # Dependency injection
          initialize_params: extract_initialize_params(source),
          injected_dependencies: extract_injected_deps(source),

          # Error handling
          custom_errors: extract_custom_errors(source),
          rescues: extract_rescue_handlers(source),

          # Return patterns
          return_type: infer_return_type(source),

          # Metrics
          loc: source.lines.count { |l| l.strip.present? && !l.strip.start_with?('#') },
          method_count: source.scan(/def\s+(?:self\.)?\w+/).size,
          complexity: estimate_complexity(source),

          # Directory context (what kind of service pattern)
          service_type: infer_service_type(file_path)
        }
        state_access = StateAccessScanner.scan(source)
        metadata[:state_access] = state_access if state_access
        metadata
      end

      def extract_injected_deps(source)
        # Look for attr_reader/accessor that match common dependency patterns
        deps = []

        source.scan(/attr_(?:reader|accessor)\s+(.+)/) do |match|
          match[0].scan(/:(\w+)/).flatten.each do |attr|
            deps << attr if attr.match?(/service|repository|client|adapter|gateway|notifier|mailer/)
          end
        end

        # Also look for initialize assignments
        source.scan(/@(\w+)\s*=\s*(\w+)/) do |ivar, value|
          deps << ivar if value.match?(/Service|Client|Repository|Adapter|Gateway/)
        end

        deps.uniq
      end

      def extract_rescue_handlers(source)
        source.scan(/rescue\s+([\w:]+)/).flatten.uniq
      end

      def infer_return_type(source)
        return :dry_monad if source.match?(/Success\(|Failure\(/)
        return :result_object if source.match?(/Result\.new|OpenStruct\.new/)
        return :boolean if source.match?(/def call.*?(?:true|false)\s*$/m)

        :unknown
      end

      def estimate_complexity(source)
        # Simple cyclomatic complexity estimate
        branches = source.scan(/\b(?:if|unless|elsif|when|while|until|for|rescue|&&|\|\|)\b/).size
        branches + 1
      end

      def infer_service_type(file_path)
        case file_path
        when /interactors/ then :interactor
        when /operations/ then :operation
        when /commands/ then :command
        when /use_cases/ then :use_case
        else :service
        end
      end

      # ──────────────────────────────────────────────────────────────────────
      # Dependency Extraction
      # ──────────────────────────────────────────────────────────────────────

      def extract_dependencies(source)
        source = CommentBlanking.ruby(source)
        deps = scan_common_dependencies(source)

        # Interactors
        source.scan(/(\w+Interactor)(?:\.|::)/).flatten.uniq.each do |interactor|
          deps << { type: :interactor, target: interactor, via: :code_reference }
        end

        # External API clients
        source.scan(/(\w+Client)(?:\.|::new)/).flatten.uniq.each do |client|
          deps << { type: :api_client, target: client, via: :code_reference }
        end

        # HTTP calls
        if source.match?(/HTTParty|Faraday|RestClient|Net::HTTP/)
          deps << { type: :external, target: :http_api, via: :external_call }
        end

        # Redis
        if source.match?(/Redis\.current|REDIS|Sidekiq\.redis/)
          deps << { type: :infrastructure, target: :redis, via: :code_reference }
        end

        consolidate_dependencies(deps)
      end
    end
  end
end
