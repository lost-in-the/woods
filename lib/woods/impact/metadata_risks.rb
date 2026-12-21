# frozen_string_literal: true

require_relative 'value'
require_relative 'risk_budget'
require 'set'

module Woods
  module Impact
    # Evidence-only metadata comparisons; missing policy facts are never negatives.
    class MetadataRisks
      REQUIRED = { 'model' => ['callbacks'], 'controller' => ['filters'],
                   'database_table' => ['foreign_keys'] }.freeze
      # Resolved filter applicability (W-8). A generation produced before W-8
      # lacks these keys, so they are compared only when both sides carry them.
      FILTER_APPLICABILITY_KEYS = %w[owner applies_to applicability].freeze
      # Optional foreign-key attributes added in later producers or adapters.
      # Compared only when both endpoints publish the key so upgrading Woods
      # never flags unchanged foreign keys as dropped.
      OPTIONAL_FOREIGN_KEY_KEYS = %w[primary_key name on_delete on_update deferrable].freeze
      # Where a filter or a callback's operation sits in its file (including
      # CallbackSites' `declaration` coordinate hash). Adding a line above moves
      # them without changing behaviour (#1085), so they are left out of every
      # comparison and kept in the evidence.
      POSITION_KEYS = %w[line end_line file_line file_end_line statement_line file file_unit declaration].freeze
      # @param type [String] actual unit type
      def initialize(type, budget: RiskBudget.new(10_000))
        @type = type
        @budget = budget
      end

      # @param before [Hash, nil] base metadata; nil for focus or added units
      # @param after [Hash, nil] head metadata; nil for removed units
      # @param current [Hash] metadata belonging to the reported endpoint
      # @return [Hash] risks and unknowns without endpoint context
      def call(before, after, current:)
        @risks = []
        @unknowns = []
        reason = catch(:risk_budget) do
          compare(before, after) if before && after
          retry_policy(current) if @type == 'job'
          nil
        end
        unknown(reason) if reason
        { 'risks' => @risks, 'unknowns' => @unknowns }
      end

      private

      def compare(before, after)
        if recorded?('filters', before, after)
          old_filters, new_filters = without_positions(comparable_filters(before['filters'], after['filters']))
          changed_array({ 'filters' => old_filters }, { 'filters' => new_filters }, 'filters', 'filter_chain_change')
        end
        callbacks(before['callbacks'], after['callbacks']) if recorded?('callbacks', before, after)
        foreign_keys(before, after) if recorded?('foreign_keys', before, after)
      end

      def recorded?(key, before, after) = REQUIRED.fetch(@type, []).include?(key) || before.key?(key) || after.key?(key)

      def comparable_filters(old, current)
        return [old, current] unless old.is_a?(Array) && current.is_a?(Array)
        return [old, current] if key_present?(old, 'applicability') == key_present?(current, 'applicability')

        strip_keys(old, current, FILTER_APPLICABILITY_KEYS)
      end

      def strip_keys(old, current, keys)
        [old, current].map { |list| list.map { |item| item.is_a?(Hash) ? item.except(*keys) : item } }
      end

      def key_present?(records, key) = records.any? { |item| item.is_a?(Hash) && item.key?(key) }

      def changed_array(before, after, key, kind)
        old = before[key]
        current = after[key]
        return unknown("#{key}_unavailable") unless old.is_a?(Array) && current.is_a?(Array)

        @budget.consume(old.size + current.size)
        return if Value.json(old) == Value.json(current)

        risk(kind, 'metadata_key' => key, 'before_count' => old.size, 'after_count' => current.size)
      end

      def callbacks(before, after)
        old = effects(before)
        current = effects(after)
        return unknown('callback_side_effects_unavailable') unless old && current
        return if Value.json(without_positions(old)) == Value.json(without_positions(current))

        risk('callback_side_effect_change', 'metadata_key' => 'callbacks.side_effects',
                                            'before' => old, 'after' => current)
      end

      # @param value [Object] published metadata
      # @return [Object] +value+ with {POSITION_KEYS} removed at every level
      def without_positions(value)
        return value.map { |item| without_positions(item) } if value.is_a?(Array)
        return value unless value.is_a?(Hash)

        value.except(*POSITION_KEYS).transform_values { |item| without_positions(item) }
      end

      def effects(callbacks)
        return unless callbacks.is_a?(Array)

        @budget.consume(callbacks.size)
        return unless callbacks.all? { |item| item.is_a?(Hash) && item['side_effects'].is_a?(Hash) }

        callbacks.map { |item| item.slice('filter', 'type', 'kind', 'conditions', 'name', 'event', 'side_effects') }
      end

      def foreign_keys(before, after)
        old = before['foreign_keys']
        current = after['foreign_keys']
        return unknown('foreign_key_evidence_unavailable') unless old.is_a?(Array) && current.is_a?(Array)

        @budget.consume(old.size + current.size)
        return unknown('foreign_key_capture_completeness_unavailable') if old.empty? || current.empty?

        removed = removed_foreign_keys(old, current)
        risk('dropped_foreign_key', 'metadata_key' => 'foreign_keys', 'removed' => removed) unless removed.empty?
      end

      def removed_foreign_keys(old, current)
        asym = OPTIONAL_FOREIGN_KEY_KEYS.reject { |key| key_present?(old, key) == key_present?(current, key) }
        comp_old, comp_current = asym.empty? ? [old, current] : strip_keys(old, current, asym)
        current_keys = comp_current.to_set { |item| Value.json(item) }
        old.each_with_index.filter_map { |key, idx| key unless current_keys.include?(Value.json(comp_old[idx])) }
      end

      def retry_policy(metadata)
        config = metadata['retry_config']
        options = metadata['sidekiq_options']
        value = config['sidekiq_retries'] if config.is_a?(Hash)
        value = options['retry'] if options.is_a?(Hash) && options.key?('retry')
        return if retry_enabled?(metadata, value)
        return unknown('job_retry_policy_unavailable') unless metadata['job_type'] == 'sidekiq'

        return unknown('job_retry_policy_unavailable') unless [false, 0, 'false', '0'].include?(value)

        risk('job_without_retry_touched', 'metadata_key' => 'retry_config/sidekiq_options', 'explicit_retry' => value)
      end

      def retry_enabled?(metadata, value)
        (metadata['retry_on'].is_a?(Array) && !metadata['retry_on'].empty?) || value == true ||
          (value.is_a?(Numeric) && value.positive?) || (value.is_a?(String) && value.match?(/\A[1-9]\d*\z/))
      end

      def risk(kind, evidence) = @risks << { 'kind' => kind, 'evidence' => evidence }
      def unknown(kind) = @unknowns << { 'kind' => kind }
    end
  end
end
