# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/mcp/server'
require 'woods/mcp/tasks/store'
require 'woods/session_tracer/file_store'
require 'woods/temporal/json_snapshot_store'
require 'woods/watch/status'
require 'woods/watch/supervision_status'

# The artifacts the Index Server serves, its task records, temporal snapshots
# and session files are read through Woods::IndexFile: a symlinked file or
# directory below the root, and a final entry that is not a regular file, are
# refused in each reader's own contract, and nothing of the file outside the
# index (nor its absolute path) reaches a result or a message.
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

    it 'reads healthy artifacts' do
      expect(reader.manifest).to include('counts')
      expect(reader.graph_analysis).to be_a(Hash)
      expect(reader.dependency_graph.node_exists?('Post')).to be(true)
      expect(reader.summary).to be_a(String)
      expect(reader.list_units(type: 'model').map { |entry| entry['identifier'] }).to include('Post')
    end

    it 'still raises Errno::ENOENT for a missing graph_analysis.json and nil for a missing SUMMARY.md' do
      FileUtils.rm_f(File.join(@index_dir, 'graph_analysis.json'))
      FileUtils.rm_f(File.join(@index_dir, 'SUMMARY.md'))
      expect { reader.graph_analysis }.to raise_error(Errno::ENOENT)
      expect(reader.summary).to be_nil
    end

    {
      'manifest.json' => lambda(&:manifest),
      'graph_analysis.json' => lambda(&:graph_analysis),
      'dependency_graph.json' => lambda(&:dependency_graph),
      'SUMMARY.md' => lambda(&:summary),
      'models/_index.json' => ->(reader) { reader.list_units(type: 'model') }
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

  describe Woods::Watch::Status do
    let(:path) { File.join(@index_dir, described_class::FILENAME) }
    let(:record) do
      { 'state' => 'running', 'reason' => 'watching', 'pid' => Process.pid, 'generation' => 1,
        'updated_at' => Time.now.utc.iso8601 }
    end

    it 'reads a healthy record, and refuses a symlinked one in Status#read and woods_status' do
      File.write(path, JSON.generate(record))
      expect(described_class.new(output_dir: @index_dir).read).to include('reason' => 'watching')
      expect(call_tool('woods_status')).to include('watching')

      link_outside(path, JSON.generate(record.merge('reason' => marker)))
      status = described_class.new(output_dir: @index_dir).read
      expect(status).to include('state' => 'stopped')
      expect(status['reason'])
        .to eq("unreadable status file: symlink below the index root: #{described_class::FILENAME}")
      # woods_status names the index directory itself; the outside file must not appear.
      expect(call_tool('woods_status')).not_to include(marker)
    end
  end

  describe Woods::Watch::SupervisionStatus do
    let(:token) { 'a' * 32 }
    let(:record_name) { "#{token}.json" }

    def supervision_record(reason)
      JSON.generate('version' => 1, 'launcher' => token, 'pid' => Process.pid,
                    'host' => Woods::Watch::Status.host_identity, 'updated_at' => Time.now.utc.iso8601,
                    'state' => 'ready', 'reason' => reason)
    end

    it 'reads a healthy record' do
      FileUtils.mkdir_p(File.join(@index_dir, described_class::DIRECTORY))
      File.write(File.join(@index_dir, described_class::DIRECTORY, record_name), supervision_record('reconciled'))
      expect(described_class.read(@index_dir)[:records].map { |record| record['reason'] }).to eq(['reconciled'])
    end

    it 'never reads a record through a linked watch_supervisors/ directory' do
      outside = File.join(@outside, 'supervisors')
      FileUtils.mkdir_p(outside)
      File.write(File.join(outside, record_name), supervision_record(marker))
      File.symlink(outside, File.join(@index_dir, described_class::DIRECTORY))

      expect(described_class.read(@index_dir)[:records]).to eq([])
      expect(described_class.send(:read_record, File.join(@index_dir, described_class::DIRECTORY, record_name)))
        .to be_nil
      expect(call_tool('woods_status')).not_to include(marker)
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
