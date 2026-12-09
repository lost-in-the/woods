# frozen_string_literal: true

require 'spec_helper'
require 'digest'
require 'fileutils'
require 'json'
require 'timeout'
require 'tmpdir'
require 'woods/mcp/index_reader'

RSpec.describe Woods::MCP::IndexReader, 'cache concurrency' do
  let(:root) { Dir.mktmpdir('woods-cache-concurrency') }
  let(:generation) { Woods::Generation.new(output_dir: root) }
  let(:reader) { described_class.new(root) }

  after { FileUtils.remove_entry(root) }

  def filename(identifier)
    base = identifier.gsub('::', '__').gsub(/[^a-zA-Z0-9_-]/, '_')
    "#{base}_#{Digest::SHA256.hexdigest(identifier)[0, 8]}.json"
  end

  def write_payload(name, sha:, models:)
    dir = File.join(root, 'payloads', name)
    FileUtils.mkdir_p(File.join(dir, 'models'))
    write_json(File.join(dir, 'manifest.json'), 'git_sha' => sha, 'counts' => { 'models' => models.size })
    File.write(File.join(dir, 'SUMMARY.md'), "# Summary #{sha}\n")
    write_json(File.join(dir, 'graph_analysis.json'), 'hubs' => [], 'cycles' => [], 'sha' => sha)
    write_models_and_graph(dir, models)
  end

  def write_models_and_graph(dir, models)
    nodes = {}
    edges = {}
    reverse = {}
    entries = models.each_with_index.map do |id, idx|
      unit = build_model_unit(id)
      write_json(File.join(dir, 'models', filename(id)), unit)
      record_graph_node(id, models[idx + 1], nodes, edges, reverse)
      unit.slice('identifier', 'type', 'file_path')
    end
    write_json(File.join(dir, 'models', '_index.json'), entries)
    write_json(File.join(dir, 'dependency_graph.json'), 'nodes' => nodes, 'edges' => edges, 'reverse' => reverse)
  end

  def build_model_unit(id)
    {
      'identifier' => id,
      'type' => 'model',
      'file_path' => "app/models/#{id.downcase}.rb",
      'source_code' => "class #{id}; end",
      'metadata' => { 'table_name' => "#{id.downcase}s" }
    }
  end

  def record_graph_node(id, next_id, nodes, edges, reverse)
    nodes[id] = { 'type' => 'model', 'database' => 'primary' }
    edges[id] = next_id ? [{ 'target' => next_id, 'via' => 'association' }] : []
    reverse[next_id] = [id] if next_id
  end

  def write_json(path, payload)
    File.write(path, JSON.generate(payload))
  end

  it 'synchronizes lazy caches across concurrent cold readers without error or deadlock' do
    models = 20.times.map { |i| "Model#{i}" }
    write_payload('one', sha: 'sha-1', models: models)
    generation.bump!(payload: 'payloads/one')

    ready = Queue.new
    go = Queue.new
    thread_count = 8
    threads = thread_count.times.map do |i|
      Thread.new do
        ready << i
        go.pop
        {
          manifest_sha: reader.manifest['git_sha'],
          summary: reader.summary,
          analysis_sha: reader.graph_analysis['sha'],
          graph_count: (reader.dependency_graph.to_h[:nodes] || reader.dependency_graph.to_h['nodes']).size,
          unit_id: reader.find_unit("Model#{i % models.size}")['identifier'],
          list_size: reader.list_units(type: 'model').size,
          search_total: reader.search('Model', types: ['model']).fetch(:total_matches),
          clusters: reader.domain_clusters(min_size: 2)
        }
      end
    end

    thread_count.times { ready.pop }
    thread_count.times { go << true }
    results = Timeout.timeout(10) { threads.map(&:value) }

    expect(results.map { |r| r[:manifest_sha] }.uniq).to eq(['sha-1'])
    expect(results.map { |r| r[:analysis_sha] }.uniq).to eq(['sha-1'])
    expect(results.map { |r| r[:graph_count] }.uniq).to eq([20])
    expect(results.map { |r| r[:list_size] }.uniq).to eq([20])
    expect(results.map { |r| r[:search_total] }.uniq).to eq([20])
  end

  it 'prevents an in-flight pre-reload parse from polluting post-reload caches' do
    write_payload('one', sha: 'sha-1', models: %w[Alpha Beta])
    generation.bump!(payload: 'payloads/one')
    expect(reader.manifest['git_sha']).to eq('sha-1')

    entered = Queue.new
    release = Queue.new
    blocked_once = false
    allow(reader).to receive(:parse_json).and_wrap_original do |original, file|
      if file == 'graph_analysis.json' && !blocked_once
        blocked_once = true
        result = original.call(file)
        entered << true
        release.pop
        result
      else
        original.call(file)
      end
    end

    stale_thread = Thread.new { reader.graph_analysis }
    Timeout.timeout(5) { entered.pop }

    write_payload('two', sha: 'sha-2', models: %w[Alpha Beta Gamma])
    generation.bump!(payload: 'payloads/two')
    reader.reload!
    release << true

    expect(Timeout.timeout(5) { stale_thread.value }['sha']).to eq('sha-1')
    expect(reader.graph_analysis['sha']).to eq('sha-2')
    expect(reader.manifest['git_sha']).to eq('sha-2')
  end
end
