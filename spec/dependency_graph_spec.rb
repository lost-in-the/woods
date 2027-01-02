# frozen_string_literal: true

require 'spec_helper'
require 'json'

RSpec.describe Woods::DependencyGraph do
  let(:graph) { described_class.new }
  let(:colliding_view) do
    make_unit(type: :database_view, identifier: 'reports', file_path: '/db/views/reports.sql',
              dependencies: [{ type: :model, target: 'Order', via: :code_reference }])
  end
  let(:colliding_factory) do
    make_unit(type: :factory, identifier: 'reports', file_path: '/spec/factories/reports.rb',
              dependencies: [{ type: :model, target: 'Report', via: :code_reference }])
  end

  # Helper to create a minimal ExtractedUnit-like object
  def make_unit(type:, identifier:, file_path: nil, dependencies: [])
    unit = Woods::ExtractedUnit.new(
      type: type,
      identifier: identifier,
      file_path: file_path || "/app/#{identifier.underscore}.rb"
    )
    unit.dependencies = dependencies
    unit
  end

  describe 'external dependency identity across incremental restoration' do
    let(:first) do
      make_unit(type: :service, identifier: 'First', dependencies: [{ target: :http_api, via: :code_reference }])
    end
    let(:second) do
      make_unit(type: :service, identifier: 'Second', dependencies: [{ target: :http_api, via: 'code_reference' }])
    end

    it 'keeps every dependent after JSON restoration and re-registration without changing unit metadata' do
      [first, second].each { |unit| graph.register(unit) }
      restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))
      restored.register(first)

      expect(restored.to_h[:reverse]).to eq('http_api' => %w[First Second])
      expect(restored.dependents_of('http_api', via: :code_reference)).to contain_exactly('First', 'Second')
      expect(graph.dependencies_of('Second', via: :code_reference)).to eq(['http_api'])
      expect(restored.to_h).to eq(graph.to_h)
      expect(first.dependencies).to eq([{ target: :http_api, via: :code_reference }])
      expect(second.dependencies).to eq([{ target: :http_api, via: 'code_reference' }])
    end

    it 'normalizes symbolic forward targets in a legacy in-memory graph on restoration' do
      restored = described_class.from_h(
        edges: { 'First' => [{ target: :http_api, via: 'code_reference' }] },
        reverse: { http_api: ['First'] }
      )

      expect(restored.dependencies_of('First', via: :code_reference)).to eq(['http_api'])
      expect(restored.dependents_of('http_api', via: :code_reference)).to eq(['First'])
      restored.unregister('First')
      expect(restored.dependents_of('http_api')).to be_empty
      expect(restored.dependents_of('http_api', via: :code_reference)).to be_empty
    end

    it 'preserves a colliding type contribution until the final type is removed' do
      graph.register(first)
      graph.register(make_unit(type: :job, identifier: 'First',
                               dependencies: [{ target: 'http_api', via: 'code_reference' }]))
      restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))
      restored.register(first)
      restored.remove('First', type: :service)

      expect(restored.dependents_of('http_api', via: :code_reference)).to eq(['First'])
      expect(restored.dependents_detail('http_api')).to eq([{ type: :job, identifier: 'First', via: :code_reference }])
      restored.remove('First', type: :job)
      expect(restored.to_h[:reverse]).to be_empty
      expect(restored.dependents_of('http_api', via: :code_reference)).to be_empty
    end

    it 'merges symbol and string reverse keys when restoring an in-memory hash' do
      restored = described_class.from_h(reverse: { http_api: ['First'], 'http_api' => ['Second'] })

      expect(restored.to_h[:reverse]).to eq('http_api' => %w[First Second])
    end
  end

  describe '#register' do
    it 'records a (target, via) pair once however many times a unit emits it' do
      graph = described_class.new
      unit = Woods::ExtractedUnit.new(type: :graphql_type, identifier: 'Types::ShipmentType',
                                      file_path: 'app/graphql/types/shipment_type.rb')
      unit.dependencies = [{ type: :model, target: 'Shipment', via: :code_reference },
                           { type: :service, target: 'Shipment', via: :code_reference },
                           { type: :model, target: 'Shipment', via: :belongs_to }]
      graph.register(unit)
      edges = graph.edge_records('Types::ShipmentType')
      expect(edges.map { |edge| [edge[:target], edge[:via]] })
        .to eq([['Shipment', :code_reference], ['Shipment', :belongs_to]])
      expect(graph.dependents_of('Shipment')).to eq(['Types::ShipmentType'])
      expect(graph.to_h[:edges]['Types::ShipmentType'].size).to eq(2)
    end

    it 'preserves registry candidates beside direct references in both directions after JSON restoration' do
      target = 'Widgets::Heading'
      registry = 'Widgets::Registry'
      graph.register(make_unit(type: :poro, identifier: target))
      graph.register(make_unit(type: :lib, identifier: registry, dependencies: [
                                 { type: :poro, target: target, via: :constant_registry },
                                 { type: :poro, target: target, via: :code_reference }
                               ]))
      restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))
      expect(restored.dependencies_of(registry, via: :constant_registry)).to eq([target])
      expect(restored.dependents_of(target, via: :constant_registry)).to eq([registry])
      expect(restored.dependents_of(target, via: :code_reference)).to eq([registry])
    end

    it 'adds a node to the graph' do
      graph.register(make_unit(type: :model, identifier: 'User'))

      expect(graph.units_of_type(:model)).to include('User')
    end

    it 'does not add duplicate entries to type_index on re-registration' do
      unit = make_unit(type: :model, identifier: 'User')

      graph.register(unit)
      graph.register(unit)
      graph.register(unit)

      expect(graph.units_of_type(:model).count('User')).to eq(1)
    end

    it 'builds reverse edges' do
      user_unit = make_unit(type: :model, identifier: 'User')
      order_unit = make_unit(
        type: :model,
        identifier: 'Order',
        dependencies: [{ type: :model, target: 'User' }]
      )

      graph.register(user_unit)
      graph.register(order_unit)

      expect(graph.dependents_of('User')).to include('Order')
      expect(graph.dependencies_of('Order')).to include('User')
    end

    it 'removes stale reverse edges when a unit is re-registered with different dependencies' do
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(make_unit(type: :model, identifier: 'Account'))

      order_v1 = make_unit(
        type: :model,
        identifier: 'Order',
        dependencies: [{ type: :model, target: 'User', via: :belongs_to }]
      )
      graph.register(order_v1)
      expect(graph.dependents_of('User')).to include('Order')

      # The Order source dropped its User dependency — incremental
      # re-extraction registers into the already-loaded graph.
      order_v2 = make_unit(
        type: :model,
        identifier: 'Order',
        dependencies: [{ type: :model, target: 'Account', via: :belongs_to }]
      )
      graph.register(order_v2)

      expect(graph.dependents_of('User')).not_to include('Order')
      expect(graph.dependents_of('User', via: :belongs_to)).not_to include('Order')
      expect(graph.dependents_of('Account')).to include('Order')
    end

    it 'updates the file map when a unit is re-registered under a new path' do
      graph.register(make_unit(type: :model, identifier: 'User', file_path: '/app/models/user.rb'))
      graph.register(
        make_unit(
          type: :model,
          identifier: 'Consumer',
          dependencies: [{ type: :model, target: 'User', via: :code_reference }]
        )
      )
      graph.register(make_unit(type: :model, identifier: 'User', file_path: '/app/models/core/user.rb'))

      expect(graph.affected_by(['/app/models/user.rb'])).to be_empty
      expect(graph.affected_by(['/app/models/core/user.rb'])).to contain_exactly('User', 'Consumer')
    end

    it 'cleans stale reverse edges when re-registering into a graph loaded from JSON' do
      order = make_unit(
        type: :model,
        identifier: 'Order',
        dependencies: [{ type: :model, target: 'User', via: :belongs_to }]
      )
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(order)

      loaded = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))
      order_v2 = make_unit(type: :model, identifier: 'Order', dependencies: [])
      loaded.register(order_v2)

      expect(loaded.dependents_of('User')).not_to include('Order')
    end
  end

  describe '#affected_by' do
    before do
      graph.register(make_unit(type: :model, identifier: 'User', file_path: 'app/models/user.rb'))
      graph.register(make_unit(
                       type: :service, identifier: 'UserService',
                       file_path: 'app/services/user_service.rb',
                       dependencies: [{ type: :model, target: 'User' }]
                     ))
      graph.register(make_unit(
                       type: :controller, identifier: 'UsersController',
                       file_path: 'app/controllers/users_controller.rb',
                       dependencies: [{ type: :service, target: 'UserService' }]
                     ))
    end

    it 'returns directly changed units' do
      affected = graph.affected_by(['app/models/user.rb'])
      expect(affected).to include('User')
    end

    it 'returns transitively affected units' do
      affected = graph.affected_by(['app/models/user.rb'])
      expect(affected).to include('UserService')
      expect(affected).to include('UsersController')
    end

    it 'returns empty for unrelated files' do
      affected = graph.affected_by(['app/models/product.rb'])
      expect(affected).to be_empty
    end

    it 'respects max_depth' do
      affected = graph.affected_by(['app/models/user.rb'], max_depth: 1)
      expect(affected).to include('User')
      expect(affected).to include('UserService')
      expect(affected).not_to include('UsersController')
    end

    # #946 option 3: structural edges (inheritance, include, extend) carry a
    # change to any depth, because an STI grandchild or an includer reflects
    # what it inherits; every other edge carries it one hop.
    context 'with structural_vias' do
      def register(identifier, type, *dependencies)
        graph.register(make_unit(
                         type: type, identifier: identifier,
                         file_path: "app/#{type}s/#{identifier.downcase}.rb",
                         dependencies: dependencies.map { |target, via| { type: :model, target: target, via: via } }
                       ))
      end

      before do
        register('Vehicle', :model)
        register('Car', :model, %w[Vehicle inheritance])
        register('SportsCar', :model, %w[Car inheritance])
        register('Garage', :service, %w[SportsCar code_reference])
        register('GaragesController', :controller, %w[Garage code_reference])
        register('Fleet', :service, %w[Vehicle code_reference])
        register('FleetsController', :controller, %w[Fleet code_reference])
        register('Towing', :concern, %w[Fleet include])
      end

      let(:affected) { graph.affected_by(['app/models/vehicle.rb'], structural_vias: %w[inheritance include extend]) }

      it 'follows inheritance edges to any depth' do
        expect(affected).to include('Car', 'SportsCar')
      end

      it 'takes one other hop from every unit the structural walk reaches' do
        expect(affected).to include('Garage', 'Fleet')
      end

      it 'stops after that hop, whatever edge comes next' do
        expect(affected).not_to include('GaragesController', 'FleetsController', 'Towing')
      end

      it 'reads edge kinds published as strings, the way a reloaded graph holds them' do
        reloaded = described_class.from_h(graph.to_h)
        expect(reloaded.affected_by(['app/models/vehicle.rb'], structural_vias: %w[inheritance]))
          .to contain_exactly('Vehicle', 'Car', 'SportsCar', 'Garage', 'Fleet')
      end
    end
  end

  describe '#typed_identifiers' do
    it 'lists every registration in the order to_h publishes its type index' do
      graph.register(colliding_view)
      graph.register(colliding_factory)
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(make_unit(type: :model, identifier: 'Account'))
      published = graph.to_h[:type_index].flat_map { |type, ids| ids.map { |id| [type, id] } }

      expect(graph.typed_identifiers).to eq(published)
      expect(graph.typed_identifiers).to eq([[:database_view, 'reports'], [:factory, 'reports'],
                                             [:model, 'Account'], [:model, 'User']])
    end
  end

  describe '#pagerank' do
    it 'returns empty hash for empty graph' do
      expect(graph.pagerank).to eq({})
    end

    # Writing the graph and analysing it both rank it; the second ranking of
    # an unchanged graph reuses the first.
    describe 'memoization' do
      before do
        graph.register(make_unit(type: :model, identifier: 'User'))
        graph.register(make_unit(type: :model, identifier: 'Order', dependencies: [{ type: :model, target: 'User' }]))
      end

      it 'ranks an unchanged graph once' do
        first = graph.pagerank
        allow(graph).to receive(:pagerank_step).and_call_original

        expect(graph.pagerank).to eq(first)
        expect(graph).not_to have_received(:pagerank_step)
      end

      it 'hands each caller its own scores' do
        graph.pagerank['User'] = 99.0

        expect(graph.pagerank['User']).not_to eq(99.0)
      end

      it 'ranks again after a registration or a removal' do
        before_change = graph.pagerank
        graph.register(make_unit(type: :service, identifier: 'Billing',
                                 dependencies: [{ type: :model, target: 'Order' }]))
        added = graph.pagerank
        graph.remove('Billing', type: :service)

        expect(added).not_to eq(before_change)
        expect(added).to include('Billing')
        expect(graph.pagerank).to eq(before_change)
      end

      it 'keeps scores across an annotation, which no score depends on' do
        first = graph.pagerank
        allow(graph).to receive(:pagerank_step).and_call_original
        graph.annotate('User', type: :model, commit_count: 3)

        expect(graph.pagerank).to eq(first)
        expect(graph).not_to have_received(:pagerank_step)
      end

      it 'keeps separate scores per damping and iteration count' do
        expect(graph.pagerank(damping: 0.5)).not_to eq(graph.pagerank)
      end
    end

    it 'assigns higher scores to highly-depended-upon nodes' do
      # User is depended upon by Order, UserService, and UsersController
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(make_unit(type: :model, identifier: 'Order',
                               dependencies: [{ type: :model, target: 'User' }]))
      graph.register(make_unit(type: :service, identifier: 'UserService',
                               dependencies: [{ type: :model, target: 'User' }]))
      graph.register(make_unit(type: :controller, identifier: 'UsersController',
                               dependencies: [{ type: :model, target: 'User' }]))
      graph.register(make_unit(type: :model, identifier: 'Product'))

      scores = graph.pagerank
      expect(scores['User']).to be > scores['Product']
    end

    it 'scores sum approximately to 1.0' do
      graph.register(make_unit(type: :model, identifier: 'A',
                               dependencies: [{ type: :model, target: 'B' }]))
      graph.register(make_unit(type: :model, identifier: 'B',
                               dependencies: [{ type: :model, target: 'C' }]))
      graph.register(make_unit(type: :model, identifier: 'C'))

      total = graph.pagerank.values.sum
      expect(total).to be_within(0.01).of(1.0)
    end

    # #205 — out-degree was counted over raw edges while contributions were
    # summed over the deduplicated reverse Set, so a source with two edges to
    # one target (`:belongs_to` + `:code_reference` is documented normal, see
    # #dependents_detail) delivered only half its mass.
    context 'when a source has two edges to one target (#205)' do
      before do
        graph.register(make_unit(type: :model, identifier: 'User'))
        graph.register(make_unit(type: :model, identifier: 'Account'))
        graph.register(make_unit(
                         type: :model, identifier: 'Order',
                         dependencies: [
                           { type: :model, target: 'User', via: :belongs_to },
                           { type: :model, target: 'User', via: :code_reference },
                           { type: :model, target: 'Account', via: :belongs_to }
                         ]
                       ))
      end

      it 'conserves total mass' do
        total = graph.pagerank.values.sum
        expect(total).to be_within(0.01).of(1.0)
      end

      it 'ranks the twice-referenced target above the once-referenced one' do
        scores = graph.pagerank
        expect(scores['User']).to be > scores['Account']
      end
    end

    # #205 — an edge to a target that is not a registered node (a gem or
    # framework constant) inflated out-degree, so its share of the source's
    # mass vanished from the system every iteration.
    context 'when edges point at unregistered targets (#205)' do
      before do
        graph.register(make_unit(type: :model, identifier: 'User'))
        graph.register(make_unit(
                         type: :service, identifier: 'Signup',
                         dependencies: [
                           { type: :model, target: 'User', via: :code_reference },
                           { type: :service, target: 'Stripe::Client', via: :code_reference }
                         ]
                       ))
      end

      it 'conserves total mass' do
        total = graph.pagerank.values.sum
        expect(total).to be_within(0.01).of(1.0)
      end

      it 'treats a node whose every edge is unresolvable as dangling' do
        graph.register(make_unit(
                         type: :service, identifier: 'Webhook',
                         dependencies: [{ type: :service, target: 'Stripe::Event', via: :code_reference }]
                       ))

        total = graph.pagerank.values.sum
        expect(total).to be_within(0.01).of(1.0)
      end
    end

    # EXTB-10. `from_h` accepts (and #registered_types relies on) a hash
    # carrying edges for an identifier it has no node for. `pagerank_step`
    # read `scores[src]` for every reverse source, so a node-less source
    # crashed the whole refresh with `nil * 1`.
    context 'when the restored graph carries edges for a node-less source' do
      let(:restored) do
        described_class.from_h(
          'nodes' => {
            'User' => { 'type' => 'model', 'file_path' => 'app/models/user.rb' }
          },
          'edges' => {
            'Ghost' => [{ 'target' => 'User', 'via' => 'code_reference' }]
          },
          'reverse' => {
            'User' => ['Ghost']
          },
          'type_index' => { 'model' => ['User'] }
        )
      end

      it 'returns finite scores instead of raising' do
        scores = restored.pagerank

        expect(scores.keys).to eq(['User'])
        expect(scores['User']).to be_finite
      end

      it 'conserves total mass (a phantom source contributes nothing)' do
        expect(restored.pagerank.values.sum).to be_within(0.01).of(1.0)
      end
    end
  end

  describe '#node_exists?' do
    before do
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(make_unit(type: :service, identifier: 'Order::Update'))
    end

    it 'returns true for a registered node' do
      expect(graph.node_exists?('User')).to be true
    end

    it 'returns false for an unknown identifier' do
      expect(graph.node_exists?('NonExistent')).to be false
    end

    it 'returns true for a namespaced node by full identifier' do
      expect(graph.node_exists?('Order::Update')).to be true
    end

    it 'returns false for a partial identifier that is not an exact match' do
      expect(graph.node_exists?('Update')).to be false
    end
  end

  describe '#find_node_by_suffix' do
    before do
      graph.register(make_unit(type: :service, identifier: 'Order::Update'))
      graph.register(make_unit(type: :service, identifier: 'User::Update'))
      graph.register(make_unit(type: :model, identifier: 'Product'))
    end

    it 'returns the matching node identifier when suffix matches' do
      result = graph.find_node_by_suffix('Update')
      expect(['Order::Update', 'User::Update']).to include(result)
    end

    it 'returns nil when no node matches the suffix' do
      expect(graph.find_node_by_suffix('NonExistent')).to be_nil
    end

    it 'returns nil for an exact-match identifier (suffix requires :: prefix)' do
      expect(graph.find_node_by_suffix('Product')).to be_nil
    end

    it 'returns the first match when multiple nodes share a suffix' do
      result = graph.find_node_by_suffix('Update')
      expect(result).not_to be_nil
      expect(result).to end_with('::Update')
    end
  end

  describe '#find_all_by_suffix' do
    before do
      graph.register(make_unit(type: :service, identifier: 'Order::Update'))
      graph.register(make_unit(type: :service, identifier: 'User::Update'))
      graph.register(make_unit(type: :model, identifier: 'Product'))
    end

    it 'returns every namespaced identifier sharing the suffix' do
      expect(graph.find_all_by_suffix('Update')).to contain_exactly('Order::Update', 'User::Update')
    end

    it 'returns an empty array when nothing matches' do
      expect(graph.find_all_by_suffix('NonExistent')).to eq([])
    end

    it 'returns an empty array for an exact-match identifier (suffix requires a :: prefix)' do
      expect(graph.find_all_by_suffix('Product')).to eq([])
    end

    it 'does not change find_node_by_suffix\'s existing single-result contract' do
      expect(graph.find_node_by_suffix('Update')).to eq(graph.find_all_by_suffix('Update').min)
    end
  end

  describe '#dependencies_of with via filter' do
    before do
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(make_unit(
                       type: :controller,
                       identifier: 'UsersController',
                       dependencies: [
                         { type: :model, target: 'User', via: :code_reference },
                         { type: :controller, target: 'ApplicationController', via: :include },
                         { type: :controller, target: 'PostsController', via: :redirect_to }
                       ]
                     ))
    end

    it 'returns all targets when via is nil' do
      deps = graph.dependencies_of('UsersController')
      expect(deps).to contain_exactly('User', 'ApplicationController', 'PostsController')
    end

    it 'filters by a single via type' do
      deps = graph.dependencies_of('UsersController', via: :redirect_to)
      expect(deps).to eq(['PostsController'])
    end

    it 'filters by multiple via types' do
      deps = graph.dependencies_of('UsersController', via: %i[code_reference redirect_to])
      expect(deps).to contain_exactly('User', 'PostsController')
    end

    it 'returns empty when no edges match the via filter' do
      deps = graph.dependencies_of('UsersController', via: :link_to)
      expect(deps).to be_empty
    end
  end

  describe '#dependents_of with via filter' do
    before do
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(make_unit(
                       type: :service, identifier: 'UserService',
                       dependencies: [{ type: :model, target: 'User', via: :code_reference }]
                     ))
      graph.register(make_unit(
                       type: :controller, identifier: 'UsersController',
                       dependencies: [{ type: :model, target: 'User', via: :link_to }]
                     ))
    end

    it 'returns all dependents when via is nil' do
      deps = graph.dependents_of('User')
      expect(deps).to contain_exactly('UserService', 'UsersController')
    end

    it 'filters dependents by via type' do
      deps = graph.dependents_of('User', via: :link_to)
      expect(deps).to eq(['UsersController'])
    end

    it 'returns empty when no dependents match the via filter' do
      deps = graph.dependents_of('User', via: :redirect_to)
      expect(deps).to be_empty
    end
  end

  describe '@edges shape' do
    it 'stores edges as hashes with target and via keys' do
      graph.register(make_unit(
                       type: :model, identifier: 'Order',
                       dependencies: [{ type: :model, target: 'User', via: :belongs_to }]
                     ))

      edges = graph.instance_variable_get(:@edges)
      expect(edges['Order']).to eq(model: [{ target: 'User', via: :belongs_to }])
    end

    it 'stores nil via when dependency has no via key' do
      graph.register(make_unit(
                       type: :model, identifier: 'Order',
                       dependencies: [{ type: :model, target: 'User' }]
                     ))

      edges = graph.instance_variable_get(:@edges)
      expect(edges['Order']).to eq(model: [{ target: 'User', via: nil }])
    end
  end

  describe 'Set-based internals' do
    it 'stores @reverse values as Sets' do
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(make_unit(type: :model, identifier: 'Order',
                               dependencies: [{ type: :model, target: 'User' }]))

      reverse = graph.instance_variable_get(:@reverse)
      expect(reverse['User']).to be_a(Set)
      expect(reverse['User']).to include('Order')
    end

    it 'stores @type_index values as Sets' do
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(make_unit(type: :model, identifier: 'Post'))

      type_index = graph.instance_variable_get(:@type_index)
      expect(type_index[:model]).to be_a(Set)
      expect(type_index[:model]).to contain_exactly('User', 'Post')
    end

    it 'deduplicates reverse entries on repeated registration' do
      user = make_unit(type: :model, identifier: 'User')
      order = make_unit(type: :model, identifier: 'Order',
                        dependencies: [{ type: :model, target: 'User' }])

      graph.register(user)
      graph.register(order)
      graph.register(order) # duplicate

      reverse = graph.instance_variable_get(:@reverse)
      expect(reverse['User'].size).to eq(1)
    end
  end

  describe '#to_h memoization' do
    before do
      graph.register(make_unit(type: :model, identifier: 'User'))
    end

    it 'returns equal but distinct objects on consecutive calls (dup protection)' do
      first = graph.to_h
      second = graph.to_h
      expect(first).to eq(second)
      expect(first).not_to equal(second)
    end

    # EXTB-11. `@to_h.dup` copies only the top level, so `to_h[:edges][id]`
    # was the very Array `@edges` holds — a caller appending to it polluted
    # the live graph, not just their own copy.
    it 'does not expose the live edge arrays' do
      graph.register(make_unit(type: :model, identifier: 'Order',
                               dependencies: [{ type: :model, target: 'User', via: :belongs_to }]))

      snapshot = graph.to_h
      snapshot[:edges]['Order'] << { target: 'EVIL', via: :code_reference }

      expect(graph.dependencies_of('Order')).to eq(['User'])
      expect(graph.to_h[:edges]['Order'].map { |e| e[:target] }).to eq(['User'])
    end

    # F12. Edge hashes were duplicated, but their `:target` strings were the
    # live graph's, so `to_h[:edges]['Order'][0][:target] << '_x'` rewrote
    # what `dependencies_of` answered; nodes, reverse, file_map, type_index
    # and stats were the memo's own containers, so a mutation changed every
    # later `to_h`. A snapshot is now the caller's alone.
    it 'does not expose live strings or the memo through any section' do
      graph.register(make_unit(type: :model, identifier: 'Order', file_path: +'/app/order.rb',
                               dependencies: [{ type: :model, target: +'User', via: :belongs_to }]))
      before = JSON.parse(JSON.generate(graph.to_h))

      snapshot = graph.to_h
      snapshot[:edges]['Order'].first[:target] << '_x'
      snapshot[:nodes]['Order'][:file_path] << '_x'
      snapshot[:reverse]['User'] << 'EVIL'
      snapshot[:file_map].each_value { |identifiers| identifiers << 'EVIL' }
      snapshot[:type_index][:model] << 'EVIL'
      snapshot[:stats][:types][:model] = 99

      expect(graph.dependencies_of('Order')).to eq(['User'])
      expect(graph.dependents_of('User')).to eq(['Order'])
      expect(JSON.parse(JSON.generate(graph.to_h))).to eq(before)
      expect(JSON.parse(JSON.generate(described_class.from_h(graph.to_h).to_h))).to eq(before)
    end

    it 'copies frozen strings too, so a returned string is the caller\'s to change in place' do
      graph.register(make_unit(type: :model, identifier: 'Order',
                               dependencies: [{ type: :model, target: 'User', via: :belongs_to }]))

      target = graph.to_h[:edges]['Order'].first[:target]
      target.replace('Changed')

      expect(graph.dependencies_of('Order')).to eq(['User'])
      expect(graph.to_h[:edges]['Order'].first[:target]).to eq('User')
    end

    it 'invalidates the cache when a new unit is registered' do
      first = graph.to_h
      graph.register(make_unit(type: :model, identifier: 'Post'))
      second = graph.to_h

      expect(second).not_to equal(first)
      expect(second[:stats][:node_count]).to eq(2)
    end
  end

  describe 'JSON round-trip' do
    before do
      graph.register(make_unit(type: :model, identifier: 'User',
                               file_path: 'app/models/user.rb'))
      graph.register(make_unit(type: :service, identifier: 'UserService',
                               file_path: 'app/services/user_service.rb',
                               dependencies: [{ type: :model, target: 'User' }]))
    end

    it 'preserves graph structure through JSON serialization' do
      json = JSON.generate(graph.to_h)
      restored = described_class.from_h(JSON.parse(json))

      expect(restored.dependencies_of('UserService')).to include('User')
      expect(restored.dependents_of('User')).to include('UserService')
      expect(restored.units_of_type(:model)).to include('User')
      expect(restored.units_of_type(:service)).to include('UserService')
    end

    it 'normalizes node value keys to symbols after JSON round-trip' do
      json = JSON.generate(graph.to_h)
      restored = described_class.from_h(JSON.parse(json))

      node = restored.to_h[:nodes]['User']
      expect(node[:type]).to eq(:model)
      expect(node[:file_path]).to eq('app/models/user.rb')
    end

    it 'normalizes type_index keys to symbols after JSON round-trip' do
      json = JSON.generate(graph.to_h)
      restored = described_class.from_h(JSON.parse(json))

      expect(restored.units_of_type(:model)).to include('User')
      expect(restored.units_of_type(:service)).to include('UserService')
    end

    it 'restores @reverse as Sets after round-trip' do
      json = JSON.generate(graph.to_h)
      restored = described_class.from_h(JSON.parse(json))

      reverse = restored.instance_variable_get(:@reverse)
      expect(reverse['User']).to be_a(Set)
      expect(reverse['User']).to include('UserService')
    end

    it 'restores @type_index as Sets after round-trip' do
      json = JSON.generate(graph.to_h)
      restored = described_class.from_h(JSON.parse(json))

      type_index = restored.instance_variable_get(:@type_index)
      expect(type_index[:model]).to be_a(Set)
      expect(type_index[:service]).to be_a(Set)
    end

    it 'serializes @reverse Sets as arrays in to_h output' do
      serialized = graph.to_h
      expect(serialized[:reverse]['User']).to be_a(Array)
      expect(serialized[:reverse]['User']).to include('UserService')
    end

    it 'serializes @type_index Sets as arrays in to_h output' do
      serialized = graph.to_h
      expect(serialized[:type_index][:model]).to be_a(Array)
      expect(serialized[:type_index][:service]).to be_a(Array)
    end

    it 'preserves via metadata through JSON round-trip' do
      via_graph = described_class.new
      via_graph.register(make_unit(
                           type: :model, identifier: 'User',
                           file_path: 'app/models/user.rb'
                         ))
      via_graph.register(make_unit(
                           type: :controller, identifier: 'UsersController',
                           file_path: 'app/controllers/users_controller.rb',
                           dependencies: [
                             { type: :model, target: 'User', via: :code_reference },
                             { type: :controller, target: 'PostsController', via: :redirect_to }
                           ]
                         ))

      json = JSON.generate(via_graph.to_h)
      restored = described_class.from_h(JSON.parse(json))

      expect(restored.dependencies_of('UsersController')).to contain_exactly('User', 'PostsController')
      expect(restored.dependencies_of('UsersController', via: :redirect_to)).to eq(['PostsController'])
      expect(restored.dependencies_of('UsersController', via: :code_reference)).to eq(['User'])
    end

    it 'handles old format (bare string edges) in from_h' do
      old_data = {
        'nodes' => {
          'User' => { 'type' => 'model', 'file_path' => 'app/models/user.rb' },
          'Order' => { 'type' => 'model', 'file_path' => 'app/models/order.rb' }
        },
        'edges' => {
          'Order' => ['User']
        },
        'reverse' => {
          'User' => ['Order']
        },
        'file_map' => {
          'app/models/user.rb' => 'User',
          'app/models/order.rb' => 'Order'
        },
        'type_index' => {
          'model' => %w[User Order]
        }
      }

      restored = described_class.from_h(old_data)

      expect(restored.dependencies_of('Order')).to eq(['User'])
      expect(restored.dependents_of('User')).to eq(['Order'])

      edges = restored.instance_variable_get(:@edges)
      expect(edges['Order']).to eq(model: [{ target: 'User', via: nil }])
    end

    it 'widens a single-valued file_map from a pre-migration graph (#164 gap 3)' do
      restored = described_class.from_h(
        'nodes' => { 'User' => { 'type' => 'model', 'file_path' => 'app/models/user.rb' } },
        'file_map' => { 'app/models/user.rb' => 'User' }
      )

      expect(restored.identifiers_for_path('app/models/user.rb')).to eq(['User'])
    end

    it 'round-trips a multi-valued file_map through JSON' do
      graph.register(make_unit(type: :rake_task, identifier: 'db:seed', file_path: '/app/lib/tasks/db.rake'))
      graph.register(make_unit(type: :rake_task, identifier: 'db:reset', file_path: '/app/lib/tasks/db.rake'))

      restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))

      expect(restored.identifiers_for_path('/app/lib/tasks/db.rake')).to contain_exactly('db:seed', 'db:reset')
    end
  end

  # A single file can define several units — a .rake file with several tasks,
  # an i18n YAML, a lib file with several classes. Before #164 the file map
  # kept only the last-registered identifier per path, so anything reached
  # *from* a path was lossy and units could ghost.
  describe 'multi-unit files' do
    before do
      graph.register(make_unit(type: :rake_task, identifier: 'db:seed', file_path: '/app/lib/tasks/db.rake'))
      graph.register(make_unit(type: :rake_task, identifier: 'db:reset', file_path: '/app/lib/tasks/db.rake'))
    end

    it 'keeps every identifier defined by one path' do
      expect(graph.identifiers_for_path('/app/lib/tasks/db.rake')).to contain_exactly('db:seed', 'db:reset')
    end

    it 'marks every unit in the file as affected by a change to it' do
      expect(graph.affected_by(['/app/lib/tasks/db.rake'])).to contain_exactly('db:seed', 'db:reset')
    end

    it 'drops only the removed identifier from the path' do
      graph.remove('db:seed')

      expect(graph.identifiers_for_path('/app/lib/tasks/db.rake')).to eq(['db:reset'])
    end

    it 'forgets the path once its last unit is removed' do
      graph.remove('db:seed')
      graph.remove('db:reset')

      expect(graph.registered_paths).not_to include('/app/lib/tasks/db.rake')
    end
  end

  describe 'a rake task reopened in several files' do
    before { allow(described_class).to receive(:graph_root).and_return('/app') }

    def rake_unit(identifier, metadata)
      unit = make_unit(type: :rake_task, identifier: identifier, file_path: '/app/lib/tasks/widgets.rake')
      unit.metadata = metadata
      unit
    end

    it 'maps every file that defines the task to its one unit' do
      graph.register(rake_unit('backfill_widgets',
                               defined_in: %w[lib/tasks/widgets.rake lib/tasks/one_offs/widgets_again.rake]))

      expect(graph.identifiers_for_path('/app/lib/tasks/one_offs/widgets_again.rake')).to eq(['backfill_widgets'])
      expect(graph.identifiers_for_path('/app/lib/tasks/widgets.rake')).to eq(['backfill_widgets'])
      expect(graph.units_for_path('/app/lib/tasks/one_offs/widgets_again.rake'))
        .to eq([['backfill_widgets', :rake_task]])
    end

    it 'maps a file that only enhances the task to its unit' do
      graph.register(rake_unit('widgets:sync', enhanced_in: %w[rake/widgets_hooks.rake]))

      expect(graph.affected_by(['/app/rake/widgets_hooks.rake'])).to eq(['widgets:sync'])
    end

    it 'forgets every file of the task once it is removed' do
      graph.register(rake_unit('backfill_widgets',
                               defined_in: %w[lib/tasks/widgets.rake lib/tasks/one_offs/widgets_again.rake]))
      graph.remove('backfill_widgets')

      expect(graph.registered_paths).to be_empty
    end

    it 'keeps a single-file task on its file_path alone' do
      graph.register(rake_unit('widgets:prune', {}))

      expect(graph.to_h[:nodes]['widgets:prune']).not_to have_key(:source_paths)
    end
  end

  describe 'a view component with a sidecar template' do
    before { allow(described_class).to receive(:graph_root).and_return('/app') }

    def component_unit(metadata)
      unit = make_unit(type: :view_component, identifier: 'ShelfComponent',
                       file_path: '/app/app/components/shelf_component.rb')
      unit.metadata = metadata
      unit
    end

    it 'maps the template to the component and lists both files as its sources' do
      graph.register(component_unit(sidecar_template: 'app/components/shelf_component.html.erb'))

      template = '/app/app/components/shelf_component.html.erb'
      expect(graph.units_for_path(template)).to eq([['ShelfComponent', :view_component]])
      expect(graph.affected_by([template])).to eq(['ShelfComponent'])
      expect(graph.to_h[:nodes]['ShelfComponent'][:source_paths])
        .to match_array(%w[app/components/shelf_component.rb app/components/shelf_component.html.erb])
    end

    it 'keeps a component without a template on its file_path alone' do
      graph.register(component_unit(sidecar_template: nil))

      expect(graph.to_h[:nodes]['ShelfComponent']).not_to have_key(:source_paths)
    end
  end

  describe '#remove' do
    before do
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(
        make_unit(type: :service, identifier: 'Signup', dependencies: [{ target: 'User', via: :code_reference }])
      )
    end

    it 'returns the removed node the first time and nil after' do
      expect(graph.remove('Signup')).to include(type: :service)
      expect(graph.remove('Signup')).to be_nil
    end

    it 'drops the node, its edges, and its type-index entry' do
      graph.remove('Signup')

      expect(graph.node_exists?('Signup')).to be(false)
      expect(graph.dependencies_of('Signup')).to be_empty
      expect(graph.units_of_type(:service)).to be_empty
    end

    it 'drops the type bucket entirely rather than leaving it empty' do
      graph.remove('Signup')

      expect(graph.to_h[:type_index]).not_to have_key(:service)
      expect(graph.to_h[:stats][:types]).not_to have_key(:service)
    end

    it 'withdraws the removed unit from its targets reverse edges' do
      graph.remove('Signup')

      expect(graph.dependents_of('User')).to be_empty
      expect(graph.dependents_of('User', via: :code_reference)).to be_empty
    end

    it 'leaves reverse edges pointing at the removed unit alone' do
      # Signup still declares an edge to User, so a full extraction would
      # record that reverse entry too — a dependency target need not be a
      # registered node.
      graph.remove('User')

      expect(graph.dependents_of('User')).to eq(['Signup'])
    end

    it 'invalidates the memoized serialization' do
      graph.to_h
      graph.remove('Signup')

      expect(graph.to_h[:nodes]).not_to have_key('Signup')
    end
  end

  describe '#dependents_detail' do
    it 'reports the dependent type alongside the identifier' do
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(
        make_unit(type: :service, identifier: 'Signup', dependencies: [{ target: 'User', via: :code_reference }])
      )

      expect(graph.dependents_detail('User')).to eq([{ type: :service, identifier: 'Signup', via: :code_reference }])
    end

    it 'preserves multiplicity when one unit references a target twice' do
      graph.register(make_unit(type: :model, identifier: 'User'))
      graph.register(
        make_unit(
          type: :model, identifier: 'Order',
          dependencies: [{ target: 'User', via: :belongs_to }, { target: 'User', via: :code_reference }]
        )
      )

      expect(graph.dependents_detail('User').size).to eq(2)
    end

    it 'ignores dependents that are not registered nodes' do
      expect(graph.dependents_detail('Nobody')).to be_empty
    end

    it 'lists dependents in canonical order, whatever order the units registered in' do
      units = [
        make_unit(type: :model, identifier: 'Ledger'),
        make_unit(type: :service, identifier: 'Shipment', dependencies: [{ target: 'Ledger', via: :code_reference }]),
        make_unit(type: :job, identifier: 'Audit', dependencies: [{ target: 'Ledger', via: :code_reference }]),
        make_unit(type: :model, identifier: 'Widget', dependencies: [{ target: 'Ledger', via: :belongs_to }])
      ]
      forward = described_class.new.tap { |built| units.each { |unit| built.register(unit) } }
      backward = described_class.new.tap { |built| units.reverse_each { |unit| built.register(unit) } }

      expect(forward.dependents_detail('Ledger')).to eq(
        [{ type: :job, identifier: 'Audit', via: :code_reference },
         { type: :service, identifier: 'Shipment', via: :code_reference },
         { type: :model, identifier: 'Widget', via: :belongs_to }]
      )
      expect(backward.dependents_detail('Ledger')).to eq(forward.dependents_detail('Ledger'))
      expect(JSON.generate(backward.to_h)).to eq(JSON.generate(forward.to_h))
    end
  end

  # #166 — the index has to be readable off the machine that wrote it. Extraction
  # in a container writes /app/...; a host reading the volume mount sees a
  # different absolute prefix, so absolute paths in the artifact made the graph's
  # path index resolve to nothing there.
  describe 'path portability (#166)' do
    let(:root) { '/srv/app' }

    before { stub_const('Rails', double('Rails', root: Pathname.new(root))) }

    def graph_with_unit(file_path)
      unit = Woods::ExtractedUnit.new(type: :model, identifier: 'User', file_path: file_path)
      described_class.new.tap { |g| g.register(unit) }
    end

    it 'persists node file_path relative to the root' do
      data = graph_with_unit("#{root}/app/models/user.rb").to_h

      expect(data[:nodes]['User'][:file_path]).to eq('app/models/user.rb')
    end

    it 'persists file_map keys relative to the root' do
      data = graph_with_unit("#{root}/app/models/user.rb").to_h

      expect(data[:file_map].keys).to eq(['app/models/user.rb'])
    end

    it 'keeps absolute paths in memory, which is what File.exist? callers need' do
      graph = graph_with_unit("#{root}/app/models/user.rb")

      expect(graph.node('User')[:file_path]).to eq("#{root}/app/models/user.rb")
      expect(graph.identifiers_for_path("#{root}/app/models/user.rb")).to eq(['User'])
    end

    it 'leaves out-of-tree paths alone' do
      data = graph_with_unit('/gems/activerecord/lib/base.rb').to_h

      expect(data[:nodes]['User'][:file_path]).to eq('/gems/activerecord/lib/base.rb')
    end

    it 'round-trips back to absolute paths' do
      original = graph_with_unit("#{root}/app/models/user.rb")
      restored = described_class.from_h(JSON.parse(JSON.generate(original.to_h)))

      expect(restored.node('User')[:file_path]).to eq("#{root}/app/models/user.rb")
      expect(restored.identifiers_for_path("#{root}/app/models/user.rb")).to eq(['User'])
    end

    # The whole point: a graph this version writes under one prefix resolves
    # under another. Extraction in a container, Index Server on the host.
    it 'resolves a graph written under one root against a different one' do
      written_in_container = JSON.parse(
        JSON.generate(graph_with_unit("#{root}/app/models/user.rb").to_h)
      )

      stub_const('Rails', double('Rails', root: Pathname.new('/host/checkout')))
      rehydrated = described_class.from_h(written_in_container)

      expect(rehydrated.identifiers_for_path('/host/checkout/app/models/user.rb')).to eq(['User'])
      expect(rehydrated.node('User')[:file_path]).to eq('/host/checkout/app/models/user.rb')
    end

    # Stated limitation rather than a gap: a graph written *before* #166 holds
    # absolute paths, and there is no way to know which prefix was that machine's
    # root, so it cannot be re-pointed. It loads and works in place — which is
    # what keeps it from needing a re-index — and becomes portable the next time
    # a full extraction rewrites it.
    it 'cannot re-point a pre-migration graph at a different root' do
      pre_migration = {
        'nodes' => { 'User' => { 'type' => 'model', 'file_path' => '/app/app/models/user.rb' } },
        'file_map' => { '/app/app/models/user.rb' => ['User'] }
      }

      stub_const('Rails', double('Rails', root: Pathname.new('/host/checkout')))
      restored = described_class.from_h(pre_migration)

      expect(restored.identifiers_for_path('/app/app/models/user.rb')).to eq(['User'])
      expect(restored.identifiers_for_path('/host/checkout/app/models/user.rb')).to be_empty
    end

    # A pre-#166 graph is already absolute; absolutizing must be idempotent so it
    # loads without a re-index, the way normalize_edges/normalize_file_map do.
    it 'loads a pre-migration absolute-keyed graph unchanged' do
      restored = described_class.from_h(
        'nodes' => { 'User' => { 'type' => 'model', 'file_path' => "#{root}/app/models/user.rb" } },
        'file_map' => { "#{root}/app/models/user.rb" => ['User'] }
      )

      expect(restored.identifiers_for_path("#{root}/app/models/user.rb")).to eq(['User'])
    end

    it 'keeps file_map values as Sets so unregister can delete from them' do
      graph = graph_with_unit("#{root}/app/models/user.rb")
      restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))

      expect { restored.unregister('User') }.not_to raise_error
      expect(restored.identifiers_for_path("#{root}/app/models/user.rb")).to be_empty
    end
  end

  # Two units of different types can share one identifier — a Scenic view
  # `reports` and a factory `reports`. The index has always written them to
  # two files (`database_view/reports.json`, `factory/reports.json`); the
  # graph now holds them as two nodes under one identifier rather than
  # letting the second registration unregister the first's side effects.
  describe 'identifier collision across types' do
    it "keeps both units' nodes, edges, file_map entries, and type-index entries" do
      view = make_unit(
        type: :database_view, identifier: 'reports', file_path: '/db/views/reports.sql',
        dependencies: [{ type: :model, target: 'Order', via: :code_reference }]
      )
      factory = make_unit(
        type: :factory, identifier: 'reports', file_path: '/spec/factories/reports.rb',
        dependencies: [{ type: :model, target: 'Report', via: :code_reference }]
      )

      graph.register(view)
      graph.register(factory)

      expect(graph.units_of_type(:database_view)).to include('reports')
      expect(graph.units_of_type(:factory)).to include('reports')
      expect(graph.identifiers_for_path('/db/views/reports.sql')).to include('reports')
      expect(graph.identifiers_for_path('/spec/factories/reports.rb')).to include('reports')
      expect(graph.dependencies_of('reports')).to include('Order')
    end

    it 'answers each colliding unit separately when the type is named' do
      graph.register(colliding_view)
      graph.register(colliding_factory)

      expect(graph.node('reports', type: :database_view)[:file_path]).to eq('/db/views/reports.sql')
      expect(graph.node('reports', type: :factory)[:file_path]).to eq('/spec/factories/reports.rb')
      expect(graph.dependencies_of('reports', type: :database_view)).to eq(['Order'])
      expect(graph.dependencies_of('reports', type: :factory)).to eq(['Report'])
    end

    it 'reports every registered type, sorted' do
      graph.register(colliding_view)
      graph.register(colliding_factory)

      expect(graph.node_types('reports')).to eq(%i[database_view factory])
    end

    it 'attributes each path to the type that registered it' do
      graph.register(colliding_view)
      graph.register(colliding_factory)

      expect(graph.units_for_path('/db/views/reports.sql')).to eq([['reports', :database_view]])
      expect(graph.units_for_path('/spec/factories/reports.rb')).to eq([['reports', :factory]])
    end

    it 'removes only the named type, leaving the other unit whole' do
      graph.register(colliding_view)
      graph.register(colliding_factory)

      graph.remove('reports', type: :database_view)

      expect(graph.node_types('reports')).to eq([:factory])
      expect(graph.units_of_type(:database_view)).to be_empty
      expect(graph.units_of_type(:factory)).to include('reports')
      expect(graph.identifiers_for_path('/db/views/reports.sql')).to be_empty
      expect(graph.dependencies_of('reports')).to eq(['Report'])
    end

    it 'keeps a shared dependent registered while either type still points at it' do
      graph.register(make_unit(type: :database_view, identifier: 'reports',
                               file_path: '/db/views/reports.sql',
                               dependencies: [{ type: :model, target: 'Order', via: :code_reference }]))
      graph.register(make_unit(type: :factory, identifier: 'reports',
                               file_path: '/spec/factories/reports.rb',
                               dependencies: [{ type: :model, target: 'Order', via: :code_reference }]))

      graph.remove('reports', type: :database_view)

      expect(graph.dependents_of('Order')).to include('reports')
    end
  end

  describe 'variant serialization' do
    let(:colliding_graph) do
      described_class.new.tap do |g|
        g.register(colliding_view)
        g.register(colliding_factory)
      end
    end

    it 'omits the variants key entirely when no identifier is shared across types' do
      graph.register(make_unit(type: :model, identifier: 'User'))

      expect(graph.to_h).not_to have_key(:variants)
    end

    it 'serializes the sorted-first type as the primary node' do
      expect(colliding_graph.to_h[:nodes]['reports'][:type]).to eq(:database_view)
    end

    it 'carries every non-primary node in variants with its own edges' do
      variants = colliding_graph.to_h[:variants]

      expect(variants.size).to eq(1)
      expect(variants.first).to include(
        identifier: 'reports',
        type: :factory,
        file_path: '/spec/factories/reports.rb',
        edges: [{ target: 'Report', via: :code_reference }]
      )
    end

    it 'counts units rather than identifiers in stats' do
      expect(colliding_graph.to_h[:stats][:node_count]).to eq(2)
      expect(colliding_graph.to_h[:stats][:edge_count]).to eq(2)
    end

    it 'round-trips both units through JSON' do
      restored = described_class.from_h(JSON.parse(JSON.generate(colliding_graph.to_h)))

      expect(restored.node_types('reports')).to eq(%i[database_view factory])
      expect(restored.node('reports', type: :factory)[:file_path]).to eq('/spec/factories/reports.rb')
      expect(restored.dependencies_of('reports', type: :database_view)).to eq(['Order'])
      expect(restored.dependencies_of('reports', type: :factory)).to eq(['Report'])
      expect(restored.units_of_type(:database_view)).to include('reports')
      expect(restored.units_of_type(:factory)).to include('reports')
    end

    it 'loads a graph persisted before variants existed without conversion' do
      legacy = {
        'nodes' => { 'User' => { 'type' => 'model', 'file_path' => 'app/models/user.rb' } },
        'edges' => { 'User' => [{ 'target' => 'Account', 'via' => 'belongs_to' }] },
        'reverse' => { 'Account' => ['User'] },
        'file_map' => { 'app/models/user.rb' => ['User'] },
        'type_index' => { 'model' => ['User'] }
      }

      restored = described_class.from_h(legacy)

      expect(restored.node('User')[:type]).to eq(:model)
      expect(restored.node_types('User')).to eq([:model])
      expect(restored.dependencies_of('User')).to eq(['Account'])
      expect(restored.dependents_of('Account')).to eq(['User'])
      expect(restored.to_h).not_to have_key(:variants)
    end
  end

  describe 'node attributes' do
    def unit_with_metadata(type:, identifier:, metadata:, dependencies: [])
      unit = make_unit(type: type, identifier: identifier, dependencies: dependencies)
      unit.metadata = metadata
      unit
    end

    it 'records database, table, foreign key tables, and package from unit metadata' do
      graph.register(unit_with_metadata(
                       type: :model, identifier: 'Invoice',
                       metadata: {
                         table_name: 'invoices', database: :billing, package: 'packs/billing',
                         foreign_keys: [{ column: 'plan_id', to_table: 'plans' },
                                        { column: 'account_id', to_table: 'accounts' }]
                       }
                     ))

      node = graph.to_h[:nodes]['Invoice']
      expect(node).to include(database: 'billing', table: 'invoices', package: 'packs/billing',
                              foreign_key_tables: %w[accounts plans])
    end

    it 'records the container kind from metadata[:container] (W-9)' do
      graph.register(unit_with_metadata(type: :job, identifier: 'SendJob',
                                        metadata: { container: { kind: 'jobs', queue: 'mailers' } }))

      expect(graph.to_h[:nodes]['SendJob']).to include(container: 'jobs')
    end

    it 'adds no attribute keys when the metadata carries none' do
      graph.register(make_unit(type: :service, identifier: 'Checkout'))

      expect(graph.to_h[:nodes]['Checkout'].keys).to contain_exactly(:type, :file_path, :namespace)
    end

    it 'records table only for model units and enforce_dependencies only for package units' do
      graph.register(unit_with_metadata(type: :service, identifier: 'Reports',
                                        metadata: { table_name: 'reports', enforce_dependencies: true }))
      graph.register(unit_with_metadata(type: :package, identifier: 'packs/billing',
                                        metadata: { enforce_dependencies: 'strict' }))

      expect(graph.to_h[:nodes]['Reports'].keys).to contain_exactly(:type, :file_path, :namespace)
      expect(graph.to_h[:nodes]['packs/billing']).to include(enforce_dependencies: 'strict')
    end

    it 'records commit_count and change_frequency from git metadata' do
      graph.register(unit_with_metadata(type: :model, identifier: 'User',
                                        metadata: { git: { commit_count: 12, change_frequency: :hot } }))

      expect(graph.to_h[:nodes]['User']).to include(commit_count: 12, change_frequency: 'hot')
    end

    it 'summarises unresolved renders and the actions with facts, so readers skip the other units (#837)' do
      graph.register(unit_with_metadata(type: :controller, identifier: 'WidgetsController',
                                        metadata: { actions: %w[index show edit],
                                                    action_facts: { 'show' => {}, 'index' => {} },
                                                    unresolved_renders: [{ name: 'Ghost', reason: 'no_component' },
                                                                         { name: 'Shade', reason: 'no_component' }] }))
      graph.register(unit_with_metadata(type: :component, identifier: 'BadgeComponent',
                                        metadata: { unresolved_renders: [] }))
      graph.register(unit_with_metadata(type: :mailer, identifier: 'WidgetMailer',
                                        metadata: { action_facts: { 'shipped' => {} } }))

      nodes = graph.to_h[:nodes]
      expect(nodes['WidgetsController']).to include(unresolved_render_count: 2, fact_actions: %w[index show])
      expect(nodes['BadgeComponent'].keys).not_to include(:unresolved_render_count, :fact_actions)
      expect(nodes['WidgetMailer']).to include(fact_actions: %w[shipped])
      expect(graph.to_h[:node_facts]).to eq(%w[fact_actions unresolved_render_count])
      restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))
      expect(JSON.generate(restored.to_h)).to eq(JSON.generate(graph.to_h))
    end

    it 'records lines and loc from the source size, and nothing without one (#810)' do
      graph.register(unit_with_metadata(type: :model, identifier: 'User',
                                        metadata: { source_size: { lines: 40, loc: 31 } }))
      graph.register(unit_with_metadata(type: :service, identifier: 'Pay',
                                        metadata: { 'source_size' => { 'lines' => 3, 'loc' => 2 } }))
      graph.register(unit_with_metadata(type: :route, identifier: 'GET /', metadata: {}))

      expect(graph.to_h[:nodes]['User']).to include(lines: 40, loc: 31)
      expect(graph.to_h[:nodes]['Pay']).to include(lines: 3, loc: 2)
      expect(graph.to_h[:nodes]['GET /'].keys).not_to include(:lines, :loc)
      restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))
      expect(restored.to_h[:nodes]['User']).to include(lines: 40, loc: 31)
    end

    it 'round-trips node attributes through JSON' do
      graph.register(unit_with_metadata(type: :model, identifier: 'Invoice',
                                        metadata: { table_name: 'invoices', database: 'billing',
                                                    git: { commit_count: 3, change_frequency: 'stable' } }))

      restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))

      expect(restored.to_h[:nodes]['Invoice']).to include(
        database: 'billing', table: 'invoices', commit_count: 3, change_frequency: 'stable'
      )
    end

    it 'round-trips variant node attributes through JSON' do
      view = unit_with_metadata(type: :database_view, identifier: 'reports',
                                metadata: { database: 'analytics' })
      factory = unit_with_metadata(type: :factory, identifier: 'reports', metadata: { package: 'packs/qa' })
      graph.register(view)
      graph.register(factory)

      restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))

      expect(restored.node('reports', type: :database_view)).to include(database: 'analytics')
      expect(restored.node('reports', type: :factory)).to include(package: 'packs/qa')
    end

    describe '#annotate' do
      it 'adds attributes to an existing node' do
        graph.register(make_unit(type: :model, identifier: 'User'))

        node = graph.annotate('User', type: :model, commit_count: '12', change_frequency: :hot)

        expect(node).to include(commit_count: 12, change_frequency: 'hot')
        expect(graph.to_h[:nodes]['User']).to include(commit_count: 12, change_frequency: 'hot')
      end

      it 'removes an attribute when the value is nil' do
        graph.register(unit_with_metadata(type: :model, identifier: 'User', metadata: { package: 'packs/a' }))

        graph.annotate('User', type: :model, package: nil)

        expect(graph.to_h[:nodes]['User']).not_to have_key(:package)
      end

      it 'returns nil for a node that is not registered' do
        expect(graph.annotate('Ghost', type: :model, commit_count: 1)).to be_nil
      end

      it 'rejects an unknown attribute key' do
        graph.register(make_unit(type: :model, identifier: 'User'))

        expect { graph.annotate('User', type: :model, colour: 'red') }.to raise_error(ArgumentError, /colour/)
      end
    end
  end

  describe 'edge attributes' do
    it 'keeps through and disable_joins on the edge record' do
      graph.register(make_unit(type: :model, identifier: 'Order', dependencies: [
                                 { type: :model, target: 'Invoice', via: :has_many, through: :subscriptions,
                                   disable_joins: true }
                               ]))

      expect(graph.to_h[:edges]['Order']).to eq([
                                                  { target: 'Invoice', via: :has_many, through: 'subscriptions',
                                                    disable_joins: true }
                                                ])
    end

    it 'omits edge attribute keys when the dependency has none' do
      graph.register(make_unit(type: :model, identifier: 'Order',
                               dependencies: [
                                 { type: :model, target: 'User', via: :belongs_to, disable_joins: false }
                               ]))

      expect(graph.to_h[:edges]['Order']).to eq([{ target: 'User', via: :belongs_to }])
    end

    it 'round-trips edge attributes through JSON' do
      graph.register(make_unit(type: :model, identifier: 'Order', dependencies: [
                                 { type: :model, target: 'Invoice', via: :has_many, through: 'subscriptions',
                                   disable_joins: true }
                               ]))

      restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))

      expect(restored.edge_records('Order')).to eq([
                                                     { target: 'Invoice', via: :has_many, through: 'subscriptions',
                                                       disable_joins: true }
                                                   ])
    end

    context 'when an enqueue edge names the methods it is reached through' do
      def enqueuing_graph(through)
        attributes = through ? { through: through } : {}
        described_class.new.tap do |built|
          built.register(make_unit(type: :job, identifier: 'RefundJob'))
          built.register(make_unit(type: :model, identifier: 'Ledger', dependencies: [
                                     { type: :job, target: 'RefundJob', via: :code_reference },
                                     { type: :job, target: 'RefundJob', via: :job_enqueue }.merge(attributes)
                                   ]))
        end
      end

      let(:plain) { enqueuing_graph(nil) }
      let(:annotated) { enqueuing_graph('capture!, refund!') }

      it 'answers dependents and dependencies exactly as without it' do
        expect(annotated.dependents_of('RefundJob')).to eq(plain.dependents_of('RefundJob'))
        expect(annotated.dependents_of('RefundJob', via: :job_enqueue))
          .to eq(plain.dependents_of('RefundJob', via: :job_enqueue))
        expect(annotated.dependents_detail('RefundJob')).to eq(plain.dependents_detail('RefundJob'))
        expect(annotated.dependencies_of('Ledger')).to eq(plain.dependencies_of('Ledger'))
        expect(annotated.to_h[:reverse]).to eq(plain.to_h[:reverse])
        expect(annotated.pagerank).to eq(plain.pagerank)
      end

      it 'keeps the edge count and carries the methods on the edge record' do
        expect(annotated.edge_records('Ledger')).to eq([
                                                         { target: 'RefundJob', via: :code_reference },
                                                         { target: 'RefundJob', via: :job_enqueue,
                                                           through: 'capture!, refund!' }
                                                       ])
        expect(plain.edge_records('Ledger').size).to eq(2)
      end

      it 'round-trips the methods through JSON' do
        restored = described_class.from_h(JSON.parse(JSON.generate(annotated.to_h)))

        expect(restored.edge_records('Ledger')).to eq(annotated.edge_records('Ledger'))
        expect(restored.dependents_of('RefundJob', via: :job_enqueue)).to eq(['Ledger'])
      end
    end

    it 'keeps through_db on the edge record' do
      graph.register(make_unit(type: :model, identifier: 'Invoice', dependencies: [
                                 { type: :model, target: 'Account', via: :has_many, through: 'subscriptions',
                                   through_db: 'analytics' }
                               ]))

      expect(graph.to_h[:edges]['Invoice']).to eq([
                                                    { target: 'Account', via: :has_many, through: 'subscriptions',
                                                      through_db: 'analytics' }
                                                  ])
    end

    it 'omits through_db when the dependency has none' do
      graph.register(make_unit(type: :model, identifier: 'Order', dependencies: [
                                 { type: :model, target: 'Invoice', via: :has_many, through: 'subscriptions' }
                               ]))

      expect(graph.to_h[:edges]['Order']).to eq([{ target: 'Invoice', via: :has_many, through: 'subscriptions' }])
    end

    it 'round-trips through_db through JSON' do
      graph.register(make_unit(type: :model, identifier: 'Invoice', dependencies: [
                                 { type: :model, target: 'Account', via: :has_many, through: 'subscriptions',
                                   through_db: 'analytics' }
                               ]))

      restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))

      expect(restored.edge_records('Invoice')).to eq([
                                                       { target: 'Account', via: :has_many,
                                                         through: 'subscriptions', through_db: 'analytics' }
                                                     ])
    end

    it 'returns copies from #edge_records' do
      graph.register(make_unit(type: :model, identifier: 'Order',
                               dependencies: [{ type: :model, target: 'User', via: :belongs_to }]))

      graph.edge_records('Order').first[:target] = 'Mutated'

      expect(graph.dependencies_of('Order')).to eq(['User'])
    end

    describe 'route_dispatch target_member resolution (WDS-271)' do
      def unit_with_metadata(type:, identifier:, metadata: {}, dependencies: [])
        unit = make_unit(type: type, identifier: identifier, dependencies: dependencies)
        unit.metadata = metadata
        unit
      end

      def route_unit(identifier, controller, action)
        unit_with_metadata(
          type: :route,
          identifier: identifier,
          metadata: { controller: controller.underscore.delete_suffix('_controller'), action: action },
          dependencies: [{ type: :controller, target: controller, via: :route_dispatch,
                           target_member: { kind: 'action', name: action } }]
        )
      end

      def posts_controller(action_sources: nil, actions: nil, inherited_gem_actions: nil, action_missing: nil)
        sources = action_sources || {
          'index' => { owner: 'PostsController', defined_in: 'PostsController',
                       file: 'app/controllers/posts_controller.rb', line: 6, column: 2 },
          'create' => { owner: 'PostsController', defined_in: 'PostsController',
                        file: 'app/controllers/posts_controller.rb', line: 14, column: 2 },
          'health' => { owner: 'ApplicationController', defined_in: 'ApplicationController',
                        file: 'app/controllers/application_controller.rb', line: 4, column: 2 },
          'publish' => { owner: 'Publishable', defined_in: 'Publishable',
                         file: 'app/controllers/concerns/publishable.rb', line: 3, column: 2 }
        }
        meta = { actions: actions || sources.keys.sort, action_sources: sources }
        meta[:inherited_gem_actions] = inherited_gem_actions if inherited_gem_actions
        meta[:action_missing] = true if action_missing
        unit_with_metadata(type: :controller, identifier: 'PostsController', metadata: meta)
      end

      it 'resolves own, inherited, and concern-defined actions from generation-bound controller records' do
        graph.register(route_unit('GET /posts', 'PostsController', 'index'))
        graph.register(route_unit('POST /posts', 'PostsController', 'create'))
        graph.register(route_unit('GET /posts/health', 'PostsController', 'health'))
        graph.register(route_unit('POST /posts/:id/publish', 'PostsController', 'publish'))
        graph.register(posts_controller)

        expect(graph.edge_records('GET /posts').first[:target_member]).to eq(
          kind: 'action', name: 'index', resolution: 'resolved', owner: 'PostsController',
          defined_in: 'PostsController', file: 'app/controllers/posts_controller.rb', line: 6, column: 2
        )
        expect(graph.edge_records('POST /posts').first[:target_member]).to include(
          kind: 'action', name: 'create', resolution: 'resolved', owner: 'PostsController', line: 14
        )
        expect(graph.edge_records('GET /posts/health').first[:target_member]).to eq(
          kind: 'action', name: 'health', resolution: 'resolved', owner: 'ApplicationController',
          defined_in: 'ApplicationController', file: 'app/controllers/application_controller.rb', line: 4, column: 2
        )
        expect(graph.edge_records('POST /posts/:id/publish').first[:target_member]).to eq(
          kind: 'action', name: 'publish', resolution: 'resolved', owner: 'Publishable',
          defined_in: 'Publishable', file: 'app/controllers/concerns/publishable.rb', line: 3, column: 2
        )
      end

      it 'round-trips through JSON identically regardless of registration order and preserves graph reach' do
        units = [route_unit('GET /posts', 'PostsController', 'index'),
                 route_unit('POST /posts', 'PostsController', 'create'),
                 posts_controller]
        forward = described_class.new.tap { |g| units.each { |u| g.register(u) } }
        reverse = described_class.new.tap { |g| units.reverse_each { |u| g.register(u) } }
        restored = described_class.from_h(JSON.parse(JSON.generate(forward.to_h)))

        expect(JSON.generate(forward.to_h)).to eq(JSON.generate(reverse.to_h))
        expect(JSON.generate(restored.to_h)).to eq(JSON.generate(forward.to_h))
        expect(restored.dependents_of('PostsController', via: :route_dispatch))
          .to contain_exactly('GET /posts', 'POST /posts')
        expect(restored.dependents_detail('PostsController').map { |d| [d[:identifier], d.dig(:target_member, :name)] })
          .to eq([['GET /posts', 'index'], ['POST /posts', 'create']])
        expect(restored.to_h[:reverse_via]['PostsController'].map { |r| r.dig(:target_member, :name) })
          .to eq(%w[index create])
      end

      it 'updates carried route edges immediately when the controller is re-registered without re-extracting routes' do
        graph.register(route_unit('GET /posts', 'PostsController', 'index'))
        graph.register(posts_controller)
        restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))

        # Controller edit moves `index` into a concern on a new line
        moved = posts_controller(
          action_sources: {
            'index' => { owner: 'PostListing', defined_in: 'PostListing',
                         file: 'app/controllers/concerns/post_listing.rb', line: 12, column: 4 }
          }
        )
        restored.register(moved)

        expect(restored.edge_records('GET /posts').first[:target_member]).to eq(
          kind: 'action', name: 'index', resolution: 'resolved', owner: 'PostListing',
          defined_in: 'PostListing', file: 'app/controllers/concerns/post_listing.rb', line: 12, column: 4
        )

        # Controller edit deletes `index` altogether
        restored.register(posts_controller(action_sources: {}, actions: []))

        expect(restored.edge_records('GET /posts').first[:target_member]).to eq(
          kind: 'action', name: 'index', resolution: 'missing_action'
        )
      end

      it 'distinguishes gem-inherited, implicit-render, dynamic, missing, unresolved, and non-controller targets' do
        graph.register(posts_controller(
                         action_sources: {}, actions: [],
                         inherited_gem_actions: { 'devise_new' => { owner: 'Devise::SessionsController' } }
                       ))
        graph.register(unit_with_metadata(type: :controller, identifier: 'DynamicController',
                                          metadata: { actions: [], action_missing: true }))
        graph.register(make_unit(type: :controller, identifier: 'BareController'))
        graph.register(make_unit(type: :view_template, identifier: 'posts/about.html.erb',
                                 dependencies: [{ type: :controller, target: 'PostsController', via: :view_render }]))
        graph.register(route_unit('GET /devise', 'PostsController', 'devise_new'))
        graph.register(route_unit('GET /about', 'PostsController', 'about'))
        graph.register(route_unit('GET /missing', 'PostsController', 'missing'))
        graph.register(route_unit('GET /dyn', 'DynamicController', 'anything'))
        graph.register(route_unit('GET /bare', 'BareController', 'show'))
        graph.register(route_unit('GET /ghost', 'GhostController', 'index'))
        graph.register(make_unit(type: :route, identifier: 'ANY /ledger (mount)',
                                 dependencies: [{ type: :engine, target: 'Ledger::Engine', via: :mount }]))

        expect(graph.edge_records('GET /devise').first[:target_member]).to eq(
          kind: 'action', name: 'devise_new', resolution: 'inherited_gem_action', owner: 'Devise::SessionsController'
        )
        expect(graph.edge_records('GET /about').first[:target_member]).to eq(
          kind: 'action', name: 'about', resolution: 'implicit_render'
        )
        expect(graph.edge_records('GET /missing').first[:target_member]).to eq(
          kind: 'action', name: 'missing', resolution: 'missing_action'
        )
        expect(graph.edge_records('GET /dyn').first[:target_member]).to eq(
          kind: 'action', name: 'anything', resolution: 'dynamic_action'
        )
        expect(graph.edge_records('GET /bare').first[:target_member]).to eq(
          kind: 'action', name: 'show', resolution: 'unresolved'
        )
        expect(graph.edge_records('GET /ghost').first[:target_member]).to eq(
          kind: 'action', name: 'index', resolution: 'unresolved_controller'
        )
        expect(graph.edge_records('ANY /ledger (mount)').first).not_to have_key(:target_member)
      end

      it 'reads action inventories and dynamic dispatch from string-keyed metadata' do
        graph.register(unit_with_metadata(type: :controller, identifier: 'PostsController',
                                          metadata: { 'actions' => ['index'], 'action_missing' => true }))
        graph.register(route_unit('GET /posts', 'PostsController', 'index'))
        graph.register(route_unit('GET /other', 'PostsController', 'other'))

        expect(graph.edge_records('GET /posts').first.dig(:target_member, :resolution)).to eq('resolved')
        expect(graph.edge_records('GET /other').first.dig(:target_member, :resolution)).to eq('dynamic_action')
      end

      it 'prefers dynamic_action over implicit_render when action_missing and a template both match' do
        direct = Woods::RouteDispatchTarget.resolve(
          { kind: 'action', name: 'preview' },
          controller_node: { actions: [], action_missing: true },
          template_actions: -> { ['preview'] }
        )
        expect(direct).to eq(kind: 'action', name: 'preview', resolution: 'dynamic_action')

        graph.register(unit_with_metadata(type: :controller, identifier: 'DynamicController',
                                          metadata: { actions: [], action_missing: true }))
        graph.register(make_unit(type: :view_template, identifier: 'dynamic/preview.html.erb',
                                 dependencies: [{ type: :controller, target: 'DynamicController', via: :view_render }]))
        graph.register(route_unit('GET /dyn/preview', 'DynamicController', 'preview'))

        expect(graph.edge_records('GET /dyn/preview').first[:target_member]).to eq(
          kind: 'action', name: 'preview', resolution: 'dynamic_action'
        )

        restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))
        expect(restored.edge_records('GET /dyn/preview').first[:target_member]).to eq(
          kind: 'action', name: 'preview', resolution: 'dynamic_action'
        )

        # Removing action_missing on re-registration falls through to the matching template
        restored.register(unit_with_metadata(type: :controller, identifier: 'DynamicController',
                                             metadata: { actions: [] }))
        expect(restored.edge_records('GET /dyn/preview').first[:target_member]).to eq(
          kind: 'action', name: 'preview', resolution: 'implicit_render'
        )
      end

      it 'handles colliding types sharing an identifier without confusing non-controller units' do
        graph.register(make_unit(type: :service, identifier: 'OrdersController'))
        graph.register(route_unit('GET /orders', 'OrdersController', 'index'))

        expect(graph.edge_records('GET /orders').first[:target_member]).to eq(
          kind: 'action', name: 'index', resolution: 'unresolved_controller'
        )

        # Adding a colliding :controller variant resolves against the :controller node
        controller_variant = unit_with_metadata(
          type: :controller,
          identifier: 'OrdersController',
          metadata: {
            actions: ['index'],
            action_sources: { 'index' => { owner: 'OrdersController', defined_in: 'OrdersController',
                                           file: 'app/controllers/orders_controller.rb', line: 3 } }
          }
        )
        graph.register(controller_variant)
        restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))

        expect(restored.edge_records('GET /orders').first[:target_member]).to eq(
          kind: 'action', name: 'index', resolution: 'resolved', owner: 'OrdersController',
          defined_in: 'OrdersController', file: 'app/controllers/orders_controller.rb', line: 3
        )
        expect(restored.to_h[:variants].map { |v| [v[:identifier], v[:type]] })
          .to eq([['OrdersController', :service]])
      end

      it 'preserves variant route edges with target_member through serialization and reload' do
        graph.register(posts_controller)
        graph.register(make_unit(type: :doc, identifier: 'GET /posts'))
        graph.register(route_unit('GET /posts', 'PostsController', 'index'))

        restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))
        variant = restored.to_h[:variants].find { |v| v[:identifier] == 'GET /posts' && v[:type] == :route }

        expect(variant[:edges].first[:target_member]).to include(
          kind: 'action', name: 'index', resolution: 'resolved', owner: 'PostsController'
        )
        expect(restored.to_h[:reverse_via]['PostsController'].first[:target_member]).to include(
          kind: 'action', name: 'index', resolution: 'resolved', owner: 'PostsController'
        )
      end

      it 'detaches target_member copies from the live graph' do
        graph.register(posts_controller)
        graph.register(route_unit('GET /posts', 'PostsController', 'index'))

        graph.edge_records('GET /posts').first[:target_member][:name] = 'mutated'
        graph.to_h[:edges]['GET /posts'].first[:target_member][:owner] << '_mutated'

        expect(graph.edge_records('GET /posts').first[:target_member]).to include(
          name: 'index', owner: 'PostsController'
        )
      end

      it 'detaches target_member strings after JSON restoration so in-place mutations cannot corrupt the graph' do
        graph.register(posts_controller)
        graph.register(route_unit('GET /posts', 'PostsController', 'index'))
        restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))
        before_json = JSON.generate(restored.to_h)
        expected = {
          kind: 'action', name: 'index', resolution: 'resolved', owner: 'PostsController',
          defined_in: 'PostsController', file: 'app/controllers/posts_controller.rb', line: 6, column: 2
        }

        member = restored.edge_records('GET /posts').first[:target_member]
        member[:kind] << '_mutated'
        member[:name] << '_mutated'
        member[:resolution].replace('mutated')
        member[:owner] << '_mutated'
        member[:defined_in].replace('Mutated')
        member[:file] << '.mutated'

        detail_member = restored.dependents_detail('PostsController').first[:target_member]
        detail_member[:name].replace('mutated')
        detail_member[:owner] << '_mutated'
        detail_member[:defined_in] << '_mutated'
        detail_member[:file].replace('mutated.rb')

        expect(restored.edge_records('GET /posts').first[:target_member]).to eq(expected)
        expect(restored.dependents_detail('PostsController').first[:target_member]).to eq(expected)
        expect(JSON.generate(restored.to_h)).to eq(before_json)
      end

      it 'detaches inherited_gem_action target_member strings after JSON restoration' do
        graph.register(posts_controller(
                         action_sources: {}, actions: [],
                         inherited_gem_actions: { 'devise_new' => { owner: 'Devise::SessionsController' } }
                       ))
        graph.register(route_unit('GET /devise', 'PostsController', 'devise_new'))
        restored = described_class.from_h(JSON.parse(JSON.generate(graph.to_h)))
        before_json = JSON.generate(restored.to_h)
        expected = {
          kind: 'action', name: 'devise_new', resolution: 'inherited_gem_action',
          owner: 'Devise::SessionsController'
        }

        member = restored.edge_records('GET /devise').first[:target_member]
        member[:kind].replace('mutated')
        member[:name] << '_mutated'
        member[:resolution] << '_mutated'
        member[:owner].replace('Mutated::Controller')

        expect(restored.edge_records('GET /devise').first[:target_member]).to eq(expected)
        expect(JSON.generate(restored.to_h)).to eq(before_json)
      end
    end
  end

  # ── B-180: serialization is a pure function of graph content ────────────
  #
  # Verified on a 7k-unit host app: edit one model, run woods:incremental,
  # revert, run again. Every graph section was byte-identical except `reverse`
  # and `type_index`, whose members came back in a different order because
  # `to_h` emitted `Set#to_a`. The digest the extractor publishes as
  # `graph_sha` therefore changed after a no-op, so a consumer caching on it
  # redid its work.
  describe 'serialization determinism' do
    def determinism_units
      [
        make_unit(type: :model, identifier: 'User'),
        make_unit(type: :model, identifier: 'Account',
                  dependencies: [{ type: :model, target: 'User', via: :belongs_to }]),
        make_unit(type: :model, identifier: 'Order',
                  dependencies: [{ type: :model, target: 'User', via: :belongs_to },
                                 { type: :model, target: 'Account', via: :code_reference }]),
        make_unit(type: :service, identifier: 'Billing::Charge',
                  dependencies: [{ type: :model, target: 'Order', via: :code_reference },
                                 { type: :model, target: 'User', via: :code_reference }]),
        make_unit(type: :job, identifier: 'ChargeJob',
                  dependencies: [{ type: :service, target: 'Billing::Charge', via: :code_reference },
                                 { type: :model, target: 'User', via: :code_reference }])
      ]
    end

    def graph_from(units)
      described_class.new.tap { |g| units.each { |unit| g.register(unit) } }
    end

    it 'emits the same hash for two registration orders' do
      units = determinism_units

      expect(graph_from(units).to_h).to eq(graph_from(units.reverse).to_h)
    end

    it 'emits the same JSON bytes for two registration orders' do
      units = determinism_units

      expect(JSON.generate(graph_from(units).to_h))
        .to eq(JSON.generate(graph_from(units.reverse).to_h))
    end

    it 'sorts the members of reverse' do
      units = determinism_units

      expect(graph_from(units.reverse).to_h[:reverse]['User']).to eq(%w[Account ChargeJob Order Billing::Charge].sort)
    end

    it 'sorts the members of type_index' do
      units = determinism_units

      expect(graph_from(units.reverse).to_h[:type_index][:model]).to eq(%w[Account Order User])
    end

    it 'sorts the members of file_map' do
      shared = '/app/models/shared.rb'
      units = [make_unit(type: :model, identifier: 'Zebra', file_path: shared),
               make_unit(type: :model, identifier: 'Ant', file_path: shared)]

      expect(graph_from(units).to_h[:file_map][shared]).to eq(%w[Ant Zebra])
    end
  end
end
