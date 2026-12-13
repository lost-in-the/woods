# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/dependency_graph'
require 'woods/flow_assembler'
require 'woods/mcp/server'
require 'woods/mcp/tasks/store'
require 'woods/published_index'
require 'woods/session_tracer/file_store'
require 'woods/temporal/json_snapshot_store'

# The artifacts the Index Server and the published-index readers serve are
# read through Woods::IndexFile: a symlinked file or directory below the
# root, and a final entry that is not a regular file, are refused in each
# reader's own contract, and nothing of the file outside the index (nor its
# absolute path) reaches a result or a message.
RSpec.describe 'Served index artifacts refuse untrusted files' do
  let(:marker) { 'OUTSIDE-INDEX-MARKER' }

  around do |example|
    Dir.mktmpdir('woods-served-artifacts') do |dir|
      @base = dir
      @outside = File.join(dir, 'outside')
      @index_dir = File.join(dir, 'index')
      FileUtils.mkdir_p(@outside)
      FileUtils.cp_r(File.expand_path('fixtures/woods', __dir__), @index_dir)
      example.run
    end
  end

  def expect_clean(text)
    expect(text).not_to include(marker)
    expect(text).not_to include(@base)
  end

  def link_outside(path, content)
    FileUtils.rm_rf(path)
    outside = File.join(@outside, File.basename(path))
    File.write(outside, content)
    File.symlink(outside, path)
  end

  def call_tool(name, **arguments)
    server = Woods::MCP::Server.build(index_dir: @index_dir, response_format: :json, warmup: false)
    request = { jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name: name, arguments: arguments } }
    server.handle_json(JSON.generate(request))
  end

  describe 'IndexReader payload artifacts' do
    let(:reader) { Woods::MCP::IndexReader.new(@index_dir) }

    before do
      File.write(File.join(@index_dir, 'skipped_files.json'),
                 JSON.generate('flow_failures' => [{ 'entry_point' => 'PostsController#index' }]))
    end

    it 'reads healthy artifacts' do
      expect(reader.manifest).to include('counts')
      expect(reader.graph_analysis).to be_a(Hash)
      expect(reader.dependency_graph.node_exists?('Post')).to be(true)
      expect(reader.summary).to be_a(String)
      expect(reader.flow_failures.map { |f| f['entry_point'] }).to eq(['PostsController#index'])
    end

    {
      'manifest.json' => lambda(&:manifest),
      'graph_analysis.json' => lambda(&:graph_analysis),
      'dependency_graph.json' => lambda(&:dependency_graph),
      'SUMMARY.md' => lambda(&:summary),
      'skipped_files.json' => lambda(&:flow_failures)
    }.each do |file, read|
      it "refuses a symlinked #{file}" do
        reader.manifest
        link_outside(File.join(@index_dir, file), JSON.generate('note' => marker))
        expect { read.call(Woods::MCP::IndexReader.new(@index_dir)) }
          .to raise_error(IOError, "symlink below the index root: #{file}")
      end

      # A manifest.json directory is not an index at all: the reader refuses to open it.
      next if file == 'manifest.json'

      it "refuses a #{file} that is not a regular file" do
        FileUtils.rm_rf(File.join(@index_dir, file))
        FileUtils.mkdir_p(File.join(@index_dir, file))
        expect { read.call(Woods::MCP::IndexReader.new(@index_dir)) }
          .to raise_error(IOError, "not a regular file in the index: #{file}")
      end
    end

    it 'answers corrupt_artifact from graph_analysis and structure, leaking nothing' do
      link_outside(File.join(@index_dir, 'graph_analysis.json'), JSON.generate('hubs' => [marker]))
      link_outside(File.join(@index_dir, 'SUMMARY.md'), marker)
      [call_tool('graph_analysis'), call_tool('structure', detail: 'full')].each do |text|
        body = JSON.parse(text)
        expect(body).not_to have_key('error')
        expect(body.dig('result', '_meta', 'error_code')).to eq('corrupt_artifact')
        expect_clean(text)
      end
    end
  end

  describe 'FlowAssembler top-level constant verdicts' do
    let(:path) { File.join(@index_dir, Woods::FlowAssembler::TOP_LEVEL_CONSTANTS_PATH) }

    def verdicts
      Woods::FlowAssembler.new(graph: Woods::DependencyGraph.new, extracted_dir: @index_dir)
                          .send(:published_top_level_constants)
    end

    it 'reads healthy verdicts' do
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.generate('top_level_constants' => ['I18n']))
      expect(verdicts).to eq(Set['I18n'])
    end

    it 'refuses verdicts under a symlinked flows/ directory' do
      FileUtils.mkdir_p(File.join(@outside, 'flows'))
      File.write(File.join(@outside, 'flows', 'top_level_constants.json'),
                 JSON.generate('top_level_constants' => [marker]))
      File.symlink(File.join(@outside, 'flows'), File.join(@index_dir, 'flows'))
      expect { verdicts }.to raise_error(IOError, 'symlink below the index root: flows')
    end

    it 'refuses symlinked verdicts' do
      FileUtils.mkdir_p(File.dirname(path))
      link_outside(path, JSON.generate('top_level_constants' => [marker]))
      expect { verdicts }.to raise_error(IOError, 'symlink below the index root: flows/top_level_constants.json')
    end
  end

  describe Woods::PublishedIndex::CommitTable do
    let(:path) { File.join(@index_dir, 'git_commits.json') }

    it 'refuses a git_commits.json that is a symlink or not a regular file' do
      link_outside(path, JSON.generate('schema_version' => 1, 'note' => marker))
      expect { described_class.load(@index_dir) }
        .to raise_error(Woods::PublishedIndex::CorruptArtifactError, 'symlinked git_commits.json') { |e|
          expect(e.cause).to be_nil
        }
      FileUtils.rm_f(path)
      FileUtils.mkdir_p(path)
      expect { described_class.load(@index_dir) }
        .to raise_error(Woods::PublishedIndex::CorruptArtifactError,
                        'not a regular file in the index: git_commits.json')
    end
  end

  describe Woods::MCP::Tasks::Store do
    let(:store) { described_class.new(@index_dir) }

    it 'reads a healthy task and refuses a symlinked record or tasks/ directory' do
      task = store.create!(tool: 'pipeline_extract')
      expect(store.get(task.id).id).to eq(task.id)

      record = File.join(@index_dir, 'tasks', "#{task.id}.json")
      link_outside(record, File.read(record).sub('pipeline_extract', marker))
      expect { store.get(task.id) }
        .to raise_error(Woods::MCP::Tasks::Store::CorruptRecordError) { |error| expect_clean(error.message) }

      FileUtils.mv(File.join(@index_dir, 'tasks'), File.join(@outside, 'tasks'))
      File.symlink(File.join(@outside, 'tasks'), File.join(@index_dir, 'tasks'))
      expect { store.get(task.id) }.to raise_error(Woods::MCP::Tasks::Store::CorruptRecordError)
    end
  end

  describe Woods::Temporal::JsonSnapshotStore do
    let(:store) { described_class.new(dir: @index_dir, retention: 10) }
    let(:unit) { { identifier: 'User', type: 'model', source_hash: 'original' } }

    it 'finds a healthy snapshot and skips a symlinked one with a warning' do
      store.capture({ git_sha: 'aaa111', extracted_at: '2026-01-01' }, [unit])
      expect(store.find('aaa111')).to include(git_sha: 'aaa111')

      path = File.join(@index_dir, 'snapshots', 'aaa111.json')
      link_outside(path, File.read(path).sub('User', marker))
      expect { expect(store.find('aaa111')).to be_nil }
        .to output(%r{unreadable snapshot aaa111\.json: symlink below the index root: snapshots/aaa111}).to_stderr
      expect { expect(store.list).to eq([]) }.to output(/Skipping unreadable snapshot/).to_stderr
    end

    it 'skips every snapshot of a symlinked snapshots/ directory, in find and list alike' do
      store.capture({ git_sha: 'aaa111', extracted_at: '2026-01-01' }, [unit])
      FileUtils.mv(File.join(@index_dir, 'snapshots'), File.join(@outside, 'snapshots'))
      File.symlink(File.join(@outside, 'snapshots'), File.join(@index_dir, 'snapshots'))
      expect { expect(store.find('aaa111')).to be_nil }
        .to output(/unreadable snapshot aaa111\.json: symlink below the index root: snapshots$/).to_stderr
      expect { expect(store.list).to eq([]) }.to output(/symlink below the index root: snapshots$/).to_stderr
    end
  end

  describe Woods::SessionTracer::FileStore do
    let(:base_dir) { File.join(@index_dir, 'sessions') }
    let(:store) { described_class.new(base_dir: base_dir) }

    it 'reads a healthy session and refuses a symlinked one' do
      store.record('s1', 'path' => '/posts')
      expect(store.read('s1')).to eq([{ 'path' => '/posts' }])

      file = Dir.glob(File.join(base_dir, '*.jsonl')).first
      link_outside(file, "#{JSON.generate('path' => marker)}\n")
      expect { store.read('s1') }.to raise_error(IOError, /symlink below the index root: b64\./) { |error|
        expect_clean(error.message)
      }
      expect { store.record('s1', 'path' => '/more') }.to raise_error(IOError, /symlink below the index root/)
    end
  end
end
