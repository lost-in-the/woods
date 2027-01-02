# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'securerandom'
require 'tmpdir'
require 'woods'
require 'woods/mcp/bootstrapper'
require 'woods/mcp/served_identity'
require 'woods/skipped_files'
require 'woods/watch/status'
require 'woods/watch/supervision_status'

# The served identity (instructions, woods_status.identity), the semantic
# boot graph, the skipped-files report, and the watch and supervision
# records reach clients too. Each reads through Woods::IndexFile, so a
# symlinked file is refused in the reader's own contract and nothing from
# the file it points at is reported.
RSpec.describe 'Status and identity reads refuse linked files' do
  let(:marker) { 'OUTSIDE-INDEX-MARKER' }

  around do |example|
    Dir.mktmpdir('woods-status-identity') do |dir|
      @base = dir
      @index = File.join(dir, 'index')
      @payload = File.join(@index, 'payloads', 'gen-1')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@payload, @outside])
      File.write(File.join(@payload, 'manifest.json'), JSON.generate('git_branch' => 'main', 'counts' => {}))
      File.write(File.join(@payload, 'dependency_graph.json'),
                 JSON.generate(nodes: {}, edges: {}, reverse: {}, file_map: {}))
      File.write(File.join(@index, 'generation.json'),
                 JSON.generate('number' => 1, 'token' => 't', 'payload' => 'payloads/gen-1'))
      example.run
    end
  end

  def link_outside(path, content)
    File.write(File.join(@outside, File.basename(path)), content)
    FileUtils.rm_f(path)
    File.symlink(File.join(@outside, File.basename(path)), path)
  end

  describe 'the served identity' do
    it 'reads a healthy manifest and ignores a linked one' do
      expect(Woods::MCP::ServedIdentity.read(@index).manifest).to include('git_branch' => 'main')
      link_outside(File.join(@payload, 'manifest.json'), JSON.generate('git_branch' => marker))
      expect(Woods::MCP::ServedIdentity.read(@index).manifest).to eq({})
    end
  end

  describe 'the semantic boot graph store' do
    let(:config) { Woods::Configuration.new.tap { |c| c.graph_store = :in_memory } }
    let(:artifact) { Woods::IndexArtifact.new(@index) }

    def hydrate(state = nil)
      Woods::MCP::Bootstrapper.send(:hydrated_graph_store, config, artifact, state)
    end

    it 'hydrates a healthy graph and records a linked one as a failed hydration' do
      expect(hydrate).to be_a(Woods::Storage::GraphStore::Memory)
      link_outside(File.join(@payload, 'dependency_graph.json'),
                   JSON.generate(nodes: { marker => { type: 'model' } }, edges: {}, reverse: {}, file_map: {}))
      state = Woods::MCP::BootstrapState.new
      expect { expect(hydrate(state)).to be_nil }
        .to output(/graph hydration failed \(Woods::IndexFile::Refused: symlink below the index root: dependency/)
        .to_stderr
    end
  end

  describe Woods::SkippedFiles do
    it 'reads a healthy report and refuses a linked one' do
      File.write(File.join(@payload, 'skipped_files.json'), JSON.generate('total' => 0))
      expect(described_class.read(@payload)).to eq('total' => 0)
      link_outside(File.join(@payload, 'skipped_files.json'), JSON.generate('flow_failures' => [marker]))
      expect { described_class.read(@payload) }
        .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: skipped_files.json')
    end
  end

  describe Woods::Watch::Status do
    let(:path) { File.join(@index, Woods::Watch::Status::FILENAME) }

    it 'reports a linked status file as unreadable, without its content' do
      File.write(path, JSON.generate('state' => 'running'))
      expect(described_class.new(output_dir: @index).read).to include('state' => 'running')
      link_outside(path, JSON.generate('state' => 'running', 'reason' => marker))
      record = described_class.new(output_dir: @index).read
      expect(record).to eq('state' => 'stopped',
                           'reason' => 'unreadable status file: symlink below the index root: watch_status.json')
    end
  end

  describe 'worktree routing' do
    it 'takes the recorded root from a healthy source_inputs.json and ignores a linked one' do
      require 'woods/mcp/worktree_routing'
      File.write(File.join(@payload, 'source_inputs.json'), JSON.generate('root' => '/srv/app'))
      reader = Struct.new(:payload_dir).new(Pathname.new(@payload))
      router = Woods::MCP::WorktreeRouting::Router.new(reader: reader, index_dir: @index)
      expect(router.send(:recorded_root)).to eq('/srv/app')
      link_outside(File.join(@payload, 'source_inputs.json'), JSON.generate('root' => "/#{marker}"))
      expect(router.send(:recorded_root)).to be_nil
    end
  end

  describe Woods::Watch::SupervisionStatus do
    def write_record(directory, token)
      FileUtils.mkdir_p(directory)
      body = { version: 1, launcher: token, pid: Process.pid, host: Woods::Watch::Status.host_identity,
               updated_at: Time.now.utc.iso8601, state: 'ready', reason: marker }
      File.write(File.join(directory, "#{token}.json"), JSON.generate(body))
    end

    it 'reads no record through a watch_supervisors directory linked outside the index' do
      write_record(File.join(@outside, 'supervisors'), SecureRandom.hex(16))
      File.symlink(File.join(@outside, 'supervisors'), File.join(@index, Woods::Watch::SupervisionStatus::DIRECTORY))
      expect(described_class.read(@index)[:records]).to eq([])
      expect(described_class.send(:read_record, Dir.glob(File.join(@index, 'watch_supervisors', '*.json')).first))
        .to be_nil
    end

    it 'skips a linked supervision record' do
      token = SecureRandom.hex(16)
      record = File.join(@index, Woods::Watch::SupervisionStatus::DIRECTORY, "#{token}.json")
      FileUtils.mkdir_p(File.dirname(record))
      body = { version: 1, launcher: token, pid: Process.pid, host: Woods::Watch::Status.host_identity,
               updated_at: Time.now.utc.iso8601, state: 'ready' }
      File.write(record, JSON.generate(body))
      expect(described_class.read(@index)[:records].size).to eq(1)

      link_outside(record, JSON.generate(body.merge(reason: marker)))
      expect(described_class.read(@index)[:records]).to eq([])
    end
  end
end
