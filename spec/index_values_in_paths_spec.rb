# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/mcp/index_reader'
require 'woods/temporal/json_snapshot_store'

# A value read from an index file never reaches a message inside a path or
# beside a field name: a unit file name built from an _index.json
# identifier, a system error's path, a git SHA read from a snapshot.
RSpec.describe 'Index values inside paths and fields' do
  let(:token) { 'PATH-VALUE-TOKEN' }
  let(:fixture_dir) { File.expand_path('fixtures/woods', __dir__) }

  around do |example|
    Dir.mktmpdir('woods-paths') do |dir|
      @index = File.join(dir, 'index')
      FileUtils.cp_r(fixture_dir, @index)
      example.run
    end
  end

  def chain(error)
    list = [error]
    list << error while (error = error.cause)
    list
  end

  it 'names the type index, not the file name built from its identifier, when that unit file cannot be read' do
    long = "#{token}#{'x' * 300}"
    File.write(File.join(@index, 'models', '_index.json'), JSON.generate([{ 'identifier' => long }]))
    expect { Woods::MCP::IndexReader.new(@index).find_unit(long) }.to raise_error(IOError) { |error|
      expect(error.message).to eq('models/_index.json lists a unit file that cannot be read (Errno::ENAMETOOLONG)')
      expect(error).to be_a(Woods::IndexFile::OwnMessage)
      expect(chain(error).map(&:message).join("\n")).not_to include(token)
    }
  end

  it 'reports a system error by its class, never the path its message carries' do
    error = Errno::ENAMETOOLONG.new("#{@index}/models/#{token}.json")
    expect(Woods::IndexFile.failure_summary(error)).to eq('Errno::ENAMETOOLONG')
    expect(Woods::IndexFile.failure_detail(error)).to eq('Errno::ENAMETOOLONG')
    expect(Woods::IndexFile.failure_cause(error)).to be_nil
  end

  it 'names the Woods-fixed file a system error happened on, never its path' do
    require 'woods/mcp/bootstrapper'
    error = Errno::EACCES.new("#{@index}/#{token}")
    expect(Woods::IndexFile.failure_summary(error, file: 'woods.sqlite3')).to eq('Errno::EACCES on woods.sqlite3')
    expect(Woods::IndexFile.client_detail(error, file: 'dependency_graph.json'))
      .to eq('Errno::EACCES on dependency_graph.json')
    expect(Woods::IndexFile.failure_summary(ArgumentError.new('x'), file: 'woods.sqlite3')).to eq('ArgumentError: x')

    allow(Woods::IndexFile).to receive(:read).and_call_original
    allow(Woods::IndexFile).to receive(:read).with(anything, 'dependency_graph.json').and_raise(error)
    config = Woods::Configuration.new.tap { |c| c.graph_store = :in_memory }
    expect { Woods::MCP::Bootstrapper.send(:hydrated_graph_store, config, Woods::IndexArtifact.new(@index)) }
      .to output('[woods-mcp] graph hydration failed (Errno::EACCES on dependency_graph.json); ' \
                 "starting with empty store\n").to_stderr
  end

  it 'refuses a git SHA read from a snapshot without quoting it' do
    store = Woods::Temporal::JsonSnapshotStore.new(dir: @index)
    File.write(File.join(@index, 'snapshots', 'abc1234.json'),
               JSON.generate('git_sha' => token, 'extracted_at' => '2099-01-01T00:00:00Z', 'units' => {}))
    expect { store.capture({ 'git_sha' => 'def5678', 'extracted_at' => '2100-01-01T00:00:00Z' }, []) }
      .to raise_error(ArgumentError, 'Invalid git SHA (expected hexadecimal)')
  end
end
