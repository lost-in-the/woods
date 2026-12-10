# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'pathname'
require 'tmpdir'
require 'active_support'
require 'active_support/core_ext/time'
require 'woods'
require 'woods/extractor'
require 'woods/extracted_unit'
require 'woods/flow_precomputer'
require 'woods/index_artifact'
require 'woods/index_file'
require 'woods/embedding/indexer'
require 'woods/embedding/text_preparer'
require 'woods/storage/snapshotter/vector'
require 'woods/storage/snapshotter/metadata'
require 'woods/temporal/json_snapshot_store'
require 'woods/session_tracer/file_store'

# Every write below the index directory goes through Woods::IndexWrite: a
# link at the file, or a directory linked outside the index, refuses the
# write. For each write family the outside file stays byte-identical and the
# outside directory's listing unchanged; a directory link that resolves
# inside the index, a symlinked index root and a healthy run keep working.
RSpec.describe 'Index writes at untrusted paths' do
  let(:refused) { Woods::IndexFile::Refused }
  let(:logger) { double('Logger').as_null_object }

  around do |example|
    Dir.mktmpdir do |dir|
      @base = dir
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@index, File.join(@outside, 'dir')])
      @target = File.join(@outside, 'target.json')
      File.write(@target, 'OUTSIDE')
      example.run
    end
  end

  before do
    stub_const('Rails', double('Rails'))
    allow(Rails).to receive(:root).and_return(Pathname.new(@base))
    allow(Rails).to receive(:logger).and_return(logger)
    allow(Rails).to receive(:version).and_return('8.0.0')
    @original_config = Woods.configuration
    Woods.configuration = Woods::Configuration.new
  end

  after { Woods.configuration = @original_config }

  def outside_listing
    Dir.glob('**/*', File::FNM_DOTMATCH, base: @outside).sort
  end

  # Runs the block after damaging the index, then checks the outside tree.
  def expect_refused_without_outside_writes(pattern, &block)
    listing = outside_listing
    expect(&block).to raise_error(refused, pattern) { |error| expect(error.cause).to be_nil }
    expect(File.read(@target)).to eq('OUTSIDE')
    expect(outside_listing).to eq(listing)
  end

  def link(relative, target = @target)
    path = File.join(@index, relative)
    FileUtils.mkdir_p(File.dirname(path))
    FileUtils.rm_rf(path)
    File.symlink(target, path)
  end

  def unit(identifier, type: :model)
    Woods::ExtractedUnit.new(type: type, identifier: identifier, file_path: "app/models/#{identifier.downcase}.rb")
                        .tap { |u| u.source_code = "class #{identifier}; end" }
  end

  def unit_file(identifier)
    "models/#{identifier}_#{Digest::SHA256.hexdigest(identifier)[0, 8]}.json"
  end

  describe 'extraction output' do
    def extractor(root = @index)
      Woods::Extractor.new(output_dir: root).tap do |e|
        e.instance_variable_set(:@results, { models: [unit('Post')] })
      end
    end

    it 'refuses to write a unit file through a link' do
      link(unit_file('Post'))
      expect_refused_without_outside_writes(/symlink below the index root: models/) { extractor.send(:write_results) }
    end

    it 'refuses a type directory linked outside the index, at setup and at the write' do
      link('models', File.join(@outside, 'dir'))
      expect_refused_without_outside_writes(/symlink below the index root: models/) do
        extractor.send(:setup_output_directory)
      end
      expect_refused_without_outside_writes(/symlink below the index root: models/) do
        extractor.send(:write_results)
      end
    end

    it 'refuses root artifacts that are links' do
      link('dependency_graph.json')
      e = extractor
      e.instance_variable_set(:@dependency_graph, Woods::DependencyGraph.new)
      expect_refused_without_outside_writes(/dependency_graph\.json/) { e.send(:write_dependency_graph) }
      link('SUMMARY.md')
      expect_refused_without_outside_writes(/SUMMARY\.md/) { e.send(:write_structural_summary) }
    end

    it 'refuses precomputed flows under a flows directory linked outside the index' do
      link('flows', File.join(@outside, 'dir'))
      precomputer = Woods::FlowPrecomputer.new(units: [], graph: Woods::DependencyGraph.new, output_dir: @index)
      expect_refused_without_outside_writes(/symlink below the index root: flows/) { precomputer.precompute }
    end

    it 'refuses a type directory linked inside the index, as the reader refuses it' do
      FileUtils.mkdir_p(File.join(@index, 'kept-models'))
      link('models', File.join(@index, 'kept-models'))
      expect_refused_without_outside_writes(/symlink below the index root: models/) do
        extractor.send(:write_results)
      end
      expect(Dir.children(File.join(@index, 'kept-models'))).to be_empty
    end

    it 'writes through a linked index root (must keep)' do
      root_link = "#{@index}-link"
      File.symlink(@index, root_link)
      extractor(root_link).send(:write_results)
      expect(JSON.parse(File.read(File.join(@index, unit_file('Post'))))['identifier']).to eq('Post')
    end
  end

  describe 'the embedding checkpoint' do
    let(:provider) { Class.new { def embed_batch(texts) = texts.map { [0.1, 0.2] } }.new }

    def indexer
      Woods::Embedding::Indexer.new(provider: provider, text_preparer: Woods::Embedding::TextPreparer.new,
                                    vector_store: Woods::Storage::VectorStore::InMemory.new,
                                    output_dir: @index, chunker: nil)
    end

    before do
      FileUtils.mkdir_p(File.join(@index, 'models'))
      File.write(File.join(@index, 'models', 'Post.json'),
                 JSON.generate('type' => 'model', 'identifier' => 'Post', 'source_code' => 'class Post; end',
                               'source_hash' => 'h1'))
    end

    it 'refuses to write the checkpoint through a link' do
      link('checkpoint.json')
      expect_refused_without_outside_writes(/checkpoint\.json/) { indexer.index_incremental }
    end

    it 'writes a healthy checkpoint (must keep)' do
      indexer.index_incremental
      expect(JSON.parse(File.read(File.join(@index, 'checkpoint.json')))).to have_key('Post')
    end
  end

  describe 'dumps and the dump pointer' do
    let(:artifact) { Woods::IndexArtifact.new(@index) }
    let(:store) do
      Woods::Storage::VectorStore::InMemory.new.tap { |s| s.store('Post', [0.1, 0.2], {}) }
    end

    it 'refuses a new dump under a dumps directory linked outside the index' do
      link('dumps', File.join(@outside, 'dir'))
      expect_refused_without_outside_writes(/leaves the index root: dumps/) { artifact.new_dump_dir }
    end

    it 'refuses to write a dump into a dump directory linked outside the index' do
      dump_dir = artifact.new_dump_dir
      FileUtils.rm_rf(dump_dir)
      File.symlink(File.join(@outside, 'dir'), dump_dir.to_s)
      expect_refused_without_outside_writes(/leaves the index root: dumps/) do
        Woods::Storage::Snapshotter::Vector.dump(store, artifact, dump_dir)
      end
      expect_refused_without_outside_writes(/leaves the index root: dumps/) do
        Woods::Storage::Snapshotter::Metadata.dump(Woods::Storage::MetadataStore::InMemory.new, artifact, dump_dir)
      end
    end

    it 'refuses to flip a pointer that is a link, leaving the link as it was' do
      dump_dir = artifact.new_dump_dir
      link('dumps/latest')
      expect_refused_without_outside_writes(%r{dumps/latest}) { artifact.promote(dump_dir) }
      expect(File.symlink?(artifact.latest_pointer_path)).to be(true)
    end

    it 'refuses to write woods.json through a link' do
      link('woods.json')
      expect_refused_without_outside_writes(/woods\.json/) { artifact.write_config('a' => 1) }
    end

    it 'refuses to prune dumps under a dumps directory linked outside the index' do
      FileUtils.mkdir_p(File.join(@outside, 'dir', '2020-01-01T00-00-00Z'))
      FileUtils.mkdir_p(File.join(@outside, 'dir', '2020-01-02T00-00-00Z'))
      link('dumps', File.join(@outside, 'dir'))
      indexer = Woods::Embedding::Indexer.new(provider: nil, text_preparer: nil, vector_store: store,
                                              output_dir: @index, dump_retention_count: 1)
      expect_refused_without_outside_writes(/leaves the index root: dumps/) do
        indexer.send(:prune_old_dumps, artifact)
      end
    end

    it 'writes, promotes and loads a healthy dump (must keep)' do
      dump_dir = artifact.new_dump_dir
      Woods::Storage::Snapshotter::Vector.dump(store, artifact, dump_dir)
      artifact.promote(dump_dir)
      artifact.write_config('a' => 1)
      expect(Woods::Storage::Snapshotter::Vector.load_or_empty(artifact).count).to eq(1)
      expect(File.stat(dump_dir.join('vectors.bin')).mode & 0o777).to eq(0o600)
    end
  end

  describe 'snapshots' do
    let(:manifest) { { 'git_sha' => 'abc1234', 'extracted_at' => '2026-01-01T00:00:00Z' } }

    it 'refuses a snapshots directory linked outside the index' do
      link('snapshots', File.join(@outside, 'dir'))
      expect_refused_without_outside_writes(/symlink below the index root: snapshots/) do
        Woods::Temporal::JsonSnapshotStore.new(dir: @index)
      end
    end

    it 'refuses to write a snapshot through a link' do
      store = Woods::Temporal::JsonSnapshotStore.new(dir: @index)
      link('snapshots/abc1234.json')
      expect_refused_without_outside_writes(%r{snapshots/abc1234\.json}) { store.capture(manifest, []) }
    end

    it 'turns the snapshot tools off in one line at MCP boot when the JSON fallback is refused' do
      require 'woods/mcp/bootstrapper'
      require 'sqlite3'
      link('snapshots', File.join(@outside, 'dir'))
      allow(SQLite3::Database).to receive(:new).and_raise(SQLite3::Exception, 'cannot open')
      listing = outside_listing
      store = :unset
      original = ENV.fetch('WOODS_SNAPSHOTS', nil)
      ENV['WOODS_SNAPSHOTS'] = 'true'
      expect { store = Woods::MCP::Bootstrapper.build_snapshot_store(@index) }
        .to output(/snapshot tools are off: symlink below the index root: snapshots\n\z/).to_stderr
      expect(store).to be_nil
      expect(outside_listing).to eq(listing)
    ensure
      original ? ENV['WOODS_SNAPSHOTS'] = original : ENV.delete('WOODS_SNAPSHOTS')
    end

    it 'refuses a snapshots directory linked inside the index, as the snapshot read refuses it' do
      FileUtils.mkdir_p(File.join(@index, 'kept-snapshots'))
      link('snapshots', File.join(@index, 'kept-snapshots'))
      expect_refused_without_outside_writes(/symlink below the index root: snapshots/) do
        Woods::Temporal::JsonSnapshotStore.new(dir: @index)
      end
    end
  end

  describe 'sessions' do
    let(:sessions) { File.join(@index, 'sessions') }
    let(:store) { Woods::SessionTracer::FileStore.new(base_dir: sessions) }

    before { store }

    it 'refuses to append to a session file that is a link' do
      link('sessions/abc.jsonl')
      expect_refused_without_outside_writes(/abc\.jsonl/) { store.record('abc', 'path' => '/') }
    end

    it 'refuses a session directory linked below the index' do
      FileUtils.mkdir_p(File.join(@index, 'kept-sessions'))
      FileUtils.rm_rf(sessions)
      File.symlink(File.join(@index, 'kept-sessions'), sessions)
      Woods.configuration.output_dir = @index
      expect_refused_without_outside_writes(/symlink below the index root: sessions/) do
        Woods::SessionTracer::FileStore.new(base_dir: sessions)
      end
    end

    it 'refuses to append to a hard-linked session file, leaving the other name as it was' do
      store.record('abc', 'path' => '/')
      File.link(File.join(sessions, 'abc.jsonl'), File.join(@outside, 'abc-copy.jsonl'))
      before = File.read(File.join(@outside, 'abc-copy.jsonl'))
      expect { store.record('abc', 'path' => '/two') }
        .to raise_error(refused, 'hard-linked file in the index: abc.jsonl') { |error| expect(error.cause).to be_nil }
      expect(File.read(File.join(@outside, 'abc-copy.jsonl'))).to eq(before)
    end

    it 'reads a hard-linked session file' do
      store.record('abc', 'path' => '/')
      File.link(File.join(sessions, 'abc.jsonl'), File.join(@outside, 'abc-copy.jsonl'))
      expect(store.read('abc')).to eq([{ 'path' => '/' }])
    end

    it 'records a healthy session (must keep)' do
      store.record('abc', 'path' => '/')
      expect(store.read('abc')).to eq([{ 'path' => '/' }])
    end
  end
end
