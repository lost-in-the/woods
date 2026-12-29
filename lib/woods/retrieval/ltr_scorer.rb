# frozen_string_literal: true

require 'set'
require_relative 'ranker'
require_relative 'context_assembler'

module Woods
  module Retrieval
    # Pure-Ruby 21-feature linear learning-to-rank scorer for hybrid RRF
    # retrieval candidates.
    #
    # Scores candidates produced by {HybridLtrExecutor} using frozen linear
    # weights calibrated across multi-app Rails corpora with zero external
    # runtime dependencies. Ranks candidates strictly by score with
    # deterministic identifier tie-breaking and never drops candidates by score
    # threshold. Non-fused candidates (e.g. native `:direct`, `:graph`, or
    # within-type `:vector` fallback) delegate to {Ranker#rank}.
    class LtrScorer < Ranker
      DEFAULT_LIMIT = 20

      # Domain-general behavioral code unit types (models, controllers,
      # services, jobs, policies, components, etc.). Soft-boosted by learned
      # weights; other unit types remain eligible and are never hard-banned.
      BEHAVIORAL_TYPES = %w[
        model controller service job mailer concern poro lib validator
        policy pundit_policy serializer manager component view_component
        decorator action_cable_channel scheduled_job rake_task middleware
        state_machine event graphql_type graphql_mutation graphql_resolver
        graphql_query engine
      ].to_set.freeze

      # Framework and gem source unit types.
      FRAMEWORK_TYPES = %w[rails_source gem_source].to_set.freeze

      # Auxiliary configuration, schema, template, routing, and documentation
      # unit types. Soft-demoted via learned weights rather than excluded.
      AUXILIARY_TYPES = %w[
        view_template migration route route_file caching database_table
        database_view configuration config_file doc i18n factory js_module
        package external_consumer
      ].to_set.freeze

      # Frozen 21-feature linear weights calibrated for 1024-dim bge-m3 indexes.
      WEIGHTS_BGE_M3 = {
        control_b_rrf_score: 112.53019903633174,
        has_vector: -0.410426788078688,
        has_lexical: -0.07137893694591298,
        in_both_sources: -0.5338330190570644,
        vector_raw_score: 0.1678755180076141,
        vector_inv_rank: 55.04536835385443,
        vector_score_gap: -0.202259332321416,
        lexical_log_score: 0.12200718659788638,
        lexical_inv_rank: 45.850986807210965,
        lexical_score_gap: 1.1502262667708383,
        lexical_matched_fields_count: 0.00849614010601551,
        sig_recency: 2.260314983468306,
        sig_importance: 1.3996533284443067,
        sig_type_match: -0.5154242546548063,
        log_unit_token_length_est: -0.272717121608276,
        is_chunked: -0.35317298761385474,
        log_chunk_count: -0.10080800566533375,
        is_behavioral_code: 1.6716282385588177,
        is_auxiliary_plumbing: -1.6154745134878319,
        is_framework_source: -0.6504973252128796,
        framework_match: -0.7151263144593664
      }.freeze

      # Frozen 21-feature linear weights calibrated for 768-dim nomic indexes
      # and used as the default profile for unknown embedding providers.
      WEIGHTS_NOMIC = {
        control_b_rrf_score: 114.97154281017312,
        has_vector: -0.3966518834806726,
        has_lexical: -0.04455324094356209,
        in_both_sources: -0.5125312289293615,
        vector_raw_score: 0.2876738063967036,
        vector_inv_rank: 40.53014518274267,
        vector_score_gap: -0.1331480501960404,
        lexical_log_score: 0.126096607964618,
        lexical_inv_rank: 58.11485416150763,
        lexical_score_gap: 1.291631044036876,
        lexical_matched_fields_count: -0.0018604218576542182,
        sig_recency: 2.282649588512152,
        sig_importance: 0.8972183689279628,
        sig_type_match: -0.5256924757881694,
        log_unit_token_length_est: -0.3265973879598875,
        is_chunked: -0.02818180606640987,
        log_chunk_count: -0.05131697268087429,
        is_behavioral_code: 2.005169227507155,
        is_auxiliary_plumbing: -1.896005472139819,
        is_framework_source: -0.8514187854435045,
        framework_match: -0.7808667467132201
      }.freeze

      WEIGHT_PROFILES = {
        bge_m3: WEIGHTS_BGE_M3,
        nomic: WEIGHTS_NOMIC
      }.freeze

      # @return [Symbol] Active weight profile (`:bge_m3` or `:nomic`)
      attr_reader :profile

      # Select the weight profile for an embedding provider without making any
      # network probes.
      #
      # Uses `:bge_m3` when the model name indicates `bge-m3` or when the
      # provider's pure configured dimension count is >= 1024; falls back to
      # `:nomic` otherwise.
      #
      # @param embedding_provider [Object, nil]
      # @return [Symbol] `:bge_m3` or `:nomic`
      def self.profile_for(embedding_provider)
        return :nomic unless embedding_provider

        model = safe_model_name(embedding_provider)
        return :bge_m3 if model.match?(/bge-m3/i)
        return :nomic if model.match?(/nomic-embed/i)

        dims = safe_configured_dimensions(embedding_provider)
        dims && dims >= 1024 ? :bge_m3 : :nomic
      end

      def self.safe_model_name(provider)
        return '' unless provider.respond_to?(:model_name)

        provider.model_name.to_s
      rescue NotImplementedError, StandardError
        ''
      end
      private_class_method :safe_model_name

      def self.safe_configured_dimensions(provider)
        return nil unless provider.respond_to?(:configured_dimensions)

        dims = provider.configured_dimensions
        dims.is_a?(Integer) && dims.positive? ? dims : nil
      rescue NotImplementedError, StandardError
        nil
      end
      private_class_method :safe_configured_dimensions

      # @param metadata_store [#find_batch] Store resolving identifiers to units
      # @param graph_store [#pagerank, nil] Optional graph store for PageRank importance
      # @param assembler [ContextAssembler, nil] Assembler used for unit token estimates
      # @param profile [Symbol] Weight profile (`:bge_m3` or `:nomic`)
      # @param limit [Integer] Maximum ranked candidates returned for fused pools
      def initialize(metadata_store:, graph_store: nil, assembler: nil, profile: :nomic, limit: DEFAULT_LIMIT)
        super(metadata_store: metadata_store, graph_store: graph_store)
        @profile = profile.to_sym
        @weights = WEIGHT_PROFILES.fetch(@profile) do
          raise ArgumentError, "Unknown LTR weight profile: #{profile.inspect}"
        end
        @assembler = assembler || ContextAssembler.new(metadata_store: metadata_store)
        @limit = limit
      end

      # Rank candidates. Fused hybrid RRF pools (candidates responding to
      # `#rrf_score`) are scored with the 21-feature linear model; native
      # `:direct`, `:graph`, and within-type `:vector` candidates delegate to
      # {Ranker#rank}.
      #
      # @param candidates [Array<Candidate, HybridLtrExecutor::FusedCandidate>]
      # @param classification [QueryClassifier::Classification]
      # @return [Array<SearchExecutor::Candidate>]
      def rank(candidates, classification:)
        return [] if candidates.empty?
        return super unless fused_candidates?(candidates)

        score_fused_pool(candidates, classification)
      end

      # Compute the 21-feature hash for one fused candidate.
      #
      # @param candidate [HybridLtrExecutor::FusedCandidate]
      # @param unit [Hash, nil] Metadata record for the candidate
      # @param classification [QueryClassifier::Classification]
      # @param max_vec [Float] Maximum raw vector cosine score in the pool
      # @param max_lex_log [Float] Maximum `log(1 + lex_score)` in the pool
      # @return [Hash{Symbol => Float}]
      def extract_features(candidate, unit:, classification:, max_vec:, max_lex_log:)
        vec_rank = candidate.vector_rank
        lex_rank = candidate.lexical_rank
        has_vec = vec_rank ? 1.0 : 0.0
        has_lex = lex_rank ? 1.0 : 0.0
        vec_sc = candidate.vector_score ? candidate.vector_score.to_f : 0.0
        lex_log = candidate.lexical_score ? Math.log(1.0 + [candidate.lexical_score.to_f, 0.0].max) : 0.0

        unit_type = unit_type_of(unit, candidate)
        is_fw = FRAMEWORK_TYPES.include?(unit_type) ? 1.0 : 0.0
        is_fw_query = framework_query?(classification) ? 1.0 : 0.0
        chunk_count = [candidate.chunk_count.to_i, 0].max
        est_tokens = @assembler.estimate_unit_tokens(unit)
        matched_fields = candidate.matched_fields || []

        {
          control_b_rrf_score: candidate.rrf_score.to_f,
          has_vector: has_vec,
          has_lexical: has_lex,
          in_both_sources: has_vec * has_lex,
          vector_raw_score: vec_sc,
          vector_inv_rank: vec_rank ? 1.0 / (RRF_K.to_f + vec_rank.to_f) : 0.0,
          vector_score_gap: candidate.vector_score ? (vec_sc - max_vec) : -1.0,
          lexical_log_score: lex_log,
          lexical_inv_rank: lex_rank ? 1.0 / (RRF_K.to_f + lex_rank.to_f) : 0.0,
          lexical_score_gap: candidate.lexical_score ? (lex_log - max_lex_log) : -1.0,
          lexical_matched_fields_count: matched_fields.size.to_f,
          sig_recency: recency_score(unit).to_f,
          sig_importance: importance_score(unit, candidate.identifier).to_f,
          sig_type_match: type_match_score(unit, classification).to_f,
          log_unit_token_length_est: Math.log(1.0 + [est_tokens.to_f, 0.0].max),
          is_chunked: chunk_count > 1 ? 1.0 : 0.0,
          log_chunk_count: Math.log(1.0 + chunk_count.to_f),
          is_behavioral_code: BEHAVIORAL_TYPES.include?(unit_type) ? 1.0 : 0.0,
          is_auxiliary_plumbing: AUXILIARY_TYPES.include?(unit_type) ? 1.0 : 0.0,
          is_framework_source: is_fw,
          framework_match: is_fw * is_fw_query
        }
      end

      private

      def fused_candidates?(candidates)
        candidates.all? { |c| c.respond_to?(:rrf_score) }
      end

      def score_fused_pool(candidates, classification)
        unit_map = @metadata_store.find_batch(candidates.map(&:identifier).uniq)
        max_vec = candidates.filter_map { |c| c.vector_score&.to_f }.max || 0.0
        max_lex_log = candidates.filter_map do |c|
          c.lexical_score ? Math.log(1.0 + [c.lexical_score.to_f, 0.0].max) : nil
        end.max || 0.0

        scored = candidates.map do |candidate|
          unit = unit_map[candidate.identifier]
          features = extract_features(
            candidate,
            unit: unit,
            classification: classification,
            max_vec: max_vec,
            max_lex_log: max_lex_log
          )
          score = dot_product(features)
          [candidate, unit, score]
        end

        scored.sort_by! { |candidate, _unit, score| [-score, candidate.identifier.to_s] }
        scored.first(@limit).map do |candidate, unit, score|
          fields = candidate.matched_fields
          build_candidate(
            identifier: candidate.identifier,
            score: score,
            source: :rrf,
            metadata: unit || candidate.metadata || {},
            matched_fields: fields && !fields.empty? ? fields : nil
          )
        end
      end

      def dot_product(features)
        total = 0.0
        @weights.each { |key, weight| total += features.fetch(key) * weight }
        total
      end

      def unit_type_of(unit, candidate)
        value = dig_metadata(unit, :type) if unit
        value ||= fetch_either(candidate.metadata, :type)
        value.to_s
      end

      def framework_query?(classification)
        return false unless classification

        classification.intent == :framework || classification.framework_context
      end
    end
  end
end
