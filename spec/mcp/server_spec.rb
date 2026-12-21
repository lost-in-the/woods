# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'woods'
require 'woods/dependency_graph'
require 'woods/flow_document'
require 'woods/mcp/bootstrapper'
require 'woods/mcp/server'
# The verifying doubles below reference these constants directly, so the
# spec must load them itself — in the full suite other files load them
# first, which hides the dependency until this file runs standalone.
require 'woods/feedback/store'
require 'woods/operator/pipeline_guard'
require 'woods/operator/status_reporter'
require 'woods/session_tracer/file_store'
require 'woods/session_tracer/session_flow_assembler'

RSpec.describe Woods::MCP::Server do
  let(:fixture_dir) { File.expand_path('../fixtures/woods', __dir__) }
  let(:server) { described_class.build(index_dir: fixture_dir, response_format: :json) }

  # The pipeline tools lock the index they serve and write into it, so a server
  # wired with an operator gets a writable copy of the fixture rather than the
  # tracked one.
  let(:served_index_dir) do
    Dir.mktmpdir('woods-mcp-served').tap do |dir|
      FileUtils.cp_r(File.join(fixture_dir, '.'), dir)
      @served_index_dirs = [*@served_index_dirs, dir]
    end
  end

  after { Array(@served_index_dirs).each { |dir| FileUtils.rm_rf(dir) } }

  describe '.build' do
    it 'returns an MCP::Server' do
      expect(server).to be_a(MCP::Server)
    end

    it 'uses a private copy of the current MCP configuration' do
      global = MCP.configuration
      global.validate_tool_call_results = false
      global.validate_tool_call_arguments = false

      built = described_class.build(index_dir: fixture_dir, response_format: :json, warmup: false)
      configuration = built.configuration

      expect(configuration).not_to equal(global)
      expect(configuration.validate_tool_call_arguments?).to be(false)
      expect(configuration.validate_tool_call_results?).to be(true)
      expect(global.validate_tool_call_results?).to be(false)
    ensure
      global.validate_tool_call_arguments = true
      global.validate_tool_call_results = false
    end

    it 'does not change foreign servers or leak between Woods servers' do
      foreign_before = MCP::Server.new(name: 'before', version: '1')
      first = described_class.build(index_dir: fixture_dir, response_format: :json, warmup: false)
      second = described_class.build(index_dir: fixture_dir, response_format: :json, warmup: false)
      foreign_after = MCP::Server.new(name: 'after', version: '1')

      first.configuration.validate_tool_call_arguments = false

      expect(foreign_before.configuration.validate_tool_call_results?).to be(false)
      expect(foreign_after.configuration.validate_tool_call_results?).to be(false)
      expect(foreign_before.configuration).to equal(MCP.configuration)
      expect(foreign_after.configuration).to equal(MCP.configuration)
      expect(second.configuration.validate_tool_call_arguments?).to be(true)
      expect(first.configuration).not_to equal(second.configuration)
    end

    it 'registers 16 tools when no optional collaborators are wired' do
      # Without operator / feedback_store / snapshot_store / session_store /
      # notion config, the 16 collaborator-dependent tools (5 pipeline_*, 4
      # retrieval_*, 5 snapshot/history/impact, session_trace, notion_sync) are
      # intentionally NOT registered — advertising them in tools/list when
      # they're guaranteed to error just wastes LLM context. Core tools that
      # only need the on-disk index remain advertised.
      tools = server.instance_variable_get(:@tools)
      expect(tools.size).to eq(16)
    end

    it 'registers the always-on tool names when no optional collaborators are wired' do
      tools = server.instance_variable_get(:@tools)
      expect(tools.keys).to contain_exactly(
        'lookup', 'search', 'dependencies', 'dependents', 'path',
        'structure', 'graph_analysis', 'domain_clusters', 'pagerank', 'framework',
        'recent_changes', 'reload', 'codebase_retrieve',
        'trace_flow', 'diagram',
        'woods_status'
      )
    end

    it 'registers pipeline_* tools when operator is wired' do
      operator = { status_reporter: double('reporter'), pipeline_guard: nil, pipeline_lock: nil, error_escalator: nil }
      srv = described_class.build(index_dir: fixture_dir, operator: operator)
      tools = srv.instance_variable_get(:@tools)
      expect(tools.keys).to include('pipeline_extract', 'pipeline_embed', 'pipeline_status',
                                    'pipeline_diagnose', 'pipeline_repair')
    end

    it 'registers retrieval_* tools when feedback_store is wired' do
      srv = described_class.build(index_dir: fixture_dir, feedback_store: double('fb'))
      tools = srv.instance_variable_get(:@tools)
      expect(tools.keys).to include('retrieval_rate', 'retrieval_report_gap',
                                    'retrieval_explain', 'retrieval_suggest')
    end

    it 'registers snapshot_* tools when snapshot_store is wired' do
      srv = described_class.build(index_dir: fixture_dir, snapshot_store: double('snap'))
      tools = srv.instance_variable_get(:@tools)
      expect(tools.keys).to include('list_snapshots', 'snapshot_diff', 'unit_history', 'snapshot_detail',
                                    'change_impact')
    end

    it 'registers 2 resources' do
      resources = server.instance_variable_get(:@resources)
      expect(resources.size).to eq(2)
    end

    it 'registers expected resource URIs' do
      resources = server.instance_variable_get(:@resources)
      uris = resources.map(&:uri)
      expect(uris).to contain_exactly('codebase://manifest', 'codebase://graph')
    end

    it 'registers 2 resource templates' do
      templates = server.instance_variable_get(:@resource_templates)
      expect(templates.size).to eq(2)
    end

    it 'registers expected resource template URIs' do
      templates = server.instance_variable_get(:@resource_templates)
      uris = templates.map(&:uri_template)
      expect(uris).to contain_exactly('codebase://unit/{identifier}', 'codebase://type/{type}')
    end

    it 'warms the index reader cache by default' do
      reader = Woods::MCP::IndexReader.new(fixture_dir)
      allow(Woods::MCP::IndexReader).to receive(:new).and_return(reader)

      described_class.build(index_dir: fixture_dir, response_format: :json)

      # After build, the manifest is already memoized — reading it should not
      # call File.read on manifest.json.
      allow(File).to receive(:read).and_call_original
      reader.manifest
      expect(File).not_to have_received(:read)
    end

    it 'skips warmup when warmup: false' do
      reader = Woods::MCP::IndexReader.new(fixture_dir)
      allow(Woods::MCP::IndexReader).to receive(:new).and_return(reader)
      expect(reader).not_to receive(:warmup!)

      described_class.build(index_dir: fixture_dir, response_format: :json, warmup: false)
    end
  end

  describe 'tool: lookup' do
    # The fixture's graph analysis reports `DELETE /posts/:id` as a
    # `missing_action` route of PostsController.
    it 'flags the routed actions of a controller that nothing answers' do
      data = parse_response(call_tool(server, 'lookup', identifier: 'PostsController'))

      expect(data['metadata']['routes_without_action']).to eq(['destroy'])
      expect(data['metadata']['actions']).to eq(%w[index show])
    end

    it 'flags them on a typed lookup and with selected sections' do
      data = parse_response(call_tool(server, 'lookup', identifier: 'PostsController', type: 'controller',
                                                        sections: ['metadata']))

      expect(data['metadata']['routes_without_action']).to eq(['destroy'])
    end

    it 'adds no routes_without_action to a unit that is not a controller' do
      data = parse_response(call_tool(server, 'lookup', identifier: 'Post'))

      expect(data['metadata']).not_to have_key('routes_without_action')
    end

    it 'looks a controller up, unflagged, when the generation has no graph analysis' do
      Dir.mktmpdir do |dir|
        FileUtils.cp_r("#{fixture_dir}/.", dir)
        FileUtils.rm(File.join(dir, 'graph_analysis.json'))
        bare = described_class.build(index_dir: dir, response_format: :json)

        data = parse_response(call_tool(bare, 'lookup', identifier: 'PostsController'))

        expect(data['identifier']).to eq('PostsController')
        expect(data['metadata']).not_to have_key('routes_without_action')
      end
    end

    it 'prints no routes_without_action for a controller whose every route has an action, ' \
       'even one its unit file carries' do
      Dir.mktmpdir do |dir|
        FileUtils.cp_r("#{fixture_dir}/.", dir)
        path = Dir[File.join(dir, 'controllers', 'PostsController*.json')].first
        unit = JSON.parse(File.read(path, encoding: 'UTF-8'))
        unit['metadata']['routes_without_action'] = []
        File.write(path, JSON.generate(unit))
        File.write(File.join(dir, 'graph_analysis.json'), JSON.generate('unresolvable_routes' => []))

        %i[json markdown plain].each do |format|
          text = call_tool(described_class.build(index_dir: dir, response_format: format), 'lookup',
                           identifier: 'PostsController').content.first[:text]

          expect(text).to include('PostsController')
          expect(text).not_to include('routes_without_action')
        end
      end
    end

    it 'returns unit data for a valid identifier' do
      response = call_tool(server, 'lookup', identifier: 'Post')
      data = parse_response(response)
      expect(data['identifier']).to eq('Post')
      expect(data['type']).to eq('model')
      expect(data['source_code']).to include('has_many')
    end

    it 'returns not found message for invalid identifier' do
      response = call_tool(server, 'lookup', identifier: 'NonExistent')
      expect(response_text(response)).to include('not found')
    end

    # N-mcp-3: an unknown type answered not_found with a hint to search, while
    # search refused the same type as invalid_params; an agent following the
    # hint looped between the two.
    it 'refuses an unknown type with invalid_params and the accepted types instead of not_found' do
      response = call_tool(server, 'lookup', identifier: 'Post', type: 'class')
      expect(response.error?).to be(true)
      expect(response.meta).to include(error_code: :invalid_params, tool: 'lookup', argument: 'type')
      expect(response.meta[:accepted_types]).to include('model', 'graphql_mutation', 'graphql', 'rails_source')
      expect(response.meta[:accepted_types]).not_to include('class')
      expect(response_text(response)).to include('unknown lookup type: class')
    end

    it 'still answers not_found for an unknown identifier under a known type' do
      response = call_tool(server, 'lookup', identifier: 'NonExistent', type: 'model')
      expect(response.meta).to include(error_code: :not_found)
    end

    it 'names every type of a shared identifier when the lookup is untyped' do
      Dir.mktmpdir('woods-shared-identifier') do |dir|
        FileUtils.cp_r("#{fixture_dir}/.", dir)
        add_factory_named_post(dir)
        shared = described_class.build(index_dir: dir, response_format: :json)

        untyped = call_tool(shared, 'lookup', identifier: 'Post')
        expect(untyped.error?).to be(false)
        expect(untyped.meta).to include(ambiguous_types: %w[factory model])

        typed = call_tool(shared, 'lookup', identifier: 'Post', type: 'model')
        expect(parse_response(typed)['type']).to eq('model')
        expect(typed.meta).to be_nil.or(satisfy { |meta| !meta.key?(:ambiguous_types) })
      end
    end

    it 'excludes source_code when include_source is false' do
      response = call_tool(server, 'lookup', identifier: 'Post', include_source: false)
      data = parse_response(response)
      expect(data['identifier']).to eq('Post')
      expect(data).not_to have_key('source_code')
      expect(data['metadata']).to be_a(Hash)
    end

    it 'returns only selected sections plus always-included keys' do
      response = call_tool(server, 'lookup', identifier: 'Post', sections: ['metadata'])
      data = parse_response(response)
      expect(data.keys).to contain_exactly('type', 'identifier', 'file_path', 'namespace', 'metadata')
    end

    it 'returns full data by default for backward compatibility' do
      response = call_tool(server, 'lookup', identifier: 'Post')
      data = parse_response(response)
      expect(data).to have_key('source_code')
      expect(data).to have_key('metadata')
      expect(data).to have_key('dependencies')
    end

    it 'treats empty sections array as no filtering' do
      response = call_tool(server, 'lookup', identifier: 'Post', sections: [])
      data = parse_response(response)
      expect(data).to have_key('source_code')
      expect(data).to have_key('metadata')
      expect(data).to have_key('dependencies')
    end

    it 'accepts `name` as an alias for `identifier`' do
      response = call_tool(server, 'lookup', name: 'Post')
      data = parse_response(response)
      expect(data['identifier']).to eq('Post')
    end

    it 'returns a typed error when neither identifier nor name is provided' do
      response = call_tool(server, 'lookup')
      expect(response_text(response)).to include('lookup requires')
    end
  end

  describe 'tool: search' do
    it 'returns matching results' do
      response = call_tool(server, 'search', query: 'Post')
      data = parse_response(response)
      expect(data['result_count']).to be >= 1
      identifiers = data['results'].map { |r| r['identifier'] }
      expect(identifiers).to include('Post')
    end

    it 'filters by type' do
      response = call_tool(server, 'search', query: 'Post', types: ['model'])
      data = parse_response(response)
      data['results'].each do |r|
        expect(r['type']).to eq('model')
      end
    end

    it 'respects limit' do
      response = call_tool(server, 'search', query: 'o', limit: 1)
      data = parse_response(response)
      expect(data['results'].size).to eq(1)
    end

    it 'coerces string types parameter to array' do
      response = call_tool(server, 'search', query: 'Post', types: 'model')
      data = parse_response(response)
      data['results'].each do |r|
        expect(r['type']).to eq('model')
      end
    end

    it 'coerces string fields parameter to array' do
      response = call_tool(server, 'search', query: 'class', fields: 'source_code')
      data = parse_response(response)
      expect(data['result_count']).to be >= 1
    end

    it 'filters by exact_prefix (case-insensitive, literal)' do
      response = call_tool(server, 'search', query: '.', exact_prefix: 'Post')
      data = parse_response(response)
      identifiers = data['results'].map { |r| r['identifier'] }
      expect(identifiers).to include('Post', 'PostsController')
      expect(identifiers).not_to include('Comment', 'UserMailer')
    end

    it 'filters by exact_suffix (case-insensitive, literal)' do
      response = call_tool(server, 'search', query: '.', exact_suffix: 'Controller')
      data = parse_response(response)
      identifiers = data['results'].map { |r| r['identifier'] }
      expect(identifiers).to eq(['PostsController'])
    end

    it 'combines exact_prefix with regex query' do
      response = call_tool(server, 'search', query: 'Post|Comment', exact_prefix: 'Post')
      data = parse_response(response)
      identifiers = data['results'].map { |r| r['identifier'] }
      expect(identifiers).to include('Post')
      expect(identifiers).not_to include('Comment')
    end

    it 'accepts exact_prefix without a query' do
      response = call_tool(server, 'search', exact_prefix: 'Post')
      data = parse_response(response)
      identifiers = data['results'].map { |r| r['identifier'] }
      expect(identifiers).to include('Post', 'PostsController')
    end

    it 'returns a structured error when query and both filters are missing' do
      response = call_tool(server, 'search')
      expect(response.error?).to be true
      expect(response_text(response)).to include('search requires')
      expect(response.meta[:error_code]).to eq(:unsupported_argument)
    end
  end

  describe 'tool: dependencies' do
    it 'returns forward dependencies' do
      response = call_tool(server, 'dependencies', identifier: 'Comment')
      data = parse_response(response)
      expect(data['root']).to eq('Comment')
      expect(data['nodes']['Comment']['deps']).to include('Post')
    end

    it 'returns empty for unknown identifier' do
      response = call_tool(server, 'dependencies', identifier: 'NonExistent')
      data = parse_response(response)
      expect(data['nodes']).to be_empty
      expect(data['found']).to be false
    end

    it 'includes message for unknown identifier' do
      response = call_tool(server, 'dependencies', identifier: 'NonExistent')
      data = parse_response(response)
      expect(data['found']).to be false
      expect(data['message']).to include('not found in the index')
    end
  end

  describe 'tool: dependents' do
    it 'returns reverse dependencies' do
      response = call_tool(server, 'dependents', identifier: 'Post')
      data = parse_response(response)
      expect(data['root']).to eq('Post')
      expect(data['nodes']['Post']['deps']).to include('Comment', 'PostsController')
    end

    it 'returns found: true with no message for known identifier' do
      response = call_tool(server, 'dependents', identifier: 'Post')
      data = parse_response(response)
      expect(data['found']).to be true
      expect(data).not_to have_key('message')
    end
  end

  # B-183: `dependents` on a hub model at the default depth returned about
  # 178 KB with no truncation marker, while `graph_analysis` in the same
  # server printed a "Showing N of M (truncated)" line.
  describe 'tool: dependents and dependencies paging' do
    let(:wide_dir) { Dir.mktmpdir('woods-traverse-paging') }
    let(:wide_server) { described_class.build(index_dir: wide_dir, response_format: :json) }

    before do
      File.write(File.join(wide_dir, 'manifest.json'), JSON.pretty_generate(total_units: 0))
      dependents = Array.new(120) { |i| format('Dep%03d', i) }
      nodes = { 'Hub' => { 'type' => 'model' } }
      dependents.each { |id| nodes[id] = { 'type' => 'service' } }
      File.write(
        File.join(wide_dir, 'dependency_graph.json'),
        JSON.pretty_generate(
          nodes: nodes,
          edges: dependents.to_h { |id| [id, [{ 'target' => 'Hub', 'via' => 'code_reference' }]] },
          reverse: { 'Hub' => dependents }
        )
      )
    end

    after { FileUtils.remove_entry(wide_dir) if File.directory?(wide_dir) }

    it 'separates a partial traversal prefix from pagination and keeps repeated pages stable' do
      first = parse_response(call_tool(wide_server, 'dependents', identifier: 'Hub', max_nodes: 4, limit: 2))
      last = parse_response(call_tool(wide_server, 'dependents', identifier: 'Hub', max_nodes: 4, limit: 2, offset: 2))
      beyond = parse_response(call_tool(wide_server, 'dependents', identifier: 'Hub', max_nodes: 4, offset: 4))
      expect(first).to include('partial' => true, 'partial_reason' => 'node_budget', 'nodes_total' => 4)
      expect(first['nodes'].keys + last['nodes'].keys).to eq(%w[Hub Dep000 Dep001 Dep002])
      expect(last).to include('partial' => true, 'nodes_total' => 4, 'nodes_offset' => 2)
      expect(beyond['nodes']).to be_empty
      expect(beyond).to include('partial' => true, 'nodes_total' => 4)
    end

    it 'keeps traversal depth independent of a one-node page' do
      data = parse_response(call_tool(wide_server, 'dependencies', identifier: 'Dep000', limit: 1, max_edges: 1))
      expect(data['nodes_total']).to eq(2)
      expect(data).not_to have_key('partial')
    end

    it 'bounds the default page and marks it truncated' do
      data = parse_response(call_tool(wide_server, 'dependents', identifier: 'Hub'))

      expect(data['nodes'].size).to eq(Woods::MCP::Server::DEFAULT_TRAVERSAL_LIMIT)
      expect(data['nodes_total']).to eq(121)
      expect(data['nodes_truncated']).to be true
    end

    it 'accepts limit and offset like graph_analysis' do
      data = parse_response(call_tool(wide_server, 'dependents', identifier: 'Hub', limit: 5, offset: 2))

      expect(data['nodes'].size).to eq(5)
      expect(data['nodes_offset']).to eq(2)
      expect(data['nodes_total']).to eq(121)
    end

    # The marker keyed on `total > offset + limit`, so the *last* page came
    # back looking exactly like an unpaged complete answer: no total, no
    # offset, nothing to say 70 nodes were skipped.
    it 'marks the last page rather than rendering it as a complete answer' do
      data = parse_response(call_tool(wide_server, 'dependents', identifier: 'Hub', limit: 50, offset: 100))

      expect(data['nodes'].size).to eq(21)
      expect(data['nodes_total']).to eq(121)
      expect(data['nodes_offset']).to eq(100)
    end

    it 'marks a page that is short of the total even at offset zero' do
      data = parse_response(call_tool(wide_server, 'dependents', identifier: 'Hub', limit: 121))

      expect(data).not_to have_key('nodes_total')
    end

    it 'leaves a page that fits unmarked' do
      data = parse_response(call_tool(server, 'dependents', identifier: 'Post'))

      expect(data).not_to have_key('nodes_total')
      expect(data).not_to have_key('nodes_truncated')
      expect(data).not_to have_key('nodes_offset')
    end

    it 'bounds dependencies the same way' do
      data = parse_response(call_tool(wide_server, 'dependencies', identifier: 'Dep000', limit: 1))

      expect(data['nodes'].size).to eq(1)
      expect(data['nodes_total']).to eq(2)
    end

    it 'names depth, types and via first in both descriptions' do
      %w[dependents dependencies].each do |name|
        description = wide_server.instance_variable_get(:@tools)[name].description
        expect(description).to match(/depth.*types.*via/m), name
      end
    end
  end

  describe 'tool: structure' do
    it 'returns manifest by default' do
      response = call_tool(server, 'structure')
      data = parse_response(response)
      expect(data['manifest']).to include('rails_version' => '8.1.2')
    end

    it 'includes summary when detail is full' do
      response = call_tool(server, 'structure', detail: 'full')
      data = parse_response(response)
      expect(data['summary']).to include('Codebase Index Summary')
    end

    it 'excludes summary when detail is summary' do
      response = call_tool(server, 'structure', detail: 'summary')
      data = parse_response(response)
      expect(data).not_to have_key('summary')
    end
  end

  describe 'tool: graph_analysis' do
    it 'returns all sections by default' do
      response = call_tool(server, 'graph_analysis')
      data = parse_response(response)
      expect(data).to include('orphans', 'dead_ends', 'hubs', 'cycles')
    end

    it 'returns a specific section' do
      response = call_tool(server, 'graph_analysis', analysis: 'orphans')
      data = parse_response(response)
      expect(data).to have_key('orphans')
      expect(data['orphans']).to include('PostsController')
    end

    it 'truncates each section when analysis is all with limit' do
      response = call_tool(server, 'graph_analysis', analysis: 'all', limit: 1)
      data = parse_response(response)
      expect(data['hubs'].size).to eq(1)
      expect(data['hubs_total']).to eq(3)
      expect(data['hubs_truncated']).to be true
      # Sections with 1 or fewer items should not have truncation metadata
      expect(data['orphans'].size).to eq(1)
      expect(data).not_to have_key('orphans_truncated')
    end

    it 'truncates nested dependents in hub entries' do
      response = call_tool(server, 'graph_analysis', analysis: 'hubs', limit: 1)
      data = parse_response(response)
      hub = data['hubs'].first
      expect(hub['identifier']).to eq('Post')
      expect(hub['dependents'].size).to eq(1)
      expect(hub['dependents_truncated']).to be true
      expect(hub['dependents_total']).to eq(2)
    end

    it 'handles negative limit without crashing' do
      response = call_tool(server, 'graph_analysis', analysis: 'all', limit: -1)
      data = parse_response(response)
      expect(data['hubs']).to eq([])
      expect(data).to have_key('stats')
    end

    it 'applies offset to skip items per section' do
      # Get full results first for reference
      full = parse_response(call_tool(server, 'graph_analysis', analysis: 'hubs', limit: 10))
      total_hubs = full['hubs'].size

      # Skip the first item
      response = call_tool(server, 'graph_analysis', analysis: 'hubs', offset: 1, limit: 10)
      data = parse_response(response)
      expect(data['hubs'].size).to eq(total_hubs - 1)
      expect(data['hubs_offset']).to eq(1)
    end

    it 'applies offset with limit for pagination' do
      response = call_tool(server, 'graph_analysis', analysis: 'hubs', offset: 1, limit: 1)
      data = parse_response(response)
      expect(data['hubs'].size).to eq(1)
      expect(data['hubs_offset']).to eq(1)
    end

    it 'returns the cross-database and volatile sections (#280)' do
      data = parse_response(call_tool(server, 'graph_analysis'))

      expect(data['cross_database_edges'].first).to include('from' => 'Comment', 'to' => 'Post',
                                                            'kind' => 'association_across_databases')
      expect(data['volatile_dependencies'].first).to include('from' => 'PostsController', 'ratio' => 4.5)
    end

    it 'returns the undeclared package edges section (#280)' do
      data = parse_response(call_tool(server, 'graph_analysis'))

      expect(data['undeclared_package_edges'].first).to include(
        'from' => 'PostsController', 'to' => 'BillingService',
        'from_package' => 'checkout', 'to_package' => 'billing'
      )
    end

    it 'accepts each new section name and paginates it' do
      %w[cross_database_edges volatile_dependencies undeclared_package_edges].each do |section|
        data = parse_response(call_tool(server, 'graph_analysis', analysis: section, limit: 1))

        expect(data).to have_key(section)
        expect(data).to have_key('stats')
      end
    end

    it 'advertises the new sections in the analysis enum' do
      tool = server.instance_variable_get(:@tools)['graph_analysis']
      enum = tool.input_schema.to_h.dig(:properties, :analysis, :enum) ||
             tool.input_schema.to_h.dig('properties', 'analysis', 'enum')

      expect(enum).to include('cross_database_edges', 'volatile_dependencies', 'undeclared_package_edges', 'all')
    end
  end

  describe 'tool: domain_clusters' do
    it 'returns clusters from the graph' do
      response = call_tool(server, 'domain_clusters')
      data = parse_response(response)
      expect(data).to have_key('clusters')
      expect(data).to have_key('total')
      expect(data['clusters']).to be_an(Array)
    end

    it 'respects min_size parameter' do
      response = call_tool(server, 'domain_clusters', min_size: 100)
      data = parse_response(response)
      # With a very high min_size, all clusters should still be present
      # (disconnected clusters are preserved, not dropped)
      expect(data['clusters']).to be_an(Array)
    end

    it 'coerces string min_size' do
      response = call_tool(server, 'domain_clusters', min_size: '3')
      data = parse_response(response)
      expect(data['clusters']).to be_an(Array)
    end

    it 'filters by types' do
      response = call_tool(server, 'domain_clusters', types: ['model'])
      data = parse_response(response)
      expect(data['clusters']).to be_an(Array)
    end
  end

  describe 'tool: domain_clusters paging' do
    let(:paged_dir) { Dir.mktmpdir('woods-cluster-paging') }
    let(:paged_server) { described_class.build(index_dir: paged_dir, response_format: :json) }
    let(:markdown_server) { described_class.build(index_dir: paged_dir, response_format: :markdown) }
    let(:plain_server) { described_class.build(index_dir: paged_dir, response_format: :plain) }

    before do
      File.write(File.join(paged_dir, 'manifest.json'), JSON.pretty_generate(total_units: 0))
      nodes = {}
      # One large cluster of 60 members, then 29 disconnected clusters of 3 to 4 members.
      60.times { |i| nodes["Big::Unit#{i.to_s.rjust(2, '0')}"] = { 'type' => i.even? ? 'model' : 'service' } }
      29.times do |c|
        (c.even? ? 3 : 4).times { |i| nodes["Dom#{c.to_s.rjust(2, '0')}::Unit#{i}"] = { 'type' => 'model' } }
      end
      File.write(File.join(paged_dir, 'dependency_graph.json'),
                 JSON.pretty_generate(nodes: nodes, edges: {}, reverse: {}))
    end

    after { FileUtils.remove_entry(paged_dir) if File.directory?(paged_dir) }

    def cluster_names(data)
      data['clusters'].map { |c| c['name'] }
    end

    it 'returns 20 clusters by default, largest first, with the full total and a has_more flag' do
      data = parse_response(call_tool(paged_server, 'domain_clusters', min_size: 1))

      expect(data['clusters'].size).to eq(20)
      expect(data['total']).to eq(30)
      expect(data['clusters'].first['name']).to eq('Big')
      expect(data['completeness']).to include('has_more' => true, 'total_matches' => 30, 'status' => 'partial')
    end

    it 'pages through every cluster exactly once and reports the last page as complete' do
      first = parse_response(call_tool(paged_server, 'domain_clusters', min_size: 1, limit: 12))
      second = parse_response(call_tool(paged_server, 'domain_clusters', min_size: 1, limit: 12, offset: 12))
      third = parse_response(call_tool(paged_server, 'domain_clusters', min_size: 1, limit: 12, offset: 24))
      beyond = parse_response(call_tool(paged_server, 'domain_clusters', min_size: 1, limit: 12, offset: 99))

      all = cluster_names(first) + cluster_names(second) + cluster_names(third)
      expect(all.size).to eq(30)
      expect(all.uniq.size).to eq(30)
      expect(third['clusters'].size).to eq(6)
      expect(third['completeness']).to include('has_more' => false, 'status' => 'complete')
      expect(beyond['clusters']).to eq([])
      expect(beyond['total']).to eq(30)
      expect(beyond['completeness']).to include('has_more' => false)
    end

    it 'keeps a stable order, breaking size ties by name' do
      first = parse_response(call_tool(paged_server, 'domain_clusters', min_size: 1, limit: 30))
      again = parse_response(call_tool(paged_server, 'domain_clusters', min_size: 1, limit: 30))

      expect(cluster_names(first)).to eq(cluster_names(again))
      four_member = first['clusters'].select { |c| c['member_count'] == 4 }.map { |c| c['name'] }
      expect(four_member).to eq(four_member.sort)
    end

    it 'caps members at 50 per cluster and reports how many were left out' do
      data = parse_response(call_tool(paged_server, 'domain_clusters', min_size: 1, limit: 1))
      big = data['clusters'].first

      expect(big['member_count']).to eq(60)
      expect(big['members'].size).to eq(50)
      expect(big['members']).to eq(big['members'].sort)
      expect(big['members_omitted']).to eq(10)
    end

    it 'does not mark clusters within the member cap' do
      data = parse_response(call_tool(paged_server, 'domain_clusters', min_size: 1, limit: 30))
      small = data['clusters'].last

      expect(small['members'].size).to eq(small['member_count'])
      expect(small).not_to have_key('members_omitted')
    end

    it 'makes every member reachable with member_limit' do
      data = parse_response(call_tool(paged_server, 'domain_clusters', min_size: 1, limit: 1, member_limit: 100))

      expect(data['clusters'].first['members'].size).to eq(60)
      expect(data['clusters'].first).not_to have_key('members_omitted')
    end

    it 'filters by types before paging' do
      data = parse_response(call_tool(paged_server, 'domain_clusters', min_size: 1, types: ['service']))

      expect(cluster_names(data)).to eq(['Big'])
      expect(data['total']).to eq(1)
      expect(data['clusters'].first['member_count']).to eq(30)
      expect(data['completeness']).to include('has_more' => false)
    end

    it 'reads default limits from the environment' do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with('WOODS_DOMAIN_CLUSTERS_LIMIT', anything).and_return('5')
      allow(ENV).to receive(:fetch).with('WOODS_DOMAIN_CLUSTERS_MEMBER_LIMIT', anything).and_return('7')

      data = parse_response(call_tool(paged_server, 'domain_clusters', min_size: 1))

      expect(data['clusters'].size).to eq(5)
      expect(data['clusters'].first['members'].size).to eq(7)
      expect(data['clusters'].first['members_omitted']).to eq(53)
    end

    it 'computes clusters once per generation and exact parameters' do
      allow(Woods::GraphAnalyzer).to receive(:new).and_call_original
      3.times { |i| call_tool(paged_server, 'domain_clusters', min_size: 1, limit: 5, offset: i * 5) }
      expect(Woods::GraphAnalyzer).to have_received(:new).once

      call_tool(paged_server, 'domain_clusters', min_size: 2)
      call_tool(paged_server, 'domain_clusters', min_size: 1, types: ['model'])
      expect(Woods::GraphAnalyzer).to have_received(:new).exactly(3).times
    end

    it 'renders paging and omitted members in Markdown' do
      text = response_text(call_tool(markdown_server, 'domain_clusters', min_size: 1, limit: 2))

      expect(text).to include('Showing 2 of 30 domains')
      expect(text).to include('### Big (60 units)')
      expect(text).to include('10 more members not shown')
      expect(text).to include('More matches: yes')
    end

    it 'renders paging and omitted members in plain text' do
      text = response_text(call_tool(plain_server, 'domain_clusters', min_size: 1, limit: 2))

      expect(text).to include('Showing 2 of 30 domains')
      expect(text).to include('Big (60 units)')
      expect(text).to include('10 more members not shown')
      expect(text).to include('More matches: yes')
    end
  end

  describe 'tool: domain_clusters entry point and boundary caps' do
    let(:edge_dir) { Dir.mktmpdir('woods-cluster-edges') }
    let(:edge_server) { described_class.build(index_dir: edge_dir, response_format: :json) }
    let(:markdown_edge_server) { described_class.build(index_dir: edge_dir, response_format: :markdown) }

    before do
      File.write(File.join(edge_dir, 'manifest.json'), JSON.pretty_generate(total_units: 0))
      nodes = {}
      edges = {}
      reverse = Hash.new { |h, k| h[k] = [] }
      6.times { |i| nodes["Core::Unit#{i}"] = { 'type' => 'model' } }
      12.times do |i|
        ctl = "Web#{i.to_s.rjust(2, '0')}::Ctl"
        nodes[ctl] = { 'type' => 'controller' }
        edges[ctl] = [{ 'target' => 'Core::Unit0', 'via' => 'code_reference' }]
        reverse['Core::Unit0'] << ctl
      end
      File.write(File.join(edge_dir, 'dependency_graph.json'),
                 JSON.pretty_generate(nodes: nodes, edges: edges, reverse: reverse))
    end

    after { FileUtils.remove_entry(edge_dir) if File.directory?(edge_dir) }

    def core_cluster(server, **args)
      data = parse_response(call_tool(server, 'domain_clusters', min_size: 1, **args))
      data['clusters'].find { |c| c['name'] == 'Core' }
    end

    it 'lists every entry point and boundary edge when they fit under member_limit' do
      core = core_cluster(edge_server, member_limit: 50)

      expect(core['entry_points'].size).to eq(12)
      expect(core['boundary_edges'].size).to eq(12)
      expect(core).not_to have_key('entry_points_omitted')
      expect(core).not_to have_key('boundary_edges_omitted')
    end

    it 'caps entry points and boundary edges with member_limit and counts what was left out' do
      core = core_cluster(edge_server, member_limit: 5)

      expect(core['entry_points'].size).to eq(5)
      expect(core['entry_points_omitted']).to eq(7)
      expect(core['boundary_edges'].size).to eq(5)
      expect(core['boundary_edges_omitted']).to eq(7)
    end

    it 'shows the omitted counts in Markdown' do
      text = response_text(call_tool(markdown_edge_server, 'domain_clusters', min_size: 1, member_limit: 5))

      expect(text).to include('7 more entry points not shown')
      expect(text).to include('7 more boundary connections not shown')
    end

    it 'does not silently truncate boundary edges at 20 ahead of member_limit' do
      nodes = {}
      edges = {}
      reverse = Hash.new { |h, k| h[k] = [] }
      6.times { |i| nodes["Core::Unit#{i}"] = { 'type' => 'model' } }
      25.times do |i|
        ctl = "Web#{i.to_s.rjust(2, '0')}::Ctl"
        nodes[ctl] = { 'type' => 'controller' }
        edges[ctl] = [{ 'target' => 'Core::Unit0', 'via' => 'code_reference' }]
        reverse['Core::Unit0'] << ctl
      end
      File.write(File.join(edge_dir, 'dependency_graph.json'),
                 JSON.pretty_generate(nodes: nodes, edges: edges, reverse: reverse))
      wide_server = described_class.build(index_dir: edge_dir, response_format: :json)

      default_core = core_cluster(wide_server)
      expect(default_core['boundary_edges'].size).to eq(25)
      expect(default_core).not_to have_key('boundary_edges_omitted')

      capped_core = core_cluster(wide_server, member_limit: 22)
      expect(capped_core['boundary_edges'].size).to eq(22)
      expect(capped_core['boundary_edges_omitted']).to eq(3)
    end
  end

  describe 'tool: pagerank' do
    it 'returns ranked nodes with scores' do
      response = call_tool(server, 'pagerank')
      data = parse_response(response)
      expect(data['total_nodes']).to eq(3)
      expect(data['results']).to be_an(Array)
      expect(data['results'].first).to include('identifier', 'type', 'score')
    end

    it 'respects limit' do
      response = call_tool(server, 'pagerank', limit: 1)
      data = parse_response(response)
      expect(data['results'].size).to eq(1)
    end

    it 'filters by type' do
      response = call_tool(server, 'pagerank', types: ['model'])
      data = parse_response(response)
      expect(data['total_nodes']).to eq(3)
      expect(data['filtered_total']).to eq(2)
      data['results'].each do |r|
        expect(r['type']).to eq('model')
      end
    end

    it 'omits filtered_total when types filter is not supplied' do
      response = call_tool(server, 'pagerank')
      data = parse_response(response)
      expect(data).not_to have_key('filtered_total')
    end

    it 'coerces string types parameter to array' do
      response = call_tool(server, 'pagerank', types: 'model')
      data = parse_response(response)
      data['results'].each do |r|
        expect(r['type']).to eq('model')
      end
    end
  end

  describe 'tool: reload' do
    it 'returns reloaded confirmation with manifest fields' do
      response = call_tool(server, 'reload')
      data = parse_response(response)
      expect(data['reloaded']).to be true
      expect(data).to have_key('extracted_at')
      expect(data).to have_key('total_units')
      expect(data).to have_key('counts')
    end

    # MCP-2: both packaged executables ALWAYS wire a retriever_reloader, so a
    # reloader-less server is a shape no shipped process produces and the
    # `with_exclusive_reload` fallback branch is unreachable in production.
    # This exercises the wiring the exes build (reloader present, retriever nil
    # on a pattern-only boot) against a flat index, where the reader never
    # self-refreshes and `reload` is therefore the only freshness path.
    it 'picks up changed data after reload' do
      Dir.mktmpdir('woods-mcp-flat-reload') do |dir|
        FileUtils.cp_r(File.join(fixture_dir, '.'), dir)
        reloader = ->(reader) { Woods::MCP::Bootstrapper.reload_stores!(nil, index_dir: dir, reader: reader) }
        wired = described_class.build(index_dir: dir, retriever: nil, response_format: :json,
                                      retriever_reloader: reloader)

        pre = parse_response(call_tool(wired, 'structure'))
        expect(pre['manifest']['total_units']).to eq(9)

        manifest_path = File.join(dir, 'manifest.json')
        File.write(manifest_path, JSON.generate(JSON.parse(File.read(manifest_path)).merge('total_units' => 42)))

        reload = parse_response(call_tool(wired, 'reload'))
        expect(reload['reloaded']).to be true
        expect(reload['total_units']).to eq(42)

        post = parse_response(call_tool(wired, 'structure'))
        expect(post['manifest']['total_units']).to eq(42)
      end
    end

    # Regression — reload used to only refresh reader state. If you ran
    # `woods:embed` while the MCP server was up, reload picked up the new
    # manifest.json / dependency_graph.json but the in-memory vectors and
    # metadata still reflected the previous embed run, which meant
    # codebase_retrieve returned the old results until an MCP restart.
    it 'invokes the retriever reloader and surfaces its stats' do
      reloader = double('reloader', call: { vectors: 100, metadata: 100, graph: 1 })
      server_with_reloader = described_class.build(
        index_dir: fixture_dir, response_format: :json, retriever_reloader: reloader
      )

      response = call_tool(server_with_reloader, 'reload')
      data = parse_response(response)

      expect(reloader).to have_received(:call).with(an_instance_of(Woods::MCP::IndexReader))
      expect(data['retriever']).to include('vectors' => 100, 'metadata' => 100, 'graph' => 1)
    end

    it 'answers a failed reload with the reload-phase degraded condition instead of a success payload' do
      # M7: the reload transaction is all-or-nothing. A failure means the
      # reader caches and the store bundle were NOT touched — the previous
      # generation is still being served — so the response is a typed
      # degraded_index error naming that generation, not a success with an
      # error hash inside.
      reloader = double('reloader')
      allow(reloader).to receive(:call).and_raise(Woods::MCP::ReloadDegraded.new(
                                                    'vector store refresh failed: RuntimeError: dump missing',
                                                    generation: 3, stores: [:vector]
                                                  ))

      server_with_reloader = described_class.build(
        index_dir: fixture_dir, response_format: :json, retriever_reloader: reloader
      )

      response = call_tool(server_with_reloader, 'reload')
      expect(response.error?).to be(true)
      expect(response.meta[:error_code]).to eq(:degraded_index)
      expect(response.meta[:degraded]).to be(true)
      expect(response.meta[:phase]).to eq('reload')
      expect(response.meta[:generation]).to eq(3)
      expect(response.meta[:stores]).to eq(%w[vector])
      expect(response_text(response)).to include('Generation 3 is still being served')
      expect(response_text(response)).to include('dump missing')
    end
  end

  describe 'tool: framework' do
    it 'returns matching rails_source units by identifier keyword' do
      response = call_tool(server, 'framework', keyword: 'ActiveRecord')
      data = parse_response(response)
      expect(data['keyword']).to eq('ActiveRecord')
      expect(data['result_count']).to be >= 1
      identifiers = data['results'].map { |r| r['identifier'] }
      expect(identifiers).to include('ActiveRecord::Base')
    end

    it 'matches against source_code' do
      response = call_tool(server, 'framework', keyword: 'Persistence')
      data = parse_response(response)
      expect(data['result_count']).to be >= 1
      identifiers = data['results'].map { |r| r['identifier'] }
      expect(identifiers).to include('ActiveRecord::Base')
    end

    it 'matches against metadata' do
      response = call_tool(server, 'framework', keyword: 'controller')
      data = parse_response(response)
      identifiers = data['results'].map { |r| r['identifier'] }
      expect(identifiers).to include('ActionController::Base')
    end

    it 'returns empty results for no match' do
      response = call_tool(server, 'framework', keyword: 'zzz_no_match')
      data = parse_response(response)
      expect(data['result_count']).to eq(0)
      expect(data['results']).to be_empty
    end

    it 'respects limit' do
      response = call_tool(server, 'framework', keyword: 'Base', limit: 1)
      data = parse_response(response)
      expect(data['results'].size).to eq(1)
    end
  end

  describe 'tool: recent_changes' do
    it 'returns units sorted by last_modified descending' do
      response = call_tool(server, 'recent_changes')
      data = parse_response(response)
      expect(data['result_count']).to be >= 1
      dates = data['results'].map { |r| r['last_modified'] }
      expect(dates).to eq(dates.sort.reverse)
    end

    it 'returns the most recently modified unit first' do
      response = call_tool(server, 'recent_changes')
      data = parse_response(response)
      expect(data['results'].first['identifier']).to eq('Comment')
    end

    it 'respects limit' do
      response = call_tool(server, 'recent_changes', limit: 1)
      data = parse_response(response)
      expect(data['results'].size).to eq(1)
    end

    it 'filters by type' do
      response = call_tool(server, 'recent_changes', types: ['controller'])
      data = parse_response(response)
      data['results'].each do |r|
        expect(r['type']).to eq('controller')
      end
    end

    it 'coerces string types parameter to array' do
      response = call_tool(server, 'recent_changes', types: 'controller')
      data = parse_response(response)
      data['results'].each do |r|
        expect(r['type']).to eq('controller')
      end
    end
  end

  describe 'tool: codebase_retrieve' do
    context 'without retriever configured' do
      it 'returns an actionable fallback message' do
        response = call_tool(server, 'codebase_retrieve', query: 'How does authentication work?')
        text = response_text(response)
        expect(text).to include('disabled')
        expect(text).to include('OPENAI_API_KEY')
        expect(text).to include('search')
      end
    end

    context 'with retriever configured' do
      let(:mock_result_struct) do
        Struct.new(:context, :sources, :classification, :strategy, :tokens_used, :budget, :trace, keyword_init: true)
      end

      let(:mock_result) do
        mock_result_struct.new(
          context: "## User (model)\nclass User < ApplicationRecord\nend",
          sources: [{ identifier: 'User', type: 'model' }],
          classification: nil,
          strategy: :vector,
          tokens_used: 150,
          budget: 8000
        )
      end

      let(:retriever) do
        instance_double(Woods::Retriever).tap do |r|
          allow(r).to receive(:retrieve).and_return(mock_result)
        end
      end

      let(:server_with_retriever) do
        described_class.build(index_dir: fixture_dir, retriever: retriever, response_format: :json)
      end

      it 'calls the retriever with the query and default budget' do
        call_tool(server_with_retriever, 'codebase_retrieve', query: 'How does the User model work?')
        expect(retriever).to have_received(:retrieve)
          .with('How does the User model work?', budget: 8000, types: nil, exclude_types: nil)
      end

      it 'passes a custom budget to the retriever' do
        call_tool(server_with_retriever, 'codebase_retrieve', query: 'User model', budget: 4000)
        expect(retriever).to have_received(:retrieve)
          .with('User model', budget: 4000, types: nil, exclude_types: nil)
      end

      it 'rejects `limit` with a helpful typed error (avoids silent near-empty budget)' do
        response = call_tool(server_with_retriever, 'codebase_retrieve', query: 'User model', limit: 10)
        expect(response.error?).to be(true)
        text = response_text(response)
        expect(text).to include('codebase_retrieve uses `budget`')
        expect(text).to include('result-count')
        expect(response.meta[:error_code]).to eq(:unsupported_argument)
        expect(response.meta[:argument]).to eq('limit')
        expect(retriever).not_to have_received(:retrieve)
      end

      it 'forwards types: and exclude_types: through to the retriever' do
        call_tool(server_with_retriever, 'codebase_retrieve',
                  query: 'billing', types: %w[service], exclude_types: %w[rails_source])
        expect(retriever).to have_received(:retrieve).with(
          'billing', budget: 8000, types: %w[service], exclude_types: %w[rails_source]
        )
      end

      it 'returns the context from the retrieval result' do
        response = call_tool(server_with_retriever, 'codebase_retrieve', query: 'User model')
        text = response_text(response)
        expect(text).to include('User (model)')
        expect(text).to include('ApplicationRecord')
      end

      context 'when every matched candidate is missing from the metadata store (stale index)' do
        let(:mock_result) do
          mock_result_struct.new(
            context: 'Codebase: 12 searchable entries (2 model entries).',
            sources: [],
            classification: nil,
            strategy: :vector,
            tokens_used: 20,
            budget: 8000,
            trace: Woods::Retriever::RetrievalTrace.new(ranked_count: 2, skipped_missing_metadata: 2)
          )
        end

        it 'returns a typed, actionable error instead of empty success text' do
          response = call_tool(server_with_retriever, 'codebase_retrieve', query: 'User model')

          expect(response.error?).to be(true)
          text = response_text(response)
          expect(text).to include('stale')
          expect(text).to include('woods:embed')
          expect(response.meta[:error_code]).to eq(:stale_index)
        end
      end

      context 'when candidates matched and some resolved (not stale)' do
        let(:mock_result) do
          mock_result_struct.new(
            context: "## User (model)\nclass User < ApplicationRecord\nend",
            sources: [{ identifier: 'User', type: 'model' }],
            classification: nil,
            strategy: :vector,
            tokens_used: 150,
            budget: 8000,
            trace: Woods::Retriever::RetrievalTrace.new(ranked_count: 2, skipped_missing_metadata: 1)
          )
        end

        it 'returns the context unchanged rather than the stale-index error while disclosing skipped count' do
          response = call_tool(server_with_retriever, 'codebase_retrieve', query: 'User model')

          expect(response.error?).to be(false)
          text = response_text(response)
          expect(text).to include('User (model)')
          expect(response.meta[:stale_candidates_skipped]).to eq(1)
          expect(response.structured_content.dig(:data, :stale_candidates_skipped)).to eq(1)
        end
      end

      context 'when the retriever hits a metadata-store failure mid-query (M8)' do
        let(:retriever) do
          instance_double(Woods::Retriever).tap do |r|
            allow(r).to receive(:retrieve).and_raise(
              Woods::Retriever::StoreError,
              'metadata store count failed for type "mailer": RuntimeError: store offline'
            )
          end
        end

        it 'maps the shared store error to typed degraded metadata instead of raising through the tool boundary' do
          response = call_tool(server_with_retriever, 'codebase_retrieve', query: 'mailer')

          expect(response.error?).to be(true)
          expect(response.meta[:error_code]).to eq(:degraded_index)
          expect(response.meta[:degraded]).to be(true)
          expect(response.meta[:phase]).to eq('query')
          expect(response.meta[:stores]).to eq(%w[metadata])
          expect(response_text(response)).to include('degraded')
        end
      end

      context 'when a store failure carries database connection details' do
        let(:leak) { 'PG::ConnectionBad: server at "db-fakesecretmarker" failed for user "u-fakesecretmarker"' }
        let(:retriever) do
          instance_double(Woods::Retriever).tap do |r|
            allow(r).to receive(:retrieve)
              .and_raise(Woods::Retriever::StoreError.new("vector store call search failed: #{leak}", store: :vector))
          end
        end
        let(:bootstrap_state) do
          Woods::MCP::BootstrapState.new.tap { |s| s.mark(:degraded, reason: RuntimeError.new(leak)) }
        end
        let(:server_with_state) do
          described_class.build(
            index_dir: fixture_dir, retriever: retriever,
            bootstrap_state: bootstrap_state, response_format: :json
          )
        end

        it 'answers codebase_retrieve and woods_status without them' do
          retrieve = call_tool(server_with_state, 'codebase_retrieve', query: 'mailer')
          status = call_tool(server_with_state, 'woods_status')

          expect(retrieve.meta[:error_code]).to eq(:degraded_index)
          [retrieve, status].each do |response|
            expect(JSON.generate([response.content, response.meta])).not_to include('fakesecretmarker')
          end
          expect(response_text(retrieve)).to include('[REDACTED]')
        end
      end

      context 'when boot reported a hydration failure (M6)' do
        let(:bootstrap_state) do
          Woods::MCP::BootstrapState.new.tap do |s|
            s.record_hydration_failure(:metadata, RuntimeError.new('simulated I/O error'))
            s.mark(:degraded, reason: RuntimeError.new('simulated I/O error'))
          end
        end

        let(:server_with_state) do
          described_class.build(
            index_dir: fixture_dir, retriever: retriever,
            bootstrap_state: bootstrap_state, response_format: :json
          )
        end

        it 'answers codebase_retrieve with typed degraded metadata before running the pipeline' do
          response = call_tool(server_with_state, 'codebase_retrieve', query: 'User model')

          expect(response.error?).to be(true)
          expect(response.meta[:error_code]).to eq(:degraded_index)
          expect(response.meta[:degraded]).to be(true)
          expect(response.meta[:phase]).to eq('boot')
          expect(response.meta[:stores]).to eq(%w[metadata])
          expect(retriever).not_to have_received(:retrieve)
        end
      end
    end
  end

  # ── Operator tools ──────────────────────────────────────────────

  describe 'tool: pipeline_status' do
    context 'without operator configured' do
      it 'is not registered in tools/list when operator is missing' do
        tools = server.instance_variable_get(:@tools)
        expect(tools.keys).not_to include('pipeline_status')
      end
    end

    context 'with operator configured' do
      let(:status_reporter) do
        instance_double(Woods::Operator::StatusReporter).tap do |r|
          allow(r).to receive(:report).and_return({
                                                    status: :ok,
                                                    extracted_at: '2026-02-15T10:00:00Z',
                                                    total_units: 42,
                                                    counts: { 'models' => 10 },
                                                    git_sha: 'abc123',
                                                    git_branch: 'main',
                                                    staleness_seconds: 3600
                                                  })
        end
      end

      let(:operator) { { status_reporter: status_reporter } }

      let(:server_with_operator) do
        described_class.build(index_dir: served_index_dir, operator: operator, response_format: :json)
      end

      it 'returns pipeline status' do
        response = call_tool(server_with_operator, 'pipeline_status')
        data = parse_response(response)
        expect(data['status']).to eq('ok')
        expect(data['total_units']).to eq(42)
      end
    end
  end

  describe 'tool: pipeline_extract' do
    context 'without operator configured' do
      it 'is not registered in tools/list when operator is missing' do
        tools = server.instance_variable_get(:@tools)
        expect(tools.keys).not_to include('pipeline_extract')
      end
    end

    context 'with operator configured' do
      let(:guard) do
        instance_double(Woods::Operator::PipelineGuard).tap do |g|
          allow(g).to receive(:allow?).with(:extraction).and_return(true)
          allow(g).to receive(:record!).with(:extraction)
          allow(g).to receive(:state_status).and_return(:ok)
        end
      end

      let(:operator) { { pipeline_guard: guard } }

      let(:server_with_operator) do
        described_class.build(index_dir: served_index_dir, operator: operator, response_format: :json)
      end

      it 'returns started status and spawns a background thread' do
        wait_for_threads do
          response = call_tool(server_with_operator, 'pipeline_extract')
          data = parse_response(response)
          expect(data['status']).to eq('started')
          expect(data['message']).to include('background thread')
        end
      end

      it 'is rate-limited when guard denies with verified (:ok) cooldown state' do
        allow(guard).to receive(:allow?).with(:extraction).and_return(false)
        response = call_tool(server_with_operator, 'pipeline_extract')
        expect(response_text(response)).to include('rate-limited')
        expect(response.meta[:error_code]).to eq(:rate_limited)
      end

      # PipelineGuard#allow? fails closed on state it cannot verify, which
      # reads identically to a genuine cooldown from the boolean alone —
      # `:rate_limited, retry_after_seconds: 300` would be inaccurate public
      # metadata for state that will never resolve on its own.
      it 'reports cooldown_state_corrupt instead of rate_limited when guard state is corrupt' do
        allow(guard).to receive(:allow?).with(:extraction).and_return(false)
        allow(guard).to receive(:state_status).and_return(:corrupt)
        response = call_tool(server_with_operator, 'pipeline_extract')
        expect(response.meta[:error_code]).to eq(:cooldown_state_corrupt)
        expect(response_text(response)).not_to include('rate-limited')
      end

      it 'reports cooldown_state_unreadable instead of rate_limited when guard state is permission-denied' do
        allow(guard).to receive(:allow?).with(:extraction).and_return(false)
        allow(guard).to receive(:state_status).and_return(:permission_denied)
        response = call_tool(server_with_operator, 'pipeline_extract')
        expect(response.meta[:error_code]).to eq(:cooldown_state_unreadable)
        expect(response_text(response)).not_to include('rate-limited')
      end
    end
  end

  describe 'tool: pipeline_embed' do
    context 'without operator configured' do
      it 'is not registered in tools/list when operator is missing' do
        tools = server.instance_variable_get(:@tools)
        expect(tools.keys).not_to include('pipeline_embed')
      end
    end

    context 'with operator configured' do
      let(:guard) do
        instance_double(Woods::Operator::PipelineGuard).tap do |g|
          allow(g).to receive(:allow?).with(:embedding).and_return(true)
          allow(g).to receive(:record!).with(:embedding)
          allow(g).to receive(:state_status).and_return(:ok)
        end
      end

      let(:operator) { { pipeline_guard: guard } }

      let(:server_with_operator) do
        described_class.build(index_dir: served_index_dir, operator: operator, response_format: :json)
      end

      it 'returns started status and spawns a background thread' do
        wait_for_threads do
          response = call_tool(server_with_operator, 'pipeline_embed')
          data = parse_response(response)
          expect(data['status']).to eq('started')
          expect(data['message']).to include('background thread')
        end
      end

      it 'is rate-limited when guard denies' do
        allow(guard).to receive(:allow?).with(:embedding).and_return(false)
        response = call_tool(server_with_operator, 'pipeline_embed')
        expect(response_text(response)).to include('rate-limited')
      end
    end
  end

  describe 'tool: pipeline_extract incremental param' do
    let(:pipeline_output_dir) { Dir.mktmpdir('woods-mcp-incremental') }
    let(:guard) do
      instance_double(Woods::Operator::PipelineGuard).tap do |g|
        allow(g).to receive(:allow?).with(:extraction).and_return(true)
        allow(g).to receive(:record!).with(:extraction)
      end
    end

    let(:operator) { { pipeline_guard: guard } }

    let(:server_with_operator) do
      described_class.build(index_dir: served_index_dir, operator: operator, response_format: :json)
    end

    let(:mock_extractor) do
      double('Extractor', raise_on_publication_failure!: nil).tap do |e|
        allow(e).to receive(:extract_all)
        allow(e).to receive(:extract_changed)
      end
    end

    let(:extractor_class) { double('ExtractorClass', new: mock_extractor) }

    before do
      stub_const('Woods::Extractor', extractor_class)
      mock_config = Struct.new(:output_dir).new(pipeline_output_dir)
      Woods.configuration = mock_config
    end

    after do
      Woods.configuration = nil
      FileUtils.rm_rf(pipeline_output_dir)
    end

    it 'calls extract_changed with the supplied changed_files when incremental is true' do
      wait_for_threads do
        call_tool(server_with_operator, 'pipeline_extract',
                  incremental: true, changed_files: ['app/models/user.rb'])
      end
      expect(mock_extractor).to have_received(:extract_changed).with(['app/models/user.rb'])
    end

    it 'rejects incremental without changed_files instead of silently re-extracting nothing' do
      response = call_tool(server_with_operator, 'pipeline_extract', incremental: true)

      expect(response_text(response)).to include('changed_files')
      expect(mock_extractor).not_to have_received(:extract_changed)
    end

    it 'calls extract_all when incremental is false' do
      wait_for_threads { call_tool(server_with_operator, 'pipeline_extract', incremental: false) }
      expect(mock_extractor).to have_received(:extract_all)
    end
  end

  # pipeline_start only guards THIS process. The rake writers and the watch
  # daemon serialize on the on-disk PipelineLock, and an unlocked MCP
  # extraction was the sixth writer — free to rewrite the dependency graph
  # under any of them (#170).
  describe 'tool: pipeline_extract lock contention (#170)' do
    let(:guard) do
      instance_double(Woods::Operator::PipelineGuard).tap do |g|
        allow(g).to receive(:allow?).with(:extraction).and_return(true)
        allow(g).to receive(:record!).with(:extraction)
      end
    end

    let(:operator) { { pipeline_guard: guard } }

    let(:server_with_operator) do
      described_class.build(index_dir: served_index_dir, operator: operator, response_format: :json)
    end

    let(:tmp_output_dir) { Dir.mktmpdir('woods-mcp-lock') }

    let(:mock_extractor) do
      double('Extractor', raise_on_publication_failure!: nil).tap { |e| allow(e).to receive(:extract_all) }
    end

    before do
      stub_const('Woods::Extractor', double('ExtractorClass', new: mock_extractor))
      # Sitting out the real short wait on every contention example would
      # slow the suite for nothing.
      stub_const('Woods::MCP::Server::PIPELINE_LOCK_WAIT', 0)
      Woods.configuration = Struct.new(:output_dir).new(tmp_output_dir)
    end

    after do
      Woods.configuration = nil
      FileUtils.rm_rf(tmp_output_dir)
    end

    # A fresh lock held by "another process" — same name and directory the
    # rake writers and the daemon use: the index this server serves.
    def seed_foreign_lock!
      require 'woods/coordination/pipeline_lock'
      lock = Woods::Coordination::PipelineLock.new(
        lock_dir: served_index_dir, name: 'extraction', stale_timeout: 600
      )
      raise 'could not seed foreign lock' unless lock.acquire
    end

    it 'reports contention as a tool error instead of writing under another writer' do
      seed_foreign_lock!

      response = call_tool(server_with_operator, 'pipeline_extract')

      expect(response_text(response)).to include('extraction lock')
      expect(mock_extractor).not_to have_received(:extract_all)
    end

    it 'does not record the run against the guard cooldown on contention' do
      seed_foreign_lock!

      call_tool(server_with_operator, 'pipeline_extract')

      expect(guard).not_to have_received(:record!)
    end

    it 'releases the in-process pipeline flag on contention so the next attempt can run' do
      seed_foreign_lock!

      call_tool(server_with_operator, 'pipeline_extract')

      expect(described_class.send(:pipeline_start, :extraction)).to be(true)
      described_class.send(:pipeline_finish, :extraction)
    end

    it 'takes and releases the on-disk lock around a successful background run' do
      wait_for_threads { call_tool(server_with_operator, 'pipeline_extract') }

      expect(mock_extractor).to have_received(:extract_all)
      expect(Dir.children(served_index_dir).grep(/\.lock\z/)).to be_empty
    end

    # The served index and the configured output directory differ here: the
    # operator tool must lock the index it serves and extract into the same
    # place, never take a lock in `config.output_dir` while writing elsewhere.
    context 'when the configured output_dir is not the served index' do
      it 'ignores a lock held in the configured output_dir' do
        require 'woods/coordination/pipeline_lock'
        other = Woods::Coordination::PipelineLock.new(lock_dir: tmp_output_dir, name: 'extraction',
                                                      stale_timeout: 600)
        raise 'could not seed lock' unless other.acquire

        wait_for_threads { call_tool(server_with_operator, 'pipeline_extract') }

        expect(mock_extractor).to have_received(:extract_all)
      ensure
        other&.release
      end

      it 'extracts into the directory it locked' do
        locked_dirs = []
        allow(described_class).to receive(:build_extraction_lock).and_wrap_original do |original, dir|
          locked_dirs << dir
          original.call(dir)
        end
        extractor_class = double('ExtractorClass')
        allow(extractor_class).to receive(:new).and_return(mock_extractor)
        stub_const('Woods::Extractor', extractor_class)

        wait_for_threads { call_tool(server_with_operator, 'pipeline_extract') }

        expect(locked_dirs).to eq([served_index_dir])
        expect(extractor_class).to have_received(:new).with(output_dir: served_index_dir)
        expect(Dir.children(tmp_output_dir)).to be_empty
      end
    end
  end

  # Embedding writes the checkpoint, dump directories and metadata into the
  # same index directory the rake embed twins already lock — one lock domain
  # per index (#170). An unlocked MCP embed was free to interleave with
  # `woods:embed`, the rake extract writers, or the watch daemon.
  describe 'tool: pipeline_embed lock contention (#170)' do
    let(:guard) do
      instance_double(Woods::Operator::PipelineGuard).tap do |g|
        allow(g).to receive(:allow?).with(:embedding).and_return(true)
        allow(g).to receive(:record!).with(:embedding)
      end
    end

    let(:operator) { { pipeline_guard: guard } }

    let(:server_with_operator) do
      described_class.build(index_dir: served_index_dir, operator: operator, response_format: :json)
    end

    let(:tmp_output_dir) { Dir.mktmpdir('woods-mcp-embed-lock') }

    let(:mock_indexer) do
      double('Indexer').tap { |i| allow(i).to receive(:index_all) }
    end

    before do
      allow(Woods::Tasks).to receive(:build_embed_indexer).and_return(mock_indexer)
      # Sitting out the real short wait on every contention example would
      # slow the suite for nothing.
      stub_const('Woods::MCP::Server::PIPELINE_LOCK_WAIT', 0)
      Woods.configuration = Struct.new(:output_dir).new(tmp_output_dir)
    end

    after do
      Woods.configuration = nil
      FileUtils.rm_rf(tmp_output_dir)
    end

    # A fresh lock held by "another process" — same name and directory the
    # rake writers and the daemon use: the index this server serves.
    def seed_foreign_lock!
      require 'woods/coordination/pipeline_lock'
      lock = Woods::Coordination::PipelineLock.new(
        lock_dir: served_index_dir, name: 'extraction', stale_timeout: 600
      )
      raise 'could not seed foreign lock' unless lock.acquire
    end

    it 'reports contention as a tool error instead of embedding under another writer' do
      seed_foreign_lock!

      response = call_tool(server_with_operator, 'pipeline_embed')

      expect(response_text(response)).to include('extraction lock')
      expect(mock_indexer).not_to have_received(:index_all)
    end

    it 'does not record the run against the guard cooldown on contention' do
      seed_foreign_lock!

      call_tool(server_with_operator, 'pipeline_embed')

      expect(guard).not_to have_received(:record!)
    end

    it 'releases the in-process pipeline flag on contention so the next attempt can run' do
      seed_foreign_lock!

      call_tool(server_with_operator, 'pipeline_embed')

      expect(described_class.send(:pipeline_start, :embedding)).to be(true)
      described_class.send(:pipeline_finish, :embedding)
    end

    it 'takes and releases the on-disk lock around a successful background run' do
      wait_for_threads { call_tool(server_with_operator, 'pipeline_embed') }

      expect(mock_indexer).to have_received(:index_all)
      expect(Dir.children(served_index_dir).grep(/\.lock\z/)).to be_empty
    end

    it 'still locks the served index on an unconfigured host' do
      Woods.configuration = nil
      seed_foreign_lock!

      response = call_tool(server_with_operator, 'pipeline_embed')

      expect(response.meta[:error_code]).to eq(:locked)
      expect(mock_indexer).not_to have_received(:index_all)
    end

    it 'embeds into the directory it locked, not the configured output_dir' do
      locked_dirs = []
      allow(described_class).to receive(:build_extraction_lock).and_wrap_original do |original, dir|
        locked_dirs << dir
        original.call(dir)
      end

      wait_for_threads { call_tool(server_with_operator, 'pipeline_embed') }

      expect(locked_dirs).to eq([served_index_dir])
      expect(Woods::Tasks).to have_received(:build_embed_indexer).with(output_dir: served_index_dir)
      expect(Dir.children(tmp_output_dir)).to be_empty
    end
  end

  # L6: the rescue around the task-durability guard only covered
  # SystemCallError/IOError. A guard BUG raising anything else (TypeError,
  # NoMethodError, ...) escaped before the rescue ran and leaked the on-disk
  # lock — every later writer (rake, daemon, other MCP runs) blocked until
  # the stale window expired. The release must be ensure-based.
  describe 'run_pipeline_in_background lock release (L6)' do
    let(:tmp_output_dir) { Dir.mktmpdir('woods-mcp-l6-lock') }

    after do
      described_class.send(:pipeline_finish, :extraction)
      FileUtils.rm_rf(tmp_output_dir)
    end

    def build_lock
      require 'woods/coordination/pipeline_lock'
      Woods::Coordination::PipelineLock.new(
        lock_dir: tmp_output_dir, name: 'extraction', stale_timeout: 600
      )
    end

    def run_with_guard_raising(lock)
      described_class.send(
        :run_pipeline_in_background,
        kind: :extraction, tool: 'pipeline_extract', lock: lock,
        task_store: nil, respond: ->(_text) {}, respond_err: ->(*_args) {},
        runner: -> {}, started: -> {}, started_message: 'started'
      )
    end

    it 'releases the on-disk lock when the task guard raises a non-SystemCallError' do
      lock = build_lock
      expect(lock.acquire).to be(true)
      allow(described_class).to receive(:create_pipeline_task).and_raise(TypeError, 'guard bug')

      expect do
        run_with_guard_raising(lock)
      end.to raise_error(TypeError, /guard bug/)

      # The lock file is gone and a fresh contender can take the lock again.
      expect(Dir.children(tmp_output_dir).grep(/\.lock\z/)).to be_empty
      expect(build_lock.acquire).to be(true)
    end

    it 'still releases the on-disk lock on SystemCallError from the guard' do
      lock = build_lock
      expect(lock.acquire).to be(true)
      allow(described_class).to receive(:create_pipeline_task).and_raise(Errno::EACCES, 'permission denied')

      expect do
        run_with_guard_raising(lock)
      end.not_to raise_error

      expect(Dir.children(tmp_output_dir).grep(/\.lock\z/)).to be_empty
      expect(build_lock.acquire).to be(true)
    end
  end

  # MCP-3: a raising `lock.acquire` — a read-only or permission-restricted
  # index directory, which the documented Docker deployment makes easy — used
  # to escape between `pipeline_start` and the background hand-off. The
  # in-process flag leaked for the life of the process (every later call
  # answered `already_running`) and the escaping SystemCallError was relabeled
  # `corrupt_artifact` by ToolContract, a misdiagnosis of a permissions
  # failure. Distinct from L6, which fixed the same class of leak one layer
  # lower.
  describe 'pipeline lock acquisition that raises (MCP-3)' do
    let(:guard) do
      instance_double(Woods::Operator::PipelineGuard).tap do |g|
        allow(g).to receive(:allow?).and_return(true)
        allow(g).to receive(:record!)
      end
    end

    let(:server_with_operator) do
      described_class.build(index_dir: served_index_dir, operator: { pipeline_guard: guard }, response_format: :json)
    end

    let(:tmp_output_dir) { Dir.mktmpdir('woods-mcp-lock-raise') }

    before do
      stub_const('Woods::MCP::Server::PIPELINE_LOCK_WAIT', 0)
      Woods.configuration = Struct.new(:output_dir).new(tmp_output_dir)
      require 'woods/coordination/pipeline_lock'
    end

    after do
      described_class.send(:pipeline_finish, :extraction)
      Woods.configuration = nil
      FileUtils.rm_rf(tmp_output_dir)
    end

    it 'answers a typed lock error naming permissions, not a corrupt artifact' do
      allow_any_instance_of(Woods::Coordination::PipelineLock)
        .to receive(:acquire).and_raise(Errno::EACCES, 'read-only index dir')

      response = call_tool(server_with_operator, 'pipeline_extract')

      expect(response.error?).to be(true)
      expect(response.meta[:error_code]).to eq(:lock_unwritable)
      expect(response_text(response)).to include('lock')
      expect(response_text(response)).not_to include('unavailable or malformed')
    end

    it 'releases the in-process pipeline flag so a later attempt is not refused as already running' do
      allow_any_instance_of(Woods::Coordination::PipelineLock)
        .to receive(:acquire).and_raise(Errno::EACCES, 'read-only index dir')
      call_tool(server_with_operator, 'pipeline_extract')

      allow_any_instance_of(Woods::Coordination::PipelineLock)
        .to receive(:acquire).and_return(false)
      second = call_tool(server_with_operator, 'pipeline_extract')

      expect(second.meta[:error_code]).not_to eq(:already_running)
      expect(second.meta[:error_code]).to eq(:locked)
    end

    it 'releases the embedding flag on the pipeline_embed twin too' do
      allow_any_instance_of(Woods::Coordination::PipelineLock)
        .to receive(:acquire).and_raise(Errno::EROFS, 'read-only file system')

      first = call_tool(server_with_operator, 'pipeline_embed')
      expect(first.meta[:error_code]).to eq(:lock_unwritable)

      expect(described_class.send(:pipeline_start, :embedding)).to be(true)
      described_class.send(:pipeline_finish, :embedding)
    end
  end

  describe 'tool: pipeline_embed incremental param' do
    let(:guard) do
      instance_double(Woods::Operator::PipelineGuard).tap do |g|
        allow(g).to receive(:allow?).with(:embedding).and_return(true)
        allow(g).to receive(:record!).with(:embedding)
      end
    end

    let(:operator) { { pipeline_guard: guard } }

    let(:server_with_operator) do
      described_class.build(index_dir: served_index_dir, operator: operator, response_format: :json)
    end

    let(:mock_indexer) do
      double('Indexer').tap do |i|
        allow(i).to receive(:index_all)
        allow(i).to receive(:index_incremental)
      end
    end

    before do
      # The MCP pipeline_embed tool now delegates to Woods::Tasks.build_embed_indexer
      # so it picks up the same provider-tuned chunker/text-preparer wiring as
      # the rake task path. Stub at that seam.
      allow(Woods::Tasks).to receive(:build_embed_indexer).and_return(mock_indexer)
    end

    after do
      Woods.configuration = nil
    end

    it 'calls index_incremental when incremental is true' do
      wait_for_threads { call_tool(server_with_operator, 'pipeline_embed', incremental: true) }
      expect(mock_indexer).to have_received(:index_incremental)
    end

    it 'calls index_all when incremental is false' do
      wait_for_threads { call_tool(server_with_operator, 'pipeline_embed', incremental: false) }
      expect(mock_indexer).to have_received(:index_all)
    end
  end

  describe 'tool: trace_flow' do
    let(:mock_flow_doc) do
      instance_double(
        'Woods::FlowDocument',
        to_h: {
          entry_point: 'PostsController#create',
          route: { verb: 'POST', path: '/posts' },
          max_depth: 3,
          generated_at: '2026-02-17T00:00:00Z',
          steps: []
        }
      )
    end

    let(:mock_assembler) do
      instance_double(Woods::FlowAssembler).tap do |a|
        allow(a).to receive(:assemble).and_return(mock_flow_doc)
      end
    end

    before(:all) { require 'woods/flow_assembler' }

    before do
      allow(Woods::FlowAssembler).to receive(:new).and_return(mock_assembler)
    end

    it 'returns a flow document for a valid entry point' do
      response = call_tool(server, 'trace_flow', entry_point: 'PostsController#create')
      data = parse_response(response)
      expect(data['entry_point']).to eq('PostsController#create')
      expect(data).to have_key('steps')
      expect(data).to have_key('route')
    end

    it 'passes entry_point and max_depth to the assembler' do
      call_tool(server, 'trace_flow', entry_point: 'PostsController#create', depth: 5)
      expect(mock_assembler).to have_received(:assemble).with('PostsController#create', max_depth: 5)
    end

    it 'starts from a model callback event of an indexed model (W-5)' do
      call_tool(server, 'trace_flow', entry_point: 'Post@after_commit(create)')
      expect(mock_assembler).to have_received(:assemble).with('Post@after_commit(create)', max_depth: 3)
    end

    it 'refuses a model event of a unit that is not indexed' do
      response = call_tool(server, 'trace_flow', entry_point: 'Ghost@create')
      expect(response.error?).to be(true)
      expect(mock_assembler).not_to have_received(:assemble)
    end

    it 'uses default depth of 3 when not specified' do
      call_tool(server, 'trace_flow', entry_point: 'PostsController#index')
      expect(mock_assembler).to have_received(:assemble).with('PostsController#index', max_depth: 3)
    end

    it 'reuses the existing IndexReader instead of creating a new one' do
      # server is already built (which calls IndexReader.new once).
      # Verify that calling trace_flow does NOT create another IndexReader.
      server # force build
      expect(Woods::MCP::IndexReader).not_to receive(:new)
      call_tool(server, 'trace_flow', entry_point: 'PostsController#create')
    end

    it 'returns an MCP error response when assembly raises' do
      allow(mock_assembler).to receive(:assemble).and_raise(StandardError, 'unit not found')
      response = call_tool(server, 'trace_flow', entry_point: 'PostsController#action')
      expect(response.error?).to be(true)
      expect(response_text(response)).to include('trace_flow failed')
      expect(response_text(response)).to include('unit not found')
    end

    context 'with a precomputed flow JSON on disk' do
      let(:tmp_index_dir) { Dir.mktmpdir('woods-flows') }
      let(:precomputed_server) do
        described_class.build(index_dir: tmp_index_dir, response_format: :json, warmup: false)
      end
      let(:precomputed_payload) do
        {
          entry_point: 'PostsController#create',
          route: { verb: 'POST', path: '/posts' },
          max_depth: 3,
          generated_at: '2026-04-24T00:00:00Z',
          steps: [
            {
              unit: 'PostsController#create',
              type: 'controller',
              file_path: 'app/controllers/posts_controller.rb',
              operations: [
                { type: 'call', target: 'Post', method: 'create!', line: 7 },
                { type: 'response', status_code: 201, render_method: 'render', line: 9 }
              ]
            }
          ]
        }
      end

      before do
        FileUtils.cp_r(File.join(fixture_dir, 'controllers'), tmp_index_dir)
        FileUtils.mkdir_p(File.join(tmp_index_dir, 'flows'))
        File.write(
          File.join(tmp_index_dir, 'manifest.json'),
          JSON.pretty_generate(total_units: 0, counts: {})
        )
        File.write(
          File.join(tmp_index_dir, 'dependency_graph.json'),
          JSON.pretty_generate(nodes: {}, edges: {}, reverse: {})
        )
        File.write(
          File.join(tmp_index_dir, 'flows', 'PostsController_create.json'),
          JSON.pretty_generate(precomputed_payload)
        )
      end

      after { FileUtils.remove_entry(tmp_index_dir) if File.directory?(tmp_index_dir) }

      it 'serves the precomputed JSON and bypasses FlowAssembler' do
        expect(Woods::FlowAssembler).not_to receive(:new)

        response = call_tool(precomputed_server, 'trace_flow', entry_point: 'PostsController#create')
        data = parse_response(response)

        expect(data['entry_point']).to eq('PostsController#create')
        expect(data['steps']).not_to be_empty
        expect(data['steps'].first['operations'].size).to eq(2)
      end

      it 'serves carried-forward pre-upgrade flow JSON at default depth until a full rebuild replaces it' do
        allow(Woods::FlowAssembler).to receive(:new).and_call_original
        FileUtils.mkdir_p(File.join(tmp_index_dir, 'services'))

        controller_unit = {
          identifier: 'OrdersController',
          type: 'controller',
          file_path: 'app/controllers/orders_controller.rb',
          source_code: <<~RUBY,
            class OrdersController < ApplicationController
              def create
                OrderService.validate(params)
                OrderService.charge(params)
              end
            end
          RUBY
          dependencies: [{ type: 'service', target: 'OrderService', via: 'call' }],
          metadata: { actions: ['create'] }
        }
        service_unit = {
          identifier: 'OrderService',
          type: 'service',
          file_path: 'app/services/order_service.rb',
          source_code: <<~RUBY,
            class OrderService
              def self.validate(params)
                Validator.check(params)
              end

              def self.charge(params)
                @order.with_lock { Gateway.capture(params) }
              end
            end
          RUBY
          dependencies: [],
          metadata: {}
        }
        old_flow = {
          entry_point: 'OrdersController#create',
          route: nil,
          max_depth: 3,
          generated_at: '2026-01-01T00:00:00Z',
          steps: [
            {
              unit: 'OrdersController#create',
              type: 'controller',
              file_path: 'app/controllers/orders_controller.rb',
              operations: [
                { type: 'call', target: 'OrderService', method: 'validate', line: 3 },
                { type: 'call', target: 'OrderService', method: 'charge', line: 4 }
              ]
            },
            {
              unit: 'OrderService',
              type: 'service',
              file_path: 'app/services/order_service.rb',
              operations: [
                { type: 'transaction', receiver: '@order', line: 7, nested: [] }
              ]
            }
          ]
        }

        filename_helper = Object.new.extend(Woods::FilenameUtils)
        File.write(
          File.join(tmp_index_dir, 'controllers', filename_helper.collision_safe_filename('OrdersController')),
          JSON.pretty_generate(controller_unit)
        )
        File.write(
          File.join(tmp_index_dir, 'controllers', '_index.json'),
          JSON.pretty_generate([{ identifier: 'OrdersController', file_path: controller_unit[:file_path] }])
        )
        File.write(
          File.join(tmp_index_dir, 'services', filename_helper.collision_safe_filename('OrderService')),
          JSON.pretty_generate(service_unit)
        )
        File.write(
          File.join(tmp_index_dir, 'services', '_index.json'),
          JSON.pretty_generate([{ identifier: 'OrderService', file_path: service_unit[:file_path] }])
        )
        File.write(
          File.join(tmp_index_dir, 'dependency_graph.json'),
          JSON.pretty_generate(
            nodes: {
              'OrdersController' => { type: 'controller', file_path: controller_unit[:file_path] },
              'OrderService' => { type: 'service', file_path: service_unit[:file_path] }
            },
            edges: {
              'OrdersController' => [{ target: 'OrderService', via: 'call' }],
              'OrderService' => []
            },
            reverse: { 'OrderService' => ['OrdersController'] }
          )
        )
        old_flow_path = File.join(tmp_index_dir, 'flows', 'OrdersController_create.json')
        File.write(old_flow_path, JSON.pretty_generate(old_flow))

        # Pre-upgrade boundary: default trace_flow serves the carried-forward precomputed file.
        stale = parse_response(call_tool(precomputed_server, 'trace_flow', entry_point: 'OrdersController#create'))
        stale_service_steps = stale['steps'].select { |step| step['unit'] == 'OrderService' }
        expect(stale_service_steps.size).to eq(1)
        expect(stale_service_steps.first['operations'].first).not_to have_key('method')

        # After a full extract replaces/clears the pre-upgrade file, reassembly emits both method ports and with_lock.
        FileUtils.rm(old_flow_path)
        fresh = parse_response(call_tool(precomputed_server, 'trace_flow', entry_point: 'OrdersController#create'))
        fresh_service_steps = fresh['steps'].select { |step| step['unit'] == 'OrderService' }
        expect(fresh_service_steps.size).to eq(2)
        expect(fresh_service_steps.last['operations'].first).to include(
          'type' => 'transaction', 'method' => 'with_lock'
        )
      end

      it 'reassembles via FlowAssembler when the caller requests a depth different from precomputed max_depth' do
        [0, 1, 5].each do |requested_depth|
          call_tool(precomputed_server, 'trace_flow', entry_point: 'PostsController#create', depth: requested_depth)
          expect(mock_assembler).to have_received(:assemble)
            .with('PostsController#create', max_depth: requested_depth)
        end
      end

      it 'falls back to FlowAssembler when no precomputed JSON exists for the entry point' do
        response = call_tool(precomputed_server, 'trace_flow', entry_point: 'PostsController#destroy')
        expect(mock_assembler).to have_received(:assemble).with('PostsController#destroy', max_depth: 3)
        expect(parse_response(response)['entry_point']).to eq('PostsController#create')
      end

      it 'degrades to reassembly when the precomputed file is torn or mis-encoded, not internal_error' do
        # Bytes invalid in UTF-8 *and* truncated mid-document — what a torn
        # pre-#190 plain File.write left behind. Before the EncodingError
        # rescue, this escaped load_precomputed_flow and trace_flow answered
        # internal_error instead of reassembling.
        File.binwrite(
          File.join(tmp_index_dir, 'flows', 'PostsController_edit.json'),
          "{\"entry_point\": \"PostsController#edit\xFF".b
        )

        response = call_tool(precomputed_server, 'trace_flow', entry_point: 'PostsController#edit')

        expect(response.error?).to be(false)
        expect(mock_assembler).to have_received(:assemble).with('PostsController#edit', max_depth: 3)
      end
    end

    describe '.load_precomputed_flow' do
      let(:tmp_dir) { Dir.mktmpdir('woods-flows-helper') }

      after { FileUtils.remove_entry(tmp_dir) if File.directory?(tmp_dir) }

      it 'returns nil when the entry point has no method suffix' do
        expect(described_class.send(:load_precomputed_flow, tmp_dir, 'PostsController')).to be_nil
      end

      it 'returns nil when the file is absent' do
        expect(described_class.send(:load_precomputed_flow, tmp_dir, 'X#y')).to be_nil
      end

      it 'translates namespaced controllers via :: → __' do
        FileUtils.mkdir_p(File.join(tmp_dir, 'flows'))
        File.write(
          File.join(tmp_dir, 'flows', 'Admin__PostsController_create.json'),
          JSON.pretty_generate(entry_point: 'Admin::PostsController#create', steps: [])
        )
        doc = described_class.send(:load_precomputed_flow, tmp_dir, 'Admin::PostsController#create')
        expect(doc).to be_a(Woods::FlowDocument)
        expect(doc.entry_point).to eq('Admin::PostsController#create')
      end

      it 'returns nil when the JSON file is corrupt' do
        FileUtils.mkdir_p(File.join(tmp_dir, 'flows'))
        File.write(File.join(tmp_dir, 'flows', 'X_y.json'), 'not json')
        expect(described_class.send(:load_precomputed_flow, tmp_dir, 'X#y')).to be_nil
      end

      it 'does not read files outside flows/ for traversal-shaped entry points' do
        # "../evil#x" used to resolve to <tmp_dir>/flows/../evil_x.json —
        # i.e. a file OUTSIDE the flows dir. The allow-list must neutralize
        # path separators and dots.
        FileUtils.mkdir_p(File.join(tmp_dir, 'flows'))
        File.write(
          File.join(tmp_dir, 'evil_x.json'),
          JSON.pretty_generate(entry_point: 'stolen', steps: [])
        )
        expect(described_class.send(:load_precomputed_flow, tmp_dir, '../evil#x')).to be_nil
      end

      it 'reads non-ASCII flow content under the suite US-ASCII default external encoding' do
        # The suite runs under LANG=C (US-ASCII default external) — a bare
        # File.read here used to tag the UTF-8 bytes US-ASCII, so JSON.parse
        # raised Encoding::InvalidByteSequenceError past the old rescue list
        # and trace_flow reported internal_error (B-078 / #190).
        payload = JSON.pretty_generate(
          entry_point: 'X#y',
          steps: [
            { unit: 'X#y', type: 'controller',
              operations: [{ type: 'call', target: 'Svc', args_hint: 'label — em dash' }] }
          ]
        )
        Woods::AtomicFile.write(File.join(tmp_dir, 'flows', 'X_y.json'), payload)

        doc = described_class.send(:load_precomputed_flow, tmp_dir, 'X#y')
        expect(doc).to be_a(Woods::FlowDocument)
        # from_h deep-symbolizes keys.
        expect(doc.steps.first[:operations].first[:args_hint]).to eq('label — em dash')
      end

      it 'returns nil (degrades) when the file is torn mid-write with bytes invalid in UTF-8' do
        # Both failure modes at once: truncated JSON and a byte invalid in
        # UTF-8. Depending on json-gem version this raises JSON::ParserError
        # or an EncodingError — either must degrade to nil, never escape.
        FileUtils.mkdir_p(File.join(tmp_dir, 'flows'))
        File.binwrite(File.join(tmp_dir, 'flows', 'X_y.json'), "{\"entry_point\": \"X#y\xFF".b)

        expect(described_class.send(:load_precomputed_flow, tmp_dir, 'X#y')).to be_nil
      end

      it 'resolves a flow even when a legacy flow_index.json holds another machine absolute paths' do
        # Pre-#190 indexes persisted the extraction machine's absolute paths
        # in flow_index.json (e.g. container-side /app/...). The reader never
        # consults those values — it derives the filename from the entry
        # point and joins its OWN index_dir — so legacy indexes keep
        # resolving with no migration.
        FileUtils.mkdir_p(File.join(tmp_dir, 'flows'))
        File.write(
          File.join(tmp_dir, 'flows', 'flow_index.json'),
          JSON.pretty_generate('X#y' => '/app/tmp/woods/flows/X_y.json')
        )
        File.write(
          File.join(tmp_dir, 'flows', 'X_y.json'),
          JSON.pretty_generate(entry_point: 'X#y', steps: [])
        )

        doc = described_class.send(:load_precomputed_flow, tmp_dir, 'X#y')
        expect(doc).to be_a(Woods::FlowDocument)
        expect(doc.entry_point).to eq('X#y')
      end

      it 'resolves flows written by FlowPrecomputer after the index dir moves to a new mount point' do
        require 'woods/flow_precomputer'

        controller = Woods::ExtractedUnit.new(
          type: :controller,
          identifier: 'PostsController',
          file_path: 'app/controllers/posts_controller.rb'
        )
        controller.metadata = { actions: %w[create] }
        graph = Woods::DependencyGraph.new
        graph.register(controller)

        source_dir = Dir.mktmpdir('woods-flows-source')
        begin
          # FlowAssembler.new is stubbed to mock_assembler in this describe,
          # so the precomputer writes mock_flow_doc's payload.
          Woods::FlowPrecomputer.new(units: [controller], graph: graph, output_dir: source_dir).precompute

          moved_dir = File.join(tmp_dir, 'relocated-index')
          FileUtils.mv(source_dir, moved_dir)

          doc = described_class.send(:load_precomputed_flow, moved_dir, 'PostsController#create')
          expect(doc).to be_a(Woods::FlowDocument)
          expect(doc.entry_point).to eq('PostsController#create')
        ensure
          FileUtils.rm_rf(source_dir)
        end
      end
    end
  end

  describe 'pipeline serialization (pipeline_start/pipeline_finish)' do
    after do
      # Release any lock this group's examples may have left held.
      described_class.send(:pipeline_finish, :extraction)
    end

    it 'has an eagerly-initialized mutex (no lazy ||= race under the HTTP transport)' do
      expect(described_class.instance_variable_get(:@pipeline_mutex)).to be_a(Mutex)
    end

    it 'admits exactly one starter for a given kind until it finishes' do
      expect(described_class.send(:pipeline_start, :extraction)).to be(true)
      expect(described_class.send(:pipeline_start, :extraction)).to be(false)

      described_class.send(:pipeline_finish, :extraction)
      expect(described_class.send(:pipeline_start, :extraction)).to be(true)
    end

    it 'admits exactly one starter under concurrent contention' do
      described_class.send(:pipeline_finish, :extraction) # ensure released
      results = Queue.new
      barrier = Queue.new

      threads = 25.times.map do
        Thread.new do
          barrier.pop # release all threads together
          results << described_class.send(:pipeline_start, :extraction)
        end
      end
      25.times { barrier << true }
      threads.each(&:join)

      admitted = Array.new(25) { results.pop }.count(true)
      expect(admitted).to eq(1)
    end
  end

  describe '.coerce_integer' do
    it 'passes Integer through unchanged' do
      expect(described_class.send(:coerce_integer, 7)).to eq(7)
    end

    it 'passes nil through unchanged' do
      expect(described_class.send(:coerce_integer, nil)).to be_nil
    end

    it 'converts a numeric-shaped String to Integer' do
      expect(described_class.send(:coerce_integer, '42')).to eq(42)
      expect(described_class.send(:coerce_integer, '-5')).to eq(-5)
      expect(described_class.send(:coerce_integer, '+12')).to eq(12)
    end

    it 'raises ArgumentError for junk strings instead of silently returning 0' do
      expect { described_class.send(:coerce_integer, 'abc') }
        .to raise_error(ArgumentError, /expected integer/)
      expect { described_class.send(:coerce_integer, '1abc') }
        .to raise_error(ArgumentError, /expected integer/)
      expect { described_class.send(:coerce_integer, '') }
        .to raise_error(ArgumentError, /expected integer/)
    end

    it 'raises ArgumentError for non-integer scalar types' do
      expect { described_class.send(:coerce_integer, 3.14) }
        .to raise_error(ArgumentError, /expected integer/)
      expect { described_class.send(:coerce_integer, true) }
        .to raise_error(ArgumentError, /expected integer/)
      expect { described_class.send(:coerce_integer, []) }
        .to raise_error(ArgumentError, /expected integer/)
    end
  end

  describe 'tool: session_trace' do
    before(:all) { require 'woods/session_tracer/session_flow_assembler' }

    context 'without session store configured' do
      before do
        mock_config = Struct.new(:session_store).new(nil)
        Woods.configuration = mock_config
      end

      after { Woods.configuration = nil }

      it 'is not registered in tools/list when session_store is missing' do
        # Rebuild server so the session_tracer_wired? check sees the mock config.
        srv = described_class.build(index_dir: fixture_dir, response_format: :json)
        tools = srv.instance_variable_get(:@tools)
        expect(tools.keys).not_to include('session_trace')
      end
    end

    context 'with a record-only store (missing read/sessions)' do
      let(:record_only_store) do
        Class.new do
          def record(_session_id, _data); end
          # no :read / :sessions
        end.new
      end

      before do
        Woods.configuration = Struct.new(:session_store).new(record_only_store)
      end

      after { Woods.configuration = nil }

      it 'refuses to register session_trace when the store cannot answer reads' do
        srv = described_class.build(index_dir: fixture_dir, response_format: :json)
        tools = srv.instance_variable_get(:@tools)
        expect(tools.keys).not_to include('session_trace')
      end
    end

    context 'with session store configured' do
      let(:mock_store) do
        instance_double(Woods::SessionTracer::FileStore).tap do |s|
          allow(s).to receive(:read).with('sess1').and_return([
                                                                {
                                                                  'method' => 'GET', 'path' => '/posts',
                                                                  'controller' => 'PostsController',
                                                                  'action' => 'index',
                                                                  'status' => 200, 'duration_ms' => 12
                                                                }
                                                              ])
          # session_tracer_wired? probes for :sessions before registering
          # the tool — stub it so the wire-up check passes without having
          # to assert on any particular return value.
          allow(s).to receive(:sessions).and_return([])
        end
      end

      let(:mock_doc) do
        instance_double(
          'Woods::SessionTracer::SessionFlowDocument',
          to_markdown: "## Session: sess1\n_Generated at 2026-02-18T00:00:00Z | 1 requests | ~42 tokens_"
        )
      end

      let(:mock_assembler) do
        instance_double(Woods::SessionTracer::SessionFlowAssembler).tap do |a|
          allow(a).to receive(:assemble).and_return(mock_doc)
        end
      end

      before do
        mock_config = Struct.new(:session_store).new(mock_store)
        Woods.configuration = mock_config
        allow(Woods::SessionTracer::SessionFlowAssembler).to receive(:new).and_return(mock_assembler)
      end

      after { Woods.configuration = nil }

      it 'calls the assembler with session_id and default parameters' do
        call_tool(server, 'session_trace', session_id: 'sess1')
        expect(mock_assembler).to have_received(:assemble).with('sess1', budget: 8000, depth: 1)
      end

      it 'passes custom budget and depth to the assembler' do
        call_tool(server, 'session_trace', session_id: 'sess1', budget: 4000, depth: 2)
        expect(mock_assembler).to have_received(:assemble).with('sess1', budget: 4000, depth: 2)
      end

      it 'returns the markdown from the session flow document' do
        response = call_tool(server, 'session_trace', session_id: 'sess1')
        text = response_text(response)
        expect(text).to include('Session: sess1')
      end

      it 'returns a structured internal error when assembly raises' do
        allow(mock_assembler).to receive(:assemble).and_raise(StandardError, 'store unavailable')
        response = call_tool(server, 'session_trace', session_id: 'sess1')
        expect(response_text(response)).to include('store unavailable')
        expect(response.error?).to be(true)
        expect(response.meta[:error_code]).to eq(:internal_error)
      end
    end
  end

  describe 'tool: pipeline_repair' do
    context 'without operator configured' do
      it 'is not registered in tools/list when operator is missing' do
        tools = server.instance_variable_get(:@tools)
        expect(tools.keys).not_to include('pipeline_repair')
      end
    end
  end

  # ── Feedback tools ─────────────────────────────────────────────

  describe 'tool: retrieval_rate' do
    context 'without feedback store configured' do
      it 'is not registered in tools/list when feedback_store is missing' do
        tools = server.instance_variable_get(:@tools)
        expect(tools.keys).not_to include('retrieval_rate')
      end
    end

    context 'with feedback store configured' do
      let(:feedback_store) do
        instance_double(Woods::Feedback::Store).tap do |s|
          allow(s).to receive(:record_rating)
        end
      end

      let(:server_with_feedback) do
        described_class.build(index_dir: fixture_dir, feedback_store: feedback_store, response_format: :json)
      end

      it 'records a rating and returns confirmation' do
        response = call_tool(server_with_feedback, 'retrieval_rate', query: 'User model', score: 4)
        data = parse_response(response)
        expect(data['recorded']).to be true
        expect(data['score']).to eq(4)
        expect(feedback_store).to have_received(:record_rating).with(query: 'User model', score: 4, comment: nil)
      end
    end
  end

  describe 'tool: retrieval_report_gap' do
    context 'without feedback store configured' do
      it 'is not registered in tools/list when feedback_store is missing' do
        tools = server.instance_variable_get(:@tools)
        expect(tools.keys).not_to include('retrieval_report_gap')
      end
    end
  end

  describe 'tool: retrieval_explain' do
    context 'without feedback store configured' do
      it 'is not registered in tools/list when feedback_store is missing' do
        tools = server.instance_variable_get(:@tools)
        expect(tools.keys).not_to include('retrieval_explain')
      end
    end

    context 'with feedback store configured' do
      let(:feedback_store) do
        instance_double(Woods::Feedback::Store).tap do |s|
          allow(s).to receive(:ratings).and_return([
                                                     { 'query' => 'test', 'score' => 4,
                                                       'timestamp' => '2026-02-15T10:00:00Z' }
                                                   ])
          allow(s).to receive(:gaps).and_return([])
          allow(s).to receive(:average_score).and_return(4.0)
        end
      end

      let(:server_with_feedback) do
        described_class.build(index_dir: fixture_dir, feedback_store: feedback_store, response_format: :json)
      end

      it 'returns feedback statistics' do
        response = call_tool(server_with_feedback, 'retrieval_explain')
        data = parse_response(response)
        expect(data['total_ratings']).to eq(1)
        expect(data['average_score']).to eq(4.0)
        expect(data['total_gaps']).to eq(0)
      end
    end
  end

  describe 'tool: retrieval_suggest' do
    context 'without feedback store configured' do
      it 'is not registered in tools/list when feedback_store is missing' do
        tools = server.instance_variable_get(:@tools)
        expect(tools.keys).not_to include('retrieval_suggest')
      end
    end
  end

  context 'with markdown format' do
    let(:md_server) { described_class.build(index_dir: fixture_dir, response_format: :markdown) }

    it 'renders lookup as markdown' do
      response = call_tool(md_server, 'lookup', identifier: 'Post')
      text = response_text(response)
      expect(text).to include('## Post (model)')
      expect(text).to include('```ruby')
      expect(text).not_to start_with('{')
    end

    it 'renders search as markdown' do
      response = call_tool(md_server, 'search', query: 'Post')
      text = response_text(response)
      expect(text).to include('## Search: "Post"')
      expect(text).to include('results returned')
      expect(text).not_to start_with('{')
    end

    it 'renders dependencies as markdown' do
      response = call_tool(md_server, 'dependencies', identifier: 'Comment')
      text = response_text(response)
      expect(text).to include('## Dependencies of Comment')
      expect(text).not_to start_with('{')
    end

    it 'renders structure as markdown' do
      response = call_tool(md_server, 'structure')
      text = response_text(response)
      expect(text).to include('## Codebase Structure')
      expect(text).not_to start_with('{')
    end

    it 'renders pagerank as markdown table' do
      response = call_tool(md_server, 'pagerank')
      text = response_text(response)
      expect(text).to include('## PageRank Scores')
      expect(text).to include('| Rank | Identifier | Type | Score |')
      expect(text).not_to start_with('{')
    end
  end

  describe 'resource template: codebase://unit/{identifier}' do
    it 'returns unit data for a valid identifier' do
      contents = read_resource(server, 'codebase://unit/Post')
      data = JSON.parse(contents.first[:text])
      expect(data['identifier']).to eq('Post')
      expect(data['type']).to eq('model')
    end

    it 'returns not found for an invalid identifier' do
      expect do
        read_resource(server, 'codebase://unit/NonExistent')
      end.to raise_error(MCP::Server::ResourceNotFoundError)
    end
  end

  describe 'resource template: codebase://type/{type}' do
    it 'returns all units of the given type' do
      contents = read_resource(server, 'codebase://type/model')
      data = JSON.parse(contents.first[:text])
      identifiers = data.map { |u| u['identifier'] }
      expect(identifiers).to contain_exactly('Post', 'Comment')
    end

    it 'returns empty array for unknown type' do
      expect do
        read_resource(server, 'codebase://type/nonexistent')
      end.to raise_error(MCP::Server::ResourceNotFoundError)
    end
  end

  # ────────────────────────────────────────────────────────────────────
  # Integer coercion (Issue A: MCP clients may send "2" instead of 2)
  # ────────────────────────────────────────────────────────────────────

  describe 'integer parameter coercion' do
    it 'coerces string limit in search tool' do
      response = call_tool(server, 'search', query: 'o', limit: '1')
      data = parse_response(response)
      expect(data['results'].size).to eq(1)
    end

    it 'coerces string depth in dependencies tool' do
      response = call_tool(server, 'dependencies', identifier: 'Comment', depth: '1')
      data = parse_response(response)
      expect(data['root']).to eq('Comment')
    end

    it 'coerces string budget in codebase_retrieve tool' do
      # Without a retriever, the tool returns a fallback message regardless of budget,
      # but the coercion must not raise on the string value.
      response = call_tool(server, 'codebase_retrieve', query: 'test', budget: '4000')
      expect(response_text(response)).to include('disabled')
    end
  end

  # ────────────────────────────────────────────────────────────────────
  # Helpers
  # ────────────────────────────────────────────────────────────────────

  # Call a tool on the server by name with the given arguments.
  # MCP stores tools as Hash<String, Class>.
  # Publish a second unit named Post under factories/ so the identifier is
  # shared across two types; manifest counts must match the typed index.
  def add_factory_named_post(dir)
    FileUtils.mkdir_p(File.join(dir, 'factories'))
    unit = { 'identifier' => 'Post', 'type' => 'factory', 'file_path' => 'spec/factories/posts.rb',
             'namespace' => nil, 'source_code' => "FactoryBot.define { factory :post }\n" }
    File.write(File.join(dir, 'factories', "Post_#{Digest::SHA256.hexdigest('Post')[0, 8]}.json"), JSON.generate(unit))
    File.write(File.join(dir, 'factories', '_index.json'),
               JSON.generate([{ 'identifier' => 'Post', 'file_path' => unit['file_path'], 'namespace' => nil,
                                'estimated_tokens' => 10, 'chunk_count' => 1 }]))
    manifest = JSON.parse(File.read(File.join(dir, 'manifest.json')))
    manifest['counts']['factories'] = 1
    manifest['total_units'] = manifest['total_units'].to_i + 1
    File.write(File.join(dir, 'manifest.json'), JSON.generate(manifest))
  end

  def call_tool(server, tool_name, **args)
    tools = server.instance_variable_get(:@tools)
    tool_class = tools[tool_name]
    raise "Tool not found: #{tool_name}" unless tool_class

    tool_class.call(**args, server_context: {})
  end

  # Extract the text content from a tool response.
  def response_text(response)
    response.content.first[:text]
  end

  # Parse JSON from a tool response.
  def parse_response(response)
    JSON.parse(response_text(response))
  end

  # Call the resources_read_handler on the server.
  def read_resource(server, uri)
    handler = server.instance_variable_get(:@handlers)
    read_handler = handler[MCP::Methods::RESOURCES_READ]
    read_handler.call(uri: uri)
  end
end
