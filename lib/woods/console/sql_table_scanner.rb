# frozen_string_literal: true

require 'woods/console/sql_noise_stripper'

# @see Woods
module Woods
  module Console
    # Extracts table and schema-qualified identifiers from a SQL string.
    #
    # Handles both JOIN-style and ANSI-89 comma-join syntax across MySQL and
    # PostgreSQL quoting styles (`backtick`, `"double"`, bare). Schema-qualified
    # identifiers (`schema.table`, `"schema"."table"`, `` `db`.`table` ``) are
    # returned as `schema.table` strings so callers can compare against either
    # the bare or qualified form.
    #
    # Noise (comments, string literals, dollar-quoted bodies) is stripped via
    # {SqlNoiseStripper} before scanning so that identifiers embedded in literal
    # content are never surfaced.
    #
    # All methods are module-level and stateless — pass a SQL string in, receive
    # an array of identifier strings out.
    #
    # @example
    #   SqlTableScanner.identifiers_in('SELECT * FROM users JOIN orders ON ...')
    #   # => ["users", "orders"]
    #
    #   SqlTableScanner.identifiers_in('SELECT * FROM "audit"."events"')
    #   # => ["audit.events"]
    #
    module SqlTableScanner # rubocop:disable Metrics/ModuleLength
      # Matches a JOIN token followed by its target identifier. The identifier
      # may be schema-qualified in any quoting style — `"schema"."table"`,
      # `` `db`.`table` ``, bare `schema.table`, or the mixed
      # `schema."table"` / `` schema.`table` `` forms — and the optional
      # schema prefix is captured separately so callers can compare against
      # either the bare or qualified configured form. An optional `ONLY`
      # keyword (PostgreSQL inheritance opt-out) is consumed before the
      # identifier so it does not hide the table name. ANSI-89 comma joins
      # are handled separately — see FROM_CLAUSE.
      JOIN_REFERENCE = /
        \b(?:STRAIGHT_)?JOIN(?=[\s("`])\s*
        (?:ONLY(?=[\s("`])\s*\(?\s*)?
        (?:
          (?:
            `(?<jcat_bt>(?:``|[^`])+)` |
            "(?<jcat_dq>(?:""|[^"])+)" |
            (?<jcat_bare>[A-Za-z0-9_$\u0080-\u{10ffff}]+)
          )
          \s* \. \s*
        )?
        (?:
          (?:
            `(?<jschema_bt>(?:``|[^`])+)` |
            "(?<jschema_dq>(?:""|[^"])+)" |
            (?<jschema_bare>[A-Za-z0-9_$\u0080-\u{10ffff}]+)
          )
          \s* \. \s*
        )?
        (?:
          `(?<backtick>(?:``|[^`])+)` |
          "(?<double>(?:""|[^"])+)"   |
          (?<bare>[A-Za-z0-9_$\u0080-\u{10ffff}]+(?:\.[A-Za-z0-9_$\u0080-\u{10ffff}]+){0,2})
        )
      /xi

      # Matches a FROM clause and captures its body up to the next clause
      # terminator. The body may be a single table or a comma-joined list.
      #
      # An inner `FROM` is also a terminator — this is H-3 of the bypass
      # series. Without it, a FROM-clause subquery like
      # `FROM (SELECT * FROM blocked) AS a` would be swallowed by the outer
      # clause's `.+?` match, and the inner `FROM blocked` would never be
      # re-scanned because `.scan` advances past consumed input. Treating
      # every `FROM` as its own independent scan match is what keeps CTEs,
      # UNIONs, and nested subqueries in coverage.
      FROM_CLAUSE = /
        \bFROM(?=[\s("`])\s*
        (?<clause>.+?)
        (?=
          \b(?:WHERE|GROUP|HAVING|ORDER|LIMIT|OFFSET|UNION|INTERSECT|EXCEPT|
               STRAIGHT_JOIN|JOIN|INNER|OUTER|LEFT|RIGHT|FULL|CROSS|FROM)\b
          | [;)]
          | \z
        )
      /xim

      # Matches a leading table identifier at the start of a FROM-list chunk.
      # The identifier may carry an optional schema prefix in any quoting
      # style — `"schema"."table"`, `` `db`.`table` ``, or the mixed
      # `schema."table"` / `` schema.`table` `` form — captured separately so
      # callers can match against bare or qualified configured forms.
      LEAD_IDENT = /
        \A
        (?:
          (?:
            `(?<cat_bt>(?:``|[^`])+)` |
            "(?<cat_dq>(?:""|[^"])+)" |
            (?<cat_bare>[A-Za-z0-9_$\u0080-\u{10ffff}]+)
          )
          \s* \. \s*
        )?
        (?:
          (?:
            `(?<schema_bt>(?:``|[^`])+)` |
            "(?<schema_dq>(?:""|[^"])+)" |
            (?<schema_bare>[A-Za-z0-9_$\u0080-\u{10ffff}]+)
          )
          \s* \. \s*
        )?
        (?:
          `(?<backtick>(?:``|[^`])+)` |
          "(?<double>(?:""|[^"])+)"   |
          (?<bare>[A-Za-z0-9_$\u0080-\u{10ffff}]+(?:\.[A-Za-z0-9_$\u0080-\u{10ffff}]+){0,2})
        )
      /xi

      # PostgreSQL ONLY keyword that appears between FROM and the table
      # identifier. Strip it so the lead-identifier regex sees the table
      # directly. Anchored with `\A` because callers strip leading whitespace
      # first via #strip.
      ONLY_PREFIX = /\AONLY(?=[\s("`])\s*/i

      # Matches a MySQL executable comment (`/*!...*/` or the version-guarded
      # `/*!NNNNN...*/`), capturing the body. Mirrors
      # SqlValidator::EXECUTABLE_COMMENT_PATTERN — {SqlNoiseStripper}
      # deliberately leaves these markers in place because their meaning is
      # version-dependent; .executable_comment_views scans both of their
      # possible semantics.
      EXECUTABLE_COMMENT_PATTERN = %r{/\*(?:M)?!(?:\d{5,6})?(.*?)\*/}m

      # Matches the standalone SQL `TABLE name` statement (PostgreSQL, and
      # MySQL 8.0.19+) — shorthand for `SELECT * FROM name`. It appears as a
      # full statement, inside a CTE body (`WITH x AS (TABLE blocked) ...`),
      # or as a FROM-clause subquery (`FROM (TABLE blocked) AS t`), so it is
      # scanned independently of FROM_CLAUSE/JOIN_REFERENCE rather than as
      # part of either. The identifier grammar mirrors LEAD_IDENT.
      TABLE_STATEMENT = /
        \bTABLE(?=[\s("`])\s*
        (?:ONLY(?=[\s("`])\s*\(?\s*)?
        (?:
          (?:
            `(?<cat_bt>(?:``|[^`])+)` |
            "(?<cat_dq>(?:""|[^"])+)" |
            (?<cat_bare>[A-Za-z0-9_$\u0080-\u{10ffff}]+)
          )
          \s* \. \s*
        )?
        (?:
          (?:
            `(?<schema_bt>(?:``|[^`])+)` |
            "(?<schema_dq>(?:""|[^"])+)" |
            (?<schema_bare>[A-Za-z0-9_$\u0080-\u{10ffff}]+)
          )
          \s* \. \s*
        )?
        (?:
          `(?<backtick>(?:``|[^`])+)` |
          "(?<double>(?:""|[^"])+)"   |
          (?<bare>[A-Za-z0-9_$\u0080-\u{10ffff}]+(?:\.[A-Za-z0-9_$\u0080-\u{10ffff}]+){0,2})
        )
      /xi

      # Returns every table/schema-qualified identifier referenced in the SQL
      # string. Noise (comments, string literals, dollar-quoted bodies) is
      # stripped before scanning. Both JOIN-style and ANSI-89 comma-join syntax
      # are handled.
      #
      # A known adapter restricts the dialect, but not its session quote modes.
      # Without known session settings, MySQL scans every quote-mode combination. An unknown
      # adapter also scans PostgreSQL. This may over-detect, but must not hide a
      # table merely because the server uses a different quote interpretation.
      #
      # MySQL executable comments (`/*! ... */`) are scanned under both of
      # their possible semantics (see .executable_comment_views) so a table
      # hidden at FROM/JOIN/subquery lead position is still surfaced.
      #
      # @param sql [String, nil] the SQL string to scan
      # @return [Array<String>] identifiers in first-encounter order, deduplicated
      def self.identifiers_in(sql, dialect: nil, mysql_modes: nil)
        return [] if sql.nil? || sql.empty?

        results = []
        (dialect ? [dialect] : %i[postgres mysql]).each do |dialect|
          views = SqlNoiseStripper.security_views(sql, dialect: dialect, mysql_modes: mysql_modes)
          views.flat_map { |stripped| executable_comment_views(stripped) }.each do |view|
            collect_join_identifiers(view, results)
            collect_from_identifiers(view, results)
            collect_table_statement_identifiers(view, results)
          end
        end
        results.uniq
      end

      # Table-factor prefixes, retaining commas after balanced subqueries and
      # JOIN predicates. Each nested FROM/JOIN is also scanned independently.
      # SQL punctuation separates tokens without mandatory whitespace. Keep
      # compact quoted targets and parenthesized relations in the same policy.
      # @param sql [String] noise-stripped SQL
      # @return [Array<String>]
      def self.relation_factors(sql)
        sql.to_enum(:scan, /\b(?:FROM|(?:STRAIGHT_)?JOIN)(?=[\s("`])\s*/i).flat_map do
          match = Regexp.last_match
          next [] if match[0].match?(/\AFROM\b/i) && sql[0...match.begin(0)].match?(/\bDISTINCT\s+\z/i)

          suffix = sql[match.end(0)..]
          split_top_level_commas(relation_clause(suffix))
        end
      end

      # Quoted tokens shield punctuation and clause words; a closing parenthesis
      # at depth zero ends this query's clause, not a nested table expression.
      def self.relation_clause(suffix)
        depth = 0
        tokens = /
          "(?:[^"]|"")*"|`(?:[^`]|``)*`|''|[()]|
          \b(?:WHERE|GROUP|HAVING|ORDER|LIMIT|OFFSET|UNION|INTERSECT|EXCEPT|WINDOW)\b
        /ix
        suffix.to_enum(:scan, tokens).each do
          token = Regexp.last_match[0]
          start = Regexp.last_match.begin(0)
          finish = Regexp.last_match.end(0)
          boundary = token == ')' || relation_keyword_boundary?(suffix[0...start], suffix[finish..], token)
          return suffix[0...start] if depth.zero? && boundary

          depth += 1 if token == '('
          depth -= 1 if token == ')'
        end
        suffix
      end
      private_class_method :relation_clause

      def self.relation_keyword_boundary?(prefix, rest, token)
        return false unless token.match?(/\A[A-Za-z]/)
        return false if prefix.strip.empty? || prefix.match?(/(?:\.|,|\bAS)\s*\z/i) || rest.lstrip.start_with?(',')
        return rest.match?(/\A\s+BY\b/i) if %w[GROUP ORDER].include?(token.upcase)
        return rest.match?(/\A\s+[A-Za-z0-9_$\u0080-\u{10ffff}]+\s+AS\b/i) if token.casecmp?('WINDOW')

        true
      end
      private_class_method :relation_keyword_boundary?

      # @api private
      # Every view of the stripped SQL the FROM/JOIN scans must consider for
      # MySQL executable comments (`/*! ... */`). {SqlNoiseStripper} leaves
      # these forms in place because MySQL executes their body, but the lead
      # grammars (FROM_CLAUSE/LEAD_IDENT/JOIN_REFERENCE) cannot start on a
      # comment marker, so `SELECT * FROM /*!authorizations*/` surfaced no
      # identifier and a blocked table slipped past TableGate. Each view
      # interprets the form under one of its two possible semantics, mirroring
      # SqlValidator#lock_clause_views: the whole construct replaced by its
      # body (version guard satisfied — the body executes in place) and the
      # whole construct dropped (guard unsatisfied — the form is inert
      # whitespace). The stripped text itself is always scanned too: it keeps
      # the preserved-form behavior the post-comma executable-comment shape
      # relies on, and no comment body is ever hidden from the union.
      #
      # Over-detection on PostgreSQL (where the `/*!` form is a syntax error)
      # is acceptable: the gate may reject more than a server would execute,
      # never less.
      def self.executable_comment_views(stripped)
        [stripped,
         stripped.gsub(EXECUTABLE_COMMENT_PATTERN) { Regexp.last_match[1] },
         stripped.gsub(EXECUTABLE_COMMENT_PATTERN, ' ')]
      end
      private_class_method :executable_comment_views

      # @api private
      def self.collect_join_identifiers(sql, results)
        sql.scan(JOIN_REFERENCE) do
          match = Regexp.last_match
          results << qualified_identifier(match)
        end
      end
      private_class_method :collect_join_identifiers

      # @api private
      def self.collect_from_identifiers(sql, results)
        relation_factors(sql).each do |chunk|
          collect_factor_identifiers(chunk, results)
        end
      end
      private_class_method :collect_from_identifiers

      def self.collect_factor_identifiers(chunk, results)
        trimmed = chunk.to_s.strip
        if trimmed.start_with?('(')
          inner = unwrap_parenthesized_factor(trimmed)
          if inner && !inner.lstrip.match?(/\A(?:SELECT|WITH|TABLE)\b/i)
            split_top_level_commas(inner).each { |part| collect_factor_identifiers(part, results) }
            return
          end
        end

        ident = lead_identifier(trimmed)
        results << ident if ident
      end
      private_class_method :collect_factor_identifiers

      def self.unwrap_parenthesized_factor(chunk)
        depth = 0
        chunk.to_enum(:scan, /"(?:[^"]|"")*"|`(?:[^`]|``)*`|''|[()]/).each do
          tok = Regexp.last_match[0]
          depth += 1 if tok == '('
          next unless tok == ')'

          depth -= 1
          return chunk[1...Regexp.last_match.begin(0)] if depth.zero?
        end
        nil
      end
      private_class_method :unwrap_parenthesized_factor

      # @api private
      # Collect identifiers referenced by the standalone `TABLE name`
      # statement (see {TABLE_STATEMENT}).
      def self.collect_table_statement_identifiers(sql, results)
        sql.scan(TABLE_STATEMENT) do
          results << qualified_identifier(Regexp.last_match)
        end
      end
      private_class_method :collect_table_statement_identifiers

      # @api private
      # Split a comma-separated list at depth 0, skipping commas inside parens.
      def self.split_top_level_commas(clause) # rubocop:disable Metrics/MethodLength
        depth = 0
        buf = +''
        parts = []
        clause.scan(/"(?:[^"]|"")*"|`(?:[^`]|``)*`|''|./m).each do |ch|
          case ch
          when '('
            depth += 1
            buf << ch
          when ')'
            depth -= 1
            buf << ch
          when ','
            if depth.zero?
              parts << buf
              buf = +''
            else
              buf << ch
            end
          else
            buf << ch
          end
        end
        parts << buf unless buf.strip.empty?
        parts
      end
      private_class_method :split_top_level_commas

      # @api private
      # Extract the table identifier at the start of a FROM-list chunk,
      # joining a schema prefix to the table when both are present. The
      # PostgreSQL `ONLY` inheritance keyword is stripped first so it does
      # not hide the table.
      def self.lead_identifier(chunk)
        stripped = chunk.to_s.strip.sub(/\A(?:\(\s*)+/, '').sub(ONLY_PREFIX, '')
        stripped = stripped.sub(/\A(?:\(\s*)+/, '')
        return nil if stripped.empty? || stripped.match?(/\A(?:SELECT|WITH|TABLE)\b/i)

        match = LEAD_IDENT.match(stripped)
        return nil unless match

        qualified_identifier(match)
      end
      private_class_method :lead_identifier

      # @api private
      # Combine a schema prefix with the table identifier captured by
      # JOIN_REFERENCE / LEAD_IDENT into a single `schema.table` string.
      def self.qualified_identifier(match)
        captures = match.named_captures
        table = decoded_identifier(*captures.values_at('backtick', 'double', 'bare'))
        schema = decoded_identifier(captures['schema_bt'] || captures['jschema_bt'],
                                    captures['schema_dq'] || captures['jschema_dq'],
                                    captures['schema_bare'] || captures['jschema_bare'])
        catalog = decoded_identifier(captures['cat_bt'] || captures['jcat_bt'],
                                     captures['cat_dq'] || captures['jcat_dq'],
                                     captures['cat_bare'] || captures['jcat_bare'])
        [catalog, schema, table].compact.join('.')
      end
      private_class_method :qualified_identifier

      def self.decoded_identifier(backtick, double, bare)
        return backtick.gsub('``', '`') if backtick
        return double.gsub('""', '"') if double

        bare
      end
      private_class_method :decoded_identifier
    end
  end
end
