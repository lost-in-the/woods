# frozen_string_literal: true

require 'psych'
require 'yaml'

require_relative '../git_source_filter'
require_relative '../source_file'
require_relative '../source_inputs/consumer_errors'
require_relative 'config_file_extractor'
require_relative 'shared_utility_methods'

module Woods
  module Extractors
    # I18nExtractor handles internationalization locale file extraction.
    #
    # Parses YAML files from `config/locales/` to extract translation keys,
    # locale information, and key structure. Each locale file becomes one
    # ExtractedUnit.
    #
    # @example
    #   extractor = I18nExtractor.new
    #   units = extractor.extract_all
    #   en = units.find { |u| u.identifier == "en.yml" }
    #
    class I18nExtractor
      include SharedUtilityMethods

      # Directories to scan for locale files
      I18N_DIRECTORIES = %w[
        config/locales
      ].freeze

      MAX_BYTES = 1_048_576
      MAX_YAML_NODES = 50_000
      MAX_YAML_DEPTH = 32

      class YamlExpansionError < StandardError; end

      def initialize
        @root = Rails.root.to_s
        @directories = I18N_DIRECTORIES.map { |d| Rails.root.join(d) }
                                       .select(&:directory?)
      end

      # Extract all locale files
      #
      # @return [Array<ExtractedUnit>] List of i18n units
      def extract_all
        find_files_in_directories(@directories, '**/*.yml').filter_map do |file|
          extract_i18n_file(file)
        end
      end

      # Extract a single locale file
      #
      # @param file_path [String] Path to the YAML locale file
      # @return [ExtractedUnit, nil] The extracted unit or nil on failure
      def extract_i18n_file(file_path)
        return nil unless readable_target?(file_path.to_s)

        source = SourceFile.read(file_path)
        return nil if source.bytesize > MAX_BYTES

        data = safe_load_bounded(source)

        return nil unless data.is_a?(Hash) && data.any?

        identifier = build_identifier(file_path)
        locale = data.keys.first

        unit = ExtractedUnit.new(
          type: :i18n,
          identifier: identifier,
          file_path: file_path
        )

        unit.namespace = locale
        unit.source_code = source
        unit.metadata = build_metadata(data, locale)
        unit.dependencies = []

        unit
      rescue StandardError => e
        SourceInputs::ConsumerErrors.log(self, "Failed to extract i18n #{file_path}: #{e.class}")
        nil
      end

      private

      def readable_target?(file_path)
        return false unless File.file?(file_path) && File.size(file_path) <= MAX_BYTES

        root_real = File.realpath(@root)
        target_real = File.realpath(file_path)
        prefix = root_real.end_with?('/') ? root_real : "#{root_real}/"
        return false unless target_real.start_with?(prefix)

        relative = file_path.delete_prefix("#{@root}/")
        resolved_relative = target_real.delete_prefix(prefix)
        if ConfigFileExtractor.secret_path?(relative) || ConfigFileExtractor.secret_path?(resolved_relative)
          return false
        end

        !(@git_filter ||= GitSourceFilter.new(root: @root)).skip_reason(relative)
      rescue SystemCallError
        false
      end

      def safe_load_bounded(source)
        stream = Psych.parse_stream(source)
        verify_yaml_bounds!(stream) if stream
        # aliases: true — locale files commonly share defaults via anchors
        # (`<<: *defaults`); without it Psych 4+ raises AliasesNotEnabled and
        # the whole file is silently dropped (#203). Bounds above reject alias
        # amplification before expansion runs.
        YAML.safe_load(source, permitted_classes: [Symbol, Date, Time, Regexp], aliases: true)
      end

      def verify_yaml_bounds!(stream)
        anchors = {}
        visits = [0]
        walk_yaml_node(stream, anchors, visits, 0)
      end

      def walk_yaml_node(node, anchors, visits, depth)
        raise YamlExpansionError, 'YAML nesting depth limit exceeded' if depth > MAX_YAML_DEPTH

        visits[0] += 1
        raise YamlExpansionError, 'YAML expansion node limit exceeded' if visits[0] > MAX_YAML_NODES

        if node.is_a?(Psych::Nodes::Alias)
          target = anchors[node.anchor]
          walk_yaml_node(target, anchors, visits, depth + 1) if target
          return
        end

        anchors[node.anchor] = node if node.respond_to?(:anchor) && node.anchor
        Array(node.children).each { |child| walk_yaml_node(child, anchors, visits, depth + 1) }
      end

      # Build a readable identifier from the file path.
      #
      # @param file_path [String] Absolute path
      # @return [String] Relative identifier like "en.yml" or "models/en.yml"
      def build_identifier(file_path)
        relative = file_path.sub("#{Rails.root}/", '')
        relative.sub(%r{^config/locales/}, '')
      end

      # Build metadata for the locale file.
      #
      # @param data [Hash] Parsed YAML data
      # @param locale [String] The locale key (e.g., "en")
      # @return [Hash]
      def build_metadata(data, locale)
        locale_data = data[locale] || {}
        key_paths = flatten_keys(locale_data)

        {
          locale: locale,
          key_count: key_paths.size,
          top_level_keys: locale_data.is_a?(Hash) ? locale_data.keys : [],
          key_paths: key_paths
        }
      end

      # Flatten a nested hash into dot-notation key paths.
      #
      # @param hash [Hash] Nested hash to flatten
      # @param prefix [String] Current key prefix
      # @return [Array<String>] Flattened key paths
      def flatten_keys(hash, prefix = '')
        return ["#{prefix}(leaf)"] unless hash.is_a?(Hash)

        hash.flat_map do |key, value|
          full_key = prefix.empty? ? key.to_s : "#{prefix}.#{key}"
          if value.is_a?(Hash)
            flatten_keys(value, full_key)
          else
            [full_key]
          end
        end
      end
    end
  end
end
