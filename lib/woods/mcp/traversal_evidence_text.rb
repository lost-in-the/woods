# frozen_string_literal: true

require_relative '../edge_evidence'
require_relative 'traversal_evidence_index'

module Woods
  module MCP
    # Equivalent evidence for all text renderers; JSON retains the same records.
    module TraversalEvidenceText
      # One line that defines the `evidence` attribute's values.
      EVIDENCE_LEGEND = "Evidence: #{EdgeEvidence::LEGEND} unknown = no classification in this build. " \
                        'None means the code runs.'.freeze

      def self.lines(explanation)
        return [] unless explanation

        lines = ['',
                 'Recorded relationships (original source -> target; ' \
                 "traversal: #{value(explanation, :direction)}):",
                 "Root identity: #{identity(value(explanation, :root))}"]
        value(explanation, :edges).each do |id, edge|
          attributes = TraversalEvidenceIndex::ATTRIBUTES.map do |attribute|
            stored = value(edge, attribute)
            "#{attribute}=#{stored.nil? ? 'unknown' : stored}"
          end
          member = target_member_attribute(value(edge, :target_member))
          attributes << member if member
          lines << "#{id}: #{identity(value(edge, :source))} -> #{identity(value(edge, :target))}; " \
                   "#{attributes.join('; ')}; evidence=#{evidence(edge)}"
        end
        lines << EVIDENCE_LEGEND if value(explanation, :edges).any?
        lines << 'Witnesses: direct = recorded root relationship; ' \
                 'transitive = inferred reachability, not observed execution.'
        value(explanation, :witnesses).each do |identifier, witness|
          lines << witness_line(identifier, witness)
        end
        lines
      end

      def self.identity(endpoint)
        type = value(endpoint, :type)
        label = if type
                  type
                else
                  candidates = value(endpoint, :candidate_types) || []
                  "#{value(endpoint, :resolution)}; " \
                    "candidate types: #{candidates.empty? ? 'none' : candidates.join(', ')}"
                end
        "#{value(endpoint, :identifier)} (#{label})"
      end

      def self.evidence(edge)
        EdgeEvidence.label(value(edge, :evidence) || EdgeEvidence::UNKNOWN, value(edge, :evidence_mixed))
      end

      def self.witness_line(identifier, witness)
        parent = value(witness, :parent) || 'none'
        edge = value(witness, :edge_id) || 'none'
        complete = value(witness, :typed_path_complete) ? 'yes' : 'no'
        context = value(witness, :context) ? 'yes' : 'no'
        selection = value(witness, :selection)
        "#{identifier}: #{value(witness, :impact)}; parent=#{parent}; edge=#{edge}; " \
          "witness types unambiguous=#{complete}; context only=#{context}#{"; selection=#{selection}" if selection}"
      end

      def self.target_member_attribute(member)
        return nil unless member.is_a?(Hash)

        kind = value(member, :kind)
        name = value(member, :name)
        return nil unless kind && name

        details = []
        resolution = value(member, :resolution)
        details << resolution if resolution
        owner = value(member, :owner)
        details << "owner=#{owner}" if owner
        defined_in = value(member, :defined_in)
        details << "defined_in=#{defined_in}" if defined_in
        file = value(member, :file)
        line = value(member, :line)
        details << "file=#{line ? "#{file}:#{line}" : file}" if file
        suffix = details.empty? ? '' : " (#{details.join('; ')})"
        "target_member=#{kind}:#{name}#{suffix}"
      end

      def self.value(hash, key)
        hash.key?(key.to_sym) ? hash[key.to_sym] : hash[key.to_s]
      end
      private_class_method :identity, :evidence, :witness_line, :target_member_attribute, :value
    end
  end
end
