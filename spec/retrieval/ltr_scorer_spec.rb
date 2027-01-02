# frozen_string_literal: true

require 'spec_helper'
require 'woods/retrieval/ltr_scorer'
require 'woods/retrieval/hybrid_ltr_executor'
require 'woods/retrieval/query_classifier'
require 'woods/storage/metadata_store'
require 'woods/storage/graph_store'

RSpec.describe Woods::Retrieval::LtrScorer do
  let(:metadata_store) { Woods::Storage::MetadataStore::InMemory.new }
  let(:graph_store) { Woods::Storage::GraphStore::Memory.new }
  let(:classification) do
    Woods::Retrieval::QueryClassifier::Classification.new(
      intent: :understand,
      scope: :focused,
      target_type: nil,
      framework_context: false,
      keywords: %w[billing invoice]
    )
  end

  def fused_candidate(id, rrf: 0.03, vec_rank: 1, vec_score: 0.85, lex_rank: 1, lex_score: 12.0,
                      matched_fields: ['identifier:invoice'], chunk_count: 1, metadata: {})
    Woods::Retrieval::HybridLtrExecutor::FusedCandidate.new(
      identifier: id,
      score: rrf,
      source: :rrf,
      metadata: metadata,
      matched_fields: matched_fields,
      rrf_score: rrf,
      vector_rank: vec_rank,
      vector_score: vec_score,
      lexical_rank: lex_rank,
      lexical_score: lex_score,
      chunk_count: chunk_count
    )
  end

  describe '.profile_for' do
    it 'selects :bge_m3 for bge-m3 model names without probing #dimensions or #embed' do
      provider = double('provider', model_name: 'bge-m3:latest')
      expect(provider).not_to receive(:dimensions)
      expect(provider).not_to receive(:embed)

      expect(described_class.profile_for(provider)).to eq(:bge_m3)
    end

    it 'selects :nomic for nomic-embed before the dimension fallback' do
      provider = double('provider', model_name: 'nomic-embed-text', configured_dimensions: 1536)
      expect(described_class.profile_for(provider)).to eq(:nomic)
    end

    it 'selects :bge_m3 when configured_dimensions is >= 1024 for other models' do
      provider = double('provider', model_name: 'text-embedding-3-small', configured_dimensions: 1536)
      expect(described_class.profile_for(provider)).to eq(:bge_m3)
    end

    it 'falls back to :nomic for < 1024 configured dimensions or nil provider' do
      provider = double('provider', model_name: 'custom-model', configured_dimensions: 768)
      expect(described_class.profile_for(provider)).to eq(:nomic)
      expect(described_class.profile_for(nil)).to eq(:nomic)
    end

    it 'handles providers whose model_name raises NotImplementedError' do
      provider = Object.new
      def provider.model_name
        raise NotImplementedError
      end

      expect(described_class.profile_for(provider)).to eq(:nomic)
    end
  end

  describe 'weight profiles' do
    it 'uses the exact same 21 feature keys for both frozen weight profiles' do
      expect(described_class::WEIGHTS_BGE_M3.size).to eq(21)
      expect(described_class::WEIGHTS_NOMIC.keys).to eq(described_class::WEIGHTS_BGE_M3.keys)
    end

    it 'raises ArgumentError on unknown weight profiles' do
      expect do
        described_class.new(metadata_store: metadata_store, profile: :unknown)
      end.to raise_error(ArgumentError, /Unknown LTR weight profile/)
    end
  end

  describe '#extract_features' do
    it 'computes all 21 runtime-faithful features matching the frozen weight keys' do
      unit = {
        'identifier' => 'InvoiceService',
        'type' => 'service',
        'file_path' => 'app/services/invoice_service.rb',
        'source_code' => 'class InvoiceService; def call; end; end',
        'metadata' => { 'git' => { 'change_frequency' => 'hot' }, 'importance' => 'high' }
      }
      metadata_store.store('InvoiceService', unit)
      scorer = described_class.new(metadata_store: metadata_store, profile: :bge_m3)
      cand = fused_candidate('InvoiceService', rrf: 0.032, vec_rank: 1, vec_score: 0.9,
                                               lex_rank: 2, lex_score: 10.0, chunk_count: 3)

      features = scorer.extract_features(
        cand,
        unit: unit,
        classification: classification,
        max_vec: 0.95,
        max_lex_log: Math.log(1.0 + 20.0)
      )

      expect(features.keys).to eq(described_class::WEIGHTS_BGE_M3.keys)
      expect(features[:has_vector]).to eq(1.0)
      expect(features[:has_lexical]).to eq(1.0)
      expect(features[:in_both_sources]).to eq(1.0)
      expect(features[:vector_score_gap]).to be_within(1e-9).of(0.9 - 0.95)
      expect(features[:lexical_score_gap]).to be_within(1e-9).of(Math.log(11.0) - Math.log(21.0))
      expect(features[:sig_recency]).to eq(1.0)
      expect(features[:sig_importance]).to eq(1.0)
      expect(features[:is_chunked]).to eq(1.0)
      expect(features[:log_chunk_count]).to be_within(1e-9).of(Math.log(4.0))
      expect(features[:is_behavioral_code]).to eq(1.0)
      expect(features[:is_auxiliary_plumbing]).to eq(0.0)
      expect(features[:is_framework_source]).to eq(0.0)
      expect(features[:framework_match]).to eq(0.0)
    end

    it 'sets framework_match when both unit and query are framework-related' do
      unit = { 'identifier' => 'ActiveRecord::Base', 'type' => 'rails_source', 'source_code' => 'class Base; end' }
      metadata_store.store('ActiveRecord::Base', unit)
      fw_cls = Woods::Retrieval::QueryClassifier::Classification.new(
        intent: :framework, scope: :focused, target_type: nil, framework_context: true, keywords: ['active_record']
      )
      scorer = described_class.new(metadata_store: metadata_store, profile: :nomic)
      cand = fused_candidate('ActiveRecord::Base', vec_rank: nil, vec_score: nil, lex_rank: 1, lex_score: 5.0)

      features = scorer.extract_features(cand, unit: unit, classification: fw_cls, max_vec: 0.0,
                                               max_lex_log: Math.log(6.0))
      expect(features[:vector_score_gap]).to eq(-1.0)
      expect(features[:is_framework_source]).to eq(1.0)
      expect(features[:framework_match]).to eq(1.0)
    end
  end

  describe '#rank' do
    it 'soft-demotes auxiliary plumbing below behavioral code without dropping it' do
      metadata_store.store('BillingService', {
                             'identifier' => 'BillingService', 'type' => 'service',
                             'file_path' => 'app/services/billing_service.rb',
                             'source_code' => 'class BillingService; def charge; end; end',
                             'metadata' => { 'git' => { 'change_frequency' => 'stable' } }
                           })
      metadata_store.store('BillingRoute', {
                             'identifier' => 'BillingRoute', 'type' => 'route',
                             'file_path' => 'config/routes.rb',
                             'source_code' => 'post "/billing", to: "billing#create"',
                             'metadata' => { 'git' => { 'change_frequency' => 'stable' } }
                           })

      scorer = described_class.new(metadata_store: metadata_store, graph_store: graph_store, profile: :bge_m3)
      ranked = scorer.rank(
        [fused_candidate('BillingRoute'), fused_candidate('BillingService')],
        classification: classification
      )

      expect(ranked.map(&:identifier)).to eq(%w[BillingService BillingRoute])
      expect(ranked.first.score).to be > ranked.last.score
      expect(ranked.map(&:source)).to all(eq(:rrf))
    end

    it 'breaks ties deterministically by ascending identifier' do
      %w[BravoService AlphaService].each do |id|
        metadata_store.store(id, {
                               'identifier' => id, 'type' => 'service',
                               'file_path' => 'app/services/same.rb',
                               'source_code' => 'class Same; end', 'metadata' => {}
                             })
      end
      scorer = described_class.new(metadata_store: metadata_store, profile: :nomic)
      ranked = scorer.rank(
        [fused_candidate('BravoService'), fused_candidate('AlphaService')],
        classification: classification
      )

      expect(ranked.map(&:identifier)).to eq(%w[AlphaService BravoService])
    end

    it 'delegates non-fused candidates to standard Ranker scoring' do
      metadata_store.store('Invoice', {
                             'identifier' => 'Invoice', 'type' => 'model',
                             'file_path' => 'app/models/invoice.rb',
                             'source_code' => 'class Invoice; end', 'metadata' => {}
                           })
      scorer = described_class.new(metadata_store: metadata_store, profile: :nomic)
      direct = Woods::Retrieval::SearchExecutor::Candidate.new(
        identifier: 'Invoice', score: 1.0, source: :direct, metadata: metadata_store.find('Invoice')
      )

      ranked = scorer.rank([direct], classification: classification)
      expect(ranked.size).to eq(1)
      expect(ranked.first.identifier).to eq('Invoice')
      expect(ranked.first.source).to eq(:direct)
      expect(ranked.first.score).to be_between(0.0, 1.0)
    end
  end
end
