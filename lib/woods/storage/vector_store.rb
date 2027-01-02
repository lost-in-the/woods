# frozen_string_literal: true

require 'monitor'
require 'set'
require_relative 'local_corpus_stats'

module Woods
  module Storage
    # VectorStore provides an interface for storing and searching embedding vectors.
    #
    # All vector store adapters must include the {Interface} module and implement
    # its methods. The {InMemory} adapter is provided for development and testing.
    #
    # @example Using the in-memory adapter
    #   store = Woods::Storage::VectorStore::InMemory.new
    #   store.store("User", [0.1, 0.2, 0.3], { type: "model" })
    #   results = store.search([0.1, 0.2, 0.3], limit: 5)
    #
    module VectorStore
      # Interface that all vector store adapters must implement.
      #
      # Implementations must be thread-safe: `woods-mcp-http` searches one
      # store instance from several request threads at once. An adapter that
      # holds one connection must give each request and its response
      # exclusive use of it, as the Qdrant adapter does.
      module Interface
        DEFAULT_ID_FILTER_BATCH_SIZE = 100

        # Store a vector with associated metadata.
        #
        # @param id [String] Unique identifier for the vector
        # @param vector [Array<Float>] The embedding vector
        # @param metadata [Hash] Optional metadata to store alongside the vector
        # @raise [NotImplementedError] if not implemented by adapter
        def store(id, vector, metadata = {})
          raise NotImplementedError
        end

        # Store multiple vectors in a single batch operation.
        #
        # Default implementation falls back to individual store calls.
        # Adapters should override for bulk-optimized behavior (e.g.,
        # multi-row INSERT for pgvector, batch upsert for Qdrant).
        #
        # @param entries [Array<Hash>] Each entry has :id, :vector, :metadata keys
        def store_batch(entries)
          entries.each { |e| store(e[:id], e[:vector], e[:metadata] || {}) }
        end

        # Iterate over every live entry, yielding `(id, vector, metadata)`.
        #
        # Persistence seam for Snapshotter and similar consumers. Default
        # implementation falls through to `NotImplementedError`; adapters
        # that need to support dumping must implement it. Persistent
        # backends (pgvector, Qdrant) aren't expected to implement this —
        # the Snapshotter only touches non-persistent stores.
        #
        # @yield [id, vector, metadata]
        # @return [Enumerator] when no block given
        def each_entry
          raise NotImplementedError
        end

        # Iterate over every stored id, yielding the raw embed id (which may
        # carry a `#chunk_N` suffix). Vectors are NOT loaded.
        #
        # Reconciliation seam, and deliberately separate from {#each_entry}:
        # the embed pipeline needs to know *what a durable store currently
        # holds* so it can drop units the index no longer has, and pulling
        # every vector back over the wire to answer a question about ids would
        # be absurd. Durable adapters (pgvector, Qdrant) implement this one
        # and not {#each_entry}.
        #
        # Adapters that do not implement it are simply not reconciled — see
        # `Indexer#reconcilable?`.
        #
        # @yield [String] each stored id
        # @return [Enumerator] when no block given
        def each_id
          raise NotImplementedError
        end

        # Bulk-load pre-computed entries. Dual of {#each_entry} — the
        # Snapshotter hydrates a store by feeding this the dump contents.
        #
        # @param entries [Enumerable<Hash>] Each entry has :id, :vector, :metadata keys
        def bulk_load(entries)
          store_batch(entries.to_a)
        end

        # Search for similar vectors using cosine similarity.
        #
        # Filter values may be scalars (exact match) or Arrays (membership
        # match — "value ∈ array"). Adapters implement the membership
        # semantics natively: in-memory loops, pgvector IN (...), Qdrant
        # `match: { any: [...] }`.
        #
        # @param query_vector [Array<Float>] The query embedding vector
        # @param limit [Integer] Maximum number of results to return
        # @param filters [Hash] Optional metadata filters — values may be
        #   scalars or Arrays
        # @param ids [Array<String>, nil] Raw vector IDs eligible before ranking;
        #   optional capability advertised by #supports_id_filter?. Empty matches none.
        # @return [Array<SearchResult>] Results sorted by descending similarity
        # @raise [NotImplementedError] if not implemented by adapter
        def search(query_vector, limit: 10, filters: {}, ids: nil)
          raise NotImplementedError
        end

        # Whether native raw-ID eligibility is supported before the result limit.
        def supports_id_filter? = false

        # Whether native exclusion metadata filters (`exclude_filters:`) are
        # supported before cosine scoring.
        def supports_exclude_filter? = false

        # How many raw ids one id-filtered search may carry, or nil for no
        # bound. Adapters that bind every id as a statement parameter or send
        # them in a request body keep this default; the in-memory adapter
        # walks its whole buffer per call, so it answers nil and a scoped
        # search makes one call instead of one per hundred ids (N-ip-1).
        #
        # @return [Integer, nil]
        def id_filter_batch_size
          DEFAULT_ID_FILTER_BATCH_SIZE
        end

        # Delete a vector by ID.
        #
        # @param id [String] The identifier to delete
        # @raise [NotImplementedError] if not implemented by adapter
        def delete(id)
          raise NotImplementedError
        end

        # Delete vectors matching metadata filters.
        #
        # @param filters [Hash] Metadata key-value pairs to match
        # @raise [NotImplementedError] if not implemented by adapter
        def delete_by_filter(filters)
          raise NotImplementedError
        end

        # Return the number of stored vectors.
        #
        # @return [Integer] Total count
        # @raise [NotImplementedError] if not implemented by adapter
        def count
          raise NotImplementedError
        end
      end

      # Value object representing a single search result.
      SearchResult = Struct.new(:id, :score, :metadata, keyword_init: true)

      # In-memory vector store using hash storage and cosine similarity.
      #
      # Suitable for development and testing. Not intended for production use
      # with large datasets.
      #
      # @example
      #   store = InMemory.new
      #   store.store("doc1", [1.0, 0.0], { type: "model" })
      #   store.store("doc2", [0.0, 1.0], { type: "service" })
      #   store.search([1.0, 0.0], limit: 1)
      #   # => [#<SearchResult id="doc1", score=1.0, metadata={type: "model"}>]
      #
      class InMemory # rubocop:disable Metrics/ClassLength
        include Interface

        # Flat-buffer backing. One Array<Float> of length count*dim holds
        # every vector contiguously; two parallel Arrays hold the ids and
        # metadata at matching positions. Deleted entries are tombstoned
        # (their index is added to @tombstones) rather than removed, so
        # stored vector positions stay stable under concurrent iteration
        # and dumps. Tombstones are compacted at next full-embed run.
        #
        # The flat buffer exists both for cache friendliness during the
        # cosine kernel (all vectors live in one contiguous allocation)
        # and to make dump/load via `pack("e*")` a single call rather
        # than a per-vector concatenation.
        #
        # Reads and writes take one reentrant lock, so a search on one
        # thread never reads the parallel buffers halfway through another
        # thread's write.
        def initialize
          @dim = nil
          @ids = [] # Array<String> (frozen)
          @vectors_flat = [] # flat Array<Float>, length @ids.size * @dim
          @norms = []        # Array<Float>, each vector's Euclidean norm, index-aligned with @ids
          @metadata = []     # Array<Hash>, index-aligned with @ids
          @id_to_index = {}  # id => Integer for O(1) delete/overwrite
          @tombstones = Set.new
          @snapshot_version = 0
          @lock = Monitor.new
        end

        # Monotonic mutation counter for callers caching derived views over
        # stored vector IDs. Incremented on every store, delete, or clear.
        #
        # @return [Integer]
        def snapshot_version
          @lock.synchronize { @snapshot_version }
        end

        # @see Interface#store
        def store(id, vector, metadata = {})
          @lock.synchronize do
            @dim ||= vector.length
            unless vector.length == @dim
              raise ArgumentError,
                    "Vector dimension mismatch (#{vector.length} vs #{@dim})"
            end

            frozen_id = id.frozen? ? id : id.dup.freeze
            existing = @id_to_index[frozen_id]
            if existing
              overwrite(existing, vector, metadata)
            else
              append(frozen_id, vector, metadata)
            end
            @snapshot_version += 1
          end
        end

        # @see Interface#bulk_load
        # Single-pass hydrate — more efficient than N store calls when
        # the Snapshotter feeds a large dump at boot time.
        def bulk_load(entries)
          @lock.synchronize { entries.each { |entry| store(entry[:id], entry[:vector], entry[:metadata] || {}) } }
        end

        # Drop every stored entry, restoring the store to its post-+new+ state.
        #
        # Used by the MCP +reload+ tool to pick up a fresh embed run without
        # restarting the process. A subsequent +#bulk_load+ then repopulates
        # from disk. Safe on an already-empty store.
        def clear!
          @lock.synchronize do
            @dim = nil
            @ids = []
            @vectors_flat = []
            @norms = []
            @metadata = []
            @id_to_index = {}
            @tombstones = Set.new
            @snapshot_version += 1
          end
        end

        # @see Interface#each_entry
        def each_entry(&block)
          return enum_for(:each_entry) unless block

          @lock.synchronize { yield_entries(&block) }
        end

        def yield_entries
          @ids.each_with_index do |id, idx|
            next if @tombstones.include?(idx)

            base = idx * @dim
            yield(id, @vectors_flat[base, @dim], @metadata[idx])
          end
        end

        # @see Interface#each_id
        def each_id(&block)
          return enum_for(:each_id) unless block

          @lock.synchronize { yield_ids(&block) }
        end

        def yield_ids
          @ids.each_with_index do |id, idx|
            next if @tombstones.include?(idx)

            yield(id)
          end
        end

        def supports_id_filter? = true

        def supports_exclude_filter? = true

        # @see Interface#id_filter_batch_size — one pass over the buffer
        # answers any number of ids.
        def id_filter_batch_size = nil

        # @see Interface#search
        def search(query_vector, limit: 10, filters: {}, ids: nil, exclude_filters: {})
          @lock.synchronize { search_locked(query_vector, limit, filters, ids, exclude_filters) }
        end

        def search_locked(query_vector, limit, filters, ids, exclude_filters = {})
          return [] if @dim.nil?

          unless query_vector.length == @dim
            raise ArgumentError,
                  "Vector dimension mismatch (#{query_vector.length} vs #{@dim})"
          end

          scored = gather_candidates(query_vector, filters, ids, exclude_filters)
          # With an id filter the key is total (score, then raw id), so a
          # partial selection returns exactly what a full sort would, without
          # sorting every candidate of a large scope (N-ip-1).
          return scored.min_by(limit) { |r| [-r.score, r.id] } if ids

          scored.sort_by! { |r| -r.score }
          scored.first(limit)
        end

        # @see Interface#delete
        def delete(id)
          @lock.synchronize do
            idx = @id_to_index.delete(id)
            if idx
              @tombstones << idx
              @snapshot_version += 1
            end
          end
        end

        # @see Interface#delete_by_filter
        def delete_by_filter(filters)
          @lock.synchronize do
            deleted = false
            @ids.each_with_index do |id, idx|
              next if @tombstones.include?(idx)
              next unless filters.all? { |key, value| filter_match?(value, metadata_value(@metadata[idx], key)) }

              @tombstones << idx
              @id_to_index.delete(id)
              deleted = true
            end
            @snapshot_version += 1 if deleted
          end
        end

        # @see Interface#count
        def count
          @lock.synchronize { @ids.size - @tombstones.size }
        end

        # Local diagnostic capability; does not load or copy vector values.
        # @return [Hash] vector entry counts, including chunk entries
        def local_corpus_stats(include_types: true)
          return { count: count, by_type: nil, untyped_count: nil } unless include_types

          types = @lock.synchronize { @id_to_index.values.map { |idx| metadata_value(@metadata[idx], :type) } }
          LocalCorpusStats.from_types(types)
        end

        private :yield_entries, :yield_ids, :search_locked

        private

        # Match a filter value against a metadata value. Arrays are
        # membership filters ("any of"); scalars are equality.
        def filter_match?(filter_value, meta_value)
          filter_value.is_a?(Array) ? filter_value.include?(meta_value) : filter_value == meta_value
        end

        # Indifferent metadata lookup: vector metadata is symbol-keyed on the
        # live embed path (Indexer#store_vectors) but callers may filter with
        # string keys, and pre-fix dumps hydrated string-keyed records — the
        # key form must never decide whether a filter matches (#150 item 5).
        def metadata_value(meta, key)
          return nil unless meta

          meta.fetch(key) { key.is_a?(Symbol) ? meta[key.to_s] : meta[key.to_sym] }
        end

        # Append a new entry to the flat buffer.
        def append(id, vector, metadata)
          idx = @ids.size
          @ids << id
          @vectors_flat.concat(vector)
          @norms << norm_of(vector)
          @metadata << metadata
          @id_to_index[id] = idx
        end

        # The Euclidean norm of +vector+, accumulated in index order exactly
        # as the former per-query kernel did, so a score computed from the
        # stored norm is bit-identical to one that re-summed the squares.
        def norm_of(vector)
          len = vector.length
          i = 0
          mag = 0.0
          while i < len
            b = vector[i]
            mag += b * b
            i += 1
          end
          Math.sqrt(mag)
        end

        # Overwrite an existing entry in place.
        #
        # Only reachable via +#store+ for an +idx+ still present in
        # +@id_to_index+ — every path that tombstones an index (+#delete+,
        # +#delete_by_filter+) removes its id from +@id_to_index+ in the same
        # operation, so an idx looked up here can never also be in
        # +@tombstones+. There is nothing to un-tombstone.
        def overwrite(idx, vector, metadata)
          base = idx * @dim
          i = 0
          while i < @dim
            @vectors_flat[base + i] = vector[i]
            i += 1
          end
          @norms[idx] = norm_of(vector)
          @metadata[idx] = metadata
        end

        def excluded_index?(idx, allowed_ids)
          @tombstones.include?(idx) || (allowed_ids && !allowed_ids.include?(@ids[idx]))
        end

        def matches_filters?(meta, filters, exclude_filters)
          return false unless filters.empty? || filters.all? { |k, v| filter_match?(v, metadata_value(meta, k)) }
          return true if exclude_filters.nil? || exclude_filters.empty?

          exclude_filters.none? { |k, v| filter_match?(v, metadata_value(meta, k)) }
        end

        # Walk every non-tombstoned index, apply filters, score survivors.
        # Filter check runs BEFORE the cosine kernel — avoids computing
        # 12k dot products only to discard most of them.
        def gather_candidates(query_vector, filters, ids, exclude_filters = {})
          scored = []
          allowed_ids = ids&.to_set
          # The query's norm is one number per search, not one per candidate:
          # the kernel below only needs the dot product.
          query_norm = norm_of(query_vector)
          len = @ids.size
          idx = 0
          while idx < len
            if excluded_index?(idx, allowed_ids) || !matches_filters?(@metadata[idx], filters, exclude_filters)
              idx += 1
              next
            end

            score = cosine_similarity_strided(query_vector, query_norm, idx)
            scored << SearchResult.new(id: @ids[idx], score: score, metadata: @metadata[idx])
            idx += 1
          end
          scored
        end

        # Cosine similarity between a query Array<Float> and the vector
        # stored at position +idx+ (its floats at @vectors_flat[idx * @dim, @dim]).
        # Strided access avoids allocating a copy of the stored vector on
        # every comparison, and both norms are known before the loop: the
        # query's once per search, the stored vector's since it was stored.
        # The loop is therefore one multiply-add per dimension instead of
        # three, and its result is bit-identical to the former kernel, which
        # re-summed both sets of squares in the same order on every call.
        #
        # See bench/vector_query_and_serialization.rb for the allocation
        # story — the old Enumerable path allocated ~770 objects per pair;
        # this loop allocates none inside the hot path.
        def cosine_similarity_strided(query, query_norm, idx)
          stored_norm = @norms[idx]
          return 0.0 if query_norm.zero? || stored_norm.zero?

          strided_dot(query, idx * @dim) / (query_norm * stored_norm)
        end

        # The dot product of +query+ and the stored vector at @vectors_flat[base, @dim].
        #
        # Four products per iteration, added one after another in index
        # order (so the sum is the same as one per iteration): the loop
        # overhead is most of a pure-Ruby kernel's cost, measured 25% off.
        def strided_dot(query, base) # rubocop:disable Metrics/AbcSize -- the unrolled kernel is the point
          flat = @vectors_flat
          len = base + @dim
          i = 0
          dot = 0.0
          while base + 3 < len
            dot += query[i] * flat[base]
            dot += query[i + 1] * flat[base + 1]
            dot += query[i + 2] * flat[base + 2]
            dot += query[i + 3] * flat[base + 3]
            i += 4
            base += 4
          end
          while base < len
            dot += query[i] * flat[base]
            i += 1
            base += 1
          end
          dot
        end
      end
    end
  end
end
