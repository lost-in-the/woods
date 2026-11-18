# frozen_string_literal: true

require 'woods/console/sql_noise_stripper'
require 'woods/console/sqlite_read_guard'

# @see Woods
module Woods
  class Error < StandardError; end unless defined?(Woods::Error)

  module Console
    class SqlValidationError < Woods::Error; end

    # Validates SQL strings for read-only safety.
    #
    # Allows only SELECT and WITH...SELECT statements. Rejects DML (INSERT,
    # UPDATE, DELETE), DDL (CREATE, DROP, ALTER, TRUNCATE), and administrative
    # commands (GRANT, REVOKE). Also rejects multiple statements (semicolons).
    #
    # Uses pattern-based validation, not full SQL parsing.
    #
    # @example
    #   validator = SqlValidator.new
    #   validator.validate!('SELECT * FROM users')         # passes
    #   validator.validate!('DELETE FROM users')            # raises SqlValidationError
    #   validator.valid?('SELECT 1')                       # => true
    #
    class SqlValidator # rubocop:disable Metrics/ClassLength -- dialect views and delimiter checks supplement legacy validation
      # Forbidden statement prefixes (case-insensitive).
      #
      # Expanded beyond DML/DDL to cover:
      # - PG procedural (`DO`, `CALL`) which can run arbitrary plpgsql.
      # - Session-state mutation (`SET`, `RESET`) — `SET ROLE`, `SET search_path`
      #   can swap out the effective permission set for the rest of the session
      #   even under rollback.
      # - Admin/cluster ops (`VACUUM`, `ANALYZE`, `CLUSTER`, `REINDEX`,
      #   `REFRESH`, `LOCK`) which are reads in the English-language sense
      #   but carry side effects or heavy locks.
      # - Async signalling (`LISTEN`, `NOTIFY`).
      # - Prepared-statement lifecycle (`PREPARE`, `EXECUTE`, `DEALLOCATE`).
      # - Transaction control (`BEGIN`, `COMMIT`, `ROLLBACK`, `SAVEPOINT`,
      #   `RELEASE`, `START`) — SafeContext already owns the surrounding
      #   transaction; inner tx control would corrupt it.
      # - File I/O vectors (`LOAD`, `HANDLER`, `COPY`).
      FORBIDDEN_KEYWORDS = %w[
        INSERT UPDATE DELETE DROP ALTER TRUNCATE CREATE GRANT REVOKE
        DO CALL SET RESET LISTEN NOTIFY
        VACUUM ANALYZE CLUSTER REINDEX REFRESH LOCK
        PREPARE EXECUTE DEALLOCATE
        BEGIN COMMIT ROLLBACK SAVEPOINT RELEASE START
        LOAD HANDLER COPY
      ].freeze

      # Keywords that are forbidden anywhere in the SQL (not just at start).
      #
      # UNION / INTERSECT / EXCEPT are SQL set operators — any of them can graft
      # a second SELECT onto a validated one, which defeats the "single SELECT"
      # posture even though TableGate still catches references to blocked tables.
      # INTO / COPY are PostgreSQL write vectors that must not appear in read
      # contexts.
      BODY_FORBIDDEN_KEYWORDS = %w[UNION INTERSECT EXCEPT INTO COPY].freeze

      # Dangerous functions that can be used for DoS or file access, and
      # sequence functions that change database state (`nextval`, `setval`).
      DANGEROUS_FUNCTIONS = %w[
        pg_sleep lo_import lo_export pg_read_file pg_write_file
        load_file sleep benchmark nextval setval
      ].freeze

      # Matches attribute notation: a name selected with `.` from a
      # parenthesised or subscripted expression (`(expr).name`,
      # `(expr)[1].name`), or from a cast (`expr::type.name`). PostgreSQL
      # reads that form as a call `name(expr)`, so it is refused outright.
      # `(expr).*` stays accepted: `*` is not an identifier start. The
      # accepted cost is that a composite column's field (`(col).field`)
      # must be read some other way.
      ATTRIBUTE_NOTATION_PATTERN = /
        (?:[)\]]|::\s*(?:"(?:[^"]|"")*"|[A-Za-z_\u0080-\u{10ffff}][A-Za-z0-9_$\u0080-\u{10ffff}]*))
        \s*\.\s*["`A-Za-z_\u0080-\u{10ffff}]
      /x

      # A MySQL executable comment (`/*!...*/`, `/*M!...*/`), capturing its
      # body. {SqlNoiseStripper} leaves these visible, so
      # {#check_attribute_notation!} reads each one both as whitespace and as
      # its body.
      EXECUTABLE_COMMENT_PATTERN = %r{/\*M?!(?:\d{5,6})?(.*?)\*/}m

      # Allowed statement prefixes (case-insensitive).
      #
      # `EXPLAIN ANALYZE` actually executes the planned query on PostgreSQL
      # (and the MySQL 8.0+ `EXPLAIN ANALYZE` does the same) — explicitly
      # reject the `ANALYZE` variant. PostgreSQL also accepts an option-list
      # form `EXPLAIN (ANALYZE, FORMAT JSON) SELECT …` where `ANALYZE` follows
      # `(` rather than whitespace; the `(?!\s*\(?\s*ANALYZE)` lookahead
      # rejects both spellings so SafeContext doesn't silently trust
      # "we're just planning, not running" for what is a side-effectful
      # execution. `EXPLAIN (…)` without `ANALYZE` is still permitted
      # (e.g. `EXPLAIN (FORMAT JSON) SELECT 1`).
      ALLOWED_PREFIXES = /\A\s*(SELECT|WITH|EXPLAIN(?!\s+ANALYZE)(?!\s*\([^)]*\bANALYZE\b))\b/i

      # Frozen map of forbidden keyword => regex matching the keyword at statement start.
      # Used by {#check_forbidden_keywords!} and {#check_forbidden_keywords_in_body!}.
      FORBIDDEN_PREFIX_REGEXES = FORBIDDEN_KEYWORDS.to_h do |kw|
        [kw, /\A\s*#{kw}\b/i]
      end.freeze

      # Frozen map of forbidden body keyword => regex matching the keyword anywhere.
      # Used by {#check_body_forbidden_keywords!}.
      BODY_FORBIDDEN_REGEXES = BODY_FORBIDDEN_KEYWORDS.to_h do |kw|
        [kw, /\b#{kw}\b/i]
      end.freeze

      # Frozen map of forbidden keyword => regex matching the keyword anywhere in the body.
      # Used by {#check_forbidden_keywords_in_body!} for the whole-body scan.
      FORBIDDEN_BODY_REGEXES = FORBIDDEN_KEYWORDS.to_h do |kw|
        [kw, /\b#{kw}\b/i]
      end.freeze

      # @param dialect [Symbol, nil] Known connection dialect, when available
      def initialize(dialect: nil, mysql_modes: nil)
        @dialect = dialect
        @mysql_modes = mysql_modes
      end

      KNOWN_DIALECTS = %i[postgres mysql sqlite].freeze

      # @raise [SqlValidationError] if the SQL is not a safe read-only statement
      def validate!(sql)
        raise SqlValidationError, 'SQL is empty' if sql.nil? || sql.strip.empty?

        normalized = sql.strip
        check_balanced_delimiters!(normalized)
        check_supported_identifier_syntax!(normalized)
        SqliteReadGuard.validate!(normalized) if @dialect == :sqlite

        # Reject multiple statements (semicolons not inside string literals)
        if contains_multiple_statements?(normalized)
          raise SqlValidationError, 'Rejected: multiple statements are not allowed'
        end

        # Check for forbidden keywords at statement start
        check_forbidden_keywords!(normalized)

        # Check for writable CTEs (before body keywords to give better error messages)
        check_writable_ctes!(normalized)

        # Check for forbidden keywords anywhere in the SQL body
        check_body_forbidden_keywords!(normalized)

        # Check for dangerous functions, including attribute-notation calls
        check_dangerous_functions!(normalized)

        # After stripping comments, check again for forbidden keywords that might have been hidden
        check_forbidden_keywords_in_body!(normalized)

        # Must start with an allowed prefix
        return if normalized.match?(ALLOWED_PREFIXES)

        raise SqlValidationError, 'Rejected: SQL must start with SELECT, WITH, or EXPLAIN'
      end

      # Check if SQL is valid without raising.
      #
      # @param sql [String] SQL string to validate
      # @return [Boolean]
      def valid?(sql)
        validate!(sql)
        true
      rescue SqlValidationError
        false
      end

      private

      def validation_views(sql)
        dialects = @dialect ? [@dialect] : KNOWN_DIALECTS
        dialects.flat_map do |dialect|
          modes = if dialect == :mysql
                    @mysql_modes ? [@mysql_modes] : SqlNoiseStripper::MYSQL_QUOTE_MODES
                  else
                    [{}]
                  end
          modes.map do |mode|
            SqlNoiseStripper.strip_noise(sql, dialect: dialect, **mode) do |comment|
              next unless comment.match?(/['"`$\\]/)

              raise SqlValidationError,
                    'Rejected: quoted executable comments have ambiguous SQL grammar; use ordinary SQL.'
            end
          end
        end
      end

      # The policy scanners retain ordinary quoted identifiers but do not
      # decode PostgreSQL Unicode escapes. Refuse that grammar before the
      # adapter can resolve an identifier differently from the policy gates.
      def check_supported_identifier_syntax!(sql)
        return if @dialect && @dialect != :postgres

        stripped = SqlNoiseStripper.strip_noise(sql, dialect: :postgres)
        tokens = stripped.scan(/"(?:[^"]|"")*"|(?<![A-Za-z0-9_$\u0080-\u{10ffff}])[uU]&"/)
        return unless tokens.any? { |token| token.start_with?('U&"', 'u&"') }

        raise SqlValidationError,
              'Rejected: PostgreSQL escaped identifiers are unsupported; use ordinary quoted identifiers ' \
              'or a structured Console tool.'
      end

      def check_balanced_delimiters!(sql)
        validation_views(sql).each do |stripped|
          depth = 0
          stripped.scan(/"(?:[^"]|"")*"|`(?:[^`]|``)*`|''|[()]/).each do |token|
            depth += 1 if token == '('
            depth -= 1 if token == ')'
            raise SqlValidationError, 'Rejected: unbalanced SQL parentheses' if depth.negative?
          end
          raise SqlValidationError, 'Rejected: unbalanced SQL parentheses' unless depth.zero?
        end
      end

      # Check if the SQL contains multiple statements separated by semicolons.
      # Strips SQL comments and string literals before checking.
      #
      # @param sql [String]
      # @return [Boolean]
      def contains_multiple_statements?(sql)
        validation_views(sql).any? { |stripped| stripped.include?(';') }
      end

      # Check if the SQL starts with a forbidden keyword.
      #
      # @param sql [String]
      # @raise [SqlValidationError] if a forbidden keyword is found
      def check_forbidden_keywords!(sql)
        FORBIDDEN_PREFIX_REGEXES.each do |keyword, pattern|
          raise SqlValidationError, "Rejected: #{keyword} statements are not allowed" if sql.match?(pattern)
        end
      end

      # Check if the SQL contains forbidden keywords anywhere in the body.
      #
      # @param sql [String]
      # @raise [SqlValidationError] if a forbidden keyword is found
      def check_body_forbidden_keywords!(sql)
        BODY_FORBIDDEN_REGEXES.each do |keyword, pattern|
          raise SqlValidationError, "Rejected: #{keyword} is not allowed" if sql.match?(pattern)
        end
      end

      # Check if the SQL contains writable CTEs (WITH...DELETE/UPDATE/INSERT).
      #
      # @param sql [String]
      # @raise [SqlValidationError] if a writable CTE is found
      def check_writable_ctes!(sql)
        return unless sql.match?(/WITH\s+\w+\s+AS\s*\(\s*(DELETE|UPDATE|INSERT)\b/i)

        raise SqlValidationError, 'Rejected: writable CTEs are not allowed'
      end

      # Check if the SQL calls dangerous functions.
      #
      # @param sql [String]
      # @raise [SqlValidationError] if a dangerous function is found
      def check_dangerous_functions!(sql)
        validation_views(sql).each do |view|
          check_attribute_notation!(view)
          check_dangerous_functions_in_view!(view)
        end
      end

      # Refuse attribute notation ({ATTRIBUTE_NOTATION_PATTERN}) in one
      # noise-stripped view, under both executable-comment readings.
      #
      # @param view [String] noise-stripped SQL
      # @raise [SqlValidationError] if attribute notation is found
      def check_attribute_notation!(view)
        readings = [view.gsub(EXECUTABLE_COMMENT_PATTERN, ' '),
                    view.gsub(EXECUTABLE_COMMENT_PATTERN) { ::Regexp.last_match(1) }]
        return unless readings.any? { |reading| reading.match?(ATTRIBUTE_NOTATION_PATTERN) }

        raise SqlValidationError,
              'Rejected: attribute notation after a parenthesised expression is not allowed. ' \
              'Select the column directly.'
      end

      def check_dangerous_functions_in_view!(view)
        view.scan(/(?:"([^"\n]+)"|`([^`]+)`|\b([a-z_][a-z0-9_]*))\s*\(/i) do |quoted, backtick, bare|
          func = (quoted || backtick || bare).downcase
          next unless DANGEROUS_FUNCTIONS.include?(func)

          raise SqlValidationError, "Rejected: dangerous function #{func} is not allowed"
        end
      end

      # Check if the SQL contains forbidden keywords anywhere in the body after stripping comments.
      # This catches comment-hidden injections like "SELECT 1 --;\nDELETE FROM users".
      #
      # @param sql [String]
      # @raise [SqlValidationError] if a forbidden keyword is found
      def check_forbidden_keywords_in_body!(sql)
        stripped = SqlNoiseStripper.strip_comments(sql)

        # Check if any forbidden keyword appears anywhere (not just at start)
        FORBIDDEN_BODY_REGEXES.each do |keyword, body_pattern|
          # Look for keyword as a whole word anywhere in the stripped SQL
          next unless stripped.match?(body_pattern)

          # Make sure it's not at the very start (already checked)
          unless stripped.match?(FORBIDDEN_PREFIX_REGEXES[keyword])
            raise SqlValidationError,
                  "Rejected: #{keyword} statements are not allowed (found in SQL body)"
          end
        end
      end
    end
  end
end
