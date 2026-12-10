# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'stringio'
require 'woods'
require 'woods/index_file'
require 'woods/coordination/pipeline_lock'
require 'woods/operator/pipeline_guard'
require 'woods/feedback/store'
require 'woods/unblocked/sync_manifest'
require 'woods/resilience/index_validator'
require 'woods/storage/metadata_store'
require 'woods/obsidian/vault_exporter'
require 'woods/console/audit_logger'

# The state files Woods keeps beside the index (the pipeline lock and guard,
# the feedback log, the Unblocked sync manifest, the Console audit log), the
# IndexValidator's reads, a SQLite metadata store below the index directory
# and the Obsidian vault never read or write through a link. The outside
# file stays byte-identical and the outside directory listing unchanged.
RSpec.describe 'State files and side stores at untrusted index paths' do
  let(:refused) { Woods::IndexFile::Refused }

  around do |example|
    Dir.mktmpdir do |dir|
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@index, File.join(@outside, 'dir')])
      @target = File.join(@outside, 'target.json')
      File.write(@target, 'OUTSIDE')
      original = Woods.configuration
      Woods.configuration = Woods::Configuration.new
      Woods.configuration.output_dir = @index
      example.run
    ensure
      Woods.configuration = original
    end
  end

  def outside_listing
    Dir.glob('**/*', File::FNM_DOTMATCH, base: @outside).sort
  end

  def expect_outside_untouched(listing)
    expect(File.read(@target)).to eq('OUTSIDE')
    expect(outside_listing).to eq(listing)
  end

  def link(relative, target = @target)
    path = File.join(@index, relative)
    FileUtils.mkdir_p(File.dirname(path))
    FileUtils.rm_f(path)
    File.symlink(target, path)
  end

  describe Woods::Coordination::PipelineLock do
    let(:lock) { described_class.new(lock_dir: @index, name: 'extract') }

    it 'does not create a dangling link target when the lock path is a link' do
      link('extract.lock', File.join(@outside, 'created.lock'))
      listing = outside_listing
      expect(lock.acquire).to be(false)
      expect_outside_untouched(listing)
    end

    it 'opens the lock file without following a link' do
      allow(File).to receive(:open).and_call_original
      lock.acquire
      expect(File).to have_received(:open).with(File.join(@index, 'extract.lock'),
                                                satisfy { |flags| flags.anybits?(File::NOFOLLOW) })
    end

    it 'never reads a linked lock through the link, even when its directory is not the configured index' do
      other = described_class.new(lock_dir: File.join(@outside, 'other-index'), name: 'extract')
      expect(other.acquire).to be(true)
      lock_path = File.join(@outside, 'other-index', 'extract.lock')
      FileUtils.cp(lock_path, @target)
      File.unlink(lock_path)
      File.symlink(@target, lock_path)
      allow(File).to receive(:read).and_call_original
      other.release
      expect(File).not_to have_received(:read).with(a_string_including('extract.lock'))
    end

    it 'acquires and releases a healthy lock (must keep)' do
      expect(lock.acquire).to be(true)
      lock.release
      expect(File.exist?(File.join(@index, 'extract.lock'))).to be(false)
    end
  end

  describe Woods::Operator::PipelineGuard do
    let(:guard) { described_class.new(state_dir: @index) }

    it 'refuses to record through a linked state file, writing nothing outside' do
      link('pipeline_guard.json')
      listing = outside_listing
      expect { guard.record!(:extract) }.to raise_error(refused, /pipeline_guard\.json/)
      expect_outside_untouched(listing)
    end

    it 'reads a linked state file as a corrupt one' do
      File.write(@target, JSON.generate('extract' => Time.now.iso8601))
      link('pipeline_guard.json')
      expect(guard.allow?(:extract)).to be(true)
    end

    it 'refuses a linked state file even when its directory is not the configured index' do
      other = File.join(@outside, 'other-index')
      FileUtils.mkdir_p(other)
      File.symlink(@target, File.join(other, 'pipeline_guard.json'))
      expect { described_class.new(state_dir: other).record!(:extract) }
        .to raise_error(refused, 'symlink below the index root: pipeline_guard.json')
      expect(File.read(@target)).to eq('OUTSIDE')
    end

    it 'refuses to record into a hard-linked state file, leaving the other name as it was' do
      guard.record!(:extract)
      File.link(File.join(@index, 'pipeline_guard.json'), File.join(@outside, 'guard-copy.json'))
      before = File.read(File.join(@outside, 'guard-copy.json'))
      expect { guard.record!(:embed) }.to raise_error(refused, 'hard-linked file in the index: pipeline_guard.json')
      expect(File.read(File.join(@outside, 'guard-copy.json'))).to eq(before)
    end

    it 'records and reads a healthy state file (must keep)' do
      guard.record!(:extract)
      expect(guard.allow?(:extract)).to be(false)
    end
  end

  describe Woods::Feedback::Store do
    let(:store) { described_class.new(path: File.join(@index, 'feedback.jsonl')) }

    it 'refuses to append through a link' do
      link('feedback.jsonl')
      listing = outside_listing
      expect { store.record_gap(query: 'q', missing_unit: 'Post', unit_type: 'model') }
        .to raise_error(refused, /feedback\.jsonl/)
      expect_outside_untouched(listing)
    end

    it 'refuses to read through a link' do
      File.write(@target, "#{JSON.generate('type' => 'gap', 'query' => 'OUTSIDE')}\n")
      link('feedback.jsonl')
      expect { store.all_entries }.to raise_error(refused, /feedback\.jsonl/)
    end

    it 'appends and reads healthy entries (must keep)' do
      store.record_gap(query: 'q', missing_unit: 'Post', unit_type: 'model')
      expect(store.gaps.size).to eq(1)
    end

    it 'refuses to append to a feedback log hard-linked below the index, leaving the other name as it was' do
      store.record_gap(query: 'q', missing_unit: 'Post', unit_type: 'model')
      File.link(File.join(@index, 'feedback.jsonl'), File.join(@outside, 'feedback-copy.jsonl'))
      before = File.read(File.join(@outside, 'feedback-copy.jsonl'))
      expect { store.record_gap(query: 'q2', missing_unit: 'Post', unit_type: 'model') }
        .to raise_error(refused, 'hard-linked file in the index: feedback.jsonl')
      expect(File.read(File.join(@outside, 'feedback-copy.jsonl'))).to eq(before)
      expect(store.gaps.size).to eq(1)
    end

    it 'appends through a link outside the index, and to /dev/null, as configured' do
      outside_log = File.join(@outside, 'feedback.jsonl')
      File.symlink(@target, outside_log)
      described_class.new(path: outside_log).record_gap(query: 'q', missing_unit: 'Post', unit_type: 'model')
      expect(File.read(@target)).to start_with('OUTSIDE{')
      expect { described_class.new(path: '/dev/null').record_gap(query: 'q', missing_unit: 'Post', unit_type: 'model') }
        .not_to raise_error
    end
  end

  describe Woods::Unblocked::SyncManifest do
    let(:path) { File.join(@index, 'unblocked_sync_manifest.json') }

    it 'discards a linked manifest as a corrupt one, with a warning naming the reason' do
      File.write(@target, JSON.generate('version' => 1, 'collection_id' => 'c', 'documents' => { 'u' => {} }))
      link('unblocked_sync_manifest.json')
      manifest = nil
      expect { manifest = described_class.new(path: path, collection_id: 'c') }
        .to output(/symlink below the index root/).to_stderr
      expect(manifest).to be_empty
    end

    it 'refuses to save through a link, including a planted temp file' do
      manifest = described_class.new(path: path, collection_id: 'c')
      link('unblocked_sync_manifest.json.tmp')
      listing = outside_listing
      manifest.save
      expect_outside_untouched(listing)
      link('unblocked_sync_manifest.json', File.join(@outside, 'dir', 'manifest.json'))
      expect { manifest.save }.to raise_error(refused, /unblocked_sync_manifest\.json/)
      expect_outside_untouched(outside_listing)
    end
  end

  describe Woods::Resilience::IndexValidator do
    before do
      FileUtils.mkdir_p(File.join(@index, 'models'))
      File.write(File.join(@index, 'models', '_index.json'), JSON.generate([{ 'identifier' => 'Post' }]))
    end

    it 'reports a linked unit file as an error instead of reading it' do
      File.write(@target, JSON.generate('source_code' => 'OUTSIDE', 'source_hash' => 'x'))
      link('models/Post.json')
      report = described_class.new(index_dir: @index).validate
      expect(report.valid?).to be(false)
      expect(report.errors.join).to include('symlink below the index root: models/Post.json')
      expect(report.errors.join).not_to include('Content hash mismatch')
    end

    it 'reports a linked _index.json as an error' do
      FileUtils.rm_f(File.join(@index, 'models', '_index.json'))
      link('models/_index.json')
      report = described_class.new(index_dir: @index).validate
      expect(report.errors.join).to include('symlink below the index root: models/_index.json')
    end
  end

  describe Woods::Storage::MetadataStore::SQLite do
    around do |example|
      original = Woods.configuration
      Woods.configuration = Woods::Configuration.new
      Woods.configuration.output_dir = @index
      example.run
    ensure
      Woods.configuration = original
    end

    %w[metadata.sqlite3 metadata.sqlite3-wal metadata.sqlite3-journal].each do |name|
      it "refuses a database below the index directory when #{name} is a link" do
        link(name)
        listing = outside_listing
        expect { described_class.new(File.join(@index, 'metadata.sqlite3')) }.to raise_error(refused, /#{name}/)
        expect_outside_untouched(listing)
      end
    end

    it 'opens a database outside the index through a link, as configured' do
      outside_db = File.join(@outside, 'linked.sqlite3')
      File.symlink(File.join(@outside, 'real.sqlite3'), outside_db)
      expect(described_class.new(outside_db).count).to eq(0)
      expect(File.file?(File.join(@outside, 'real.sqlite3'))).to be(true)
    end

    it 'opens a healthy database below the index, one elsewhere, and :memory: (must keep)' do
      expect(described_class.new(File.join(@index, 'metadata.sqlite3')).count).to eq(0)
      expect(described_class.new(File.join(@outside, 'metadata.sqlite3')).count).to eq(0)
      expect(described_class.new.count).to eq(0)
    end
  end

  describe Woods::Console::AuditLogger do
    it 'refuses to append through a link' do
      link('audit.jsonl')
      listing = outside_listing
      logger = described_class.new(path: File.join(@index, 'audit.jsonl'), scanner: nil)
      expect { logger.log(tool: 't', params: {}, confirmed: true, result_summary: 'ok') }
        .to raise_error(refused, /audit\.jsonl/)
      expect_outside_untouched(listing)
    end
  end

  describe Woods::Console::AuditLogger, 'outside the index' do
    it 'appends through a link outside the index, and to /dev/null, as configured' do
      outside_log = File.join(@outside, 'audit.jsonl')
      File.symlink(@target, outside_log)
      described_class.new(path: outside_log, scanner: nil).log(tool: 't', params: {}, confirmed: true,
                                                               result_summary: 'ok')
      expect(File.read(@target)).to start_with('OUTSIDE{')
      expect do
        described_class.new(path: '/dev/null', scanner: nil).log(tool: 't', params: {}, confirmed: true,
                                                                 result_summary: 'ok')
      end.not_to raise_error
    end

    it 'appends to a plain file below the index (must keep)' do
      logger = described_class.new(path: File.join(@index, 'logs', 'audit.jsonl'), scanner: nil)
      logger.log(tool: 't', params: {}, confirmed: true, result_summary: 'ok')
      expect(logger.entries.size).to eq(1)
    end

    it 'refuses a log directory linked below the index' do
      File.symlink(File.join(@outside, 'dir'), File.join(@index, 'logs'))
      listing = outside_listing
      logger = described_class.new(path: File.join(@index, 'logs', 'audit.jsonl'), scanner: nil)
      expect { logger.log(tool: 't', params: {}, confirmed: true, result_summary: 'ok') }
        .to raise_error(refused, 'symlink below the index root: logs')
      expect_outside_untouched(listing)
    end
  end

  describe Woods::Console::AuditLogger, '#entries' do
    it 'refuses to read the audit log through a link' do
      File.write(@target, "#{JSON.generate('tool' => 'OUTSIDE')}\n")
      link('audit.jsonl')
      logger = described_class.new(path: File.join(@index, 'audit.jsonl'), scanner: nil)
      expect { logger.entries }.to raise_error(refused, /audit\.jsonl/)
    end
  end

  describe Woods::Obsidian::VaultExporter do
    let(:vault) { File.join(@index, 'obsidian_vault') }

    before do
      FileUtils.rm_rf(@index)
      FileUtils.cp_r(File.expand_path('fixtures/woods', __dir__), @index)
    end

    def export
      described_class.new(index_dir: @index, vault_path: vault, output: StringIO.new).export_all
    end

    it 'refuses to write notes into a vault directory linked outside the vault' do
      FileUtils.mkdir_p(vault)
      File.symlink(File.join(@outside, 'dir'), File.join(vault, 'models'))
      listing = outside_listing
      expect { export }.to raise_error(refused, 'symlink below the index root: models')
      expect_outside_untouched(listing)
    end

    it 'refuses to write a note through a link' do
      export
      note = Dir.glob('models/*.md', base: vault).first
      FileUtils.rm_f(File.join(vault, note))
      File.symlink(@target, File.join(vault, note))
      listing = outside_listing
      expect(export[:errors].join).to include("symlink below the index root: #{note}")
      expect_outside_untouched(listing)
    end

    it 'does not read a linked note to decide it is managed, and leaves the link alone' do
      export
      File.write(@target, "---\nwoods_managed: true\n---\n")
      File.symlink(@target, File.join(vault, 'models', 'Stale.md'))
      allow(File).to receive(:open).and_call_original
      export
      expect(File).not_to have_received(:open).with(File.join(vault, 'models', 'Stale.md'), anything)
      expect(File.symlink?(File.join(vault, 'models', 'Stale.md'))).to be(true)
    end

    it 'refuses a vault root below the index that is a link, before writing or deleting anything' do
      File.symlink(File.join(@outside, 'dir'), vault)
      listing = outside_listing
      expect { export }.to raise_error(refused, 'symlink below the index root: obsidian_vault')
      expect_outside_untouched(listing)
    end

    it 'exports to a vault configured outside the index, through a link (must keep)' do
      outside_vault = File.join(@outside, 'vault-link')
      File.symlink(File.join(@outside, 'dir'), outside_vault)
      stats = described_class.new(index_dir: @index, vault_path: outside_vault, output: StringIO.new).export_all
      expect(stats[:errors]).to be_empty
      expect(Dir.glob('models/*.md', base: File.join(@outside, 'dir'))).not_to be_empty
    end

    it 'exports a healthy vault (must keep)' do
      expect(export[:errors]).to be_empty
      expect(Dir.glob('models/*.md', base: vault)).not_to be_empty
    end
  end
end
