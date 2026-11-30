# frozen_string_literal: true

require 'spec_helper'
require 'woods/mcp/tool_response_renderer'
require 'woods/mcp/renderers/markdown_renderer'
require 'woods/mcp/renderers/claude_renderer'
require 'woods/mcp/renderers/plain_renderer'
require 'woods/mcp/renderers/json_renderer'

RSpec.describe Woods::MCP::ToolResponseRenderer do
  describe '.for' do
    it 'returns a MarkdownRenderer for :markdown' do
      expect(described_class.for(:markdown)).to be_a(Woods::MCP::Renderers::MarkdownRenderer)
    end

    it 'returns a ClaudeRenderer for :claude' do
      expect(described_class.for(:claude)).to be_a(Woods::MCP::Renderers::ClaudeRenderer)
    end

    it 'returns a PlainRenderer for :plain' do
      expect(described_class.for(:plain)).to be_a(Woods::MCP::Renderers::PlainRenderer)
    end

    it 'returns a JsonRenderer for :json' do
      expect(described_class.for(:json)).to be_a(Woods::MCP::Renderers::JsonRenderer)
    end

    it 'raises ArgumentError for unknown format' do
      expect { described_class.for(:xml) }.to raise_error(ArgumentError, /Unknown format/)
    end
  end

  describe '#render' do
    let(:renderer) { described_class.for(:markdown) }

    it 'dispatches to render_<tool_name> when method exists' do
      data = unit_fixture
      result = renderer.render(:lookup, data)
      expect(result).to include('## Post (model)')
    end

    it 'falls back to render_default for unknown tool names' do
      result = renderer.render(:unknown_tool, { 'key' => 'value' })
      expect(result).to include('key')
    end
  end

  describe 'semantic equivalence across formats' do
    it 'preserves the same material facts in JSON, Markdown, plain, and Claude output' do
      cases = {
        lookup: [unit_fixture, ['Post', 'model', 'app/models/post.rb', 'has_many :comments']],
        search: [search_fixture.merge('partial' => true, 'note' => 'scan capped'),
                 ['Post', 'PostsController', '2', 'partial', 'scan capped']],
        dependencies: [traversal_fixture, %w[Comment Post]],
        dependents: [traversal_fixture.merge('root' => 'Post'), %w[Post Comment]],
        structure: [structure_fixture, ['8.1.2', 'abc1234', 'models', '2']],
        graph_analysis: [graph_analysis_fixture.merge('hubs_total' => 10, 'hubs_truncated' => true),
                         %w[PostsController Post 10 truncated]],
        domain_clusters: [domain_clusters_fixture, %w[Billing Invoice PaymentService 2]],
        pagerank: [pagerank_fixture, ['Post', '0.5', '3']],
        framework: [framework_fixture, ['ActiveRecord', 'ActiveRecord::Base', 'rails_source']],
        recent_changes: [recent_changes_fixture, ['Post', '2026-01-15', 'dev@example.com']],
        trace_flow: [trace_flow_fixture, ['PostsController#create', '/posts', 'Post', 'create!']]
      }

      aggregate_failures do
        cases.each do |tool, (payload, facts)|
          described_class::VALID_FORMATS.each do |format|
            output = described_class.for(format).render(tool, payload)
            expect(output).to be_a(String), "#{tool}/#{format}"
            facts.each { |fact| expect(output).to include(fact), "#{tool}/#{format}: #{fact}" }
          end
        end
      end
    end

    it 'preserves search match fields and graph pagination offsets in every format' do
      search = search_fixture
      search['results'][0]['match_field'] = 'source_code'
      graph = graph_analysis_fixture.merge(
        'hubs_total' => 9,
        'hubs_truncated' => true,
        'hubs_offset' => 2
      )

      aggregate_failures do
        described_class::VALID_FORMATS.each do |format|
          search_output = described_class.for(format).render(:search, search)
          graph_output = described_class.for(format).render(:graph_analysis, graph)
          expect(search_output).to include('source_code'), "search/#{format}"
          expect(graph_output).to include('offset'), "graph_analysis/#{format}"
          expect(graph_output).to include('2'), "graph_analysis/#{format}"
        end
      end
    end
  end

  # ── JSON Renderer ──────────────────────────────────────────────────

  describe Woods::MCP::Renderers::JsonRenderer do
    let(:renderer) { described_class.new }

    it 'returns pretty-printed JSON for any data' do
      data = { 'key' => 'value', 'count' => 42 }
      result = renderer.render(:lookup, data)
      expect(JSON.parse(result)).to eq(data)
    end

    it 'handles arrays' do
      data = [1, 2, 3]
      result = renderer.render_default(data)
      expect(JSON.parse(result)).to eq(data)
    end
  end

  # ── Markdown Renderer ──────────────────────────────────────────────

  describe Woods::MCP::Renderers::MarkdownRenderer do
    let(:renderer) { described_class.new }

    describe '#render_lookup' do
      it 'renders unit with heading, file path, and source' do
        result = renderer.render(:lookup, unit_fixture)
        expect(result).to include('## Post (model)')
        expect(result).to include('**File:** `app/models/post.rb`')
        expect(result).to include('```ruby')
        expect(result).to include('has_many :comments')
        expect(result).to include('```')
      end

      it 'renders dependents section' do
        result = renderer.render(:lookup, unit_fixture)
        expect(result).to include('### Dependents')
        expect(result).to include('- Comment')
        expect(result).to include('- PostsController')
      end

      it 'renders metadata section' do
        result = renderer.render(:lookup, unit_fixture)
        expect(result).to include('### Metadata')
        expect(result).to include('**table_name:** posts')
      end

      it 'returns not found for nil data' do
        expect(renderer.render(:lookup, nil)).to eq('Unit not found')
      end

      it 'returns not found for empty hash' do
        expect(renderer.render(:lookup, {})).to eq('Unit not found')
      end

      it 'omits source section when source_code is absent' do
        data = unit_fixture.except('source_code')
        result = renderer.render(:lookup, data)
        expect(result).not_to include('### Source')
        expect(result).not_to include('```ruby')
      end
    end

    describe '#render_search' do
      it 'renders search heading and result count' do
        result = renderer.render(:search, search_fixture)
        expect(result).to include('## Search: "Post"')
        expect(result).to include('2 results returned.')
      end

      it 'renders each result as a bullet' do
        result = renderer.render(:search, search_fixture)
        expect(result).to include('- **Post** (model)')
        expect(result).to include('- **PostsController** (controller)')
      end
    end

    describe '#render_dependencies' do
      it 'renders dependency tree' do
        result = renderer.render(:dependencies, traversal_fixture)
        expect(result).to include('## Dependencies of Comment')
        expect(result).to include('**Comment**')
      end

      it 'renders not found message' do
        data = { 'root' => 'Missing', 'nodes' => {}, 'found' => false,
                 'message' => "Identifier 'Missing' not found in the index." }
        result = renderer.render(:dependencies, data)
        expect(result).to include('not found in the index')
      end
    end

    describe '#render_structure' do
      it 'renders manifest info and counts table' do
        result = renderer.render(:structure, structure_fixture)
        expect(result).to include('## Codebase Structure')
        expect(result).to include('**Rails version:** 8.1.2')
        expect(result).to include('| Type | Count |')
        expect(result).to include('| models | 2 |')
      end

      it 'includes summary when present' do
        data = structure_fixture.merge('summary' => 'Project overview here.')
        result = renderer.render(:structure, data)
        expect(result).to include('### Summary')
        expect(result).to include('Project overview here.')
      end
    end

    describe '#render_graph_analysis' do
      it 'renders stats and sections' do
        result = renderer.render(:graph_analysis, graph_analysis_fixture)
        expect(result).to include('## Graph Analysis')
        expect(result).to include('**orphan_count:** 1')
        expect(result).to include('### Orphans')
        expect(result).to include('- PostsController')
      end

      it 'renders hub entries with dependent counts' do
        result = renderer.render(:graph_analysis, graph_analysis_fixture)
        expect(result).to include('### Hubs')
        expect(result).to include('**Post** (model)')
      end

      it 'shows truncation note when present' do
        data = graph_analysis_fixture.merge('hubs_total' => 10, 'hubs_truncated' => true)
        result = renderer.render(:graph_analysis, data)
        expect(result).to include('Showing 3 of 10 (truncated)')
      end
    end

    describe '#render_pagerank' do
      it 'renders a markdown table with rank, identifier, type, and score' do
        result = renderer.render(:pagerank, pagerank_fixture)
        expect(result).to include('## PageRank Scores')
        expect(result).to include('| Rank | Identifier | Type | Score |')
        expect(result).to include('| 1 | Post | model |')
      end
    end

    describe '#render_framework' do
      it 'renders framework search results' do
        data = { 'keyword' => 'ActiveRecord', 'result_count' => 1,
                 'results' => [{ 'identifier' => 'ActiveRecord::Base', 'type' => 'rails_source',
                                 'file_path' => 'activerecord/lib/active_record/base.rb' }] }
        result = renderer.render(:framework, data)
        expect(result).to include('## Framework: "ActiveRecord"')
        expect(result).to include('**ActiveRecord::Base** (rails_source)')
        expect(result).to include('`activerecord/lib/active_record/base.rb`')
      end
    end

    describe '#render_recent_changes' do
      it 'renders a markdown table of recent changes' do
        data = { 'result_count' => 1,
                 'results' => [{ 'identifier' => 'Post', 'type' => 'model',
                                 'last_modified' => '2026-01-15', 'author' => 'dev@example.com' }] }
        result = renderer.render(:recent_changes, data)
        expect(result).to include('## Recent Changes')
        expect(result).to include('| Post | model | 2026-01-15 | dev@example.com |')
      end
    end

    describe '#render_default' do
      it 'renders hashes as key-value pairs' do
        result = renderer.render_default({ 'status' => 'ok', 'count' => 5 })
        expect(result).to include('**status:** ok')
        expect(result).to include('**count:** 5')
      end

      it 'renders arrays of hashes as tables' do
        data = [{ 'name' => 'Alice', 'role' => 'admin' }, { 'name' => 'Bob', 'role' => 'user' }]
        result = renderer.render_default(data)
        expect(result).to include('| name | role |')
        expect(result).to include('| Alice | admin |')
      end

      it 'renders simple arrays as bullet lists' do
        result = renderer.render_default(%w[one two three])
        expect(result).to include('- one')
        expect(result).to include('- two')
      end

      it 'renders scalars as strings' do
        expect(renderer.render_default(42)).to eq('42')
      end
    end
  end

  # ── Claude Renderer ────────────────────────────────────────────────

  describe Woods::MCP::Renderers::ClaudeRenderer do
    let(:renderer) { described_class.new }

    it 'wraps lookup in XML tags with attributes' do
      result = renderer.render(:lookup, unit_fixture)
      expect(result).to start_with('<lookup_result identifier="Post" type="model">')
      expect(result).to end_with('</lookup_result>')
      expect(result).to include('## Post (model)')
    end

    it 'wraps search in XML tags' do
      result = renderer.render(:search, search_fixture)
      expect(result).to start_with('<search_results query="Post">')
      expect(result).to end_with('</search_results>')
    end

    it 'wraps dependencies in XML tags' do
      result = renderer.render(:dependencies, traversal_fixture)
      expect(result).to start_with('<dependencies root="Comment">')
      expect(result).to end_with('</dependencies>')
    end

    it 'wraps dependents in XML tags' do
      data = traversal_fixture.merge('root' => 'Post')
      result = renderer.render(:dependents, data)
      expect(result).to start_with('<dependents root="Post">')
      expect(result).to end_with('</dependents>')
    end

    it 'wraps structure in XML tags' do
      result = renderer.render(:structure, structure_fixture)
      expect(result).to start_with('<structure>')
      expect(result).to end_with('</structure>')
    end

    it 'wraps graph_analysis in XML tags' do
      result = renderer.render(:graph_analysis, graph_analysis_fixture)
      expect(result).to start_with('<graph_analysis>')
      expect(result).to end_with('</graph_analysis>')
    end

    it 'wraps pagerank in XML tags' do
      result = renderer.render(:pagerank, pagerank_fixture)
      expect(result).to start_with('<pagerank>')
      expect(result).to end_with('</pagerank>')
    end

    it 'wraps framework in XML tags with keyword' do
      data = { 'keyword' => 'AR', 'result_count' => 0, 'results' => [] }
      result = renderer.render(:framework, data)
      expect(result).to start_with('<framework_results keyword="AR">')
    end

    it 'wraps recent_changes in XML tags' do
      data = { 'result_count' => 0, 'results' => [] }
      result = renderer.render(:recent_changes, data)
      expect(result).to start_with('<recent_changes>')
    end

    it 'wraps default output in result XML tags' do
      result = renderer.render_default({ 'key' => 'value' })
      expect(result).to start_with('<result>')
      expect(result).to end_with('</result>')
    end
  end

  # ── Plain Renderer ─────────────────────────────────────────────────

  describe Woods::MCP::Renderers::PlainRenderer do
    let(:renderer) { described_class.new }

    it 'renders lookup with text dividers' do
      result = renderer.render(:lookup, unit_fixture)
      expect(result).to include('Post (model)')
      expect(result).to include('=' * 60)
      expect(result).to include('File: app/models/post.rb')
      expect(result).to include('has_many :comments')
    end

    it 'renders search with text dividers' do
      result = renderer.render(:search, search_fixture)
      expect(result).to include('Search: "Post" (2 results returned)')
      expect(result).to include('Post (model)')
    end

    it 'renders structure with key-value pairs' do
      result = renderer.render(:structure, structure_fixture)
      expect(result).to include('Codebase Structure')
      expect(result).to include('rails_version: 8.1.2')
      expect(result).to include('models: 2')
    end

    it 'renders pagerank as numbered list' do
      result = renderer.render(:pagerank, pagerank_fixture)
      expect(result).to include('1. Post (model) - 0.5')
    end

    it 'renders default hash as key-value pairs' do
      result = renderer.render_default({ 'status' => 'ok' })
      expect(result).to include('status: ok')
    end
  end

  # ── Shared fixtures ────────────────────────────────────────────────

  def unit_fixture
    {
      'type' => 'model',
      'identifier' => 'Post',
      'file_path' => 'app/models/post.rb',
      'namespace' => nil,
      'source_code' => "class Post < ApplicationRecord\n  has_many :comments\nend\n",
      'metadata' => {
        'table_name' => 'posts',
        'associations' => [{ 'type' => 'has_many', 'name' => 'comments' }]
      },
      'dependencies' => [],
      'dependents' => %w[Comment PostsController]
    }
  end

  def search_fixture
    {
      'query' => 'Post',
      'result_count' => 2,
      'results' => [
        { 'identifier' => 'Post', 'type' => 'model' },
        { 'identifier' => 'PostsController', 'type' => 'controller' }
      ]
    }
  end

  # ── B-183 ────────────────────────────────────────────────────────────────
  #
  # `dependents` grew a bounded page, a truncation line, and a database column.
  # None of the three may move a byte of the output an ordinary small
  # single-database result already produced, so the literals below were
  # captured before the change and are compared exactly.
  describe 'a small single-database traversal result' do
    let(:small_result) do
      {
        'root' => 'Comment',
        'found' => true,
        'nodes' => {
          'Comment' => { 'type' => 'model', 'depth' => 0, 'deps' => %w[Post Author] },
          'Post' => { 'type' => 'model', 'depth' => 1, 'deps' => [] },
          'Author' => { 'type' => 'model', 'depth' => 1, 'deps' => [] }
        }
      }
    end

    it 'renders markdown byte for byte as before' do
      expect(described_class.for(:markdown).render(:dependents, small_result))
        .to eq("## Dependents of Comment\n\n- **Comment**\n  - Post\n  - Author\n  - **Post**\n  - **Author**")
    end

    it 'renders plain text byte for byte as before' do
      expect(described_class.for(:plain).render(:dependents, small_result))
        .to eq("Dependents of Comment\n#{'=' * 60}\n  Comment\n    -> Post\n    -> Author\n    Post\n    Author")
    end

    it 'renders the claude format byte for byte as before' do
      expect(described_class.for(:claude).render(:dependents, small_result))
        .to eq("<dependents root=\"Comment\">\n## Dependents of Comment\n\n- **Comment**\n  - Post\n  " \
               "- Author\n  - **Post**\n  - **Author**\n</dependents>")
    end
  end

  # #1041: rows come breadth first, so indenting them by depth alone put D
  # under its sibling C, which has no edge to it.
  describe 'a branching traversal result' do
    let(:branching_result) do
      {
        'root' => 'A',
        'found' => true,
        'nodes' => {
          'A' => { 'depth' => 0, 'deps' => %w[B C] },
          'B' => { 'depth' => 1, 'deps' => ['D'] },
          'C' => { 'depth' => 1, 'deps' => [] },
          'D' => { 'depth' => 2, 'deps' => [] }
        }
      }
    end

    it 'puts each row under the row whose deps name it, in markdown and claude' do
      tree = "- **A**\n  - B\n  - C\n  - **B**\n    - D\n    - **D**\n  - **C**"
      expect(described_class.for(:markdown).render(:dependencies, branching_result))
        .to eq("## Dependencies of A\n\n#{tree}")
      expect(described_class.for(:markdown).render(:dependents, branching_result))
        .to eq("## Dependents of A\n\n#{tree}")
      expect(described_class.for(:claude).render(:dependencies, branching_result)).to include(tree)
    end

    it 'puts each row under the row whose deps name it, in plain text' do
      expect(described_class.for(:plain).render(:dependencies, branching_result))
        .to eq("Dependencies of A\n#{'=' * 60}\n  A\n    -> B\n    -> C\n    B\n      -> D\n      D\n    C")
    end

    it 'shows a row whose parent is not listed at the top level, with its depth' do
      detached = branching_result.merge('nodes' => branching_result['nodes'].except('B'))
      expect(described_class.for(:markdown).render(:dependencies, detached))
        .to end_with("  - **C**\n- **D** (depth 2)")
      expect(described_class.for(:plain).render(:dependencies, detached)).to end_with("    C\n  D (depth 2)")
    end

    it 'orders a 10,000-node chain iteratively without SystemStackError while preserving preorder' do
      size = 10_000
      nodes = {}
      # Root N0 has two children: deep chain N1..N9998 and trailing sibling Tail.
      nodes['N0'] = { 'depth' => 0, 'deps' => %w[N1 Tail] }
      (1...(size - 1)).each do |depth|
        next_id = depth + 1 < size - 1 ? ["N#{depth + 1}"] : []
        nodes["N#{depth}"] = { 'depth' => depth, 'deps' => next_id }
      end
      nodes['Tail'] = { 'depth' => 1, 'deps' => [] }

      rows = Woods::MCP::TraversalTree.rows(nodes)

      expect(rows.size).to eq(size)
      expect(rows.first(3).map { |row| [row.id, row.level, row.detached] })
        .to eq([['N0', 0, false], ['N1', 1, false], ['N2', 2, false]])
      # Deepest chain node precedes Tail in preorder; Tail remains at level 1 under N0.
      expect(rows.last(2).map { |row| [row.id, row.level, row.detached] })
        .to eq([["N#{size - 2}", size - 2, false], ['Tail', 1, false]])
    end
  end

  describe 'a budget-limited traversal result' do
    %i[markdown plain claude].each do |format|
      it "warns about incomplete traversal in #{format}, independently of paging" do
        data = traversal_fixture.merge('partial' => true, 'partial_reason' => 'edge_budget')
        expect(described_class.for(format).render(:dependents, data))
          .to include('Partial traversal (edge_budget)', 'max_nodes/max_edges')
      end
    end
  end

  describe 'a truncated traversal result' do
    let(:truncated_result) do
      {
        'root' => 'Hub',
        'found' => true,
        'nodes' => { 'Hub' => { 'type' => 'model', 'depth' => 0, 'deps' => ['Dep000'] } },
        'nodes_total' => 121,
        'nodes_truncated' => true,
        'nodes_offset' => 2
      }
    end

    it 'prints the graph_analysis truncation line in markdown' do
      expect(described_class.for(:markdown).render(:dependents, truncated_result))
        .to include('_Showing 1 of 121 from offset 2 (truncated)_')
    end

    it 'prints the graph_analysis truncation line in plain text' do
      expect(described_class.for(:plain).render(:dependents, truncated_result))
        .to include('(showing 1 of 121 from offset 2; truncated)')
    end
  end

  describe 'a traversal result in a multi-database graph' do
    let(:multi_db_result) do
      {
        'root' => 'Comment',
        'found' => true,
        'nodes' => {
          'Comment' => { 'type' => 'model', 'depth' => 0, 'deps' => ['Post'], 'database' => 'analytics' },
          'Post' => { 'type' => 'model', 'depth' => 1, 'deps' => [], 'database' => 'primary' }
        }
      }
    end

    it 'names each row\'s database in markdown' do
      result = described_class.for(:markdown).render(:dependents, multi_db_result)

      expect(result).to include('- **Comment** [analytics]')
      expect(result).to include('- **Post** [primary]')
    end

    it 'names each row\'s database in plain text' do
      result = described_class.for(:plain).render(:dependents, multi_db_result)

      expect(result).to include('Comment [analytics]')
      expect(result).to include('Post [primary]')
    end
  end

  def traversal_fixture
    {
      'root' => 'Comment',
      'found' => true,
      'nodes' => {
        'Comment' => { 'depth' => 0, 'deps' => ['Post'] },
        'Post' => { 'depth' => 1, 'deps' => [] }
      }
    }
  end

  def structure_fixture
    {
      'manifest' => {
        'rails_version' => '8.1.2',
        'ruby_version' => '4.0.1',
        'git_branch' => 'main',
        'git_sha' => 'abc1234',
        'extracted_at' => '2026-01-15T12:00:00Z',
        'total_units' => 5,
        'counts' => { 'models' => 2, 'controllers' => 1 }
      }
    }
  end

  def graph_analysis_fixture
    {
      'orphans' => ['PostsController'],
      'dead_ends' => ['Post'],
      'hubs' => [
        { 'identifier' => 'Post', 'type' => 'model', 'dependent_count' => 2,
          'dependents' => %w[Comment PostsController] },
        { 'identifier' => 'Comment', 'type' => 'model', 'dependent_count' => 0, 'dependents' => [] },
        { 'identifier' => 'PostsController', 'type' => 'controller', 'dependent_count' => 0, 'dependents' => [] }
      ],
      'cycles' => [],
      'bridges' => [],
      'stats' => { 'orphan_count' => 1, 'dead_end_count' => 1, 'hub_count' => 3, 'cycle_count' => 0 }
    }
  end

  def pagerank_fixture
    {
      'total_nodes' => 3,
      'results' => [
        { 'identifier' => 'Post', 'type' => 'model', 'score' => 0.5 },
        { 'identifier' => 'Comment', 'type' => 'model', 'score' => 0.3 },
        { 'identifier' => 'PostsController', 'type' => 'controller', 'score' => 0.2 }
      ]
    }
  end

  def domain_clusters_fixture
    {
      'total' => 2,
      'clusters' => [
        {
          'name' => 'Billing',
          'member_count' => 2,
          'hub' => 'PaymentService',
          'types' => { 'model' => 1, 'service' => 1 },
          'members' => %w[Invoice PaymentService]
        }
      ]
    }
  end

  def framework_fixture
    {
      'keyword' => 'ActiveRecord',
      'result_count' => 1,
      'results' => [
        {
          'identifier' => 'ActiveRecord::Base',
          'type' => 'rails_source',
          'file_path' => 'activerecord/lib/active_record/base.rb'
        }
      ]
    }
  end

  def recent_changes_fixture
    {
      'result_count' => 1,
      'results' => [
        {
          'identifier' => 'Post',
          'type' => 'model',
          'last_modified' => '2026-01-15',
          'author' => 'dev@example.com'
        }
      ]
    }
  end

  def trace_flow_fixture
    {
      'entry_point' => 'PostsController#create',
      'route' => { 'verb' => 'POST', 'path' => '/posts' },
      'max_depth' => 3,
      'generated_at' => '2026-08-20T00:00:00Z',
      'steps' => [
        {
          'unit' => 'PostsController#create',
          'type' => 'controller',
          'file_path' => 'app/controllers/posts_controller.rb',
          'operations' => [{ 'type' => 'call', 'target' => 'Post', 'method' => 'create!', 'line' => 7 }]
        }
      ]
    }
  end
end
