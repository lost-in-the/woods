# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'woods/mcp/tool_response_renderer'
require 'woods/mcp/renderers/plain_renderer'

RSpec.describe Woods::MCP::Renderers::PlainRenderer do
  subject(:renderer) { described_class.new }

  describe '#render_lookup_member' do
    # An answer with candidates selects no definition, so the definitions
    # they override are not overridden by one "above".
    it 'says the candidates override a farther definition in an answer without a member' do
      data = { 'identifier' => 'ReportsController#render_pdf',
               'member_of' => { 'identifier' => 'ReportsController', 'type' => 'controller',
                                'file_path' => 'app/controllers/reports_controller.rb' },
               'statement' => 'ReportsController#render_pdf: Woods cannot tell which one Ruby calls.',
               'candidates' => [{ 'member' => { 'line' => 4, 'end_line' => 6, 'file_line' => 2, 'file_end_line' => 4 },
                                  'defined_in' => { 'identifier' => 'Exportable', 'file_path' => 'app/x.rb' } }],
               'other_definitions' => [{ 'line' => 9, 'end_line' => 11, 'unit' => 'ApplicationController' }] }

      text = renderer.render(:lookup_member, data)

      expect(text).to include('Also defined in the published source of ApplicationController, lines 9-11; ' \
                              'each of the candidates overrides it.')
      expect(text).not_to include('the definition above')
    end
  end

  describe '#render_lookup with file coordinates' do
    # A null file line is an answer: the line is not mapped to the file.
    it 'labels a line with no file line as not mapped and the published line as published' do
      metadata = { 'methods' => [{ 'name' => 'from_second', 'line' => 50, 'end_line' => 52, 'file_line' => nil,
                                   'file_end_line' => nil },
                                 { 'name' => 'activate', 'line' => 276, 'end_line' => 280, 'file_line' => 271,
                                   'file_end_line' => 275 }] }

      out = renderer.render(:lookup, { 'identifier' => 'Account', 'type' => 'model', 'metadata' => metadata })

      expect(out).to include('file line: not mapped, published source lines: 50-52, name: from_second')
      expect(out).to include('file lines: 271-275, published source lines: 276-280, name: activate')
    end
  end

  describe '#render_lookup' do
    it 'renders unit identifier and file' do
      out = renderer.render(:lookup, {
                              'identifier' => 'User',
                              'type' => 'model',
                              'file_path' => 'app/models/user.rb'
                            })
      expect(out).to include('User (model)')
      expect(out).to include('File: app/models/user.rb')
    end

    it 'renders the indexed ref when provided' do
      out = renderer.render(:lookup, {
                              'identifier' => 'User',
                              'type' => 'model',
                              'file_path' => 'app/models/user.rb'
                            }, indexed_ref: 'main@12345678')
      expect(out).to include('Indexed ref: main@12345678')
    end

    it 'renders the indexed ref on trace_flow when provided' do
      out = renderer.render(:trace_flow, { entry_point: 'PostsController#create', steps: [] },
                            indexed_ref: 'main@12345678')
      expect(out).to start_with("Indexed ref: main@12345678\n")
      expect(out).to include('entry_point: PostsController#create')
    end

    it 'marks a route no action answers and leaves the others as they are' do
      out = renderer.render(:lookup, {
                              'identifier' => 'ThingsController', 'type' => 'controller',
                              'metadata' => { 'routes' => { 'show' => 'GET /things/:id',
                                                            'destroy' => 'DELETE /things/:id' },
                                              'routes_without_action' => ['destroy'] }
                            })
      expect(out).to include('  routes: show=GET /things/:id, destroy (no action)=DELETE /things/:id')
      expect(out).to include("  routes_without_action:\n    - destroy")
    end

    it 'prints no metadata key that has nothing to say' do
      out = renderer.render(:lookup, {
                              'identifier' => 'ThingsController', 'type' => 'controller',
                              'metadata' => { 'routes' => { 'show' => 'GET /things/:id' },
                                              'routes_without_action' => [], 'empty_hash' => {} }
                            })
      expect(out).not_to include('routes_without_action:')
      expect(out).not_to include('empty_hash:')
      expect(out).to include('show=GET /things/:id')
    end

    it 'marks no route of a unit that carries no routes_without_action' do
      out = renderer.render(:lookup, {
                              'identifier' => 'ThingsController', 'type' => 'controller',
                              'metadata' => { 'routes' => { 'destroy' => 'DELETE /things/:id' } }
                            })
      expect(out).to include('  routes: destroy=DELETE /things/:id')
    end

    it 'returns a not-found message for non-hash input' do
      expect(renderer.render(:lookup, nil)).to eq('Unit not found')
      expect(renderer.render(:lookup, 'string input')).to eq('Unit not found')
    end

    it 'returns a not-found message for a hash without identifier' do
      expect(renderer.render(:lookup, { 'type' => 'model' })).to eq('Unit not found')
    end

    it 'includes source code when present' do
      out = renderer.render(:lookup, {
                              'identifier' => 'X',
                              'type' => 'service',
                              'source_code' => 'class X; end'
                            })
      expect(out).to include('class X; end')
    end

    it 'renders metadata hash values without crashing' do
      out = renderer.render(:lookup, {
                              'identifier' => 'User',
                              'type' => 'model',
                              'metadata' => { 'table_name' => 'users', 'columns' => %w[id email] }
                            })
      expect(out).to include('table_name: users')
      expect(out).to include('- id')
    end
  end

  describe '#render_search' do
    it 'renders query and result list' do
      data = {
        query: 'user',
        result_count: 2,
        results: [
          { identifier: 'User', type: 'model' },
          { identifier: 'UserMailer', type: 'mailer' }
        ]
      }
      out = renderer.render(:search, data)
      expect(out).to include('Search: "user" (2 results returned)')
      expect(out).to include('User (model)')
      expect(out).to include('UserMailer (mailer)')
    end

    it 'handles empty results' do
      data = { query: 'nothing', result_count: 0, results: [] }
      out = renderer.render(:search, data)
      expect(out).to include('Search: "nothing" (0 results returned)')
    end
  end

  describe '#render_dependencies' do
    it 'renders the label header with the root identifier' do
      out = renderer.render(:dependencies, {
                              root: 'Ghost',
                              nodes: {}
                            })
      expect(out).to include('Dependencies of Ghost')
    end

    it 'says an identifier is missing when found: false arrives under a symbol key' do
      out = renderer.render(:dependencies, { root: 'Ghost', found: false, nodes: {} })
      expect(out).to include("Identifier 'Ghost' not found in the index.")
    end

    it 'renders nodes tree structure' do
      out = renderer.render(:dependencies, {
                              root: 'User',
                              nodes: { 'User' => { depth: 0, deps: %w[Post] } }
                            })
      expect(out).to include('User')
      expect(out).to include('-> Post')
    end
  end

  describe '#render_default' do
    it 'handles hashes, arrays, and scalars' do
      expect(renderer.render(:unknown, { a: 1 })).to eq('a: 1')
      expect(renderer.render(:unknown, [1, 2])).to include('1').and include('2')
      expect(renderer.render(:unknown, 'hi')).to eq('hi')
    end
  end

  describe '#render_graph_analysis edge-shaped items (#280)' do
    it 'renders from, to, via, and the remaining keys on one line' do
      out = renderer.render(:graph_analysis, {
                              'volatile_dependencies' => [
                                { 'from' => 'Checkout', 'to' => 'PricingRules', 'via' => 'code_reference',
                                  'from_commits' => 5, 'to_commits' => 30, 'ratio' => 6.0, 'pagerank' => 0.1 }
                              ],
                              'stats' => {}
                            })

      expect(out).to include('VOLATILE DEPENDENCIES:')
      expect(out).to include('  Checkout -> PricingRules (code_reference): from_commits: 5, to_commits: 30, ' \
                             'ratio: 6.0, pagerank: 0.1')
    end

    it 'renders an Array detail value joined, not as Ruby array syntax' do
      fixture_path = File.expand_path('../../fixtures/woods/graph_analysis.json', __dir__)
      ambiguous = JSON.parse(File.read(fixture_path)).fetch('cross_database_edges')
                      .find { |edge| edge.key?('ambiguous_owners') }

      out = renderer.render(:graph_analysis, { 'cross_database_edges' => [ambiguous], 'stats' => {} })

      expect(out).to include('ambiguous_owners: Account, LegacyAccount')
      expect(out).not_to include('["Account"')
    end

    it 'renders a nil endpoint as (unresolved), not a blank bold pair' do
      out = renderer.render(:graph_analysis, {
                              'cross_database_edges' => [
                                { 'from' => 'Invoice', 'to' => nil, 'via' => 'foreign_key', 'kind' => 'x' }
                              ],
                              'stats' => {}
                            })

      expect(out).to include('  Invoice -> (unresolved) (foreign_key)')
      expect(out).not_to include('****')
    end

    it 'renders an unresolvable_routes entry as route, dispatch target and reason' do
      out = renderer.render(:graph_analysis, {
                              'unresolvable_routes' => [
                                { 'route' => 'DELETE /posts/:id', 'controller' => 'PostsController',
                                  'action' => 'destroy', 'reason' => 'missing_action' }
                              ],
                              'stats' => { 'unresolvable_route_count' => 1 }
                            })

      expect(out).to include('UNRESOLVABLE ROUTES:')
      expect(out).to include('  DELETE /posts/:id -> PostsController#destroy (missing_action)')
      expect(out).not_to include('dependents')
    end

    it 'renders an undeclared_package_edges entry generically, with no dedicated branch' do
      out = renderer.render(:graph_analysis, {
                              'undeclared_package_edges' => [
                                { 'from' => 'PostsController', 'from_type' => 'controller', 'to' => 'BillingService',
                                  'to_type' => 'service', 'via' => 'code_reference', 'from_package' => 'checkout',
                                  'to_package' => 'billing' }
                              ],
                              'stats' => { 'undeclared_package_edge_count' => 1 }
                            })

      expect(out).to include('UNDECLARED PACKAGE EDGES:')
      expect(out).to include('  PostsController -> BillingService (code_reference): from_type: controller, ' \
                             'to_type: service, from_package: checkout, to_package: billing')
    end

    it 'keeps existing sections byte-identical to the pre-#280 renderer (I13)' do
      old_shape = {
        'orphans' => ['PostsController'],
        'dead_ends' => ['Post'],
        'hubs' => [
          { 'identifier' => 'Post', 'type' => 'model', 'dependent_count' => 2,
            'dependents' => %w[Comment PostsController] },
          { 'identifier' => 'Comment', 'type' => 'model', 'dependent_count' => 0, 'dependents' => [] },
          { 'identifier' => 'PostsController', 'type' => 'controller', 'dependent_count' => 0, 'dependents' => [] }
        ],
        'cycles' => [], 'bridges' => [],
        'stats' => { 'orphan_count' => 1, 'dead_end_count' => 1, 'hub_count' => 3, 'cycle_count' => 0 }
      }

      # Captured by rendering this exact hash at 3498079 (task-10's base
      # commit), before cross_database_edges/volatile_dependencies existed.
      expected = <<~PLAIN.rstrip
        Graph Analysis
        #{'=' * 60}
          orphan_count: 1
          dead_end_count: 1
          hub_count: 3
          cycle_count: 0

        ORPHANS:
          PostsController

        DEAD ENDS:
          Post

        HUBS:
          Post (model) - 2 dependents
          Comment (model) - 0 dependents
          PostsController (controller) - 0 dependents
      PLAIN

      expect(renderer.render(:graph_analysis, old_shape)).to eq(expected)
    end
  end
end
