# frozen_string_literal: true

module Woods
  # Caches ActiveRecord model names and builds a precompiled regex
  # for scanning source code for model references.
  #
  # Avoids O(n*m) per-extractor iteration of ActiveRecord::Base.descendants.
  # Invalidated per extraction run (call .reset! before a new run).
  #
  # Provides two resolution layers:
  # 1. {.model_names_regex} — whole-word match against every fully-qualified
  #    model name. Catches `User`, `Library::Book`, and `"Library::Book"`
  #    (as a string literal) because `\b` treats `:` and `"` as boundaries.
  # 2. {.resolve_short_name} — when source references the bare inner name
  #    (e.g. `Book.new` inside `module Library`), resolve it back to its
  #    fully-qualified owner when the short name is unambiguous. Needed
  #    because the cache holds `Library::Book` but the source writes
  #    `Book` after a `module Library` opens.
  #
  # @example
  #   Woods::ModelNameCache.model_names
  #   # => ["User", "Library::Book", ...]
  #
  #   Woods::ModelNameCache.model_names_regex
  #   # => /\b(?:User|Library::Book|...)\b/
  #
  #   Woods::ModelNameCache.resolve_short_name("Book")
  #   # => "Library::Book"   (or nil when ambiguous)
  #
  module ModelNameCache
    class << self
      # @return [Array<String>] All named AR model descendant names
      def model_names
        @model_names ||= compute_model_names
      end

      # @return [Regexp] Precompiled regex matching any model name as a whole word
      def model_names_regex
        @model_names_regex ||= build_regex
      end

      # {.model_names} as a frozen set, for the membership tests the
      # dependency scanners run once per unit. Rebuilt whenever
      # {.model_names} answers a different array, so a reset or a stubbed
      # list never serves a stale set.
      #
      # @return [Set<String>]
      def model_name_set
        names = model_names
        return @model_name_set if @model_name_set && @model_name_set_names.equal?(names)

        @model_name_set_names = names
        @model_name_set = names.to_set.freeze
      end

      # Short-name → fully-qualified owner mapping. Ambiguous short names
      # (two different models sharing the same inner name) map to nil so
      # callers can detect the collision and skip the edge rather than
      # guess.
      #
      # @return [Hash{String => String, nil}]
      def short_name_map
        @short_name_map ||= build_short_name_map
      end

      # Resolve a bare short name (e.g. `Book`) to its fully-qualified
      # owner (`Library::Book`) when unambiguous. Returns nil otherwise.
      #
      # @param short [String]
      # @return [String, nil]
      def resolve_short_name(short)
        short_name_map[short.to_s]
      end

      # Regex matching bare short names of namespaced models. Used by the
      # dependency scanner to surface references like `Book.new`
      # inside the `Library` module, which the full-name regex misses.
      #
      # @return [Regexp]
      def short_names_regex
        @short_names_regex ||= build_short_names_regex
      end

      # Clear cache (call at the start of each extraction run)
      def reset!
        @model_names = nil
        @model_name_set = nil
        @model_name_set_names = nil
        @model_names_regex = nil
        @short_name_map = nil
        @short_names_regex = nil
      end

      private

      # Abstract models are excluded. `ApplicationRecord` is a descendant of
      # `ActiveRecord::Base` and its name appears in virtually every model file
      # (`class User < ApplicationRecord`), so including it in the scan regex
      # wired a `:code_reference` edge from nearly every model to it — graph
      # noise that also inflated its PageRank into the top ranks, where it
      # displaced real hubs in retrieval ranking.
      #
      # `abstract_class?` is guarded: a descendant that raises on it (a
      # half-loaded class under the NameError fallback) is kept rather than
      # dropped, since a phantom edge is a smaller error than a missing model.
      def compute_model_names
        return [] unless defined?(ActiveRecord::Base)

        ActiveRecord::Base.descendants
                          .reject { |klass| excluded_model?(klass) }
                          .filter_map(&:name)
                          .uniq
      end

      def excluded_model?(klass)
        abstract_model?(klass) || habtm_join_model?(klass) || stale_reloaded_class?(klass)
      end

      # @param klass [Class]
      # @return [Boolean] true when the class is an abstract AR base class
      def abstract_model?(klass)
        klass.respond_to?(:abstract_class?) && klass.abstract_class?
      rescue StandardError
        false
      end

      # Auto-generated Rails HABTM join classes (e.g. `Product::HABTM_Categories`)
      # are excluded by {Extractors::ModelExtractor} and have no model unit.
      #
      # @param klass [Class]
      # @return [Boolean]
      def habtm_join_model?(klass)
        name = klass.name
        name.is_a?(String) && name.split('::').last.to_s.start_with?('HABTM_')
      rescue StandardError
        false
      end

      # True when a real named Ruby Class object no longer owns its constant
      # path (e.g., a pre-reload class lingering in `ActiveRecord::Base.descendants`
      # after Zeitwerk removed or replaced the constant).
      #
      # @param klass [Object]
      # @return [Boolean]
      def stale_reloaded_class?(klass)
        return false unless klass.is_a?(Class)

        real_name = Module.instance_method(:name).bind_call(klass)
        return false if real_name.nil? || real_name.empty? || real_name.include?('#<')

        !resolve_loaded_constant(real_name).equal?(klass)
      rescue StandardError
        false
      end

      def resolve_loaded_constant(path)
        scope = Object
        path.delete_prefix('::').split('::').each do |part|
          return nil unless scope.is_a?(Module)
          return nil if scope.autoload?(part)
          return nil unless scope.const_defined?(part, false)

          scope = scope.const_get(part, false)
        end
        scope
      rescue NameError
        nil
      end

      def build_regex
        names = model_names
        return /(?!)/ if names.empty? # never-matching regex

        # Longest-first: regex alternation is ordered, not longest-match.
        # Without the sort, a reference to Library::Book::Chapter can match
        # the shorter Library::Book alternative (\b is satisfied at the
        # following ":"), emitting an edge to the wrong model.
        sorted = names.sort_by { |n| -n.length }
        /\b(?:#{sorted.map { |n| Regexp.escape(n) }.join('|')})\b/
      end

      # Build short-name → full-name mapping. A short name that appears on
      # multiple fully-qualified models resolves to nil so ambiguity bubbles
      # up (instead of silently picking one). Bare top-level names
      # (no `::`) map to themselves.
      def build_short_name_map
        map = {}
        model_names.each do |full|
          short = full.split('::').last
          map[short] = if map.key?(short) && map[short] != full
                         nil # mark ambiguous
                       else
                         full
                       end
        end
        map
      end

      def build_short_names_regex
        unambiguous = short_name_map.select { |short, full| full && short != full }.keys
        return /(?!)/ if unambiguous.empty?

        # Match the short name only when:
        # - NOT preceded by `::`, `.`, or another word char (avoids
        #   double-counting the full-name hit + rejects `RareBook`).
        # - Followed by a recognisable constant-use context: method call
        #   (`.` / `(`), namespace (`::`), list boundary (`,` / `)` / `]`),
        #   or end-of-line. This filters out mentions inside sentences
        #   (" ... update Book later") and inside string literals
        #   that lack a follow-up method call (`"Book"` alone).
        names = unambiguous.map { |n| Regexp.escape(n) }.join('|')
        /(?<![:.\w])(?:#{names})\b(?=\s*(?:\.|::|\(|,|\)|\]|=(?!=)|$))/
      end
    end
  end
end
