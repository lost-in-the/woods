# frozen_string_literal: true

require 'set'
require_relative 'search_executor'
require_relative 'ranker'

module Woods
  module Retrieval
    # Hybrid RRF candidate generator paired with {LtrScorer} for `:hybrid_ltr`
    # retrieval mode.
    #
    # Preserves native `:direct`, `:graph`, and explicit within-type `:vector`
    # routing via {SearchExecutor}. For open-ended conceptual, keyword, and
    # exploratory queries, executes both semantic vector search (with pre-filter
    # type exclusions when supported by the vector store) and field-aware BM25
    # lexical search ({LexicalIndex}), collapses multi-chunk vector hits to
    # base unit IDs, fuses top-K results via Reciprocal Rank Fusion (`k = 60`),
    # and emits provenance-bearing {FusedCandidate} entries for {LtrScorer}.
    class HybridLtrExecutor
      DEFAULT_POOL_K = 50
      MIN_POOL_K = 15
      CHUNK_OVERFETCH_MULTIPLIER = 3
      RRF_K = Ranker::RRF_K
      CHUNK_SUFFIX_PATTERN = /#chunk_\d+\z/
      private_constant :CHUNK_SUFFIX_PATTERN

      # Candidate with per-source RRF provenance consumed by {LtrScorer}.
      # Duck-types {SearchExecutor::Candidate} for tracing and filtering.
      FusedCandidate = Struct.new(
        :identifier, :score, :source, :metadata, :matched_fields,
        :rrf_score, :vector_rank, :vector_score, :lexical_rank, :lexical_score, :chunk_count,
        keyword_init: true
      )

      # @return [LexicalIndex] The immutable lexical index backing this executor
      attr_reader :lexical_index

      # @param search_executor [SearchExecutor] Native executor for :direct, :graph, and :vector fallback
      # @param vector_store [Object] Vector store (typically wrapped in TranslatedStore)
      # @param metadata_store [Object] Metadata store (typically wrapped in TranslatedStore)
      # @param lexical_index [LexicalIndex] Immutable field-aware BM25 index
      # @param embedding_provider [Embedding::Provider::Interface] Query embedder
      # @param raw_vector_store [Object, nil] Optional unwrapped store for local chunk-count inspection
      def initialize(search_executor:, vector_store:, metadata_store:, lexical_index:, embedding_provider:,
                     raw_vector_store: nil)
        @search_executor = search_executor
        @vector_store = vector_store
        @metadata_store = metadata_store
        @lexical_index = lexical_index
        @embedding_provider = embedding_provider
        @raw_vector_store = raw_vector_store
        @total_units, @type_counts = count_units_by_type(lexical_index)
        @chunk_counts_cache = nil
        @chunk_counts_vector_count = nil
      end

      # Execute a retrieval query in `:hybrid_ltr` mode.
      #
      # @param query [String] Natural language query
      # @param classification [QueryClassifier::Classification] Classified query
      # @param limit [Integer] Maximum candidates (used for native paths)
      # @param type_filter [Array<String>, nil] Explicit include-only types
      # @param strategy [Symbol, nil] Explicit strategy override (e.g. `:vector` fallback)
      # @param exclude_types [Array<String>, nil] Unit types to exclude during candidate generation
      # @return [SearchExecutor::ExecutionResult]
      def execute(query:, classification:, limit: 20, type_filter: nil, strategy: nil, exclude_types: nil)
        if strategy
          return @search_executor.execute(
            query: query, classification: classification,
            limit: limit, type_filter: type_filter, strategy: strategy
          )
        end

        native = native_strategy_for(classification)
        if native == :graph
          return @search_executor.execute(
            query: query, classification: classification,
            limit: limit, type_filter: type_filter, strategy: :graph
          )
        end

        if native == :direct
          direct_result = @search_executor.execute(
            query: query, classification: classification,
            limit: limit, type_filter: type_filter, strategy: :direct
          )
          return direct_result if direct_result.candidates.any? { |c| c.source == :direct }
        end

        execute_hybrid_rrf(query: query, type_filter: type_filter, exclude_types: exclude_types)
      end

      private

      def native_strategy_for(classification)
        return :graph if classification.intent == :trace

        SearchExecutor::STRATEGY_MAP[[classification.intent, classification.scope]]
      end

      def execute_hybrid_rrf(query:, type_filter:, exclude_types:)
        pool_k = dynamic_pool_k(exclude_types)
        excluded_set = normalize_type_set(exclude_types)
        allowed_set = normalize_type_set(type_filter)

        sem_ranked, hit_chunk_counts, hit_metadata = run_vector_search(
          query: query,
          pool_k: pool_k,
          exclude_types: exclude_types,
          allowed_set: allowed_set,
          excluded_set: excluded_set
        )

        lex_result = @lexical_index.execute(
          query: query,
          limit: pool_k,
          type_filter: type_filter,
          exclude_types: exclude_types
        )

        fused = fuse_candidates(
          sem_ranked: sem_ranked,
          lex_candidates: lex_result.candidates,
          hit_chunk_counts: hit_chunk_counts,
          hit_metadata: hit_metadata,
          pool_k: pool_k
        )

        SearchExecutor::ExecutionResult.new(
          candidates: fused,
          strategy: :hybrid_ltr,
          query: query
        )
      end

      def run_vector_search(query:, pool_k:, exclude_types:, allowed_set:, excluded_set:)
        query_vector = @embedding_provider.embed(query)
        filters = allowed_set ? { type: allowed_set.to_a } : {}
        vec_limit = pool_k * CHUNK_OVERFETCH_MULTIPLIER

        vec_hits = search_vector_store(query_vector, limit: vec_limit, filters: filters, exclude_types: exclude_types)

        sem_best = {}
        hit_chunk_counts = Hash.new(0)
        hit_metadata = {}

        vec_hits.each do |hit|
          bid = base_identifier(hit.id)
          unit_type = resolve_hit_type(bid, hit.metadata)
          next unless type_eligible?(unit_type, allowed_set, excluded_set)

          hit_chunk_counts[bid] += 1
          hit_metadata[bid] ||= hit.metadata if hit.metadata && !hit.metadata.empty?
          score = hit.score.to_f
          sem_best[bid] = score if sem_best[bid].nil? || score > sem_best[bid]
        end

        sem_ranked = sem_best.sort_by { |id, score| [-score, id] }.first(pool_k)
        [sem_ranked, hit_chunk_counts, hit_metadata]
      end

      def search_vector_store(query_vector, limit:, filters:, exclude_types:)
        if filters.empty? && exclude_types && !exclude_types.empty? && supports_exclude_filter?
          @vector_store.search(
            query_vector,
            limit: limit,
            filters: filters,
            exclude_filters: { type: exclude_types.map(&:to_s).uniq }
          )
        else
          @vector_store.search(query_vector, limit: limit, filters: filters)
        end
      end

      def supports_exclude_filter?
        @vector_store.respond_to?(:supports_exclude_filter?) && @vector_store.supports_exclude_filter?
      end

      def fuse_candidates(sem_ranked:, lex_candidates:, hit_chunk_counts:, hit_metadata:, pool_k:)
        sem_rank_map = {}
        sem_score_map = {}
        sem_ranked.each_with_index do |(id, score), idx|
          sem_rank_map[id] = idx + 1
          sem_score_map[id] = score
        end

        lex_rank_map = {}
        lex_score_map = {}
        lex_fields_map = {}
        lex_metadata = {}
        lex_candidates.each_with_index do |candidate, idx|
          bid = base_identifier(candidate.identifier)
          next if lex_rank_map.key?(bid)

          lex_rank_map[bid] = idx + 1
          lex_score_map[bid] = candidate.score.to_f
          lex_fields_map[bid] = candidate.matched_fields || []
          lex_metadata[bid] = candidate.metadata if candidate.metadata && !candidate.metadata.empty?
        end

        store_chunk_counts = local_vector_chunk_counts

        fused = (sem_rank_map.keys | lex_rank_map.keys).map do |bid|
          rrf = 0.0
          rrf += 1.0 / (RRF_K + sem_rank_map[bid]) if sem_rank_map[bid]
          rrf += 1.0 / (RRF_K + lex_rank_map[bid]) if lex_rank_map[bid]
          fields = lex_fields_map[bid]
          chunks = if store_chunk_counts
                     store_chunk_counts[bid]
                   else
                     hit_chunk_counts[bid]
                   end

          FusedCandidate.new(
            identifier: bid,
            score: rrf,
            source: :rrf,
            metadata: lex_metadata[bid] || @lexical_index.units[bid] || hit_metadata[bid] || {},
            matched_fields: fields && !fields.empty? ? fields : nil,
            rrf_score: rrf,
            vector_rank: sem_rank_map[bid],
            vector_score: sem_score_map[bid],
            lexical_rank: lex_rank_map[bid],
            lexical_score: lex_score_map[bid],
            chunk_count: chunks.to_i
          )
        end

        fused.sort_by! { |candidate| [-candidate.rrf_score, candidate.identifier.to_s] }
        fused.first(pool_k)
      end

      # Compute per-unit stored chunk counts for local in-memory vector stores
      # without touching durable network/DB adapters. Cached by vector count so
      # steady-state queries do zero scanning while tests that append vectors
      # after initialization stay accurate.
      def local_vector_chunk_counts
        return nil unless @raw_vector_store.is_a?(Storage::VectorStore::InMemory)

        current_count = @raw_vector_store.count
        return @chunk_counts_cache if @chunk_counts_cache && @chunk_counts_vector_count == current_count

        counts = Hash.new(0)
        @raw_vector_store.each_id { |id| counts[base_identifier(id)] += 1 }
        @chunk_counts_cache = counts
        @chunk_counts_vector_count = current_count
        counts
      end

      def dynamic_pool_k(exclude_types)
        excluded_count = Array(exclude_types).map(&:to_s).uniq.sum { |type| @type_counts[type] }
        nontest_units = [@total_units - excluded_count, 0].max
        [DEFAULT_POOL_K, (nontest_units / 3).clamp(MIN_POOL_K, DEFAULT_POOL_K)].min
      end

      def count_units_by_type(lexical_index)
        units = lexical_index.units
        counts = Hash.new(0)
        units.each_value { |unit| counts[unit['type'].to_s] += 1 }
        [units.size, counts]
      end

      def resolve_hit_type(base_id, metadata)
        unit = @lexical_index.units[base_id]
        return unit['type'].to_s if unit && unit['type']

        if metadata.is_a?(Hash)
          value = metadata[:type] || metadata['type']
          return value.to_s if value
        end

        record = @metadata_store.find(base_id)
        return '' unless record

        (record['type'] || record[:type]).to_s
      end

      def type_eligible?(unit_type, allowed_set, excluded_set)
        return allowed_set.include?(unit_type) if allowed_set
        return true unless excluded_set

        !excluded_set.include?(unit_type)
      end

      def normalize_type_set(types)
        return nil if types.nil? || types.empty?

        types.to_set(&:to_s)
      end

      def base_identifier(identifier)
        identifier.to_s.sub(CHUNK_SUFFIX_PATTERN, '')
      end
    end
  end
end
