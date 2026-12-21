# frozen_string_literal: true

require_relative '../parse_cache'

module Woods
  module Extractors
    # Extracts static syntactic state-access, concurrency, and query-shape
    # candidates from Ruby service and job source code using Prism (via
    # {ParseCache}).
    #
    # Connects syntactic pre-transaction ivar writes (`initialize_ivars`) with
    # static method-name candidates for pre-transaction reads
    # (`initialize_read_candidates`), transaction and lock boundaries
    # (`transaction_candidates`, `lock_candidates`), receiver refresh calls
    # (`reload_candidates`), read selection shapes (`read_shape_candidates`),
    # and callback-bypassing SQL writes (`callback_bypassing_write_candidates`).
    #
    # Because receivers are not type-resolved, every `*_candidates` field is a
    # static name match rather than proof of an Active Record query or lock
    # (for example, `items.count` matches `count`). `update_attribute` is
    # excluded from `CALLBACK_BYPASSING_WRITES` because it skips validations,
    # not callbacks.
    #
    # Returns +nil+ when none of these signals appear, keeping pure-Ruby units
    # free of empty metadata scaffolding.
    module StateAccessScanner
      RECEIVER_LIMIT = 80

      TRANSACTION_METHODS = %i[transaction with_lock].freeze
      LOCK_METHODS = %i[lock! lock with_lock].freeze
      RELOAD_METHODS = %i[reload reset clear_changes_information].freeze

      POINT_LOOKUP_METHODS = %i[
        find find_by find_by! take
        find_or_initialize_by find_or_create_by find_or_create_by!
      ].freeze

      SCAN_OR_AGGREGATE_METHODS = %i[
        where pluck count exists? sum average maximum minimum
        ids pick find_each find_in_batches
      ].freeze

      ALL_DB_READ_METHODS = (POINT_LOOKUP_METHODS + SCAN_OR_AGGREGATE_METHODS).freeze

      CALLBACK_BYPASSING_WRITES = %i[
        update_all delete_all touch_all
        insert_all insert_all! upsert upsert_all
        update_column update_columns
        increment! decrement! update_counters reset_counters
      ].freeze

      IVAR_WRITE_NODES = [
        Prism::InstanceVariableWriteNode,
        Prism::InstanceVariableOrWriteNode,
        Prism::InstanceVariableAndWriteNode,
        Prism::InstanceVariableOperatorWriteNode,
        Prism::InstanceVariableTargetNode
      ].freeze

      DEFERRING_CALLS = %i[lambda proc].freeze

      # @param source [String, nil] Ruby source code
      # @return [Hash, nil] Non-empty state-access facts, or nil when none appear
      def self.scan(source)
        return nil unless source.is_a?(String) && !source.empty?

        parsed = ParseCache.parse(source)
        return nil unless parsed.value

        Walker.new.scan(parsed.value)
      rescue StandardError
        nil
      end

      # Iterative/recursive Prism walker collecting state-access sightings.
      class Walker
        def initialize
          @initialize_ivars = []
          @initialize_reads = []
          @transactions = []
          @locks = []
          @reloads = []
          @point_lookups = []
          @scans_or_aggregates = []
          @bypass_writes = []
        end

        def scan(root)
          walk(root, in_def: false, in_initialize: false)
          build_result
        end

        private

        def walk(node, in_def:, in_initialize:)
          return unless node
          return if deferred_node?(node)

          if node.is_a?(Prism::DefNode)
            return if in_def

            walk(node.body, in_def: true, in_initialize: node.name == :initialize && node.receiver.nil?)
            return
          end

          record_node(node, in_initialize: in_initialize)
          node.compact_child_nodes.each { |child| walk(child, in_def: in_def, in_initialize: in_initialize) }
        end

        def record_node(node, in_initialize:)
          if in_initialize && IVAR_WRITE_NODES.any? { |klass| node.is_a?(klass) }
            @initialize_ivars << node.name.to_s
          elsif node.is_a?(Prism::CallNode)
            record_call(node, in_initialize: in_initialize)
          end
        end

        def record_call(node, in_initialize:)
          name = node.name
          receiver = format_receiver(node.receiver)
          line = node.location.start_line

          record_concurrency(node, name, receiver, line)
          record_database_access(name, receiver, in_initialize)
        end

        def record_concurrency(node, name, receiver, line)
          if TRANSACTION_METHODS.include?(name) && node.block.is_a?(Prism::BlockNode)
            @transactions << { receiver: receiver, method: name.to_s, line: line }
          end
          @locks << { receiver: receiver, method: name.to_s, line: line } if LOCK_METHODS.include?(name)
          @reloads << { receiver: receiver, method: name.to_s, line: line } if RELOAD_METHODS.include?(name)
        end

        def record_database_access(name, receiver, in_initialize)
          @point_lookups << name.to_s if POINT_LOOKUP_METHODS.include?(name)
          @scans_or_aggregates << name.to_s if SCAN_OR_AGGREGATE_METHODS.include?(name)
          @bypass_writes << name.to_s if CALLBACK_BYPASSING_WRITES.include?(name)
          return unless in_initialize && ALL_DB_READ_METHODS.include?(name)

          @initialize_reads << (receiver ? "#{receiver}.#{name}" : name.to_s)
        end

        def deferred_node?(node)
          return true if node.is_a?(Prism::LambdaNode) || node.is_a?(Prism::DefinedNode)
          return false unless node.is_a?(Prism::CallNode) && node.block.is_a?(Prism::BlockNode)

          (node.receiver.nil? && DEFERRING_CALLS.include?(node.name)) ||
            (node.name == :new && node.receiver&.slice&.delete_prefix('::') == 'Proc')
        end

        def format_receiver(receiver)
          return nil unless receiver

          receiver.slice.gsub(/\s+/, ' ').strip[0, RECEIVER_LIMIT]
        end

        def build_result
          result = {}
          add_sorted(result, :initialize_ivars, @initialize_ivars)
          add_sorted(result, :initialize_read_candidates, @initialize_reads)
          add_list(result, :transaction_candidates, @transactions)
          add_list(result, :lock_candidates, @locks)
          add_list(result, :reload_candidates, @reloads)
          shapes = build_read_shapes
          result[:read_shape_candidates] = shapes unless shapes.empty?
          add_sorted(result, :callback_bypassing_write_candidates, @bypass_writes)
          result.empty? ? nil : result
        end

        def build_read_shapes
          shapes = {}
          add_sorted(shapes, :point_lookup, @point_lookups)
          add_sorted(shapes, :scan_or_aggregate, @scans_or_aggregates)
          shapes
        end

        def add_sorted(hash, key, values)
          hash[key] = values.uniq.sort unless values.empty?
        end

        def add_list(hash, key, values)
          hash[key] = values.uniq unless values.empty?
        end
      end
    end
  end
end
