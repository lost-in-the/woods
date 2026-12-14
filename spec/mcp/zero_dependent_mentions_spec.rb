# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/mcp/server'

RSpec.describe Woods::MCP::ZeroDependentMentions do
  let(:directory) { Dir.mktmpdir('woods-zero-dep-mentions') }

  before do
    FileUtils.cp_r(File.join(File.expand_path('../fixtures/woods', __dir__), '.'), directory)
    Woods.configuration = Woods::Configuration.new
  end

  after { FileUtils.remove_entry(directory) }

  def write_unit(type_dir, unit)
    dir = File.join(directory, type_dir)
    FileUtils.mkdir_p(dir)
    id = unit['identifier']
    filename = "#{Woods::FilenameUtils.safe_segment(id)}_#{Digest::SHA256.hexdigest(id)[0, 8]}.json"
    File.write(File.join(dir, filename), JSON.generate(unit))

    entries = update_type_index(dir, unit)
    update_manifest_counts(type_dir, entries.size)
  end

  def update_type_index(dir, unit)
    index_path = File.join(dir, '_index.json')
    entries = File.exist?(index_path) ? JSON.parse(File.read(index_path)) : []
    entries.reject! { |entry| entry['identifier'] == unit['identifier'] }
    entries << { 'identifier' => unit['identifier'], 'type' => unit['type'], 'file_path' => unit['file_path'] }
    File.write(index_path, JSON.generate(entries))
    entries
  end

  def update_manifest_counts(type_dir, count)
    manifest_path = File.join(directory, 'manifest.json')
    manifest = JSON.parse(File.read(manifest_path))
    manifest['counts'] ||= {}
    manifest['counts'][type_dir] = count
    manifest['total_units'] = manifest['counts'].values.sum
    File.write(manifest_path, JSON.generate(manifest))
  end

  def register_graph_node(identifier, type: 'service', file_path: nil, dependencies: [], dependents: [])
    graph_path = File.join(directory, 'dependency_graph.json')
    graph = JSON.parse(File.read(graph_path))
    graph['nodes'][identifier] = { 'type' => type, 'file_path' => file_path }
    graph['edges'][identifier] = dependencies unless dependencies.empty?
    graph['reverse'][identifier] = dependents unless dependents.empty?
    File.write(graph_path, JSON.generate(graph))
  end

  def call_tool(server, name, **arguments)
    meta = {
      'io.modelcontextprotocol/protocolVersion' => '2026-07-28',
      'io.modelcontextprotocol/clientInfo' => { name: 'zero-dep-spec', version: '1' },
      'io.modelcontextprotocol/clientCapabilities' => {}
    }
    request = { jsonrpc: '2.0', id: 1, method: 'tools/call',
                params: { name: name, arguments: arguments, _meta: meta } }
    JSON.parse(server.handle_json(JSON.generate(request))).fetch('result')
  end

  context 'when a zero-dependent feature flag class is referenced via predicate convention' do
    before do
      write_unit('services', {
                   'type' => 'service',
                   'identifier' => 'Feature::Overhaul',
                   'file_path' => 'app/services/feature/overhaul.rb',
                   'source_code' => "module Feature\n  class Overhaul\n    ROLLOUT = 50\n  end\nend\n"
                 })
      write_unit('services', {
                   'type' => 'service',
                   'identifier' => 'Checkout::Pricing',
                   'file_path' => 'app/services/checkout/pricing.rb',
                   'source_code' => "class Checkout::Pricing\n  def call(account)\n    " \
                                    "return new_rate if account.features.has_overhaul?\n  end\nend\n"
                 })
      register_graph_node('Feature::Overhaul', type: 'service', file_path: 'app/services/feature/overhaul.rb')
      register_graph_node('Checkout::Pricing', type: 'service', file_path: 'app/services/checkout/pricing.rb')
    end

    it 'attaches source_mentions in JSON without mutating graph nodes or dependent counts' do
      server = Woods::MCP::Server.build(index_dir: directory, response_format: :json, warmup: false)
      result = call_tool(server, 'dependents', identifier: 'Feature::Overhaul')
      payload = result.dig('structuredContent', 'data')

      expect(result['isError']).to be(false)
      expect(payload['nodes'].keys).to eq(['Feature::Overhaul'])
      expect(payload.dig('dependent_counts', 'headline')).to eq(0)
      expect(payload['source_mentions']).to include(
        'term' => 'overhaul',
        'match_count' => 1,
        'truncated' => false,
        'sample_units' => ['Checkout::Pricing']
      )
      expect(payload.dig('source_mentions', 'notice')).to include(
        'No recorded graph dependents',
        'overhaul',
        'Checkout::Pricing',
        'search(query: "overhaul", fields: ["source_code"])'
      )
    end

    %i[markdown plain claude].each do |format|
      it "renders the source-mention hint in #{format} responses" do
        server = Woods::MCP::Server.build(index_dir: directory, response_format: format, warmup: false)
        text = call_tool(server, 'dependents', identifier: 'Feature::Overhaul').dig('structuredContent', 'text')

        expect(text).to include('No recorded graph dependents', 'overhaul', 'Checkout::Pricing')
      end
    end

    it 'does not run when types or via filters are active' do
      server = Woods::MCP::Server.build(index_dir: directory, response_format: :json, warmup: false)
      filtered_by_type = call_tool(server, 'dependents', identifier: 'Feature::Overhaul', types: ['model'])
      filtered_by_via = call_tool(server, 'dependents', identifier: 'Feature::Overhaul', via: 'code_reference')

      expect(filtered_by_type.dig('structuredContent', 'data')).not_to have_key('source_mentions')
      expect(filtered_by_via.dig('structuredContent', 'data')).not_to have_key('source_mentions')
    end
  end

  context 'when only the target unit itself mentions its name' do
    before do
      write_unit('services', {
                   'type' => 'service',
                   'identifier' => 'Feature::Quixotic',
                   'file_path' => 'app/services/feature/quixotic.rb',
                   'source_code' => "class Feature::Quixotic\n  def has_quixotic?; true; end\nend\n"
                 })
      register_graph_node('Feature::Quixotic', type: 'service', file_path: 'app/services/feature/quixotic.rb')
    end

    it 'omits source_mentions' do
      server = Woods::MCP::Server.build(index_dir: directory, response_format: :json, warmup: false)
      payload = call_tool(server, 'dependents', identifier: 'Feature::Quixotic').dig('structuredContent', 'data')

      expect(payload).not_to have_key('source_mentions')
    end
  end

  context 'when the leaf constant name is a generic stopword' do
    before do
      write_unit('services', {
                   'type' => 'service',
                   'identifier' => 'Feature::User',
                   'file_path' => 'app/services/feature/user.rb',
                   'source_code' => "class Feature::User; end\n"
                 })
      register_graph_node('Feature::User', type: 'service', file_path: 'app/services/feature/user.rb')
    end

    it 'checks only the exact identifier instead of matching generic "user" occurrences' do
      server = Woods::MCP::Server.build(index_dir: directory, response_format: :json, warmup: false)
      payload = call_tool(server, 'dependents', identifier: 'Feature::User').dig('structuredContent', 'data')

      expect(payload).not_to have_key('source_mentions')
    end
  end

  context 'when the unit already has recorded graph dependents' do
    it 'does not run the fallback source search' do
      reader = Woods::MCP::IndexReader.new(directory, auto_refresh: false)
      expect(reader).not_to receive(:search)

      walked = { found: true, nodes: { 'User' => { depth: 0 }, 'Post' => { depth: 1 } } }
      expect(described_class.check(reader: reader, identifier: 'User', walked: walked)).to be_nil
    end
  end

  describe 'indexed ref disclosure in lookup and trace_flow' do
    def write_manifest(branch:, sha:)
      manifest_path = File.join(directory, 'manifest.json')
      manifest = JSON.parse(File.read(manifest_path))
      manifest['git_branch'] = branch
      manifest['git_sha'] = sha
      File.write(manifest_path, JSON.generate(manifest))
    end

    it 'prints branch@short_sha inline for lookup and trace_flow across text formats while keeping JSON pure' do
      write_manifest(branch: 'feature/pricing', sha: 'deadbeef1234567890')

      %i[markdown plain claude].each do |format|
        server = Woods::MCP::Server.build(index_dir: directory, response_format: format, warmup: false)
        lookup_text = call_tool(server, 'lookup', identifier: 'Post').dig('structuredContent', 'text')
        compact_text = call_tool(server, 'lookup', identifier: 'Post', evidence: 'compact', budget: 1000)
                       .dig('structuredContent', 'text')
        flow_text = call_tool(server, 'trace_flow', entry_point: 'PostsController#create')
                    .dig('structuredContent', 'text')

        expect(lookup_text).to include('feature/pricing@deadbeef')
        expect(compact_text).to include('ref: feature/pricing@deadbeef')
        expect(flow_text).to include('feature/pricing@deadbeef')
      end

      json_server = Woods::MCP::Server.build(index_dir: directory, response_format: :json, warmup: false)
      lookup_json = JSON.parse(call_tool(json_server, 'lookup', identifier: 'Post').dig('content', 0, 'text'))
      flow_json = JSON.parse(call_tool(json_server, 'trace_flow', entry_point: 'PostsController#create')
                             .dig('content', 0, 'text'))

      expect(lookup_json).not_to have_key('indexed_ref')
      expect(flow_json).not_to have_key('indexed_ref')
    end

    it 'omits indexed ref when manifest git fields are absent or unknown' do
      write_manifest(branch: 'unknown', sha: nil)

      server = Woods::MCP::Server.build(index_dir: directory, response_format: :markdown, warmup: false)
      lookup_text = call_tool(server, 'lookup', identifier: 'Post').dig('structuredContent', 'text')
      flow_text = call_tool(server, 'trace_flow', entry_point: 'PostsController#create')
                  .dig('structuredContent', 'text')

      expect(lookup_text).not_to include('Indexed ref')
      expect(flow_text).not_to include('Indexed ref')
    end
  end
end
