# frozen_string_literal: true

module Woods
  module MCP
    # Parses a search query into literal/tokenized form and ranks index entries
    # across identifiers and relative file paths.
    #
    # Plain literal queries (including +Regexp.escape+-quoted strings) tokenize
    # whitespace-separated words and identifier segments (camelCase, +::+, +_+,
    # +/+) with AND semantics. Queries containing unescaped regex metacharacters
    # stay pure regex.
    class SearchQuery
      PLAIN_LITERAL_RE = %r{\A[\p{Alnum}_:/\s-]+\z}

      attr_reader :literal, :tokens

      # @param query [String, nil] Raw query string
      # @param prefix [String, nil] Downcased exact_prefix fallback for ranking
      def initialize(query, prefix: nil)
        raw, @query_literal = extract_raw_literal(query, prefix)
        @literal = raw&.downcase
        @tokens = @query_literal ? self.class.tokenize_segments(raw) : nil
      end

      # Split text on non-alphanumeric separators and camelCase/acronym boundaries.
      #
      # @param text [String, nil]
      # @return [Array<String>] lowercase non-empty tokens
      def self.tokenize_segments(text)
        return [] if text.nil? || text.empty?

        text.split(/[^[:alnum:]]+/).flat_map do |chunk|
          next [] if chunk.empty?

          chunk
            .gsub(/([[:upper:]]+)([[:upper:]][[:lower:]])/, '\1_\2')
            .gsub(/([[:lower:]\d])([[:upper:]])/, '\1_\2')
            .downcase
            .split('_')
            .reject(&:empty?)
        end
      end

      # @return [Boolean] true when tokenized segment/path matching is active
      def tokenized?
        !@tokens.nil? && !@tokens.empty?
      end

      # Evaluate one index entry against the regex pattern and, for literal
      # queries, tokenized identifier and file-path matching.
      #
      # @param identifier [String]
      # @param file_path [String, nil]
      # @param pattern [Regexp] compiled regex pattern (checked first so timeouts propagate)
      # @param in_degree [Integer] graph reverse-edge count for centrality tie-breaking
      # @return [Array(Array, String), nil] +[rank_tuple, match_field]+ or nil
      def match_entry(identifier, file_path, pattern:, in_degree: 0)
        return [rank_identifier(identifier, in_degree), 'identifier'] if pattern.match?(identifier)
        return nil unless tokenized?

        return [[3, -in_degree, identifier.length, 0], 'identifier'] if segment_tokens_match_identifier?(identifier)
        return [[4, -in_degree, identifier.length, 0], 'identifier'] if tokens_match_identifier?(identifier)

        return nil unless file_path && !file_path.empty? && matches_path?(identifier, file_path)

        [[5, -in_degree, file_path.length, 0], 'file_path']
      end

      # Rank an identifier that already matched +pattern+.
      #
      # Tiers (lower is better):
      #   0: exact identifier
      #   1: exact short name / route path / table name form
      #   2: prefix of identifier or a name form
      #   3: all-token identifier match
      #   4: other substring / regex identifier match
      #   5: file_path match (assigned in {#match_entry})
      #
      # Within each tier, higher graph +in_degree+ ranks first so central units
      # surface ahead of peripheral leaves.
      #
      # @param identifier [String]
      # @param in_degree [Integer]
      # @return [Array<Integer>]
      def rank_identifier(identifier, in_degree = 0)
        id = identifier.downcase
        return [4, -in_degree, id.length, 0] unless @literal

        forms = name_forms(id)
        return [0, -in_degree, id.length, 0] if id == @literal

        exact = forms.index(@literal)
        return [1, -in_degree, @literal.length, exact] if exact

        prefixed = forms.each_with_index.select { |form, _| form.start_with?(@literal) }
        if prefixed.any?
          form, index = prefixed.min_by { |candidate, position| [candidate.length, position] }
          return [2, -in_degree, form.length, index]
        end

        tier = tokenized? && segment_tokens_match_identifier?(identifier) ? 3 : 4
        [tier, -in_degree, id.length, 0]
      end

      private

      def extract_raw_literal(query, prefix)
        return [prefix, false] if query.to_s.empty?

        unescaped = query.gsub(/\\(.)/m, '\1')
        return [unescaped, true] if Regexp.escape(unescaped) == query
        return [query, true] if query.match?(PLAIN_LITERAL_RE)

        [nil, false]
      end

      # A route's identifier leads with its HTTP verb, which is not part of its
      # name: rank it by its path.
      def name_forms(downcased_id)
        normalized = downcased_id.sub(%r{\A[a-z]+ (?=/)}, '')
        [
          normalized,
          normalized.split('::').last,
          normalized.sub(/\A[a-z_]+:(?!:)/, ''),
          *normalized.split('/').reject(&:empty?)
        ].compact.uniq
      end

      def segment_tokens_match_identifier?(identifier)
        segments = self.class.tokenize_segments(identifier)
        @tokens.all? { |token| segments.any? { |segment| segment.start_with?(token) } }
      end

      def tokens_match_identifier?(identifier)
        segments = self.class.tokenize_segments(identifier)
        downcased = identifier.downcase
        @tokens.all? { |token| segment_or_text_match?(token, segments, downcased) }
      end

      def matches_path?(identifier, file_path)
        downcased_path = file_path.downcase
        return true if @literal && downcased_path.include?(@literal)

        segments = self.class.tokenize_segments(identifier) + self.class.tokenize_segments(file_path)
        combined = "#{identifier.downcase} #{downcased_path}"
        @tokens.all? { |token| segment_or_text_match?(token, segments, combined) }
      end

      def segment_or_text_match?(token, segments, downcased_text)
        segments.any? { |segment| segment.start_with?(token) } || downcased_text.include?(token)
      end
    end
  end
end
