# frozen_string_literal: true

module Woods
  module Impact
    # Compares published outgoing identities, not runtime calls or edge attributes.
    # An absent target type stays absent; it is never inferred from a live graph.
    module RelationshipDelta
      FIELDS = %w[target type via].freeze
      LIMIT_PER_SIDE = 20

      # @return [Hash] bounded additions/removals and their exact counts, or unavailable evidence
      def self.compare(before, after)
        return { 'coverage' => 'unavailable' } unless comparable?(before, after)

        old, current = [before, after].map { |edges| edges.map { |edge| edge.values_at(*FIELDS) }.uniq }
        added = current - old
        removed = old - current
        coverage = [added, removed].any? { |records| records.size > LIMIT_PER_SIDE } ? 'truncated' : 'complete'
        { 'coverage' => coverage, 'added_count' => added.size, 'removed_count' => removed.size,
          'added' => rows(added), 'removed' => rows(removed) }
      end

      def self.comparable?(*sides)
        sides.all? { |edges| edges.all? { |edge| valid?(edge) } }
      end
      private_class_method :comparable?

      def self.valid?(edge)
        edge.is_a?(Hash) && edge['target'].is_a?(String) && !edge['target'].empty? &&
          %w[type via].all? { |key| edge[key].nil? || (edge[key].is_a?(String) && !edge[key].empty?) }
      end
      private_class_method :valid?

      def self.rows(edges)
        edges.sort_by { |edge| edge.map(&:to_s) }.first(LIMIT_PER_SIDE).map do |edge|
          FIELDS.zip(edge).to_h.compact
        end
      end
      private_class_method :rows
    end
  end
end
