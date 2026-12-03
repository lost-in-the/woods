# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Woods::GraphAnalyzer, 'top-level domain seeding' do
  include_context 'isolated Woods runtime'

  let(:graph) { Woods::DependencyGraph.new }
  let(:analyzer) { described_class.new(graph) }

  def register(identifier, type:, dependencies: [], package: nil, into: graph)
    unit = Woods::ExtractedUnit.new(type: type, identifier: identifier, file_path: "/app/#{identifier}.rb")
    unit.dependencies = dependencies.map { |target, via| { target: target, via: via || :code_reference } }
    unit.metadata = package ? { package: package } : {}
    into.register(unit)
  end

  # An idiomatic Rails app: core models and their resources at top level, a
  # peripheral tooling namespace that references every core model, a utility
  # every model calls, one namespaced domain and one Packwerk package.
  let(:mixed_app) do
    [
      ['Ledger', :model, [['Utils::Money']]],
      ['LedgerEntry', :model, [['Ledger', :belongs_to], ['Utils::Money']]],
      ['LedgersController', :controller, [['Ledger'], ['Tools::Paginator'], ['Tools::Paginator']]],
      ['LedgerPolicy', :policy, [['Ledger']]],
      ['Account', :model, [['Billing::Plan', :belongs_to], ['Utils::Money']]],
      ['User', :model, [['Account', :belongs_to]]],
      ['AccountsController', :controller, [['Account'], ['Tools::Paginator'], ['Tools::Paginator']]],
      ['AccountPolicy', :policy, [['Account']]],
      ['Tools::Export', :service, [%w[Ledger], %w[LedgerEntry], %w[Account], %w[User]]],
      ['Tools::Import', :service, [%w[Ledger], %w[LedgerEntry], %w[Account], %w[User]]],
      ['Tools::Paginator', :service, []],
      ['Utils::Money', :service, []],
      ['ReportBuilder', :service, [['Tools::Export'], ['Tools::Import']]],
      ['Billing::Plan', :model, []],
      ['Billing::Charge', :model, [['Billing::Plan', :belongs_to]]],
      ['Billing::Invoice', :model, [['Billing::Charge', :has_many]]],
      ['Shipment', :model, [], 'packs/shipping'],
      ['ShipmentsController', :controller, [['Shipment']], 'packs/shipping']
    ]
  end

  def register_mixed_app(units = mixed_app, into: graph)
    units.each do |identifier, type, dependencies, package|
      register(identifier, type: type, dependencies: dependencies, package: package, into: into)
    end
  end

  def cluster_named(clusters, name)
    clusters.find { |cluster| cluster[:name] == name }
  end

  def owner(clusters, identifier)
    clusters.find { |cluster| cluster[:members].include?(identifier) }&.dig(:name)
  end

  describe 'a top-level resource family' do
    it 'seeds its own cluster from the model and the resources named after it' do
      register_mixed_app

      ledger = cluster_named(analyzer.domain_clusters, 'Ledger')

      expect(ledger[:members]).to include('Ledger', 'LedgerEntry', 'LedgerPolicy', 'LedgersController')
    end

    it 'keeps a family below min_size as its own cluster instead of merging it away' do
      register_mixed_app

      account = cluster_named(analyzer.domain_clusters(min_size: 10), 'Account')

      expect(account[:members]).to include('Account', 'AccountPolicy', 'AccountsController', 'User')
      expect(account[:members]).not_to include('Ledger')
    end

    it 'publishes the family through graph_analysis' do
      register_mixed_app

      names = analyzer.analyze[:domain_clusters].map { |cluster| cluster[:name] }

      expect(names).to include('Ledger', 'Account', 'Billing', 'Tools')
    end

    it 'joins a namespace cluster whose name is the family stem' do
      register('Order::Item', type: :model)
      register('Order::Payment', type: :model)
      register('OrdersController', type: :controller, dependencies: [['Tools::Paginator']])
      register('Tools::Paginator', type: :service)

      expect(owner(analyzer.domain_clusters(min_size: 1), 'OrdersController')).to eq('Order')
    end

    it 'does not seed a lone model with no resources and no central position' do
      register('Alpha::One', type: :service)
      register('Root', type: :model, dependencies: [['Alpha::One', :belongs_to]])

      expect(owner(analyzer.domain_clusters(min_size: 1), 'Root')).to eq('Alpha')
    end
  end

  describe 'a high-centrality top-level model' do
    it 'seeds a cluster that the models associated with it join' do
      register('User', type: :model)
      %w[Order Invoice Payment].each do |identifier|
        register(identifier, type: :model, dependencies: [['User', :belongs_to]])
      end
      register('Tools::Export', type: :service, dependencies: [%w[User], %w[Order], %w[Invoice], %w[Payment]])

      user = cluster_named(analyzer.domain_clusters(min_size: 1), 'User')

      expect(user[:members]).to eq(%w[Invoice Order Payment User])
    end
  end

  describe 'a peripheral namespace' do
    it 'never absorbs a core model that only references or calls it' do
      register_mixed_app
      clusters = analyzer.domain_clusters

      tools = %w[ReportBuilder Tools::Export Tools::Import Tools::Paginator]
      expect(cluster_named(clusters, 'Tools')[:members]).to eq(tools)
      expect(clusters.flat_map { |cluster| cluster[:members] }).to include('Ledger', 'Account', 'User')
      %w[Ledger LedgerEntry Account User].each do |model|
        expect(owner(clusters, model)).not_to eq('Utils')
      end
    end

    it 'leaves a core model referenced only by tooling unclustered rather than absorbed' do
      register('Tools::Export', type: :service, dependencies: [%w[Setting]])
      register('Tools::Import', type: :service, dependencies: [%w[Setting]])
      register('Setting', type: :model, dependencies: [['Tools::Paginator']])
      register('Tools::Paginator', type: :service)

      expect(owner(analyzer.domain_clusters(min_size: 1), 'Setting')).to be_nil
    end

    it 'still lets a model join a namespace it is associated with' do
      register('Billing::Plan', type: :model)
      register('Billing::Charge', type: :model)
      register('Subscription', type: :model, dependencies: [['Billing::Plan', :belongs_to]])

      expect(owner(analyzer.domain_clusters(min_size: 1), 'Subscription')).to eq('Billing')
    end

    it 'still takes in an un-namespaced service that works with it' do
      register_mixed_app

      expect(owner(analyzer.domain_clusters, 'ReportBuilder')).to eq('Tools')
    end
  end

  describe 'a Packwerk package' do
    it 'seeds a cluster from its un-namespaced units' do
      register('Shipment', type: :model, package: 'packs/shipping')
      register('Carrier', type: :model, package: 'packs/shipping')
      register('ShipmentsController', type: :controller, package: 'packs/shipping',
                                      dependencies: [['Tools::Paginator']])
      register('Tools::Paginator', type: :service)

      shipping = cluster_named(analyzer.domain_clusters, 'packs/shipping')

      expect(shipping[:members]).to include('Carrier', 'Shipment', 'ShipmentsController')
    end

    it 'does not seed a cluster for the root package' do
      register('Alpha::One', type: :service)
      register('Root', type: :service, package: '.', dependencies: [['Alpha::One']])

      expect(owner(analyzer.domain_clusters(min_size: 1), 'Root')).to eq('Alpha')
    end
  end

  it 'does not collapse unrelated concrete models inheriting ApplicationRecord into one domain' do
    register('ApplicationRecord', type: :model)
    %w[Invoice Shipment Ticket].each do |name|
      register(name, type: :model, dependencies: [['ApplicationRecord', :inheritance]])
    end

    clusters = analyzer.domain_clusters(min_size: 2)
    expect(clusters.map { |cluster| cluster[:name] }).not_to include('ApplicationRecord')
  end

  it 'seeds nothing from units the type filter excludes' do
    register_mixed_app

    names = analyzer.domain_clusters(min_size: 1, types: ['service']).map { |cluster| cluster[:name] }

    expect(names).to contain_exactly('Tools', 'Utils')
  end

  it 'produces identical clusters whatever order units were registered in' do
    register_mixed_app
    forward = analyzer.domain_clusters
    expect(forward.map { |cluster| cluster[:name] }).to include('Ledger', 'packs/shipping')

    mixed_app.each_index do |offset|
      rotated = Woods::DependencyGraph.new
      register_mixed_app(mixed_app.rotate(offset), into: rotated)

      expect(described_class.new(rotated).domain_clusters).to eq(forward), "rotation #{offset} changed the clusters"
    end
  end
end
