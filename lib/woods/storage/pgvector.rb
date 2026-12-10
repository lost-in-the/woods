# frozen_string_literal: true

require 'json'
require 'monitor'
require_relative 'vector_store'

module Woods
  module Storage
    module VectorStore
      # PostgreSQL + pgvector adapter for vector storage and similarity search.
      #
      # Uses the pgvector extension for efficient approximate nearest neighbor
      # search with HNSW indexing. Stores metadata as JSONB for flexible filtering.
      #
      # @example
      #   store = Pgvector.new(connection: ActiveRecord::Base.connection, dimensions: 768)
      #   store.ensure_schema!
      #   store.store("User", [0.1, 0.2, ...], { type: "model" })
      #   results = store.search([0.1, 0.2, ...], limit: 5, filters: { type: "model" })
      #
      class Pgvector # rubocop:disable Metrics/ClassLength
        include Interface

        # The store's connection, used by one caller at a time.
        #
        # One exchange at a time per connection. ActiveRecord does not
        # serialize threads that share a connection object (its adapter lock
        # is a no-op outside pinned test connections), so every call the store
        # makes on its connection, a transaction block included, runs under
        # one reentrant lock. Code outside Woods that uses the same connection
        # from another thread is not covered.
        #
        # The connection is the host's, so a failed call is re-raised and the
        # connection is never reconnected: `reconnect!` would discard the
        # host's open transaction.
        class ExclusiveConnection
          # @param connection [Object] an ActiveRecord connection or a compatible object
          def initialize(connection)
            @connection = connection
            @lock = Monitor.new
          end

          def respond_to_missing?(name, include_private = false)
            @connection.respond_to?(name, include_private) || super
          end

          def method_missing(name, ...)
            return super unless @connection.respond_to?(name)

            @lock.synchronize { @connection.public_send(name, ...) }
          end
        end
        private_constant :ExclusiveConnection

        TABLE = 'woods_vectors'

        # @param connection [Object] ActiveRecord database connection
        # @param dimensions [Integer] Size of the embedding vectors
        def initialize(connection:, dimensions:)
          unless dimensions.is_a?(Integer) && dimensions.positive?
            raise ArgumentError, "dimensions must be a positive Integer, got #{dimensions.inspect}"
          end

          @connection = ExclusiveConnection.new(connection)
          @dimensions = dimensions
        end

        # Create the pgvector extension, vectors table, and HNSW index.
        #
        # Safe to call multiple times (uses IF NOT EXISTS).
        def ensure_schema!
          @connection.execute('CREATE EXTENSION IF NOT EXISTS vector')
          @connection.execute(<<~SQL)
            CREATE TABLE IF NOT EXISTS #{TABLE} (
              id TEXT PRIMARY KEY,
              embedding vector(#{@dimensions}),
              metadata JSONB DEFAULT '{}',
              created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
            )
          SQL
          @connection.execute(<<~SQL)
            CREATE INDEX IF NOT EXISTS idx_#{TABLE}_embedding_hnsw
            ON #{TABLE} USING hnsw (embedding vector_cosine_ops)
          SQL
        end

        # Store or update a vector with metadata.
        #
        # @param id [String] Unique identifier
        # @param vector [Array<Float>] The embedding vector
        # @param metadata [Hash] Optional metadata
        # @see Interface#store
        def store(id, vector, metadata = {})
          validate_vector!(vector)
          validate_dimensions!(vector) if @dimensions
          entry = format_entry(id, vector, metadata)

          @connection.execute(<<~SQL)
            INSERT INTO #{TABLE} (id, embedding, metadata, created_at)
            VALUES #{entry}
            ON CONFLICT (id) DO UPDATE SET
              embedding = EXCLUDED.embedding,
              metadata = EXCLUDED.metadata,
              created_at = CURRENT_TIMESTAMP
          SQL
        end

        # Store multiple vectors in a single multi-row INSERT.
        #
        # @param entries [Array<Hash>] Each entry has :id, :vector, :metadata keys
        # @raise [ArgumentError] if any entry has a non-numeric or wrong-dimension vector.
        #   Validation runs BEFORE any INSERT so partial-batch writes can't occur.
        def store_batch(entries)
          return if entries.empty?

          # Pre-validate every vector before any SQL — prevents partial-batch
          # state when a later entry's dimension doesn't match.
          entries.each_with_index do |entry, idx|
            vector = entry[:vector]
            validate_vector!(vector)
            validate_dimensions!(vector, index: idx) if @dimensions
          end

          values = entries.map { |entry| format_entry(entry[:id], entry[:vector], entry[:metadata] || {}) }

          @connection.execute(<<~SQL)
            INSERT INTO #{TABLE} (id, embedding, metadata, created_at)
            VALUES #{values.join(",\n")}
            ON CONFLICT (id) DO UPDATE SET
              embedding = EXCLUDED.embedding,
              metadata = EXCLUDED.metadata,
              created_at = CURRENT_TIMESTAMP
          SQL
        end

        # Search for similar vectors using cosine distance.
        #
        # @param query_vector [Array<Float>] The query embedding
        # @param limit [Integer] Maximum results to return
        # @param filters [Hash] Metadata key-value filters
        # @return [Array<SearchResult>] Results sorted by descending similarity
        # @see Interface#search
        def search(query_vector, limit: 10, filters: {})
          validate_vector!(query_vector)
          vector_literal = build_vector_literal(query_vector)
          where_clause = build_where(filters)

          sql = <<~SQL
            SELECT id, embedding <=> '#{vector_literal}' AS distance, metadata
            FROM #{TABLE}
            #{where_clause}
            ORDER BY distance ASC
            LIMIT #{limit.to_i}
          SQL

          rows = @connection.execute(sql)
          rows.map { |row| row_to_result(row) }
        end

        # @see Interface#delete
        def delete(id)
          quoted_id = @connection.quote(id)
          @connection.execute("DELETE FROM #{TABLE} WHERE id = #{quoted_id}")
        end

        # @see Interface#delete_by_filter
        def delete_by_filter(filters)
          where_clause = build_where(filters)
          @connection.execute("DELETE FROM #{TABLE} #{where_clause}")
        end

        # @see Interface#count
        def count
          result = @connection.execute("SELECT COUNT(*) AS count FROM #{TABLE}")
          result.first['count'].to_i
        end

        private

        # Format a single entry as a SQL VALUES tuple.
        #
        # @param id [String] Unique identifier
        # @param vector [Array<Float>] Embedding vector
        # @param metadata [Hash] Entry metadata
        # @return [String] SQL values row literal
        def format_entry(id, vector, metadata)
          quoted_id = @connection.quote(id)
          quoted_metadata = @connection.quote(JSON.generate(metadata))
          vector_literal = build_vector_literal(vector)
          "(#{quoted_id}, '#{vector_literal}', #{quoted_metadata}::jsonb, CURRENT_TIMESTAMP)"
        end

        # Build the `[x,y,z]` pgvector literal from a validated numeric vector.
        # Coerces each element through `Float()` first — `Float#to_s` is
        # guaranteed to produce only digits, `.`, `-`, and `e`, which closes
        # the theoretical `Numeric`-subclass `#to_s` injection vector even
        # though {#validate_vector!} already rejects non-Numeric inputs.
        # `Float()` raises `RangeError` on `Complex` values with an imaginary
        # part — we surface that as an `ArgumentError` so callers see the
        # same error shape as the other vector-validation paths instead of
        # the raw coercion error.
        def build_vector_literal(vector)
          coerced = vector.each_with_index.map do |element, i|
            Float(element).to_s
          rescue RangeError, TypeError, ArgumentError => e
            raise ArgumentError,
                  "Vector element at index #{i} cannot be coerced to Float: #{element.inspect} (#{e.class})"
          end
          "[#{coerced.join(',')}]"
        end

        # Convert a database row to a SearchResult.
        #
        # @param row [Hash] Database row with id, distance, metadata
        # @return [SearchResult]
        def row_to_result(row)
          metadata = row['metadata']
          parsed_metadata = metadata.is_a?(String) ? JSON.parse(metadata) : metadata
          SearchResult.new(
            id: row['id'],
            score: 1.0 - row['distance'].to_f,
            metadata: parsed_metadata
          )
        end

        # Build a WHERE clause from metadata filters.
        #
        # @param filters [Hash] Metadata key-value pairs
        # @return [String] SQL WHERE clause, or empty string if no filters
        def build_where(filters)
          return '' if filters.empty?

          conditions = filters.map do |key, value|
            key_s = key.to_s
            unless key_s.match?(/\A[a-zA-Z_][a-zA-Z0-9_]*\z/)
              raise ArgumentError, "Invalid filter key: #{key_s.inspect}"
            end

            # Belt-and-suspenders: regex above already rejects any value that
            # could alter the SQL shape, but we still pass the key through
            # `@connection.quote` so the quoting story is uniform across the
            # key and value positions and a future regex-relaxation does not
            # silently unlock injection.
            if value.is_a?(Array)
              # Membership filter. An empty Array would produce `IN ()`
              # which is a syntax error; emit an always-false predicate
              # so the query still parses and returns no rows.
              next 'FALSE' if value.empty?

              quoted = value.map { |v| @connection.quote(v.to_s) }.join(', ')
              "metadata->>#{@connection.quote(key_s)} IN (#{quoted})"
            else
              "metadata->>#{@connection.quote(key_s)} = #{@connection.quote(value.to_s)}"
            end
          end
          "WHERE #{conditions.join(' AND ')}"
        end

        # Validate that all vector elements are numeric and finite.
        # Rejecting NaN / Infinity also closes a defense-in-depth gap
        # around the vector-literal SQL construction — `Float::NAN.to_s`
        # yields `"NaN"` which pgvector rejects, but other float-like
        # sentinels can leak through string construction unexpectedly.
        #
        # @param vector [Array] The vector to validate
        # @raise [ArgumentError] if any element is not numeric or is non-finite
        def validate_vector!(vector)
          vector.each_with_index do |element, i|
            unless element.is_a?(Numeric)
              raise ArgumentError, "Vector element at index #{i} is not numeric: #{element.inspect}"
            end
            if element.is_a?(Float) && !element.finite?
              raise ArgumentError, "Vector element at index #{i} is not finite: #{element.inspect}"
            end
          end
        end

        # Assert the provided vector matches the store's configured dimension.
        #
        # @param vector [Array<Numeric>]
        # @param index [Integer, nil] position in the batch, used in the error message
        # @raise [Woods::Error] on dimension mismatch
        def validate_dimensions!(vector, index: nil)
          return if vector.length == @dimensions

          where = index ? " (entry #{index})" : ''
          raise Woods::Error,
                "Vector dimension mismatch#{where}: got #{vector.length}, expected #{@dimensions}"
        end
      end
    end
  end
end
