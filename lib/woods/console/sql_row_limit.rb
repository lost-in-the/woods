# frozen_string_literal: true

require_relative 'sql_noise_stripper'
require_relative 'sql_validator'

module Woods
  module Console
    # Caps the outer query without introducing a derived table: adapters may
    # rename or reject duplicate result columns in a derived table. Only literal
    # row-count clauses are rewritten. Both original and final SQL still pass
    # the executor's complete policy checks before execution.
    class SqlRowLimit
      REFUSAL = 'Rejected: console_sql cannot safely cap this row-count clause. ' \
                'Use a literal LIMIT n with an optional literal OFFSET n.'

      # @param sql [String] Validated caller statement.
      # @param limit [Integer] Requested response cap (one extra row is fetched).
      # @param dialect [Symbol] Recognized database family.
      # @param mysql_modes [Hash, nil] Actual connection quote modes.
      def initialize(sql, limit:, dialect:, mysql_modes: nil)
        unless limit.is_a?(Integer) && limit.between?(1, 10_000)
          raise SqlValidationError, 'limit must be an integer between 1 and 10000'
        end

        @sql = sql
        @limit = limit
        @dialect = dialect
        @modes = dialect == :mysql && mysql_modes.nil? ? SqlNoiseStripper::MYSQL_QUOTE_MODES : [mysql_modes || {}]
      end

      # @return [String] Same projection and ordering, fetching at most limit + 1.
      def statement
        candidates = @modes.map { |mode| capped(mask(mode)) }.uniq
        raise SqlValidationError, REFUSAL unless candidates.one?

        candidates.first
      end

      # SQLite names repeated subquery columns with :N suffixes. The caller
      # may supply that subquery too; never send an ambiguous protected header
      # to a redactor that intentionally matches exact field names.
      # @param columns [Array<String>] Adapter result headers.
      # @param protected_columns [Array<String>] Column and EAV discriminator names.
      def self.validate_headers!(columns, protected_columns:)
        ambiguous = columns.any? do |column|
          protected_columns.any? do |name|
            next false if column == name

            # SQLite replaces an existing suffix too: duplicate physical
            # token:1 columns can become token:1 and token:2.
            base = name.sub(/(?::\d+)+\z/, '')
            /\A#{Regexp.escape(base)}(?::\d+)+\z/i.match?(column)
          end
        end
        return unless ambiguous

        raise SqlValidationError, 'Rejected: SQLite returned ambiguous protected column names. ' \
                                  'Select ordinary unaliased columns or use a structured Console tool.'
      end

      private

      def mask(mode)
        SqlNoiseStripper.strip_noise(@sql, dialect: @dialect, **mode, preserve_length: true, strict_comments: true) do
          # Executable comments can alter the grammar at server-version gates.
          raise SqlValidationError, REFUSAL
        end
      rescue SqlNoiseStripper::UnterminatedComment
        raise SqlValidationError, REFUSAL
      end

      def outer_clauses(masked)
        depth = 0
        clauses = []
        masked.to_enum(:scan, /"(?:[^"]|"")*"|`(?:[^`]|``)*`|''|[A-Za-z_][A-Za-z0-9_$]*|[()]/).each do
          token = Regexp.last_match
          text = token[0]
          depth -= 1 if text == ')'
          clauses << [text.upcase, token.begin(0)] if depth.zero? && %w[LIMIT OFFSET FETCH].include?(text.upcase)
          depth += 1 if text == '('
        end
        clauses
      end

      def capped(masked)
        clauses = outer_clauses(masked)
        return "#{@sql}\nLIMIT #{@limit + 1}" if clauses.empty?

        kind, start = clauses.first
        tail = masked[start..].strip
        suffix = case kind
                 when 'LIMIT' then limit_clause(tail)
                 when 'OFFSET' then offset_clause(tail)
                 end
        raise SqlValidationError, REFUSAL unless suffix

        # The entire tail was parsed, so no caller token is silently discarded.
        "#{@sql[0...start]}\n#{suffix}"
      end

      def limit_clause(tail) # rubocop:disable Metrics/CyclomaticComplexity
        if (match = /\ALIMIT\s+(\d+|ALL)(?:\s+OFFSET\s+(\d+)(?:\s+ROWS?)?)?\z/i.match(tail))
          return nil if match[1].casecmp?('ALL') && @dialect != :postgres

          count = match[1].casecmp?('ALL') ? @limit + 1 : [match[1].to_i, @limit + 1].min
          return "LIMIT #{count}#{" OFFSET #{match[2]}" if match[2]}"
        end
        return unless %i[mysql sqlite].include?(@dialect)

        match = /\ALIMIT\s+(\d+)\s*,\s*(\d+)\z/i.match(tail)
        "LIMIT #{[match[2].to_i, @limit + 1].min} OFFSET #{match[1]}" if match
      end

      def offset_clause(tail)
        return unless @dialect == :postgres

        match = /\AOFFSET\s+(\d+)(?:\s+ROWS?)?(?:\s+LIMIT\s+(\d+|ALL))?\z/i.match(tail)
        return unless match

        count = match[2] && !match[2].casecmp?('ALL') ? [match[2].to_i, @limit + 1].min : @limit + 1
        "LIMIT #{count} OFFSET #{match[1]}"
      end
    end
  end
end
