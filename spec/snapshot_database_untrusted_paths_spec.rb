# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'pathname'
require 'tmpdir'
require 'woods'
require 'woods/extractor'
require 'woods/index_file'
require 'woods/mcp/bootstrapper'

# SQLite opens woods.sqlite3 in the index directory, and its -wal, -shm and
# -journal siblings, by name, and writes to them (the schema migration runs
# on open). A symlink or a non-regular file at any of those names is refused
# before the open: the snapshot tools start off at MCP boot, and a capture
# during extraction logs one line. The outside file is never written.
RSpec.describe 'Snapshot databases at untrusted index paths' do
  let(:secret) { 'OUTSIDE-SECRET-CONTENT' }

  around do |example|
    Dir.mktmpdir do |dir|
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@index, @outside])
      @target = File.join(@outside, 'target.sqlite3')
      File.write(@target, "#{secret}\n")
      old = ENV.delete('WOODS_SNAPSHOTS')
      example.run
    ensure
      old ? ENV['WOODS_SNAPSHOTS'] = old : ENV.delete('WOODS_SNAPSHOTS')
    end
  end

  def link(name, target = @target)
    File.symlink(target, File.join(@index, name))
  end

  def expect_untouched
    expect(File.binread(@target)).to eq("#{secret}\n")
  end

  describe 'Woods::MCP::Bootstrapper.build_snapshot_store' do
    before do
      ENV['WOODS_SNAPSHOTS'] = 'true'
      @original_config = Woods.configuration
      Woods.configuration = Woods::Configuration.new
    end

    after { Woods.configuration = @original_config }

    %w[woods.sqlite3 woods.sqlite3-wal woods.sqlite3-shm woods.sqlite3-journal].each do |name|
      it "turns the snapshot tools off for a symlinked #{name}, in one line, without writing the target" do
        link(name)
        store = :unset
        expect { store = Woods::MCP::Bootstrapper.build_snapshot_store(@index) }
          .to output("[woods-mcp] snapshot tools are off: symlink below the index root: #{name}\n").to_stderr
        expect(store).to be_nil
        expect_untouched
      end
    end

    it 'turns the snapshot tools off for a dangling symlinked database instead of creating its target' do
      ENV.delete('WOODS_SNAPSHOTS')
      gone = File.join(@outside, 'created.sqlite3')
      link('woods.sqlite3', gone)
      expect { expect(Woods::MCP::Bootstrapper.build_snapshot_store(@index)).to be_nil }
        .to output(/snapshot tools are off: symlink below the index root: woods\.sqlite3/).to_stderr
      expect(File.exist?(gone)).to be(false)
    end

    it 'turns the snapshot tools off for a directory where the database belongs' do
      FileUtils.mkdir_p(File.join(@index, 'woods.sqlite3'))
      expect { expect(Woods::MCP::Bootstrapper.build_snapshot_store(@index)).to be_nil }
        .to output(/snapshot tools are off: not a regular file in the index: woods\.sqlite3/).to_stderr
    end

    it 'opens a healthy database (must keep)' do
      expect(Woods::MCP::Bootstrapper.build_snapshot_store(@index)).not_to be_nil
      expect(File.file?(File.join(@index, 'woods.sqlite3'))).to be(true)
    end
  end

  describe 'Woods::Extractor#capture_snapshot' do
    let(:logger) { double('Logger').as_null_object }
    let(:extractor) { Woods::Extractor.new(output_dir: @index) }

    before do
      stub_const('Rails', double('Rails'))
      allow(Rails).to receive(:root).and_return(Pathname.new(@index))
      allow(Rails).to receive(:logger).and_return(logger)
      @original_config = Woods.configuration
      Woods.configuration = Woods::Configuration.new
      Woods.configuration.enable_snapshots = true
      File.write(File.join(@index, 'manifest.json'), JSON.generate('git_sha' => 'abc123'))
      extractor.instance_variable_set(:@results, {})
    end

    after { Woods.configuration = @original_config }

    %w[woods.sqlite3 woods.sqlite3-journal].each do |name|
      it "logs one line and writes nothing for a symlinked #{name}" do
        link(name)
        extractor.send(:capture_snapshot)
        expect(logger).to have_received(:error)
          .with("[Woods] Snapshot capture failed (Woods::IndexFile::Refused): symlink below the index root: #{name}")
        expect_untouched
      end
    end

    it 'captures into a healthy database (must keep)' do
      extractor.send(:capture_snapshot)
      expect(logger).not_to have_received(:error)
      expect(File.file?(File.join(@index, 'woods.sqlite3'))).to be(true)
    end
  end
end
