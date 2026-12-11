# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'woods/extracted_unit'
require 'woods/filename_utils'
require 'woods/generation'
require 'woods/payload_store'
require 'woods/retrieval/lexical_tallies'
require 'woods/mcp/published_lexical_retriever'

RSpec.describe Woods::Retrieval::LexicalTallies do
  include Woods::FilenameUtils

  let(:raw_units) do
    {
      'model:Order' => {
        'type' => 'model',
        'identifier' => 'Order',
        'file_path' => 'app/models/order.rb',
        'source_code' => "class Order < ApplicationRecord\n  has_many :line_items\n  def total_cents; end\nend\n",
        'metadata' => {
          'associations' => [{ 'name' => 'line_items', 'type' => 'has_many' }],
          'callbacks' => ['after_commit :notify_warehouse']
        },
        'dependencies' => [{ 'type' => 'model', 'target' => 'LineItem', 'via' => 'association' }]
      },
      'service:Billing::ChargeService' => {
        'type' => 'service',
        'identifier' => 'Billing::ChargeService',
        'file_path' => 'app/services/billing/charge_service.rb',
        'source_code' => "module Billing\n  class ChargeService\n    def call(order); end\n  end\nend\n",
        'metadata' => { 'methods' => %w[call refund] },
        'dependencies' => []
      },
      'controller:OrdersController' => {
        'type' => 'controller',
        'identifier' => 'OrdersController',
        'file_path' => 'app/controllers/orders_controller.rb',
        'source_code' => "class OrdersController < ApplicationController\n  def create; end\nend\n",
        'metadata' => { 'actions' => %w[index create] },
        'dependencies' => []
      }
    }
  end

  def freeze_units(map)
    map.transform_values { |unit| JSON.parse(JSON.generate(unit), freeze: true) }
  end

  def execute_results(index, query)
    index.execute(query: query).candidates.map { |c| [c.identifier, c.score, c.matched_fields] }
  end

  it 'loads precomputed tallies without re-tokenizing and matches live LexicalIndex scores exactly' do
    units = freeze_units(raw_units)
    payload = described_class.build_from_units(units)
    table = described_class.load(JSON.generate(payload))
    expect(table).not_to be_nil

    live_index = Woods::Retrieval::LexicalIndex.new(units: units)

    expect(Woods::Retrieval::LexicalIndex).not_to receive(:tokenize_value)
    precomputed_index = Woods::Retrieval::LexicalIndex.new(units: units, precomputed: table)
    RSpec::Mocks.space.proxy_for(Woods::Retrieval::LexicalIndex).reset

    %w[order line_items Billing::ChargeService notify_warehouse create].each do |query|
      expect(execute_results(precomputed_index, query)).to eq(execute_results(live_index, query))
    end
  end

  it 'shares frozen interned vocabulary strings across documents' do
    units = freeze_units(raw_units)
    table = described_class.load(JSON.generate(described_class.build_from_units(units)))
    index = Woods::Retrieval::LexicalIndex.new(units: units, precomputed: table)

    order_doc = index.documents_by_key.fetch('model:Order')
    charge_doc = index.documents_by_key.fetch('service:Billing::ChargeService')
    order_term = order_doc.terms.find { |t| t == 'order' }
    charge_term = charge_doc.terms.find { |t| t == 'order' }

    expect(order_term).to equal(charge_term)
    expect(order_term).to be_frozen
  end

  it 'falls back to live tokenization for a unit whose digest changed while reusing unchanged units' do
    units = freeze_units(raw_units)
    table = described_class.load(JSON.generate(described_class.build_from_units(units)))

    mutated = raw_units.dup
    mutated['model:Order'] = raw_units['model:Order'].merge('source_code' => "class Order\n  def rush_ship; end\nend\n")
    mutated_units = freeze_units(mutated)

    expect(Woods::Retrieval::LexicalIndex).to receive(:tokenize_value).exactly(4).times.and_call_original
    index = Woods::Retrieval::LexicalIndex.new(units: mutated_units, precomputed: table)
    RSpec::Mocks.space.proxy_for(Woods::Retrieval::LexicalIndex).reset
    live = Woods::Retrieval::LexicalIndex.new(units: mutated_units)

    expect(execute_results(index, 'rush_ship')).to eq(execute_results(live, 'rush_ship'))
    expect(execute_results(index, 'Billing::ChargeService')).to eq(execute_results(live, 'Billing::ChargeService'))
  end

  it 'rejects payloads built under a different configuration_key or with malformed content' do
    payload = described_class.build_from_units(freeze_units(raw_units))
    expect(described_class.load(JSON.generate(payload), configuration_key: 'other-config')).to be_nil
    expect(described_class.load('not json')).to be_nil
    expect(described_class.load(JSON.generate(payload.merge('version' => 999)))).to be_nil
  end

  it 'produces byte-identical JSON from incremental update as from a fresh full build' do
    initial_json = JSON.generate(described_class.build_from_units(freeze_units(raw_units)))

    next_units = raw_units.except('controller:OrdersController')
    next_units['model:Order'] = raw_units['model:Order'].merge(
      'source_code' => "class Order < ApplicationRecord\n  def ship_now; end\nend\n"
    )
    next_units['job:SyncOrderJob'] = {
      'type' => 'job',
      'identifier' => 'SyncOrderJob',
      'file_path' => 'app/jobs/sync_order_job.rb',
      'source_code' => "class SyncOrderJob < ApplicationJob\n  def perform; end\nend\n",
      'metadata' => { 'queue' => 'default' },
      'dependencies' => []
    }

    updated = described_class.update(
      initial_json,
      live_keys: next_units.keys.to_set,
      changed_units: { 'model:Order' => next_units['model:Order'] }
    ) { |missing_key| next_units[missing_key] }

    fresh = described_class.build_from_units(freeze_units(next_units))
    expect(JSON.generate(updated)).to eq(JSON.generate(fresh))
  end

  it 'produces byte-identical JSON from ExtractedUnit objects and their serialized JSON hashes' do
    unit = Woods::ExtractedUnit.new(
      type: :model,
      identifier: 'Invoice',
      file_path: 'app/models/invoice.rb'
    )
    unit.source_code = "class Invoice < ApplicationRecord\n  belongs_to :account\nend\n"
    unit.metadata = { associations: [{ name: :account, type: :belongs_to }], table_name: 'invoices' }
    unit.dependencies = [{ type: :model, target: 'Account', via: :association }]

    from_object = described_class.build_from_units({ 'model:Invoice' => unit })
    from_json = described_class.build_from_units({ 'model:Invoice' => JSON.parse(JSON.generate(unit.to_h)) })

    expect(JSON.generate(from_object)).to eq(JSON.generate(from_json))
  end

  it 'matches JSON-parsed UTF-8 digests when ExtractedUnit strings are US-ASCII (like Class#name on Ruby 3.3)' do
    unit = Woods::ExtractedUnit.new(
      type: :model,
      identifier: 'Invoice'.encode(Encoding::US_ASCII),
      file_path: 'app/models/invoice.rb'.encode(Encoding::US_ASCII)
    )
    unit.source_code = "class Invoice\nend\n".encode(Encoding::US_ASCII)
    unit.metadata = { table_name: 'invoices'.encode(Encoding::US_ASCII) }
    unit.dependencies = []

    from_object = described_class.build_from_units({ 'model:Invoice' => unit })
    from_json = described_class.build_from_units({ 'model:Invoice' => JSON.parse(JSON.generate(unit.to_h)) })

    expect(from_object).to eq(from_json)
  end

  it 'produces identical digests and tallies when nested Hash keys appear in a different order' do
    first = raw_units['model:Order'].merge(
      'dependencies' => [{ 'type' => 'model', 'target' => 'Account', 'via' => 'belongs_to' }]
    )
    reordered = raw_units['model:Order'].merge(
      'dependencies' => [{ 'via' => 'belongs_to', 'target' => 'Account', 'type' => 'model' }]
    )

    expect(described_class.build_from_units({ 'model:Order' => first }))
      .to eq(described_class.build_from_units({ 'model:Order' => reordered }))
  end

  it 'is loaded automatically by PublishedLexicalRetriever on cold launch without live tokenization' do
    Dir.mktmpdir('woods_lexical_tallies_mcp') do |dir|
      root = Pathname.new(dir)
      payload_dir = Woods::PayloadStore.new(root).create(1)
      models_dir = payload_dir.join('models')
      FileUtils.mkdir_p(models_dir)

      order_unit = raw_units['model:Order']
      filename = collision_safe_filename('Order')
      File.write(models_dir.join(filename), JSON.generate(order_unit))
      File.write(models_dir.join('_index.json'), JSON.generate([{ 'identifier' => 'Order', 'type' => 'model' }]))
      File.write(payload_dir.join('manifest.json'), JSON.generate('woods_version' => Woods::VERSION))
      File.write(payload_dir.join('dependency_graph.json'), JSON.generate('nodes' => {}, 'edges' => {}))
      described_class.write(
        payload_dir.join(described_class::FILENAME),
        described_class.build_from_units({ Woods::StorageIdentity.key('Order', 'model') => order_unit })
      )
      Woods::Generation.new(output_dir: root).bump!(reason: 'full', payload: Woods::PayloadStore.name_for(1))

      retriever = Woods::MCP::PublishedLexicalRetriever.new(
        index_dir: root,
        token_cache: Woods::Retrieval::LexicalTokenCache.new
      )

      expect(Woods::Retrieval::LexicalIndex).not_to receive(:tokenize_value)
      retriever.warmup!
      RSpec::Mocks.space.proxy_for(Woods::Retrieval::LexicalIndex).reset

      result = retriever.retrieve('notify_warehouse')
      expect(result.sources.map { |s| s[:identifier] }).to include('Order')
    end
  end
end
