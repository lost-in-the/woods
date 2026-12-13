# frozen_string_literal: true

require 'json'
require 'set'
require_relative '../index_file'

module Woods
  module Extraction
    # Which controllers' flow documents step into a set of units, read from
    # the previous generation's flow inverse (`flows/by_unit.json`, #763).
    #
    # An incremental run reassembles a controller's flows when the dependency
    # graph puts the controller near a change ({Extractor#flow_scope_for}).
    # The flow assembler can step into a unit the graph holds no edge to, for
    # example a lib class instantiated inside an action. A change to that unit
    # then leaves the controller's flow carried forward with the old step
    # lines (#945). The inverse records every expanded step, so it names
    # those controllers directly.
    #
    # A generation written before the inverse existed has none; its published
    # flow documents are read instead, the way {FlowPrecomputer} rebuilds the
    # inverse for carried entries.
    class FlowReach
      # @param payload_dir [Pathname] the run's payload, still holding the
      #   previous generation's flow family
      # @param index_entries [Hash{String => String}] the previous
      #   `flows/flow_index.json`: entry point to payload-relative document path
      def initialize(payload_dir:, index_entries:)
        @payload_dir = Pathname.new(payload_dir)
        @index_entries = index_entries
      end

      # Controllers with a flow document that steps into any of +identifiers+.
      #
      # @param identifiers [Enumerable<String>] unit identifiers
      # @return [Set<String>] controller identifiers
      # @raise [Woods::ExtractionError] when the inverse or a document cannot be read
      def controllers_through(identifiers)
        wanted = identifiers.to_set
        return Set.new if wanted.empty?

        inverse.each_with_object(Set.new) do |(identifier, types), controllers|
          next unless wanted.include?(identifier)

          types.each_value do |entry_points|
            entry_points.each do |entry_point|
              controller, action = entry_point.split('#', 2)
              controllers << controller if action
            end
          end
        end
      end

      # Controllers with a flow document holding a call whose receiver is one
      # of +short_names+, unrooted (#967). Used when the top-level constant
      # verdicts change between generations: a carried flow assembled under
      # the old verdicts would otherwise keep a step a full run marks
      # ambiguous, or keep a marker a full run drops. The receiver is the
      # target up to its first `.`, so `Name`, `Name.new` and a mailer's
      # `Name.action` all count; reading more than the verdicts can change
      # only reassembles more.
      #
      # @param short_names [Enumerable<String>] single-segment constant names
      # @return [Set<String>] controller identifiers
      # @raise [Woods::ExtractionError] when a document cannot be read
      def controllers_calling(short_names)
        wanted = short_names.to_set
        return Set.new if wanted.empty?

        @index_entries.each_with_object(Set.new) do |(entry_point, relative), controllers|
          controller, action = entry_point.split('#', 2)
          next unless action && calls_any?(flow_document(relative), wanted)

          controllers << controller
        end
      end

      private

      def calls_any?(value, wanted)
        case value
        when Hash
          target = value['target']
          return true if target.is_a?(String) && wanted.include?(target.split('.', 2).first)

          value.each_value.any? { |nested| calls_any?(nested, wanted) }
        when Array then value.any? { |nested| calls_any?(nested, wanted) }
        else false
        end
      end

      def inverse
        text = IndexFile.read_if_present(@payload_dir, 'flows/by_unit.json')
        return inverse_from_documents unless text

        data = JSON.parse(text)
        raise ExtractionError, 'previous by_unit.json is not a typed membership map' unless membership_map?(data)

        data
      rescue JSON::ParserError, IOError => e
        raise ExtractionError, "previous flow inverse cannot be read (by_unit.json): #{IndexFile.failure_detail(e)}",
              cause: nil
      end

      def membership_map?(data)
        data.is_a?(Hash) && data.all? do |identifier, types|
          identifier.is_a?(String) && types.is_a?(Hash) &&
            types.all? { |_type, entries| entries.is_a?(Array) && entries.all?(String) }
        end
      end

      def inverse_from_documents
        @index_entries.each_with_object({}) do |(entry_point, relative), inverse|
          Array(flow_document(relative)['steps']).each do |step|
            identifier = expanded_unit(step)
            ((inverse[identifier] ||= {})[step['type'].to_s] ||= []) << entry_point if identifier
          end
        end
      end

      # Every expanded step names its unit; a cycle marker does not expand.
      # An action suffix belongs to the entry point, not to the unit.
      def expanded_unit(step)
        return unless step.is_a?(Hash) && step['type'].to_s != 'cycle' && step['unit'].is_a?(String)

        step['unit'].split('#', 2).first
      end

      # +relative+ is a value of the previous flow index, so it is read only
      # where it stays inside the payload ({IndexFile}).
      def flow_document(relative)
        document = JSON.parse(IndexFile.read(@payload_dir, relative.to_s))
        raise ExtractionError, "flow document #{relative} is not an object" unless document.is_a?(Hash)

        document
      rescue IndexFile::Refused => e
        raise ExtractionError, "previous flow document cannot be read: #{e.message}", cause: nil
      rescue JSON::ParserError => e
        raise ExtractionError, "previous flow document cannot be read (#{relative}): #{e.class}", cause: nil
      end
    end
  end
end
