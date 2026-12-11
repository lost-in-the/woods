# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/index_artifact'
require 'woods/index_file'
require 'woods/mcp/bootstrapper'
require 'woods/operator/status_reporter'

# Boot graph hydration reads dependency_graph.json and the pipeline_status
# report reads manifest.json from the index directory. Both refuse a symlink
# and keep their answer for a corrupt file: hydration warns and starts empty,
# the report says not extracted. No outside content reaches either.
RSpec.describe 'Boot and status reads of untrusted index paths' do
  let(:secret) { 'OUTSIDE-SECRET-CONTENT' }

  around do |example|
    Dir.mktmpdir do |dir|
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@index, @outside])
      File.write(File.join(@outside, 'secret.txt'), "#{secret}\n")
      example.run
    end
  end

  def link(relative, target)
    File.symlink(target, File.join(@index, relative))
  end

  describe 'dependency_graph.json for boot graph hydration' do
    let(:config) do
      Woods::Configuration.new.tap { |c| c.graph_store = :in_memory }
    end

    def hydrate
      Woods::MCP::Bootstrapper.send(:hydrated_graph_store, config, Woods::IndexArtifact.new(@index))
    end

    it 'warns without the outside content and starts with an empty store' do
      link('dependency_graph.json', File.join(@outside, 'secret.txt'))
      expect { expect(hydrate).to be_nil }
        .to output(satisfy { |text| text.include?('graph hydration failed') && !text.include?(secret) })
        .to_stderr
    end

    it 'does not hydrate the graph a symlink points at' do
      File.write(File.join(@outside, 'graph.json'),
                 JSON.generate('nodes' => { secret => { 'type' => 'model' } }, 'edges' => {}, 'reverse' => {}))
      link('dependency_graph.json', File.join(@outside, 'graph.json'))
      expect { expect(hydrate).to be_nil }.to output(/symlink below the index root/).to_stderr
    end

    it 'warns about a graph that does not parse in one line, without its bytes' do
      File.write(File.join(@index, 'dependency_graph.json'), "{#{secret}")
      expect { expect(hydrate).to be_nil }
        .to output('[woods-mcp] graph hydration failed (dependency_graph.json does not parse (JSON::ParserError)); ' \
                   "starting with empty store\n").to_stderr
    end

    it 'warns about a dangling symlinked graph rather than skipping hydration silently' do
      link('dependency_graph.json', File.join(@outside, 'gone.json'))
      expect { expect(hydrate).to be_nil }.to output(/graph hydration failed .*symlink below the index root/).to_stderr
    end

    it 'hydrates a healthy graph (must keep)' do
      File.write(File.join(@index, 'dependency_graph.json'),
                 JSON.generate('nodes' => { 'Post' => { 'type' => 'model' } }, 'edges' => {}, 'reverse' => {}))
      expect(hydrate).to be_a(Woods::Storage::GraphStore::Memory)
    end
  end

  describe 'manifest.json for the pipeline status report' do
    it 'answers not extracted for a symlinked manifest, as for a corrupt one' do
      File.write(File.join(@outside, 'manifest.json'),
                 JSON.generate('extracted_at' => Time.now.utc.iso8601, 'git_branch' => secret, 'total_units' => 1))
      link('manifest.json', File.join(@outside, 'manifest.json'))
      report = Woods::Operator::StatusReporter.new(output_dir: @index).report
      expect(report[:status]).to eq(:not_extracted)
      expect(report.to_s).not_to include(secret)
    end

    it 'reports a healthy manifest (must keep)' do
      File.write(File.join(@index, 'manifest.json'),
                 JSON.generate('extracted_at' => Time.now.utc.iso8601, 'git_branch' => 'main', 'total_units' => 1))
      expect(Woods::Operator::StatusReporter.new(output_dir: @index).report[:git_branch]).to eq('main')
    end
  end
end
