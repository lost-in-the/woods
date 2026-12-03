# frozen_string_literal: true

require 'strscan'

module Woods
  module Extractors
    # Finds the route helper a form_with / form_for call submits to, in one
    # linear pass over uncontrolled source.
    module FormActionScan
      FORM_CALL = /form_(?:with|for)\b/
      WORD_RUN = /\w+/
      ROUTE_SUFFIX = /_(?:path|url)/

      module_function

      # @param source [String]
      # @param stop [Regexp] Where a form call's argument span ends
      # @return [Array<Array(String, String)>] `[route_name, suffix]` per
      #   form call that reaches a helper, in source order
      def route_helpers(source, stop:)
        return [] unless source.match?(FORM_CALL)

        helpers = helper_words(source)
        stops = positions(source, stop).map(&:first)
        found = []
        resume = helper_index = stop_index = 0
        positions(source, FORM_CALL).each do |call_start, call_end|
          next if call_start < resume

          helper_index += 1 while helper_index < helpers.size && helpers[helper_index][0] < call_end
          stop_index += 1 while stop_index < stops.size && stops[stop_index] < call_end
          start, finish, route_name, suffix = helpers[helper_index]
          next unless start && (stop_index == stops.size || start < stops[stop_index])

          found << [route_name, suffix]
          resume = finish
        end
        found
      end

      def helper_words(source)
        positions(source, WORD_RUN).filter_map do |start, finish|
          word = source.byteslice(start...finish)
          at = word.rindex(ROUTE_SUFFIX)
          next unless at&.positive?

          suffix = word[at + 1, 4] == 'path' ? 'path' : 'url'
          [start, start + at + 1 + suffix.length, word[0...at], suffix]
        end
      end

      def positions(source, pattern)
        found = []
        scanner = StringScanner.new(source)
        found << [scanner.pos - scanner.matched_size, scanner.pos] while scanner.skip_until(pattern)
        found
      end
    end
  end
end
