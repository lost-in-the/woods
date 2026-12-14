# frozen_string_literal: true

require 'set'

module Woods
  module MCP
    # Checks published unit source text when a `dependents` traversal records
    # zero graph dependents for a found unit.
    #
    # Dynamic dispatch or convention-based callers (for example,
    # `account.features.has_overhaul?` backed by `Feature::Overhaul`) can leave
    # zero recorded graph edges while still appearing in source text. Running a
    # bounded `source_code` scan only on unfiltered zero-dependent answers lets
    # callers distinguish truly unused units from convention-dispatched ones
    # without altering graph edges or dependent counts.
    module ZeroDependentMentions
      # Bounded scan limits so zero-dependent lookups stay fast on large indexes.
      MAX_SCAN = 200
      RESULT_LIMIT = 6
      SAMPLE_LIMIT = 3
      MIN_LEAF_LENGTH = 4

      # Maximum identifier byte size eligible for this optional zero-dependent
      # source-mention hint. Oversized identifiers skip the hint without
      # affecting graph lookup.
      MAX_IDENTIFIER_BYTES = 1024

      # Generic leaf names whose snake_case form would match noise across most
      # Ruby files; for these, only exact identifier mentions are checked.
      STOPWORDS = %w[
        base call main item user post data info list type name code node unit test spec
      ].to_set.freeze

      module_function

      # Inspect published source code for mentions of a zero-dependent unit.
      #
      # @param reader [IndexReader] Reader pinned to the active generation
      # @param identifier [String] Target unit identifier
      # @param walked [Hash] Traversal result from `traverse_dependents`
      # @param filtered [Boolean] True when `types` or `via` filters were supplied
      # @return [Hash, nil] Mention summary (`:term`, `:match_count`, `:truncated`,
      #   `:sample_units`, `:notice`), or nil when inapplicable or no mentions exist
      def check(reader:, identifier:, walked:, filtered: false)
        return nil if filtered
        return nil unless zero_dependents?(walked)
        return nil unless identifier.is_a?(String) && !identifier.empty?
        return nil if identifier.bytesize > MAX_IDENTIFIER_BYTES

        pattern, term = mention_query(identifier)
        search_result = reader.search(pattern, fields: %w[source_code], limit: RESULT_LIMIT, max_scan: MAX_SCAN)
        matches = Array(search_result[:results]).reject { |entry| entry[:identifier] == identifier }
        return nil if matches.empty?

        truncated = search_result.dig(:completeness, :status) != 'complete'
        samples = matches.first(SAMPLE_LIMIT).map { |entry| entry[:identifier] }
        build_summary(term: term, count: matches.size, truncated: truncated, samples: samples)
      rescue StandardError
        nil
      end

      def zero_dependents?(walked)
        return false unless walked.is_a?(Hash) && walked[:found] != false

        nodes = walked[:nodes]
        nodes.is_a?(Hash) && nodes.size <= 1
      end
      private_class_method :zero_dependents?

      def mention_query(identifier)
        leaf = identifier.split('::').last.to_s
        snake = constant_leaf_snake(leaf)
        if snake
          escaped_id = Regexp.escape(identifier)
          escaped_snake = Regexp.escape(snake)
          ["(?:\\b#{escaped_id}\\b|(?:\\b|_)#{escaped_snake}(?:\\b|_|\\?))", snake]
        else
          ["\\b#{Regexp.escape(identifier)}\\b", identifier]
        end
      end
      private_class_method :mention_query

      def constant_leaf_snake(leaf)
        return nil unless leaf.match?(/\A[A-Z][A-Za-z0-9_]*\z/)

        snake = camel_to_snake_ascii(leaf)
        return nil if snake.length < MIN_LEAF_LENGTH || STOPWORDS.include?(snake)

        snake
      end
      private_class_method :constant_leaf_snake

      # Linear single-pass ASCII neighbor-based CamelCase/acronym to snake_case
      # conversion preserving boundaries for acronyms, lowercase letters, digits,
      # and existing underscores.
      def camel_to_snake_ascii(leaf)
        size = leaf.bytesize
        out = String.new(encoding: Encoding::UTF_8, capacity: size + 8)
        index = 0
        while index < size
          byte = leaf.getbyte(index)
          if uppercase_ascii?(byte)
            out << '_' if index.positive? && snake_boundary?(leaf, index, size)
            out << (byte + 32)
          else
            out << byte
          end
          index += 1
        end
        out
      end
      private_class_method :camel_to_snake_ascii

      def snake_boundary?(leaf, index, size)
        prev_byte = leaf.getbyte(index - 1)
        return true if lowercase_ascii?(prev_byte) || digit_ascii?(prev_byte)

        uppercase_ascii?(prev_byte) && index + 1 < size && lowercase_ascii?(leaf.getbyte(index + 1))
      end
      private_class_method :snake_boundary?

      def uppercase_ascii?(byte)
        byte.between?(65, 90)
      end
      private_class_method :uppercase_ascii?

      def lowercase_ascii?(byte)
        byte.between?(97, 122)
      end
      private_class_method :lowercase_ascii?

      def digit_ascii?(byte)
        byte.between?(48, 57)
      end
      private_class_method :digit_ascii?

      def build_summary(term:, count:, truncated:, samples:)
        count_label = truncated ? "#{count}+" : count.to_s
        noun = count == 1 && !truncated ? 'unit' : 'units'
        notice = "No recorded graph dependents, but source text mentions '#{term}' in #{count_label} other " \
                 "#{noun} (#{samples.join(', ')}); use search(query: \"#{term}\", fields: [\"source_code\"]) " \
                 'to inspect dynamic or convention-based callers.'
        {
          term: term,
          match_count: count,
          truncated: truncated,
          sample_units: samples,
          notice: notice
        }
      end
      private_class_method :build_summary
    end
  end
end
