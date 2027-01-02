# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/extractor'
require 'woods/mcp/bootstrapper'

# SQLite opens woods.sqlite3 and its journal files by name and writes to
# them. A symlink there would take the schema, and every snapshot the tools
# serve, from a file outside the index, so the store is never opened through
# one: the server starts without snapshot tools and says why in one line,
# and an extraction skips the snapshot through its existing warning.
RSpec.describe 'A snapshot database that is not a regular file' do
  let(:base) { Dir.mktmpdir('woods-sqlite-refusal') }
  let(:index_dir) { File.join(base, 'index') }
  let(:outside) { File.join(base, 'outside.sqlite3') }

  before do
    FileUtils.mkdir_p(index_dir)
    File.write(outside, '')
  end

  after { FileUtils.rm_rf(base) }

  %w[woods.sqlite3 woods.sqlite3-wal woods.sqlite3-journal].each do |name|
    it "starts the server without snapshot tools when #{name} is a symlink, leaving the target untouched" do
      File.write(File.join(index_dir, 'woods.sqlite3'), '') unless name == 'woods.sqlite3'
      File.symlink(outside, File.join(index_dir, name))
      store = nil

      expect { store = Woods::MCP::Bootstrapper.build_snapshot_store(index_dir) }
        .to output("[woods-mcp] snapshot tools are off: symlink below the index root: #{name}\n").to_stderr
      expect(store).to be_nil
      expect(File.binread(outside)).to eq('')
    end
  end

  it 'starts the server without snapshot tools when woods.sqlite3 is a directory' do
    FileUtils.mkdir_p(File.join(index_dir, 'woods.sqlite3'))
    expect { expect(Woods::MCP::Bootstrapper.build_snapshot_store(index_dir)).to be_nil }
      .to output(/snapshot tools are off: not a regular file in the index: woods\.sqlite3/).to_stderr
  end

  it 'still opens a regular snapshot database' do
    File.write(File.join(index_dir, 'woods.sqlite3'), '')
    expect(Woods::MCP::Bootstrapper.build_snapshot_store(index_dir)).to be_a(Woods::Temporal::SnapshotStore)
  end

  describe 'during extraction' do
    let(:logger) { double('Logger').as_null_object }
    let(:extractor) { Woods::Extractor.new(output_dir: index_dir) }

    before do
      stub_const('Rails', double('Rails', root: Pathname.new(base), logger: logger))
      @original = Woods.configuration
      Woods.configuration = Woods::Configuration.new
      Woods.configuration.enable_snapshots = true
    end

    after { Woods.configuration = @original }

    it 'skips the snapshot through its warning path and leaves the target untouched' do
      File.write(File.join(index_dir, 'manifest.json'), JSON.generate('git_sha' => 'abc123'))
      File.symlink(outside, File.join(index_dir, 'woods.sqlite3'))

      extractor.send(:capture_snapshot)

      expect(logger).to have_received(:error)
        .with('[Woods] Snapshot capture failed (Woods::IndexFile::Refused): ' \
              'symlink below the index root: woods.sqlite3')
      expect(File.binread(outside)).to eq('')
    end
  end
end
