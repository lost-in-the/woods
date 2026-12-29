# frozen_string_literal: true

require 'spec_helper'
require 'woods'
require 'woods/builder'
require 'woods/cache/cache_middleware'
require 'woods/extracted_unit'
require 'woods/mcp/bootstrapper'
require 'woods/mcp/server'

RSpec.describe 'Hybrid LTR retrieval mode' do
  let(:provider) { Woods::Embedding::Provider::Fake.new(dims: 16) }
  let(:metadata_store) { Woods::Storage::MetadataStore::InMemory.new }
  let(:vector_store) { Woods::Storage::VectorStore::InMemory.new }
  let(:graph_store) { Woods::Storage::GraphStore::Memory.new }
  let(:config) do
    Woods::Configuration.new.tap do |c|
      c.retrieval_mode = :hybrid_ltr
      c.embedding_provider = :fake
      c.embedding_options = { dims: 16 }
      c.cache_store = :memory
    end
  end

  def add_unit(id:, type:, source:, file_path: nil, metadata: {}, dependencies: [], chunks: 1)
    path = file_path || "app/#{type}s/#{id.downcase}.rb"
    metadata_store.store(id, {
                           'identifier' => id, 'type' => type, 'file_path' => path,
                           'source_code' => source, 'metadata' => metadata, 'dependencies' => dependencies
                         })
    unit_obj = Woods::ExtractedUnit.new(type: type.to_sym, identifier: id, file_path: path)
    unit_obj.source_code = source
    unit_obj.metadata = metadata
    unit_obj.dependencies = dependencies.map { |d| d.is_a?(Hash) ? d.transform_keys(&:to_sym) : { target: d } }
    graph_store.register(unit_obj)
    store_unit_vectors(id, type, source, chunks)
  end

  def store_unit_vectors(id, type, source, chunks)
    if chunks > 1
      chunks.times do |idx|
        vector_store.store("#{id}#chunk_#{idx}", provider.embed("#{id} #{source} chunk #{idx}"),
                           { type: type, identifier: id })
      end
    else
      vector_store.store(id, provider.embed("#{id} #{source}"), { type: type, identifier: id })
    end
  end

  before do
    add_unit(
      id: 'BillingService',
      type: 'service',
      file_path: 'packs/billing/app/services/billing_service.rb',
      source: 'class BillingService; def charge_invoice(invoice); payment_gateway.charge(invoice); end; end',
      metadata: { 'package' => 'packs/billing', 'git' => { 'change_frequency' => 'hot' } },
      dependencies: [{ target: 'Invoice', type: :model }],
      chunks: 2
    )
    add_unit(
      id: 'Invoice',
      type: 'model',
      file_path: 'packs/billing/app/models/invoice.rb',
      source: 'class Invoice < ApplicationRecord; has_many :payments; def refund!; end; end',
      metadata: { 'package' => 'packs/billing', 'git' => { 'change_frequency' => 'active' } }
    )
    add_unit(
      id: 'BillingRoute',
      type: 'route',
      file_path: 'config/routes.rb',
      source: 'post "/billing/charge_invoice", to: "billing#charge_invoice"',
      metadata: { 'git' => { 'change_frequency' => 'dormant' } }
    )
    add_unit(
      id: 'BillingServiceSpec',
      type: 'test_mapping',
      file_path: 'spec/services/billing_service_spec.rb',
      source: 'describe BillingService do it "charges invoice" do end end'
    )
  end

  describe 'configuration and builder defaults' do
    it 'accepts :hybrid_ltr and string "hybrid_ltr" and rejects unknown modes' do
      cfg = Woods::Configuration.new
      cfg.retrieval_mode = 'hybrid_ltr'
      expect(cfg.retrieval_mode).to eq(:hybrid_ltr)
      expect { cfg.retrieval_mode = :unknown }.to raise_error(Woods::ConfigurationError, /hybrid_ltr/)
    end

    it 'defaults to 3800 tokens when max_context_tokens was not explicitly set' do
      retriever = Woods::Builder.new(config).build_retriever(
        vector_store: vector_store, metadata_store: metadata_store, graph_store: graph_store
      )

      expect(retriever.mode).to eq(:hybrid_ltr)
      expect(retriever.default_budget).to eq(Woods::Retriever::DEFAULT_HYBRID_LTR_BUDGET)
      expect(retriever.retrieve('How does billing charge an invoice?').budget).to eq(3800)
    end

    it 'honors explicit config.max_context_tokens and per-call budget overrides' do
      config.max_context_tokens = 2400
      retriever = Woods::Builder.new(config).build_retriever(
        vector_store: vector_store, metadata_store: metadata_store, graph_store: graph_store
      )

      expect(retriever.default_budget).to eq(2400)
      expect(retriever.retrieve('How does billing charge an invoice?').budget).to eq(2400)
      expect(retriever.retrieve('How does billing charge an invoice?', budget: 5000).budget).to eq(5000)
    end

    it 'separates :hybrid_ltr entries from :semantic entries in a shared cache' do
      cache = Woods::Cache::InMemory.new
      config.cache_enabled = true
      config.cache_store = cache

      hybrid = Woods::Builder.new(config).build_retriever(
        vector_store: vector_store, metadata_store: metadata_store, graph_store: graph_store
      )
      semantic_cfg = config.dup
      semantic_cfg.retrieval_mode = :semantic
      semantic = Woods::Builder.new(semantic_cfg).build_retriever(
        vector_store: vector_store, metadata_store: metadata_store, graph_store: graph_store
      )

      sem_res = semantic.retrieve('How does billing charge an invoice?', budget: 3800)
      hyb_res = hybrid.retrieve('How does billing charge an invoice?', budget: 3800)

      expect(hyb_res.strategy).to eq(:hybrid_ltr)
      expect(sem_res.strategy).not_to eq(:hybrid_ltr)
      expect(hybrid.retrieve('How does billing charge an invoice?', budget: 3800).strategy).to eq(:hybrid_ltr)
    end
  end

  describe 'end-to-end retrieval behavior' do
    subject(:retriever) do
      Woods::Retriever.new(
        vector_store: vector_store,
        metadata_store: metadata_store,
        graph_store: graph_store,
        embedding_provider: provider,
        mode: :hybrid_ltr
      )
    end

    it 'fuses vector and lexical hits, collapses chunks, excludes tests before scoring, and favors behavioral code' do
      expect(vector_store).to receive(:search).with(
        anything,
        hash_including(exclude_filters: { type: array_including('test_mapping', 'test_support') })
      ).and_call_original

      result = retriever.retrieve('How does billing charge an invoice?')

      expect(result.strategy).to eq(:hybrid_ltr)
      expect(result.sources.map { |s| s[:identifier] }).to include('BillingService')
      expect(result.sources.map { |s| s[:identifier] }).not_to include('BillingServiceSpec')
      expect(result.sources.first[:identifier]).to eq('BillingService')
      expect(result.context.scan('## BillingService').size).to eq(1)
      expect(result.trace.strategy).to eq(:hybrid_ltr)
      expect(result.trace.candidate_count).to be >= 1
    end

    it 'preserves native :graph routing for trace queries' do
      result = retriever.retrieve('trace dependencies of BillingService')

      expect(result.strategy).to eq(:graph)
      expect(result.sources.map { |s| s[:identifier] }).to include('BillingService', 'Invoice')
    end

    it 'preserves native :direct routing for exact pinpoint symbol lookups' do
      result = retriever.retrieve('where is the specific Invoice')

      expect(result.strategy).to eq(:direct)
      expect(result.sources.first[:identifier]).to eq('Invoice')
    end

    it 'supports explicit types: filter including opting back into test_mapping' do
      result = retriever.retrieve('billing charge invoice', types: ['test_mapping'])

      expect(result.sources.map { |s| s[:identifier] }).to eq(['BillingServiceSpec'])
      expect(result.type_rank_context['test_mapping'][:source]).to eq(:in_top_k)
    end

    it 'preserves within-type fallback when requested type is absent from global top-K' do
      add_unit(id: 'AuditMailer', type: 'mailer', source: 'class AuditMailer < ApplicationMailer; end')
      # Restrict LtrScorer limit to 1 so AuditMailer cannot appear in global top-1.
      allow(Woods::Retrieval::LtrScorer).to receive(:new).and_wrap_original do |method, **kwargs|
        method.call(**kwargs, limit: 1)
      end
      narrow = Woods::Retriever.new(
        vector_store: vector_store, metadata_store: metadata_store,
        graph_store: graph_store, embedding_provider: provider, mode: :hybrid_ltr
      )

      result = narrow.retrieve('How does billing charge an invoice?', types: ['mailer'])

      expect(result.sources.map { |s| s[:identifier] }).to eq(['AuditMailer'])
      expect(result.type_rank_context['mailer'][:source]).to eq(:within_type_fallback)
    end

    it 'applies the dynamic tiny-corpus cap for small corpora' do
      executor = retriever.pipeline.executor
      expect(executor.send(:dynamic_pool_k, %w[test_mapping test_support])).to eq(15)
    end

    it 'invalidates cached vector chunk counts when vector IDs change at the same count' do
      executor = retriever.pipeline.executor
      before_counts = executor.send(:local_vector_chunk_counts)
      expect(before_counts['BillingService']).to eq(2)
      expect(before_counts['Invoice']).to eq(1)

      # Replace one BillingService chunk with a second Invoice chunk, keeping count identical.
      count_before = vector_store.count
      vector_store.delete('BillingService#chunk_1')
      vector_store.store('Invoice#chunk_1', provider.embed('Invoice refund'), { type: 'model', identifier: 'Invoice' })
      expect(vector_store.count).to eq(count_before)

      after_counts = executor.send(:local_vector_chunk_counts)
      expect(after_counts['BillingService']).to eq(1)
      expect(after_counts['Invoice']).to eq(2)
    end

    it 'reuses restricted_to on scoped queries instead of rebuilding LexicalIndex' do
      allow(Woods::Retrieval::LexicalIndex).to receive(:new).and_call_original
      scoped_retriever = Woods::Retriever.new(
        vector_store: vector_store, metadata_store: metadata_store,
        graph_store: graph_store, embedding_provider: provider, mode: :hybrid_ltr
      )

      result = scoped_retriever.retrieve('How does billing charge an invoice?', packages: ['packs/billing'])

      expect(Woods::Retrieval::LexicalIndex).to have_received(:new).with(hash_including(:metadata_store)).once
      expect(result.sources.map { |s| s[:identifier] }).to include('BillingService')
      expect(result.sources.map { |s| s[:identifier] }).not_to include('BillingRoute')
      expect(result.applied_scope).to include(outcome: :matched)
    end

    it 'preserves :hybrid_ltr mode across swap_stores! and reports corpus_status' do
      expect(retriever.corpus_status).to include(state: 'nonempty')

      new_meta = Woods::Storage::MetadataStore::InMemory.new
      new_vec = Woods::Storage::VectorStore::InMemory.new
      new_meta.store('CheckoutService', {
                       'identifier' => 'CheckoutService', 'type' => 'service',
                       'file_path' => 'app/services/checkout_service.rb',
                       'source_code' => 'class CheckoutService; def run; end; end', 'metadata' => {}
                     })
      new_vec.store('CheckoutService', provider.embed('CheckoutService run'),
                    { type: 'service', identifier: 'CheckoutService' })

      retriever.swap_stores!(vector_store: new_vec, metadata_store: new_meta,
                             graph_store: Woods::Storage::GraphStore::Memory.new)

      result = retriever.retrieve('How does checkout run?')
      expect(retriever.mode).to eq(:hybrid_ltr)
      expect(result.strategy).to eq(:hybrid_ltr)
      expect(result.sources.map { |s| s[:identifier] }).to eq(['CheckoutService'])
    end

    it 'tracks skipped_missing_metadata for stale vector indexes' do
      stale_vec = Woods::Storage::VectorStore::InMemory.new
      stale_vec.store('DeletedService', provider.embed('deleted service'), { type: 'service' })
      empty_meta = Woods::Storage::MetadataStore::InMemory.new

      stale = Woods::Retriever.new(
        vector_store: stale_vec, metadata_store: empty_meta,
        graph_store: Woods::Storage::GraphStore::Memory.new,
        embedding_provider: provider, mode: :hybrid_ltr
      )

      result = stale.retrieve('How does deleted service work?')
      expect(result.sources).to be_empty
      expect(result.trace.skipped_missing_metadata).to eq(1)
    end
  end

  describe 'MCP bootstrap and status reporting' do
    let(:fixture_dir) { File.expand_path('../fixtures/woods', __dir__) }

    it 'builds a :hybrid_ltr retriever via WOODS_RETRIEVAL_MODE without mutating global config' do
      original_config = Woods.configuration
      original_env = ENV.fetch('WOODS_RETRIEVAL_MODE', nil)

      host_cfg = Woods::Configuration.new
      host_cfg.embedding_provider = :fake
      host_cfg.embedding_options = { dims: 16 }
      host_cfg.vector_store = :in_memory
      host_cfg.metadata_store = :in_memory
      host_cfg.graph_store = :in_memory
      Woods.configuration = host_cfg
      ENV['WOODS_RETRIEVAL_MODE'] = 'hybrid_ltr'

      retriever, state = Woods::MCP::Bootstrapper.build_retriever(index_dir: fixture_dir)

      expect(retriever.mode).to eq(:hybrid_ltr)
      expect(retriever.default_budget).to eq(Woods::Retriever::DEFAULT_HYBRID_LTR_BUDGET)
      expect(host_cfg.retrieval_mode).to eq(:semantic)
      expect(state.status).to eq(:hydrated)
    ensure
      Woods.configuration = original_config
      if original_env.nil?
        ENV.delete('WOODS_RETRIEVAL_MODE')
      else
        ENV['WOODS_RETRIEVAL_MODE'] = original_env
      end
    end

    it 'reports hybrid_ltr mode and retains embedding features in woods_status' do
      retriever = Woods::Builder.new(config).build_retriever(
        vector_store: vector_store, metadata_store: metadata_store, graph_store: graph_store
      )
      reader = Woods::MCP::IndexReader.new(fixture_dir)
      status = Woods::MCP::Server.build_status(reader: reader, retriever: retriever, index_dir: fixture_dir)

      expect(status.dig(:retriever, :mode)).to eq('hybrid_ltr')
      expect(status.dig(:retriever, :corpus, :state)).to eq('nonempty')
      expect(status.dig(:features, :retrieval_mode)).to eq('hybrid_ltr')
      expect(status.dig(:features, :embedding_model)).not_to be_nil

      server = Woods::MCP::Server.build(
        index_dir: fixture_dir, retriever: retriever, response_format: :json, warmup: false
      )
      response = server.handle_json(JSON.generate(jsonrpc: '2.0', id: 1, method: 'tools/call',
                                                  params: { name: 'woods_status', arguments: {} }))
      body = JSON.parse(response).fetch('result')
      expect(body['isError']).not_to be(true)
      payload = JSON.parse(body.fetch('content').first.fetch('text'))
      expect(payload.dig('retriever', 'mode')).to eq('hybrid_ltr')
      expect(payload.dig('features', 'retrieval_mode')).to eq('hybrid_ltr')
    end
  end
end
