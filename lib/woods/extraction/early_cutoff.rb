# frozen_string_literal: true

require 'digest'
require 'json'
require_relative '../extracted_form'

module Woods
  module Extraction
    # Decides whether an incremental edit to a Ruby file left every external
    # fact visible to reverse dependents unchanged, allowing blast-radius
    # propagation from that file to stop after re-extracting the file itself.
    module EarlyCutoff
      # Unit types whose reverse dependents only observe declared interfaces,
      # reflected metadata, and graph edges — never raw inlined source or
      # template/fragment resolution.
      ELIGIBLE_TYPES = %i[model service poro job mailer serializer controller].freeze

      # Reverse edge vias along which a dependent may read the target's body,
      # inherit its methods/callbacks/actions, walk a through-association chain,
      # or resolve a render target. Any target with an incoming edge of one of
      # these kinds never cuts off propagation.
      BLOCKING_VIAS = %i[
        include extend prepend inheritance through_chain render partial layout
      ].flat_map { |via| [via, via.to_s] }.freeze

      # Metadata keys derived strictly from a unit's own body lines that no
      # reverse dependent reads during extraction.
      IGNORED_METADATA_KEYS = %w[
        lines loc source_size source_line_map methods method_table callback_sites
        method_effects method_effects_truncated references
      ].freeze

      module_function

      # Canonical SHA-256 digest of the external contract carried by a
      # string-keyed unit JSON document.
      #
      # @param unit_json [Hash, nil]
      # @param reference_edges [Array<Hash>] pass-added edges on a published unit
      # @return [String, nil]
      def contract_digest(unit_json, reference_edges: [])
        return nil unless unit_json.is_a?(Hash)

        cleaned = ExtractedForm.without_flow_annotation(unit_json)
        deps = ExtractedForm.own_dependencies(cleaned['dependencies'], reference_edges)
        return nil unless deps

        meta = normalize_contract_metadata(cleaned['metadata'])
        payload = [
          cleaned['type'].to_s,
          cleaned['identifier'].to_s,
          cleaned['file_path'].to_s,
          cleaned['namespace'],
          canonical_json_value(canonical_dependencies(deps)),
          canonical_json_value(meta)
        ]
        Digest::SHA256.hexdigest(JSON.generate(payload))
      rescue StandardError
        nil
      end

      # Whether blast-radius propagation from `path` can stop after
      # direct re-extraction of `path`'s own units finished.
      #
      # @param path_snapshot [Hash, nil] captured before re-extraction
      # @param after_owners [Array<Array(String, Symbol)>]
      # @param after_contracts [Hash{String => String, nil}]
      # @param after_decl [String, nil]
      # @param processed_ids [Set<String>]
      # @return [Boolean]
      def cut_off?(path_snapshot, after_owners:, after_contracts:, after_decl:, processed_ids:)
        return false unless declarations_and_owners_match?(path_snapshot, after_owners, after_decl)

        path_snapshot[:before_owners].all? do |id, type|
          owner_cut_off?(id, type, path_snapshot, after_contracts, processed_ids)
        end
      end

      def normalize_contract_metadata(metadata)
        return {} unless metadata.is_a?(Hash)

        stripped = ExtractedForm.without_tables(ExtractedForm.without_git(metadata)).except(*IGNORED_METADATA_KEYS)
        strip_line_derived_fields(stripped)
      end
      private_class_method :normalize_contract_metadata

      def strip_line_derived_fields(metadata)
        out = metadata.dup
        %w[callbacks filters].each do |key|
          list = out[key]
          next unless list.is_a?(Array)

          out[key] = list.map { |item| item.is_a?(Hash) ? strip_line_keys(item) : item }
        end
        out
      end
      private_class_method :strip_line_derived_fields

      def strip_line_keys(value)
        case value
        when Hash
          value.except('line', 'declaration').transform_values { |v| strip_line_keys(v) }
        when Array
          value.map { |item| strip_line_keys(item) }
        else
          value
        end
      end
      private_class_method :strip_line_keys

      def declarations_and_owners_match?(path_snapshot, after_owners, after_decl)
        return false unless path_snapshot
        return false if path_snapshot[:before_decl].nil? || after_decl != path_snapshot[:before_decl]

        before_owners = path_snapshot[:before_owners]
        before_owners.any? && before_owners == after_owners
      end
      private_class_method :declarations_and_owners_match?

      def owner_cut_off?(id, type, path_snapshot, after_contracts, processed_ids)
        return false unless ELIGIBLE_TYPES.include?(type) && path_snapshot[:single_type][id]
        return false if path_snapshot[:blocked][id] || !processed_ids.include?(id)

        before_contract = path_snapshot[:contracts][id]
        !before_contract.nil? && after_contracts[id] == before_contract
      end
      private_class_method :owner_cut_off?

      def canonical_dependencies(deps)
        Array(deps).map { |dep| canonical_json_value(dep) }.sort_by { |dep| JSON.generate(dep) }
      end
      private_class_method :canonical_dependencies

      def canonical_json_value(value)
        case value
        when Hash
          value.keys.map(&:to_s).sort.each_with_object({}) do |k, out|
            raw = value.key?(k) ? value[k] : value[k.to_sym]
            out[k] = canonical_json_value(raw)
          end
        when Array
          value.map { |item| canonical_json_value(item) }
        else
          value
        end
      end
      private_class_method :canonical_json_value
    end
  end
end
