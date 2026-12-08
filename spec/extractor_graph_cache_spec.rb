# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'woods/extractor'

RSpec.describe Woods::Extractor, 'in-memory graph reuse across incremental runs (WDS-158)' do
  include_context 'isolated Woods runtime'

  around do |example|
    Dir.mktmpdir('woods-graph-cache') do |root|
      @root = Pathname.new(root)
      example.run
    end
  end

  let(:output_dir) { @root.join('tmp/woods') }
  let(:logger) { double('Logger').as_null_object }
  let(:extractor) { described_class.new(output_dir: output_dir) }

  before do
    stub_const('Rails', double('Rails', root: @root, logger: logger, version: '8.0.0'))
    Woods.configuration.concurrent_extraction = false
    Woods.configuration.enable_snapshots = false
    allow(Woods::ModelNameCache).to receive(:reset!)
  end

  def publish_generation(number:, nodes:, edges:)
    store = Woods::PayloadStore.new(output_dir)
    payload_dir = store.create(number)
    manifest = {
      woods_version: Woods::VERSION,
      total_units: nodes.size,
      counts: {},
      extraction_config: Woods.configuration.extraction_fingerprint
    }
    Woods::AtomicFile.write(payload_dir.join('manifest.json'), JSON.generate(manifest))
    graph = Woods::DependencyGraph.from_h('nodes' => nodes, 'edges' => edges, 'reverse' => {}, 'file_map' => {})
    Woods::AtomicFile.write(payload_dir.join('dependency_graph.json'), JSON.generate(graph.to_h))
    Woods::Generation.new(output_dir: output_dir).bump!(reason: 'full', payload: Woods::PayloadStore.name_for(number))
  end

  it 'reuses the cached in-memory graph when the published generation matches' do
    marker = publish_generation(
      number: 1,
      nodes: { 'Account' => { 'type' => 'model', 'file_path' => 'app/models/account.rb' } },
      edges: { 'Account' => [] }
    )
    graph_path = output_dir.join(marker.payload, 'dependency_graph.json')

    # First load reads from disk
    expect(Woods::DependencyGraph).to receive(:from_h).once.and_call_original
    extractor.send(:load_or_reuse_previous_graph, graph_path)
    loaded = extractor.instance_variable_get(:@dependency_graph)
    loaded.pagerank

    # Simulating a successful publication records the stamp
    extractor.send(:record_cached_graph_stamp, marker)

    # Next load reuses the exact in-memory graph without calling DependencyGraph.from_h
    expect(Woods::DependencyGraph).not_to receive(:from_h)
    extractor.send(:load_or_reuse_previous_graph, graph_path)
    expect(extractor.instance_variable_get(:@dependency_graph)).to equal(loaded)
  end

  it 'reloads from disk when another writer published a newer generation' do
    marker1 = publish_generation(
      number: 1,
      nodes: { 'Account' => { 'type' => 'model', 'file_path' => 'app/models/account.rb' } },
      edges: { 'Account' => [] }
    )
    extractor.send(:load_or_reuse_previous_graph, output_dir.join(marker1.payload, 'dependency_graph.json'))
    extractor.send(:record_cached_graph_stamp, marker1)

    marker2 = publish_generation(
      number: 2,
      nodes: {
        'Account' => { 'type' => 'model', 'file_path' => 'app/models/account.rb' },
        'Invoice' => { 'type' => 'model', 'file_path' => 'app/models/invoice.rb' }
      },
      edges: { 'Account' => [], 'Invoice' => [] }
    )

    expect(Woods::DependencyGraph).to receive(:from_h).once.and_call_original
    extractor.send(:load_or_reuse_previous_graph, output_dir.join(marker2.payload, 'dependency_graph.json'))
    expect(extractor.instance_variable_get(:@dependency_graph).node_exists?('Invoice')).to be(true)
  end

  it 'clears the cached stamp before mutations so a failed run never poisons the next run' do
    marker = publish_generation(
      number: 1,
      nodes: { 'Account' => { 'type' => 'model', 'file_path' => 'app/models/account.rb' } },
      edges: { 'Account' => [] }
    )
    graph_path = output_dir.join(marker.payload, 'dependency_graph.json')

    extractor.send(:load_or_reuse_previous_graph, graph_path)
    extractor.send(:record_cached_graph_stamp, marker)

    # Start a run that reuses the graph, mutates it, and fails before publishing
    extractor.send(:load_or_reuse_previous_graph, graph_path)
    extractor.instance_variable_get(:@dependency_graph).register(
      Woods::ExtractedUnit.new(type: :model, identifier: 'Ghost', file_path: @root.join('app/models/ghost.rb').to_s)
    )

    # Next run must reload from disk instead of keeping the aborted mutation
    expect(Woods::DependencyGraph).to receive(:from_h).once.and_call_original
    extractor.send(:load_or_reuse_previous_graph, graph_path)
    expect(extractor.instance_variable_get(:@dependency_graph).node_exists?('Ghost')).to be(false)
  end
end
