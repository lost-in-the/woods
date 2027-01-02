# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Woods::GraphAnalyzer do
  include_context 'isolated Woods runtime'

  let(:graph) { Woods::DependencyGraph.new }
  let(:analyzer) { described_class.new(graph) }

  def make_unit(type:, identifier:, file_path: nil, dependencies: [], metadata: {})
    unit = Woods::ExtractedUnit.new(
      type: type,
      identifier: identifier,
      file_path: file_path || "/app/#{identifier.underscore}.rb"
    )
    unit.dependencies = dependencies
    unit.metadata = metadata
    unit
  end

  describe '#orphans' do
    it 'returns units with no dependents' do
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(make_unit(type: :model, identifier: 'Order',
                               dependencies: [{ type: :model, target: 'User' }]))

      # User has a dependent (Order), Order has none
      expect(analyzer.orphans).to include('Order')
      expect(analyzer.orphans).not_to include('User')
    end

    it 'excludes rails_source and gem_source types' do
      graph.register(make_unit(type: :rails_source, identifier: 'rails/activerecord/callbacks'))
      graph.register(make_unit(type: :gem_source, identifier: 'gems/devise/models'))

      expect(analyzer.orphans).not_to include('rails/activerecord/callbacks')
      expect(analyzer.orphans).not_to include('gems/devise/models')
    end

    it 'excludes package types (#280)' do
      graph.register(make_unit(type: :package, identifier: 'packs/billing'))

      expect(analyzer.orphans).not_to include('packs/billing')
    end

    it 'returns empty for empty graph' do
      expect(analyzer.orphans).to eq([])
    end
  end

  describe '#dead_ends' do
    it 'returns units with no dependencies' do
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(make_unit(type: :model, identifier: 'Order',
                               dependencies: [{ type: :model, target: 'User' }]))

      expect(analyzer.dead_ends).to include('User')
      expect(analyzer.dead_ends).not_to include('Order')
    end
  end

  describe '#hubs' do
    it 'returns units sorted by dependent count' do
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(make_unit(type: :model, identifier: 'Order',
                               dependencies: [{ type: :model, target: 'User' }]))
      graph.register(make_unit(type: :service, identifier: 'UserService',
                               dependencies: [{ type: :model, target: 'User' }]))
      graph.register(make_unit(type: :controller, identifier: 'UsersController',
                               dependencies: [{ type: :model, target: 'User' }]))
      graph.register(make_unit(type: :model, identifier: 'Product'))

      hubs = analyzer.hubs(limit: 3)
      expect(hubs.first[:identifier]).to eq('User')
      expect(hubs.first[:dependent_count]).to eq(3)
    end

    it 'respects the limit parameter' do
      5.times do |i|
        graph.register(make_unit(type: :model, identifier: "Model#{i}"))
      end

      expect(analyzer.hubs(limit: 2).size).to eq(2)
    end
  end

  describe '#cycles' do
    it 'detects a simple cycle' do
      graph.register(make_unit(type: :model, identifier: 'A',
                               dependencies: [{ type: :model, target: 'B' }]))
      graph.register(make_unit(type: :model, identifier: 'B',
                               dependencies: [{ type: :model, target: 'A' }]))

      expect(analyzer.cycles).not_to be_empty
      cycle = analyzer.cycles.first
      expect(cycle).to include('A')
      expect(cycle).to include('B')
      # Cycle should end with the same node it starts with
      expect(cycle.first).to eq(cycle.last)
    end

    it 'detects a 3-node cycle' do
      graph.register(make_unit(type: :model, identifier: 'A',
                               dependencies: [{ type: :model, target: 'B' }]))
      graph.register(make_unit(type: :model, identifier: 'B',
                               dependencies: [{ type: :model, target: 'C' }]))
      graph.register(make_unit(type: :model, identifier: 'C',
                               dependencies: [{ type: :model, target: 'A' }]))

      expect(analyzer.cycles.size).to eq(1)
      cycle = analyzer.cycles.first
      expect(cycle.size).to eq(4) # A -> B -> C -> A
    end

    it 'returns empty for acyclic graph' do
      graph.register(make_unit(type: :model, identifier: 'A',
                               dependencies: [{ type: :model, target: 'B' }]))
      graph.register(make_unit(type: :model, identifier: 'B',
                               dependencies: [{ type: :model, target: 'C' }]))
      graph.register(make_unit(type: :model, identifier: 'C'))

      expect(analyzer.cycles).to be_empty
    end

    it 'returns empty for empty graph' do
      expect(analyzer.cycles).to eq([])
    end

    it 'reports one directed cycle when two back-edges close it from the same node' do
      graph.register(make_unit(type: :model, identifier: 'Entry',
                               dependencies: [{ type: :model, target: 'LoopB' }]))
      graph.register(make_unit(type: :model, identifier: 'LoopB',
                               dependencies: [{ type: :model, target: 'LoopC' }]))
      graph.register(make_unit(type: :model, identifier: 'LoopC',
                               dependencies: [{ type: :model, target: 'LoopA' }]))
      graph.register(make_unit(type: :model, identifier: 'LoopA',
                               dependencies: [{ type: :model, target: 'LoopB', via: :belongs_to },
                                              { type: :model, target: 'LoopB', via: :has_one }]))

      expect(analyzer.cycles).to eq([%w[LoopB LoopC LoopA LoopB]])
    end
  end

  describe '#cycles caps' do
    # Ten disjoint 2-node cycles, so the count cap has something to bite on.
    def register_disjoint_cycles(count)
      count.times do |i|
        graph.register(make_unit(type: :model, identifier: "A#{i}",
                                 dependencies: [{ type: :model, target: "B#{i}" }]))
        graph.register(make_unit(type: :model, identifier: "B#{i}",
                                 dependencies: [{ type: :model, target: "A#{i}" }]))
      end
    end

    # One cycle of +length+ nodes: N0 -> N1 -> ... -> N(length-1) -> N0.
    def register_long_cycle(length)
      length.times do |i|
        graph.register(make_unit(type: :model, identifier: "N#{i}",
                                 dependencies: [{ type: :model, target: "N#{(i + 1) % length}" }]))
      end
    end

    it 'defaults to no truncation on a graph inside both caps' do
      register_disjoint_cycles(3)

      expect(analyzer.cycles.size).to eq(3)
      expect(analyzer.cycle_limit_reached?).to be(false)
    end

    it 'stops enumerating at cycle_limit and reports the truncation' do
      register_disjoint_cycles(10)
      capped = described_class.new(graph, cycle_limit: 4)

      expect(capped.cycles.size).to eq(4)
      expect(capped.cycle_limit_reached?).to be(true)
    end

    it 'skips cycles longer than cycle_max_length without stopping the scan' do
      register_long_cycle(12)
      register_disjoint_cycles(2)
      capped = described_class.new(graph, cycle_max_length: 5)

      expect(capped.cycles.map(&:size)).to all(be <= 6)
      expect(capped.cycles.size).to eq(2)
      expect(capped.cycle_limit_reached?).to be(true)
    end

    it 'publishes cycle_limit_reached in the analyze stats' do
      register_disjoint_cycles(10)

      expect(described_class.new(graph).analyze[:stats][:cycle_limit_reached]).to be(false)
      expect(described_class.new(graph, cycle_limit: 4).analyze[:stats][:cycle_limit_reached]).to be(true)
    end

    it 'preserves exact cycle ordering, counts, and caps across overlapping cycles with external edges' do
      graph.register(make_unit(type: :model, identifier: 'A', dependencies: [
                                 { type: :model, target: 'B' },
                                 { type: :model, target: 'ExternalMissing' }
                               ]))
      graph.register(make_unit(type: :model, identifier: 'B', dependencies: [
                                 { type: :model, target: 'C' },
                                 { type: :model, target: 'A' }
                               ]))
      graph.register(make_unit(type: :model, identifier: 'C', dependencies: [
                                 { type: :model, target: 'A' },
                                 { type: :model, target: 'D' }
                               ]))
      graph.register(make_unit(type: :model, identifier: 'D', dependencies: [
                                 { type: :model, target: 'B' }
                               ]))

      full = described_class.new(graph)
      expect(full.cycles).to eq([
                                  %w[A B A],
                                  %w[A B C A],
                                  %w[B C D B]
                                ])
      expect(full.cycle_limit_reached?).to be(false)

      capped = described_class.new(graph, cycle_limit: 2)
      expect(capped.cycles).to eq([%w[A B A], %w[A B C A]])
      expect(capped.cycle_limit_reached?).to be(true)
    end
  end

  describe '#bridges adjacency reuse' do
    it 'asks the graph for a node\'s dependencies at most once across the whole run' do
      12.times do |i|
        graph.register(make_unit(type: :model, identifier: "N#{i}",
                                 dependencies: [{ type: :model, target: "N#{(i + 1) % 12}" }]))
      end

      counts = Hash.new(0)
      original = graph.method(:dependencies_of)
      allow(graph).to receive(:dependencies_of) do |identifier, **kwargs|
        counts[identifier] += 1
        original.call(identifier, **kwargs)
      end

      analyzer.bridges(limit: 5, sample_size: 40)

      expect(counts).not_to be_empty
      expect(counts.values.max).to eq(1)
    end
  end

  describe '#bridges' do
    it 'credits only intermediate nodes on reachable directed paths' do
      graph.register(make_unit(type: :model, identifier: 'A',
                               dependencies: [{ type: :model, target: 'B' }]))
      graph.register(make_unit(type: :model, identifier: 'B',
                               dependencies: [{ type: :model, target: 'C' }]))
      graph.register(make_unit(type: :model, identifier: 'C',
                               dependencies: [{ type: :model, target: 'D' }]))
      graph.register(make_unit(type: :model, identifier: 'D'))
      graph.register(make_unit(type: :model, identifier: 'Z'))

      expected = [
        { identifier: 'B', type: :model, score: 2 },
        { identifier: 'C', type: :model, score: 2 }
      ]
      expect(analyzer.bridges(sample_size: 50)).to eq(expected)
    end

    it 'credits the shorter of two routes to the same target' do
      graph.register(make_unit(type: :model, identifier: 'Source',
                               dependencies: [{ type: :model, target: 'Long1' },
                                              { type: :model, target: 'Via' }]))
      graph.register(make_unit(type: :model, identifier: 'Long1',
                               dependencies: [{ type: :model, target: 'Long2' }]))
      graph.register(make_unit(type: :model, identifier: 'Long2',
                               dependencies: [{ type: :model, target: 'Destination' }]))
      graph.register(make_unit(type: :model, identifier: 'Via',
                               dependencies: [{ type: :model, target: 'Destination' }]))
      graph.register(make_unit(type: :model, identifier: 'Destination'))

      expect(analyzer.bridges(sample_size: 50)).to eq(
        [
          { identifier: 'Long1', type: :model, score: 1 },
          { identifier: 'Long2', type: :model, score: 1 },
          { identifier: 'Via', type: :model, score: 1 }
        ]
      )
    end

    it 'breaks equal bridge scores deterministically by identifier ascending' do
      graph.register(make_unit(type: :model, identifier: 'S1',
                               dependencies: [{ type: :model, target: 'Zeta' }]))
      graph.register(make_unit(type: :model, identifier: 'Zeta',
                               dependencies: [{ type: :model, target: 'T1' }]))
      graph.register(make_unit(type: :model, identifier: 'T1'))
      graph.register(make_unit(type: :model, identifier: 'S2',
                               dependencies: [{ type: :model, target: 'Alpha' }]))
      graph.register(make_unit(type: :model, identifier: 'Alpha',
                               dependencies: [{ type: :model, target: 'T2' }]))
      graph.register(make_unit(type: :model, identifier: 'T2'))

      expect(analyzer.bridges(sample_size: 100)).to eq(
        [
          { identifier: 'Alpha', type: :model, score: 1 },
          { identifier: 'Zeta', type: :model, score: 1 }
        ]
      )
    end

    it 'returns empty for small graph' do
      graph.register(make_unit(type: :model, identifier: 'A'))
      expect(analyzer.bridges).to eq([])
    end
  end

  describe '#unresolvable_routes' do
    def route(identifier, controller_class, action, controller: 'unused')
      make_unit(type: :route, identifier: identifier, file_path: nil,
                dependencies: [{ type: :controller, target: controller_class, via: :route_dispatch }],
                metadata: { controller: controller, action: action })
    end

    def controller(identifier, actions)
      make_unit(type: :controller, identifier: identifier, metadata: { actions: actions })
    end

    before do
      graph.register(controller('LedgersController', %w[index create]))
      graph.register(route('GET /ledgers', 'LedgersController', 'index'))
    end

    it 'reports nothing for a route whose controller defines the action' do
      expect(analyzer.unresolvable_routes).to eq([])
    end

    it 'reports a route whose action the controller does not have' do
      graph.register(route('DELETE /ledgers/:id', 'LedgersController', 'destroy'))

      expect(analyzer.unresolvable_routes).to eq([
                                                   { route: 'DELETE /ledgers/:id', controller: 'LedgersController',
                                                     action: 'destroy', reason: 'missing_action' }
                                                 ])
    end

    it 'reports a route whose controller has no unit' do
      graph.register(route('GET /shipments', 'ShipmentsController', 'index'))

      expect(analyzer.unresolvable_routes).to eq([
                                                   { route: 'GET /shipments', controller: 'ShipmentsController',
                                                     action: 'index', reason: 'missing_controller' }
                                                 ])
    end

    it 'skips a missing controller the resolver recognizes as defined outside the index' do
      graph.register(route('GET /widgets/blobs/:id', 'Widgets::BlobsController', 'show'))
      resolving = described_class.new(graph, controller_resolver: ->(name) { name == 'Widgets::BlobsController' })

      expect(resolving.unresolvable_routes).to eq([])
    end

    it 'resolves a routed action the controller dispatches to a gem-defined body' do
      gem_actions = { 'create' => { owner: 'Vault::SessionsController' } }
      graph.register(make_unit(type: :controller, identifier: 'Members::SessionsController',
                               metadata: { actions: ['new'], inherited_gem_actions: gem_actions }))
      graph.register(route('POST /members/sessions', 'Members::SessionsController', 'create'))

      expect(analyzer.unresolvable_routes).to eq([])
    end

    # Rails serves a routed action with no method by implicit render when a
    # template exists under the controller's view prefixes (#726).
    describe 'template-only actions' do
      def template(identifier, owner)
        make_unit(type: :view_template, identifier: identifier,
                  dependencies: [{ type: :controller, target: owner, via: :view_render }])
      end

      def reasons
        analyzer.unresolvable_routes.to_h { |entry| [entry[:action], entry[:reason]] }
      end

      before do
        graph.register(route('GET /ledgers/:id', 'LedgersController', 'show'))
        graph.register(route('GET /ledgers/summary', 'LedgersController', 'summary'))
        graph.register(route('GET /ledgers/export', 'LedgersController', 'export'))
        graph.register(route('GET /ledgers/preview', 'LedgersController', 'preview'))
      end

      it 'resolves an action whose template the controller owns, in any format or handler' do
        graph.register(template('ledgers/show.html.erb', 'LedgersController'))
        graph.register(template('ledgers/summary.haml', 'LedgersController'))
        graph.register(template('ledgers/export.csv+compact.erb', 'LedgersController'))

        expect(reasons).to eq('preview' => 'missing_action')
      end

      it 'does not treat a partial as an action template' do
        graph.register(template('ledgers/_preview.html.erb', 'LedgersController'))

        expect(reasons).to include('preview' => 'missing_action')
      end

      it 'ignores a template another controller owns' do
        graph.register(controller('ReportsController', %w[index]))
        graph.register(template('reports/preview.html.erb', 'ReportsController'))

        expect(reasons).to include('preview' => 'missing_action')
      end

      it 'resolves a template under an ancestor controller prefix' do
        graph.register(controller('ApplicationController', []))
        graph.register(make_unit(type: :controller, identifier: 'LedgersController',
                                 metadata: { actions: %w[index create] },
                                 dependencies: [{ type: :controller, target: 'ApplicationController',
                                                  via: :inheritance }]))
        graph.register(template('application/preview.html.erb', 'ApplicationController'))

        expect(reasons).not_to include('preview')
      end

      it 'reaches the same verdicts from a graph reloaded from JSON' do
        graph.register(template('ledgers/show.html.erb', 'LedgersController'))
        restored = Woods::DependencyGraph.from_h(JSON.parse(JSON.generate(graph.to_h)))

        expect(described_class.new(restored).unresolvable_routes.map { |entry| entry[:action] })
          .to eq(%w[export preview summary])
      end
    end

    it 'resolves every routed action of a controller that defines action_missing' do
      graph.register(make_unit(type: :controller, identifier: 'PagesController',
                               metadata: { actions: [], action_missing: true }))
      graph.register(route('GET /pages/about', 'PagesController', 'about'))
      restored = Woods::DependencyGraph.from_h(JSON.parse(JSON.generate(graph.to_h)))

      expect(analyzer.unresolvable_routes).to eq([])
      expect(described_class.new(restored).unresolvable_routes).to eq([])
    end

    it 'skips routes that carry no controller or action' do
      graph.register(make_unit(type: :route, identifier: 'MOUNT /widgets', file_path: nil, metadata: {}))

      expect(analyzer.unresolvable_routes).to eq([])
    end

    it 'skips a controller whose actions were never recorded' do
      graph.register(make_unit(type: :controller, identifier: 'LegacyController'))
      graph.register(route('GET /legacy', 'LegacyController', 'index'))

      expect(analyzer.unresolvable_routes).to eq([])
    end

    it 'reaches the same verdicts from a graph reloaded from JSON' do
      graph.register(route('DELETE /ledgers/:id', 'LedgersController', 'destroy'))
      restored = Woods::DependencyGraph.from_h(JSON.parse(JSON.generate(graph.to_h)))

      expect(described_class.new(restored).unresolvable_routes.map { |entry| entry[:reason] }).to eq(['missing_action'])
    end

    it 'is part of the full report, with a count' do
      graph.register(route('GET /shipments', 'ShipmentsController', 'index'))

      report = analyzer.analyze

      expect(report[:unresolvable_routes].map { |entry| entry[:route] }).to eq(['GET /shipments'])
      expect(report[:stats][:unresolvable_route_count]).to eq(1)
    end
  end

  describe '#analyze' do
    before do
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(make_unit(type: :model, identifier: 'Order',
                               dependencies: [{ type: :model, target: 'User' }]))
    end

    it 'returns all analysis sections' do
      report = analyzer.analyze

      expect(report).to have_key(:orphans)
      expect(report).to have_key(:dead_ends)
      expect(report).to have_key(:hubs)
      expect(report).to have_key(:cycles)
      expect(report).to have_key(:bridges)
      expect(report).to have_key(:stats)
    end

    it 'publishes the domain clusters with each member typed (woods#799)' do
      %w[Order::Item Order::Payment Order::Refund].each do |identifier|
        graph.register(make_unit(type: :model, identifier: identifier))
      end
      graph.register(make_unit(type: :service, identifier: 'Order::Checkout'))

      cluster = analyzer.analyze[:domain_clusters].find { |c| c[:name] == 'Order' }

      expect(cluster).to include(members: %w[Order Order::Checkout Order::Item Order::Payment Order::Refund User])
      expect(cluster[:typed_members]).to include({ identifier: 'Order::Checkout', type: 'service' },
                                                 { identifier: 'Order::Item', type: 'model' })
      expect(analyzer.analyze[:stats][:domain_cluster_count]).to eq(analyzer.analyze[:domain_clusters].size)
    end

    it 'publishes clusters of application units only, never of framework sources' do
      %w[ActiveRecord::Base ActiveRecord::Relation ActiveRecord::Migration].each do |identifier|
        graph.register(make_unit(type: :rails_source, identifier: identifier))
      end

      expect(analyzer.analyze[:domain_clusters].map { |c| c[:name] }).not_to include('ActiveRecord')
    end

    it 'leaves out the models a gem defines, whose source is outside the application' do
      %w[ActiveStorage::Blob ActiveStorage::Attachment ActiveStorage::VariantRecord].each do |identifier|
        graph.register(make_unit(type: :model, identifier: identifier,
                                 file_path: "/gems/activestorage/app/models/#{identifier.underscore}.rb"))
      end

      app_only = described_class.new(graph, application_source: ->(path) { path.start_with?('/app/') })
      expect(app_only.analyze[:domain_clusters].map { |c| c[:name] }).not_to include('ActiveStorage')
    end

    it 'includes stats with counts' do
      stats = analyzer.analyze[:stats]

      expect(stats).to have_key(:orphan_count)
      expect(stats).to have_key(:dead_end_count)
      expect(stats).to have_key(:hub_count)
      expect(stats).to have_key(:cycle_count)
    end
  end

  describe '#domain_clusters' do
    it 'groups namespaced units into clusters' do
      graph.register(make_unit(type: :model, identifier: 'Order::Item'))
      graph.register(make_unit(type: :model, identifier: 'Order::Payment'))
      graph.register(make_unit(type: :model, identifier: 'Order::Refund'))
      graph.register(make_unit(type: :model, identifier: 'Shipping::Label'))
      graph.register(make_unit(type: :model, identifier: 'Shipping::Rate'))
      graph.register(make_unit(type: :model, identifier: 'Shipping::Carrier'))

      clusters = analyzer.domain_clusters(min_size: 2)
      names = clusters.map { |c| c[:name] }

      expect(names).to contain_exactly('Order', 'Shipping')
    end

    it 'returns enriched cluster hashes with expected keys' do
      graph.register(make_unit(type: :model, identifier: 'Order::Item'))
      graph.register(make_unit(type: :model, identifier: 'Order::Payment'))
      graph.register(make_unit(type: :model, identifier: 'Order::Refund'))

      clusters = analyzer.domain_clusters(min_size: 2)
      cluster = clusters.first

      expect(cluster).to have_key(:name)
      expect(cluster).to have_key(:hub)
      expect(cluster).to have_key(:members)
      expect(cluster).to have_key(:member_count)
      expect(cluster).to have_key(:entry_points)
      expect(cluster).to have_key(:boundary_edges)
      expect(cluster).to have_key(:types)
      expect(cluster).not_to have_key(:member_set)
    end

    it 'assigns unnamespaced units to their most-connected cluster' do
      graph.register(make_unit(type: :model, identifier: 'Order::Item'))
      graph.register(make_unit(type: :model, identifier: 'Order::Payment'))
      graph.register(make_unit(type: :model, identifier: 'Order::Refund'))
      graph.register(make_unit(type: :service, identifier: 'Checkout',
                               dependencies: [{ type: :model, target: 'Order::Item' },
                                              { type: :model, target: 'Order::Payment' }]))

      clusters = analyzer.domain_clusters(min_size: 2)
      order_cluster = clusters.find { |c| c[:name] == 'Order' }

      expect(order_cluster[:members]).to include('Checkout')
    end

    it 'still merges a small cluster into its neighbor when a smaller cluster is isolated' do
      graph.register(make_unit(type: :model, identifier: 'Alpha::One'))
      graph.register(make_unit(type: :model, identifier: 'Beta::One',
                               dependencies: [{ type: :model, target: 'Gamma::One' }]))
      graph.register(make_unit(type: :model, identifier: 'Beta::Two'))
      graph.register(make_unit(type: :model, identifier: 'Gamma::One'))
      graph.register(make_unit(type: :model, identifier: 'Gamma::Two'))
      graph.register(make_unit(type: :model, identifier: 'Gamma::Three'))

      clusters = analyzer.domain_clusters(min_size: 3)

      expect(clusters.map { |c| c[:name] }).to contain_exactly('Alpha', 'Gamma')
      expect(clusters.find { |c| c[:name] == 'Alpha' }[:members]).to eq(['Alpha::One'])
      expect(clusters.find { |c| c[:name] == 'Gamma' }[:members])
        .to contain_exactly('Beta::One', 'Beta::Two', 'Gamma::One', 'Gamma::Two', 'Gamma::Three')
    end

    it 'filters by types when specified' do
      graph.register(make_unit(type: :model, identifier: 'Order::Item'))
      graph.register(make_unit(type: :service, identifier: 'Order::Sync'))
      graph.register(make_unit(type: :model, identifier: 'Order::Payment'))

      clusters = analyzer.domain_clusters(min_size: 2, types: ['model'])
      order_cluster = clusters.find { |c| c[:name] == 'Order' }

      expect(order_cluster[:members]).to contain_exactly('Order::Item', 'Order::Payment')
    end

    it 'returns empty for empty graph' do
      expect(analyzer.domain_clusters).to eq([])
    end

    it 'preserves disconnected small clusters when no merge target exists' do
      # Two disconnected components, both below min_size
      graph.register(make_unit(type: :model, identifier: 'Alpha::One'))
      graph.register(make_unit(type: :model, identifier: 'Beta::One'))

      clusters = analyzer.domain_clusters(min_size: 3)
      names = clusters.map { |c| c[:name] }

      # Both should survive — neither should be silently dropped
      expect(names).to contain_exactly('Alpha', 'Beta')
    end

    it 'merges small clusters into connected neighbors' do
      graph.register(make_unit(type: :model, identifier: 'Order::Item'))
      graph.register(make_unit(type: :model, identifier: 'Order::Payment'))
      graph.register(make_unit(type: :model, identifier: 'Order::Refund'))
      graph.register(make_unit(type: :model, identifier: 'Tax::Calculator',
                               dependencies: [{ type: :model, target: 'Order::Item' }]))

      clusters = analyzer.domain_clusters(min_size: 2)
      names = clusters.map { |c| c[:name] }

      # Tax has only 1 member but connects to Order, so it should merge
      expect(names).to include('Order')
      expect(names).not_to include('Tax')
    end

    it 'sorts clusters by member count descending' do
      graph.register(make_unit(type: :model, identifier: 'Small::One'))
      graph.register(make_unit(type: :model, identifier: 'Small::Two'))
      graph.register(make_unit(type: :model, identifier: 'Big::One'))
      graph.register(make_unit(type: :model, identifier: 'Big::Two'))
      graph.register(make_unit(type: :model, identifier: 'Big::Three'))

      clusters = analyzer.domain_clusters(min_size: 2)
      counts = clusters.map { |c| c[:member_count] }

      expect(counts).to eq(counts.sort.reverse)
    end

    it 'returns all boundary edges when boundary_edge_limit is nil and defaults to 20' do
      3.times { |i| graph.register(make_unit(type: :model, identifier: "Core::Unit#{i}")) }
      25.times do |i|
        graph.register(make_unit(type: :controller, identifier: "Web#{i.to_s.rjust(2, '0')}::Ctl",
                                 dependencies: [{ type: :model, target: 'Core::Unit0' }]))
      end

      default_core = analyzer.domain_clusters(min_size: 1).find { |c| c[:name] == 'Core' }
      full_core = analyzer.domain_clusters(min_size: 1, boundary_edge_limit: nil).find { |c| c[:name] == 'Core' }

      expect(default_core[:boundary_edges].size).to eq(20)
      expect(full_core[:boundary_edges].size).to eq(25)
    end
  end

  # The claim CLAUDE.md and docs/INCREMENTAL_EXTRACTION.md both make: two
  # extractions of the same tree publish the same analysis. It has to be tested
  # here, not in the differential harness — the harness compares a full run
  # against an incremental one, and until this was written its oracle sorted
  # both sides before comparing, so registration-order dependence was invisible
  # to the only test that could have seen it.
  #
  # Registration order is exactly what differs between the two paths in
  # practice: a full run interleaves by extractor, an incremental one appends
  # whatever it just touched.
  describe 'determinism across registration order' do
    let(:units) do
      [
        { type: :model, identifier: 'User' },
        { type: :model, identifier: 'Order', dependencies: [{ type: :model, target: 'User' }] },
        { type: :model, identifier: 'Invoice', dependencies: [{ type: :model, target: 'Order' }] },
        { type: :service, identifier: 'Loop::A', dependencies: [{ type: :service, target: 'Loop::B' }] },
        { type: :service, identifier: 'Loop::B', dependencies: [{ type: :service, target: 'Loop::A' }] },
        { type: :service, identifier: 'Detached' },
        { type: :controller, identifier: 'OrdersController', dependencies: [{ type: :model, target: 'Order' }] }
      ]
    end

    def analysis_for(units)
      built = Woods::DependencyGraph.new
      units.each { |attrs| built.register(make_unit(**attrs)) }
      described_class.new(built).analyze
    end

    it 'produces byte-identical analysis whatever order units were registered in' do
      forward = analysis_for(units)

      units.each_index do |offset|
        rotated = units.rotate(offset)
        expect(analysis_for(rotated)).to(
          eq(forward),
          "registering from index #{offset} changed the analysis — it is not a pure function of graph content"
        )
      end

      expect(analysis_for(units.reverse)).to eq(forward)
    end

    # #216 / B-103. domain_clusters is not part of analyze(), so the rotation
    # above could never see it — and it was the one analyzer output still
    # decided by registration order: max_by/min_by tie-breaks picked whichever
    # equal-scoring cluster the hash happened to enumerate first, and members,
    # entry points and boundary edges were emitted in graph order.
    describe 'domain_clusters' do
      # Deliberately tie-heavy: two same-size namespaces whose members have
      # identical connectivity, so every tie-break in the path is exercised.
      let(:cluster_units) do
        [
          { type: :model, identifier: 'Billing::Invoice', dependencies: [{ type: :model, target: 'Shared::Money' }] },
          { type: :model, identifier: 'Billing::Payment', dependencies: [{ type: :model, target: 'Shared::Money' }] },
          { type: :model, identifier: 'Billing::Refund', dependencies: [{ type: :model, target: 'Shared::Money' }] },
          { type: :model, identifier: 'Catalog::Item', dependencies: [{ type: :model, target: 'Shared::Money' }] },
          { type: :model, identifier: 'Catalog::Price', dependencies: [{ type: :model, target: 'Shared::Money' }] },
          { type: :model, identifier: 'Catalog::Stock', dependencies: [{ type: :model, target: 'Shared::Money' }] },
          { type: :model, identifier: 'Shared::Money' },
          { type: :model, identifier: 'Shared::Currency' },
          { type: :model, identifier: 'Shared::Rate' },
          # EXTB-7. Unnamespaced units are assigned to their most-connected
          # cluster, and each assignment used to mutate the cluster before the
          # next unit was scored. `Standalone1`'s only edge is to another
          # unnamespaced unit, so it joined Billing only when `Standalone2`
          # happened to be registered (and assigned) first — the fixture had no
          # such chain, so the rotation assertion could not see it.
          { type: :model, identifier: 'Standalone1',
            dependencies: [{ type: :model, target: 'Standalone2' }] },
          { type: :model, identifier: 'Standalone2',
            dependencies: [{ type: :model, target: 'Billing::Invoice' }] }
        ]
      end

      def clusters_for(units)
        built = Woods::DependencyGraph.new
        units.each { |attrs| built.register(make_unit(**attrs)) }
        described_class.new(built).domain_clusters(min_size: 2)
      end

      it 'produces identical clusters whatever order units were registered in' do
        forward = clusters_for(cluster_units)

        expect(forward).not_to be_empty

        cluster_units.each_index do |offset|
          expect(clusters_for(cluster_units.rotate(offset))).to(
            eq(forward),
            "registering from index #{offset} changed the clusters — they are not a pure function of graph content"
          )
        end

        expect(clusters_for(cluster_units.reverse)).to eq(forward)
      end

      it 'sorts members, entry points and boundary edges' do
        clusters_for(cluster_units).each do |cluster|
          expect(cluster[:members]).to eq(cluster[:members].sort)
          expect(cluster[:entry_points]).to eq(cluster[:entry_points].sort)
          boundary_keys = cluster[:boundary_edges].map { |e| [e[:from].to_s, e[:to].to_s] }
          expect(boundary_keys).to eq(boundary_keys.sort)
        end
      end
    end
  end

  describe '#cross_database_edges' do
    def model(identifier, database:, table:, dependencies: [], foreign_keys: [])
      make_unit(type: :model, identifier: identifier, dependencies: dependencies,
                metadata: { database: database, table_name: table, foreign_keys: foreign_keys })
    end

    it 'flags a has_many :through across databases without disable_joins as a join' do
      graph.register(model('Account', database: 'primary', table: 'accounts'))
      graph.register(model('Invoice', database: 'billing', table: 'invoices', dependencies: [
                             { type: :model, target: 'Account', via: :has_many, through: 'subscriptions' }
                           ]))

      expected = [
        { from: 'Invoice', to: 'Account', via: 'has_many', from_db: 'billing', to_db: 'primary',
          through: 'subscriptions', through_db: nil, disable_joins: false,
          kind: 'join_through_across_databases' }
      ]

      expect(analyzer.cross_database_edges).to eq(expected)
    end

    it 'falls back to comparing from_db and to_db when through_db is unknown' do
      graph.register(model('Account', database: 'primary', table: 'accounts'))
      graph.register(model('Invoice', database: 'billing', table: 'invoices', dependencies: [
                             { type: :model, target: 'Account', via: :has_many, through: 'subscriptions' }
                           ]))

      entry = analyzer.cross_database_edges.first

      expect(entry).to include(through_db: nil, kind: 'join_through_across_databases')
    end

    it 'flags a through association whose join model lives on a third database' do
      graph.register(model('Account', database: 'primary', table: 'accounts'))
      graph.register(model('Invoice', database: 'billing', table: 'invoices', dependencies: [
                             { type: :model, target: 'Account', via: :has_many, through: 'subscriptions',
                               through_db: 'analytics' }
                           ]))

      expected = [
        { from: 'Invoice', to: 'Account', via: 'has_many', from_db: 'billing', to_db: 'primary',
          through: 'subscriptions', through_db: 'analytics', disable_joins: false,
          kind: 'join_through_across_databases' }
      ]

      expect(analyzer.cross_database_edges).to eq(expected)
    end

    it 'downgrades the same edge to an association when disable_joins is set' do
      graph.register(model('Account', database: 'primary', table: 'accounts'))
      graph.register(model('Invoice', database: 'billing', table: 'invoices', dependencies: [
                             { type: :model, target: 'Account', via: :has_many, through: 'subscriptions',
                               disable_joins: true }
                           ]))

      expect(analyzer.cross_database_edges.first).to include(disable_joins: true,
                                                             kind: 'association_across_databases')
    end

    it 'flags a foreign key whose target table lives in another database' do
      graph.register(model('Account', database: 'primary', table: 'accounts'))
      graph.register(model('Invoice', database: 'billing', table: 'invoices',
                                      foreign_keys: [{ column: 'account_id', to_table: 'accounts' }]))

      expected = [
        { from: 'Invoice', to: 'Account', via: 'foreign_key', from_db: 'billing', to_db: 'primary',
          through: nil, through_db: nil, disable_joins: false, kind: 'foreign_key_across_databases' }
      ]

      expect(analyzer.cross_database_edges).to eq(expected)
    end

    it 'omits ambiguous_owners when exactly one database owns the target table' do
      graph.register(model('Account', database: 'primary', table: 'accounts'))
      graph.register(model('Invoice', database: 'billing', table: 'invoices',
                                      foreign_keys: [{ column: 'account_id', to_table: 'accounts' }]))

      expect(analyzer.cross_database_edges.first).not_to have_key(:ambiguous_owners)
    end

    it 'reports ambiguous_owners when the target table has owners in two other databases' do
      graph.register(model('Account', database: 'primary', table: 'shared_accounts'))
      graph.register(model('LegacyAccount', database: 'legacy', table: 'shared_accounts'))
      graph.register(model('Invoice', database: 'billing', table: 'invoices',
                                      foreign_keys: [{ column: 'account_id', to_table: 'shared_accounts' }]))

      expected = [
        { from: 'Invoice', to: nil, via: 'foreign_key', from_db: 'billing', to_db: nil,
          through: nil, through_db: nil, disable_joins: false,
          ambiguous_owners: %w[Account LegacyAccount], kind: 'foreign_key_across_databases' }
      ]

      expect(analyzer.cross_database_edges).to eq(expected)
    end

    it 'suppresses the crossing when one of the table owners lives in from_db' do
      graph.register(model('Account', database: 'primary', table: 'shared_accounts'))
      graph.register(model('BillingAccount', database: 'billing', table: 'shared_accounts'))
      graph.register(model('Invoice', database: 'billing', table: 'invoices',
                                      foreign_keys: [{ column: 'account_id', to_table: 'shared_accounts' }]))

      expect(analyzer.cross_database_edges).to eq([])
    end

    it 'keeps two distinct ambiguous foreign keys from the same model separate' do
      graph.register(model('AccountA', database: 'primary', table: 'shared_accounts'))
      graph.register(model('AccountB', database: 'legacy', table: 'shared_accounts'))
      graph.register(model('ProductA', database: 'primary', table: 'shared_products'))
      graph.register(model('ProductB', database: 'legacy', table: 'shared_products'))
      graph.register(model('Invoice', database: 'billing', table: 'invoices',
                                      foreign_keys: [
                                        { column: 'account_id', to_table: 'shared_accounts' },
                                        { column: 'product_id', to_table: 'shared_products' }
                                      ]))

      expect(analyzer.cross_database_edges.map { |e| e[:ambiguous_owners] }).to contain_exactly(
        %w[AccountA AccountB], %w[ProductA ProductB]
      )
    end

    it 'reads only :model type edges even when another type shares the identifier' do
      graph.register(model('Account', database: 'primary', table: 'accounts'))
      graph.register(model('Invoice', database: 'billing', table: 'invoices'))
      graph.register(make_unit(type: :service, identifier: 'Invoice',
                               dependencies: [{ type: :model, target: 'Account', via: :belongs_to }]))

      expect(analyzer.cross_database_edges).to eq([])
    end

    it 'ignores same-database edges, non-association edges, and nodes without a database' do
      graph.register(model('Account', database: 'primary', table: 'accounts'))
      graph.register(model('User', database: 'primary', table: 'users',
                                   dependencies: [{ type: :model, target: 'Account', via: :belongs_to }]))
      graph.register(make_unit(type: :service, identifier: 'Checkout',
                               dependencies: [{ type: :model, target: 'Account', via: :code_reference }]))
      graph.register(model('Legacy', database: nil, table: 'legacy',
                                     dependencies: [{ type: :model, target: 'Account', via: :belongs_to }]))

      expect(analyzer.cross_database_edges).to eq([])
    end

    it 'sorts entries by from, to, via so two runs publish the same list' do
      graph.register(model('Account', database: 'primary', table: 'accounts'))
      graph.register(model('Zeta', database: 'billing', table: 'zetas',
                                   dependencies: [{ type: :model, target: 'Account', via: :belongs_to }]))
      graph.register(model('Alpha', database: 'billing', table: 'alphas',
                                    dependencies: [{ type: :model, target: 'Account', via: :belongs_to }]))

      expect(analyzer.cross_database_edges.map { |e| e[:from] }).to eq(%w[Alpha Zeta])
    end

    it 'is part of analyze with a count in stats' do
      graph.register(model('Account', database: 'primary', table: 'accounts'))
      graph.register(model('Invoice', database: 'billing', table: 'invoices',
                                      dependencies: [{ type: :model, target: 'Account', via: :belongs_to }]))

      report = analyzer.analyze

      expect(report[:cross_database_edges].size).to eq(1)
      expect(report[:stats][:cross_database_edge_count]).to eq(1)
    end
  end

  describe '#volatile_dependencies' do
    def churned(identifier, commits, type: :model, dependencies: [], frequency: 'active')
      make_unit(type: type, identifier: identifier, dependencies: dependencies,
                metadata: { git: { commit_count: commits, change_frequency: frequency } })
    end

    it 'reports an edge whose dependency changes far more often than the dependent' do
      graph.register(churned('PricingRules', 30))
      graph.register(churned('Checkout', 5, type: :service, dependencies: [
                               { type: :model, target: 'PricingRules', via: :code_reference }
                             ]))

      entries = analyzer.volatile_dependencies

      expect(entries.size).to eq(1)
      expect(entries.first).to include(from: 'Checkout', to: 'PricingRules', via: 'code_reference',
                                       from_commits: 5, to_commits: 30, ratio: 6.0)
      expect(entries.first[:pagerank]).to be > 0
    end

    it 'respects the configured ratio' do
      graph.register(churned('PricingRules', 12))
      graph.register(churned('Checkout', 5, type: :service, dependencies: [
                               { type: :model, target: 'PricingRules', via: :code_reference }
                             ]))

      expect(described_class.new(graph, volatile_ratio: 2.0).volatile_dependencies.size).to eq(1)
      expect(described_class.new(graph, volatile_ratio: 3.0).volatile_dependencies).to eq([])
    end

    it 'skips young dependencies, dependencies below the commit floor, and nodes without git data' do
      graph.register(churned('Young', 2, frequency: 'new'))
      graph.register(churned('Quiet', 4))
      graph.register(make_unit(type: :model, identifier: 'Unknown'))
      graph.register(churned('Consumer', 1, type: :service, dependencies: [
                               { type: :model, target: 'Young', via: :code_reference },
                               { type: :model, target: 'Quiet', via: :code_reference },
                               { type: :model, target: 'Unknown', via: :code_reference }
                             ]))

      expect(analyzer.volatile_dependencies).to eq([])
    end

    it 'ranks by the dependency PageRank and honors the limit' do
      graph.register(churned('Hub', 40))
      graph.register(churned('Leaf', 40))
      graph.register(churned('A', 5, type: :service, dependencies: [
                               { type: :model, target: 'Hub', via: :code_reference }
                             ]))
      graph.register(churned('B', 5, type: :service, dependencies: [
                               { type: :model, target: 'Hub', via: :code_reference }
                             ]))
      graph.register(churned('C', 5, type: :service, dependencies: [
                               { type: :model, target: 'Leaf', via: :code_reference }
                             ]))

      entries = analyzer.volatile_dependencies

      expect(entries.first(2).map { |e| e[:to] }).to eq(%w[Hub Hub])
      expect(analyzer.volatile_dependencies(limit: 1).size).to eq(1)
    end

    it 'lets other hot dependencies into the report by capping each target before the global limit' do
      graph.register(churned('BusyHub', 100))
      graph.register(churned('OtherHub', 50))
      25.times do |i|
        graph.register(churned(format('BusyConsumer%02d', i), 5, type: :service, dependencies: [
                                 { type: :model, target: 'BusyHub', via: :code_reference }
                               ]))
      end
      3.times do |i|
        graph.register(churned("OtherConsumer#{i}", 5, type: :service, dependencies: [
                                 { type: :model, target: 'OtherHub', via: :code_reference }
                               ]))
      end

      unchanged = analyzer.analyze
      expect(unchanged[:volatile_dependencies].map { |entry| entry[:to] }).to eq(['BusyHub'] * 20)
      expect(described_class.new(graph, volatile_limit_per_target: nil).analyze).to eq(unchanged)
      report = described_class.new(graph, volatile_limit_per_target: 2).analyze

      expected = [%w[BusyConsumer00 BusyHub], %w[BusyConsumer01 BusyHub],
                  %w[OtherConsumer0 OtherHub], %w[OtherConsumer1 OtherHub]]
      expect(report[:volatile_dependencies].map { |entry| [entry[:from], entry[:to]] }).to eq(expected)
      expect(report[:stats]).to include(
        volatile_dependency_count: 28, volatile_dependencies_limit: 20,
        volatile_dependencies_limit_per_target: 2, volatile_dependency_reported_count: 4
      )
    end

    it 'budgets separately for report targets with the same identifier and different types' do
      capped = described_class.new(graph, volatile_limit_per_target: 1)
      # Isolate selection from the current graph's primary-node projection:
      # typed report rows must not share a budget merely because names match.
      rows = [
        { from: 'A', to: 'Shared', to_type: :model, via: 'belongs_to' },
        { from: 'B', to: 'Shared', to_type: :model, via: 'code_reference' },
        { from: 'C', to: 'Shared', to_type: :service, via: 'code_reference' }
      ]
      allow(capped).to receive(:all_volatile_dependencies).and_return(rows)

      expect(capped.volatile_dependencies).to eq([rows[0], rows[2]])
    end

    it 'preserves distinct relationship edges while limiting each dependency' do
      graph.register(churned('Hub', 30))
      graph.register(churned('Consumer', 5, type: :service, dependencies: [
                               { type: :model, target: 'Hub', via: :code_reference },
                               { type: :model, target: 'Hub', via: :belongs_to }
                             ]))
      graph.register(churned('OtherConsumer', 5, type: :service, dependencies: [
                               { type: :model, target: 'Hub', via: :code_reference }
                             ]))

      capped = described_class.new(graph, volatile_limit_per_target: 2)
      expected = [%w[Consumer belongs_to], %w[Consumer code_reference]]
      expect(capped.volatile_dependencies.map { |entry| [entry[:from], entry[:via]] }).to eq(expected)
      expect(capped.volatile_dependencies(limit: 1).size).to eq(1)
      expect(capped.analyze[:stats][:volatile_dependency_count]).to eq(3)
    end

    it 'is part of analyze with a count in stats' do
      graph.register(churned('PricingRules', 30))
      graph.register(churned('Checkout', 5, type: :service, dependencies: [
                               { type: :model, target: 'PricingRules', via: :code_reference }
                             ]))

      report = analyzer.analyze

      expect(report[:volatile_dependencies].size).to eq(1)
      expect(report[:stats][:volatile_dependency_count]).to eq(1)
    end

    it 'caps the persisted list at 20 while stats counts every qualifying edge' do
      graph.register(churned('Hub', 30))
      25.times do |i|
        graph.register(churned(format('Dep%02d', i), 5, type: :service, dependencies: [
                                 { type: :model, target: 'Hub', via: :code_reference }
                               ]))
      end

      report = analyzer.analyze

      expect(report[:volatile_dependencies].size).to eq(20)
      expect(report[:stats][:volatile_dependency_count]).to eq(25)
      expect(report[:stats][:volatile_dependency_count]).to be > 20
    end

    # B-182: a reader of the array alone could not tell it was truncated,
    # because only the full count was published beside it.
    it 'publishes the cap beside the count so a truncated array is detectable' do
      graph.register(churned('Hub', 30))
      25.times do |i|
        graph.register(churned(format('Dep%02d', i), 5, type: :service, dependencies: [
                                 { type: :model, target: 'Hub', via: :code_reference }
                               ]))
      end

      stats = analyzer.analyze[:stats]

      expect(stats[:volatile_dependencies_limit]).to eq(described_class::DEFAULT_VOLATILE_LIMIT)
      expect(stats[:volatile_dependencies_limit]).to eq(20)
    end

    it 'publishes the cap even when nothing was truncated' do
      graph.register(churned('Hub', 30))
      graph.register(churned('Dep', 5, type: :service, dependencies: [
                               { type: :model, target: 'Hub', via: :code_reference }
                             ]))

      stats = analyzer.analyze[:stats]

      expect(stats[:volatile_dependency_count]).to eq(1)
      expect(stats[:volatile_dependencies_limit]).to eq(20)
    end
  end

  describe '#package_sizes' do
    def sized(identifier, type, path, package, lines, loc)
      make_unit(type: type, identifier: identifier, file_path: path,
                metadata: { package: package, source_size: { lines: lines, loc: loc } }.compact)
    end

    it 'totals each package over its distinct files, with loc by unit type (#810)' do
      graph.register(sized('Invoice', :model, '/app/packs/billing/invoice.rb', 'packs/billing', 40, 30))
      graph.register(sized('BillingService', :service, '/app/packs/billing/service.rb', 'packs/billing', 20, 12))
      graph.register(sized('User', :model, '/app/models/user.rb', '.', 10, 8))
      graph.register(sized('Card', :poro, '/app/models/user.rb', '.', 10, 8))
      graph.register(make_unit(type: :route, identifier: 'GET /', metadata: { package: '.' }))

      expect(analyzer.package_sizes).to eq(
        '.' => { files: 1, lines: 10, loc: 8, types: { 'model' => 8 } },
        'packs/billing' => { files: 2, lines: 60, loc: 42, types: { 'model' => 30, 'service' => 12 } }
      )
    end

    it 'counts a typed variant that has its own file' do
      graph.register(sized('reports', :database_view, '/app/views/reports.rb', '.', 5, 5))
      graph.register(sized('reports', :service, '/app/services/reports.rb', '.', 9, 7))

      expect(analyzer.package_sizes['.']).to include(files: 2, loc: 12, types: { 'database_view' => 5, 'service' => 7 })
    end

    it 'is empty without packages, and published under graph_analysis' do
      graph.register(sized('User', :model, '/app/models/user.rb', nil, 10, 8))

      expect(analyzer.package_sizes).to eq({})
      expect(analyzer.analyze).to include(package_sizes: {})
    end
  end

  describe '#undeclared_package_edges' do
    def package(name, dependencies: [])
      make_unit(type: :package, identifier: name, file_path: "/app/#{name}/package.yml",
                dependencies: dependencies.map { |d| { type: :package, target: d, via: :package_dependency } })
    end

    def member(identifier, package_name, dependencies: [], type: :model)
      make_unit(type: type, identifier: identifier, dependencies: dependencies, metadata: { package: package_name })
    end

    it 'reports an edge into a package the source package never declared' do
      graph.register(package('packs/billing'))
      graph.register(package('packs/accounts'))
      graph.register(member('Account', 'packs/accounts'))
      graph.register(member('Invoice', 'packs/billing',
                            dependencies: [{ type: :model, target: 'Account', via: :belongs_to }]))

      expected = { from: 'Invoice', from_type: :model, to: 'Account', to_type: :model, via: 'belongs_to',
                   from_package: 'packs/billing', to_package: 'packs/accounts' }

      expect(analyzer.undeclared_package_edges).to eq([expected])
    end

    it 'stays silent for a declared dependency, an intra-package edge, and an unpackaged unit' do
      graph.register(package('packs/billing', dependencies: ['packs/accounts']))
      graph.register(package('packs/accounts'))
      graph.register(member('Account', 'packs/accounts'))
      graph.register(member('Plan', 'packs/billing'))
      graph.register(member('Invoice', 'packs/billing', dependencies: [
                              { type: :model, target: 'Account', via: :belongs_to },
                              { type: :model, target: 'Plan', via: :has_many },
                              { type: :service, target: 'Mailer', via: :code_reference }
                            ]))
      graph.register(make_unit(type: :service, identifier: 'Mailer'))

      expect(analyzer.undeclared_package_edges).to eq([])
    end

    it 'never reports the package declaration edges themselves' do
      graph.register(package('packs/billing', dependencies: ['packs/accounts']))
      graph.register(package('packs/accounts'))

      expect(analyzer.undeclared_package_edges).to eq([])
    end

    it 'treats the root package like any other package' do
      graph.register(package('.'))
      graph.register(package('packs/accounts'))
      graph.register(member('Account', 'packs/accounts'))
      graph.register(member('LegacyReport', '.',
                            dependencies: [{ type: :model, target: 'Account', via: :code_reference }]))

      expected = { from: 'LegacyReport', from_type: :model, to: 'Account', to_type: :model, via: 'code_reference',
                   from_package: '.', to_package: 'packs/accounts' }

      expect(analyzer.undeclared_package_edges).to eq([expected])
    end

    it 'short-circuits to an empty list when no node carries a package attribute' do
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(make_unit(type: :model, identifier: 'Order',
                               dependencies: [{ type: :model, target: 'User', via: :belongs_to }]))

      expect(analyzer.undeclared_package_edges).to eq([])
    end

    it 'is part of analyze with a count in stats' do
      graph.register(package('packs/billing'))
      graph.register(package('packs/accounts'))
      graph.register(member('Account', 'packs/accounts'))
      graph.register(member('Invoice', 'packs/billing',
                            dependencies: [{ type: :model, target: 'Account', via: :belongs_to }]))

      report = analyzer.analyze

      expect(report[:undeclared_package_edges].size).to eq(1)
      expect(report[:stats][:undeclared_package_edge_count]).to eq(1)
    end
  end
end
