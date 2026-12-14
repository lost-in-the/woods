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

  context 'when the identifier exceeds MAX_IDENTIFIER_BYTES' do
    let(:oversized_id) { "Feature::#{'A' * (1025 - 'Feature::'.bytesize - 'Tail'.bytesize)}Tail" }

    before do
      write_unit('services', {
                   'type' => 'service',
                   'identifier' => 'Checkout::Pricing',
                   'file_path' => 'app/services/checkout/pricing.rb',
                   'source_code' => "class Checkout::Pricing\n  REF = #{oversized_id}\nend\n"
                 })
      register_graph_node(oversized_id, type: 'service', file_path: 'app/services/feature/oversized.rb')
      register_graph_node('Checkout::Pricing', type: 'service', file_path: 'app/services/checkout/pricing.rb')
    end

    it 'omits source_mentions in MCP dependents without affecting graph lookup' do
      expect(oversized_id.bytesize).to eq(1025)

      server = Woods::MCP::Server.build(index_dir: directory, response_format: :json, warmup: false)
      result = call_tool(server, 'dependents', identifier: oversized_id)
      payload = result.dig('structuredContent', 'data')

      expect(result['isError']).to be(false)
      expect(payload['nodes'].keys).to eq([oversized_id])
      expect(payload.dig('dependent_counts', 'headline')).to eq(0)
      expect(payload).not_to have_key('source_mentions')
    end
  end

  describe 'identifier byte-size boundary' do
    let(:at_limit_id) { "#{'N' * (1024 - '::Overhaul'.bytesize)}::Overhaul" }
    let(:over_limit_id) { "#{'N' * (1025 - '::Overhaul'.bytesize)}::Overhaul" }
    let(:namespace_dominated_id) { "#{'Ns::' * 253}NNN::Overhaul" }

    before do
      write_unit('services', {
                   'type' => 'service',
                   'identifier' => 'Checkout::Pricing',
                   'file_path' => 'app/services/checkout/pricing.rb',
                   'source_code' => "class Checkout::Pricing\n  def call(account)\n    " \
                                    "account.features.has_overhaul?\n  end\nend\n"
                 })
    end

    it 'documents MAX_IDENTIFIER_BYTES as 1024' do
      expect(described_class::MAX_IDENTIFIER_BYTES).to eq(1024)
    end

    it 'runs source mention lookup at exactly 1024 bytes' do
      expect(at_limit_id.bytesize).to eq(1024)

      reader = Woods::MCP::IndexReader.new(directory, auto_refresh: false)
      walked = { found: true, nodes: { at_limit_id => { depth: 0 } } }
      summary = described_class.check(reader: reader, identifier: at_limit_id, walked: walked)

      expect(summary).to include(
        term: 'overhaul',
        match_count: 1,
        sample_units: ['Checkout::Pricing']
      )
    end

    it 'returns nil at 1025 bytes before splitting, conversion, pattern construction, or search' do
      expect(over_limit_id.bytesize).to eq(1025)

      reader = Woods::MCP::IndexReader.new(directory, auto_refresh: false)
      expect(described_class).not_to receive(:mention_query)
      expect(reader).not_to receive(:search)

      walked = { found: true, nodes: { over_limit_id => { depth: 0 } } }
      expect(described_class.check(reader: reader, identifier: over_limit_id, walked: walked)).to be_nil
    end

    it 'returns nil for a namespace-dominated oversized identifier with a short leaf' do
      expect(namespace_dominated_id.bytesize).to eq(1025)

      reader = Woods::MCP::IndexReader.new(directory, auto_refresh: false)
      expect(described_class).not_to receive(:mention_query)
      expect(reader).not_to receive(:search)

      walked = { found: true, nodes: { namespace_dominated_id => { depth: 0 } } }
      expect(described_class.check(reader: reader, identifier: namespace_dominated_id, walked: walked)).to be_nil
    end
  end

  describe 'acronym snake-case conversion' do
    context 'through IndexReader fallback search' do
      before do
        write_unit('services', {
                     'type' => 'service',
                     'identifier' => 'Checkout::Pricing',
                     'file_path' => 'app/services/checkout/pricing.rb',
                     'source_code' => "class Checkout::Pricing\n  def call\n    " \
                                      "use_http_server && refresh_o_auth2_token && call_api2_client\n  end\nend\n"
                   })
      end

      {
        'Feature::HTTPServer' => 'http_server',
        'Feature::OAuth2Token' => 'o_auth2_token',
        'Feature::API2Client' => 'api2_client'
      }.each do |identifier, expected_term|
        it "matches #{identifier} via #{expected_term}" do
          reader = Woods::MCP::IndexReader.new(directory, auto_refresh: false)
          walked = { found: true, nodes: { identifier => { depth: 0 } } }
          summary = described_class.check(reader: reader, identifier: identifier, walked: walked)

          expect(summary).to include(
            term: expected_term,
            match_count: 1,
            sample_units: ['Checkout::Pricing']
          )
        end
      end
    end

    context 'direct leaf conversion cases' do
      {
        'Overhaul' => 'overhaul',
        'FeatureFlag' => 'feature_flag',
        'HTTPServer' => 'http_server',
        'XMLHttpRequest' => 'xml_http_request',
        'ABCDef' => 'abc_def',
        'ABcDef' => 'a_bc_def',
        'HTTP' => 'http',
        'API2Client' => 'api2_client',
        'OAuth2Token' => 'o_auth2_token',
        'V2APIHandler' => 'v2_api_handler',
        'HTTP2' => 'http2',
        'A1B2C3' => 'a1_b2_c3',
        'Foo9Bar' => 'foo9_bar',
        'XML_HTTPRequest' => 'xml_http_request',
        'FOO_Bar' => 'foo_bar',
        'Foo__Bar' => 'foo__bar',
        'AB_CD' => 'ab_cd',
        'A' * 512 => 'a' * 512
      }.each do |leaf, expected|
        label = leaf.length > 32 ? "#{leaf.length}-char uppercase leaf" : leaf
        target = expected.length > 32 ? 'lowercase' : expected
        it "converts #{label} to #{target}" do
          expect(described_class.send(:constant_leaf_snake, leaf)).to eq(expected)
        end
      end

      %w[overhaul Api Foo A_B User Base Feature::Overhaul Foo-Bar].each do |leaf|
        it "returns nil for ineligible leaf #{leaf}" do
          expect(described_class.send(:constant_leaf_snake, leaf)).to be_nil
        end
      end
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
