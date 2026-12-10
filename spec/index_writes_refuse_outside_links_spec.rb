# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'digest'
require 'json'
require 'securerandom'
require 'tmpdir'
require 'woods'
require 'woods/atomic_file'
require 'woods/dependency_graph'
require 'woods/embedding/indexer'
require 'woods/extractor'
require 'woods/flow_precomputer'
require 'woods/index_artifact'
require 'woods/index_file'
require 'woods/mcp/tasks/store'
require 'woods/payload_store'
require 'woods/self_map/publication'
require 'woods/temporal/json_snapshot_store'
require 'woods/watch/supervision_status'
require 'woods/worktree_seed'

# Before Woods creates, writes or removes below the index root, every
# existing directory on the way must be a real directory; the payload and
# dump directories may also be a link resolving inside the root, as their
# reads allow. Anything else is refused, and nothing is created, changed or
# removed through it; a final-component file link never redirects a write,
# because AtomicFile renames a temp file over it.
RSpec.describe 'Index writes refuse a directory link out of the index' do
  around do |example|
    Dir.mktmpdir('woods-writes') do |dir|
      @base = dir
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@index, @outside])
      File.write(File.join(@outside, 'kept.txt'), 'kept')
      example.run
    end
  end

  def outside_listing
    Dir.glob(File.join(@outside, '**', '*'), File::FNM_DOTMATCH).sort.map do |path|
      [path, File.file?(path) ? File.binread(path) : :dir]
    end
  end

  def link_out(relative)
    File.symlink(@outside, File.join(@index, relative))
  end

  def expect_refused(error_class = IOError, &block)
    before = outside_listing
    expect(&block).to raise_error(error_class) { |error|
      expect(error.message).not_to include(@base)
      expect(error.cause).to be_nil
    }
    expect(outside_listing).to eq(before)
  end

  describe Woods::IndexFile, '.writable_directory' do
    it 'creates a missing directory, and refuses any link below the root in the strict form' do
      expect(described_class.writable_directory(@index, 'a/b')).to eq(Pathname.new(File.join(@index, 'a/b')))
      expect(File.directory?(File.join(@index, 'a/b'))).to be(true)
      File.symlink(File.join(@index, 'a'), File.join(@index, 'inside'))
      expect { described_class.writable_directory(@index, 'inside/c') }
        .to raise_error(described_class::Refused, 'symlink below the index root: inside') { |e|
          expect(e.cause).to be_nil
        }
      expect(File.exist?(File.join(@index, 'a', 'c'))).to be(false)
    end

    it 'accepts a link resolving inside the root only in the contained form' do
      FileUtils.mkdir_p(File.join(@index, 'a'))
      File.symlink(File.join(@index, 'a'), File.join(@index, 'inside'))
      expect(described_class.writable_directory(@index, 'inside/c', contained: true)).to be_a(Pathname)
      expect(File.directory?(File.join(@index, 'a', 'c'))).to be(true)
    end

    it 'writes below an index root that is itself a link' do
      alias_root = File.join(@base, 'alias')
      File.symlink(@index, alias_root)
      expect(described_class.writable_directory(alias_root, 'x')).to eq(Pathname.new(File.join(alias_root, 'x')))
    end

    it 'refuses a link out of the root, and a dangling link, in both forms, creating nothing through either' do
      link_out('away')
      File.symlink(File.join(@base, 'gone'), File.join(@index, 'dangling'))
      [{}, { contained: true }].each do |form|
        expect_refused { described_class.writable_directory(@index, 'away/sub', **form) }
        expect_refused { described_class.writable_directory(@index, 'dangling/sub', **form) }
      end
      expect(File.exist?(File.join(@base, 'gone'))).to be(false)
    end

    it 'names only the index-relative component' do
      link_out('away')
      expect { described_class.writable_directory(@index, 'away/sub', contained: true) }
        .to raise_error(described_class::Refused, 'index path leaves the index root: away')
      expect { described_class.writable_directory(@index, 'away/sub') }
        .to raise_error(described_class::Refused, 'symlink below the index root: away')
      File.symlink(File.join(@base, 'gone'), File.join(@index, 'dangling'))
      expect { described_class.writable_directory(@index, 'dangling', contained: true) }
        .to raise_error(described_class::Refused, 'symlink below the index root: dangling')
    end
  end

  it 'never writes through a final-component file link' do
    target = File.join(@outside, 'kept.txt')
    File.symlink(target, File.join(@index, 'status.json'))
    Woods::AtomicFile.write(File.join(@index, 'status.json'), 'new')
    expect(File.read(target)).to eq('kept')
    expect(File.symlink?(File.join(@index, 'status.json'))).to be(false)
  end

  describe 'each write family' do
    it 'refuses to stage a payload under a payloads/ link' do
      link_out('payloads')
      expect_refused { Woods::PayloadStore.new(@index).create_stage(1, 'owner') }
      expect_refused { Woods::PayloadStore.new(@index).create(1) }
    end

    it 'refuses flow documents under a flows/ link' do
      link_out('flows')
      precomputer = Woods::FlowPrecomputer.new(units: [], graph: Woods::DependencyGraph.new, output_dir: @index)
      expect_refused(Woods::ExtractionError) { precomputer.precompute }
    end

    it 'refuses snapshots under a snapshots/ link' do
      link_out('snapshots')
      expect_refused { Woods::Temporal::JsonSnapshotStore.new(dir: @index) }
    end

    it 'refuses task records under a tasks/ link' do
      link_out('tasks')
      expect_refused { Woods::MCP::Tasks::Store.new(@index).create!(tool: 'pipeline_extract') }
    end

    it 'refuses a dump and its pointer under a dumps/ link' do
      link_out('dumps')
      artifact = Woods::IndexArtifact.new(@index)
      expect_refused { artifact.new_dump_dir }
    end

    # SupervisionStatus already refused a linked records directory; pinned here.
    it 'refuses supervision records under a watch_supervisors/ link' do
      link_out(Woods::Watch::SupervisionStatus::DIRECTORY)
      status = Woods::Watch::SupervisionStatus.new(index: @index, token: SecureRandom.hex(16))
      expect_refused(ArgumentError) { status.write(state: 'starting', reason: 'boot', attempt: SecureRandom.hex(16)) }
    end

    it 'refuses a self-map report under a reports/ link' do
      link_out('reports')
      publication = Woods::SelfMap::Publication.new(@index)
      expect_refused { publication.publish('impact', { 'report.json' => '{}' }) { nil } }
    end

    describe 'a flat extraction' do
      before do
        stub_const('Rails', double('Rails', root: Pathname.new(@base), logger: double('Logger').as_null_object))
      end

      it 'refuses unit files under a linked type directory' do
        link_out('models')
        extractor = Woods::Extractor.new(output_dir: @index)
        unit = Woods::ExtractedUnit.new(type: :model, identifier: 'Post', file_path: 'app/models/post.rb')
        extractor.instance_variable_set(:@results, { models: [unit] })
        expect_refused(Woods::ExtractionError) { extractor.send(:write_results) }
      end
    end
  end

  # Removals list a directory, then delete what they find in it: each is
  # judged before anything below a link is listed.
  describe 'removals never reach through a link out of the index' do
    it 'refuses to prune generations or sweep stages below a payloads/ link' do
      link_out('payloads')
      %w[gen-1 gen-2 gen-3].each { |name| FileUtils.mkdir_p(File.join(@outside, name)) }
      store = Woods::PayloadStore.new(@index)
      expect_refused { store.prune(keep: 1, protect: 3) }
      expect_refused { store.sweep_abandoned_stages(older_than: 0) }
    end

    it 'refuses to sweep expired task records below a tasks/ link' do
      link_out('tasks')
      corrupt = File.join(@outside, "#{SecureRandom.hex(16)}.json")
      File.write(corrupt, '{not-json')
      File.utime(Time.now - (3 * 86_400), Time.now - (3 * 86_400), corrupt)
      expect_refused { Woods::MCP::Tasks::Store.new(@index).create!(tool: 'pipeline_extract') }
    end

    it 'refuses to prune dumps below a dumps/ link' do
      link_out('dumps')
      %w[2026-01-01T00-00-00Z 2026-01-02T00-00-00Z].each { |name| FileUtils.mkdir_p(File.join(@outside, name)) }
      indexer = Woods::Embedding::Indexer.allocate
      indexer.instance_variable_set(:@dump_retention_count, 1)
      expect_refused { indexer.send(:prune_old_dumps, Woods::IndexArtifact.new(@index)) }
    end

    it 'refuses to reuse or prune self-map views below a reports/ link' do
      link_out('reports')
      files = { 'report.json' => '{}' }
      key = Digest::SHA256.hexdigest(files.sort.map { |name, body| "#{name}\0#{body}" }.join("\0"))
      FileUtils.mkdir_p(File.join(@outside, key))
      File.write(File.join(@outside, key, 'report.json'), '{}')
      3.times { |n| FileUtils.mkdir_p(File.join(@outside, Digest::SHA256.hexdigest(n.to_s))) }
      expect_refused { Woods::SelfMap::Publication.new(@index).publish('impact', files) { nil } }
    end

    it 'never moves the seeded key into a directory linked at its name' do
      staging = Pathname.new(File.join(@base, 'staging'))
      FileUtils.mkdir_p(staging.join('payloads', 'gen-1'))
      File.write(staging.join(Woods::SourceInputs::PrivateKey::FILE_NAME), 'k')
      File.write(staging.join(Woods::Generation::FILENAME), '{}')
      File.symlink(@outside, File.join(@index, Woods::SourceInputs::PrivateKey::FILE_NAME))
      seed = Woods::WorktreeSeed.allocate
      seed.instance_variable_set(:@output, Pathname.new(@index))
      before = outside_listing
      seed.send(:promote, staging)
      expect(outside_listing).to eq(before)
      expect(File.file?(File.join(@index, Woods::SourceInputs::PrivateKey::FILE_NAME))).to be(true)
    end

    # A link placed at a destination after it was removed:
    # FileUtils.mv tests File.directory? on the destination, which follows a
    # link, and would move into the linked directory. A rename never does.
    it 'never moves the seeded key or payloads into a link placed after the remove' do
      staging = Pathname.new(File.join(@base, 'staging'))
      FileUtils.mkdir_p(staging.join('payloads', 'gen-1'))
      File.write(staging.join('payloads', 'gen-1', 'manifest.json'), '{}')
      File.write(staging.join(Woods::SourceInputs::PrivateKey::FILE_NAME), 'k')
      File.write(staging.join(Woods::Generation::FILENAME), '{}')
      key = File.join(@index, Woods::SourceInputs::PrivateKey::FILE_NAME)
      payloads = File.join(@index, 'payloads')
      allow(FileUtils).to receive(:rm_f).and_wrap_original do |original, path, *rest|
        original.call(path, *rest).tap { File.symlink(@outside, path.to_s) if path.to_s == key }
      end
      allow(FileUtils).to receive(:rm_rf).and_wrap_original do |original, path, *rest|
        original.call(path, *rest).tap { File.symlink(@outside, path.to_s) if path.to_s == payloads }
      end
      seed = Woods::WorktreeSeed.allocate
      seed.instance_variable_set(:@output, Pathname.new(@index))
      before = outside_listing
      begin
        seed.send(:promote, staging)
      rescue SystemCallError
        nil
      end
      expect(outside_listing).to eq(before)
    end

    it 'never renames a payload into a link placed after the generation directory is removed' do
      store = Woods::PayloadStore.new(@index)
      stage = store.create_stage(1, 'owner')
      File.write(stage.join('manifest.json'), '{}')
      target = File.join(@index, Woods::PayloadStore.name_for(1))
      allow(FileUtils).to receive(:rm_rf).and_wrap_original do |original, path, *rest|
        original.call(path, *rest).tap { File.symlink(@outside, path.to_s) if path.to_s == target }
      end
      before = outside_listing
      begin
        store.rename(stage, 1)
      rescue SystemCallError
        nil
      end
      expect(outside_listing).to eq(before)
    end

    describe 'on a flat extraction' do
      before do
        stub_const('Rails', double('Rails', root: Pathname.new(@base), logger: double('Logger').as_null_object))
      end

      let(:extractor) { Woods::Extractor.new(output_dir: @index) }

      it 'removes no unit file below a linked type directory' do
        link_out('models')
        name = extractor.send(:collision_safe_filename, 'Post')
        File.write(File.join(@outside, name), '{}')
        File.write(File.join(@outside, 'Orphan.json'), '{}')
        expect_refused(Woods::ExtractionError) { extractor.send(:remove_unit_of_type, 'Post', :model, Set.new) }
        extractor.instance_variable_set(:@results, { models: [] })
        before = outside_listing
        extractor.send(:sweep_orphaned_unit_files)
        expect(outside_listing).to eq(before)
      end

      # Already refused by the guarded flow_index.json read; pinned here.
      it 'removes no flow document below a linked flows/ directory' do
        link_out('flows')
        File.write(File.join(@outside, 'flow_index.json'), '{}')
        File.write(File.join(@outside, 'Orphan.json'), '{}')
        expect_refused(Woods::ExtractionError) { extractor.send(:sweep_orphaned_flow_files) }
      end
    end
  end

  # A write never succeeds where the read of the same file refuses: with a
  # link below the index that resolves inside it, each family either writes
  # and reads back (the payload and dump directories, whose reads accept such
  # a link), or refuses the write and creates nothing through the link.
  describe 'write, then read, through a link that resolves inside the index' do
    def link_in(relative)
      target = File.join(@index, "kept-#{relative.tr('/', '-')}")
      FileUtils.mkdir_p(target)
      File.symlink(target, File.join(@index, relative))
      target
    end

    def expect_write_refused(target, error_class = IOError, &block)
      expect(&block).to raise_error(error_class) { |error| expect(error.message).not_to include(@base) }
      expect(Dir.children(target)).to eq([])
    end

    it 'writes and reads a payload below a contained payloads/ link' do
      link_in('payloads')
      dir = Woods::PayloadStore.new(@index).create(1)
      Woods::AtomicFile.write(dir.join('manifest.json'), '{"ok":true}')
      payload = Woods::IndexFile.contained_directory(@index, Woods::PayloadStore.name_for(1))
      expect(Woods::IndexFile.read(payload, 'manifest.json')).to eq('{"ok":true}')
    end

    it 'writes, promotes and reads a dump below a contained dumps/ link' do
      link_in('dumps')
      artifact = Woods::IndexArtifact.new(@index)
      dump = artifact.new_dump_dir
      Woods::AtomicFile.write(dump.join('vectors.bin'), 'v')
      artifact.promote(dump)
      expect(Woods::IndexFile.read(artifact.latest_dump_path, 'vectors.bin')).to eq('v')
    end

    it 'refuses snapshots, tasks, flows and reports below a contained link' do
      expect_write_refused(link_in('snapshots')) { Woods::Temporal::JsonSnapshotStore.new(dir: @index) }
      expect_write_refused(link_in('tasks')) { Woods::MCP::Tasks::Store.new(@index).create!(tool: 'pipeline_extract') }
      precomputer = Woods::FlowPrecomputer.new(units: [], graph: Woods::DependencyGraph.new, output_dir: @index)
      expect_write_refused(link_in('flows'), Woods::ExtractionError) { precomputer.precompute }
      publication = Woods::SelfMap::Publication.new(@index)
      expect_write_refused(link_in('reports')) { publication.publish('impact', { 'report.json' => '{}' }) { nil } }
    end

    it 'refuses supervision records below a contained watch_supervisors/ link' do
      target = link_in(Woods::Watch::SupervisionStatus::DIRECTORY)
      status = Woods::Watch::SupervisionStatus.new(index: @index, token: SecureRandom.hex(16))
      expect_write_refused(target, ArgumentError) do
        status.write(state: 'starting', reason: 'boot', attempt: SecureRandom.hex(16))
      end
    end

    it 'refuses unit files of a flat publish below a contained type directory link' do
      stub_const('Rails', double('Rails', root: Pathname.new(@base), logger: double('Logger').as_null_object))
      target = link_in('models')
      extractor = Woods::Extractor.new(output_dir: @index)
      unit = Woods::ExtractedUnit.new(type: :model, identifier: 'Post', file_path: 'app/models/post.rb')
      extractor.instance_variable_set(:@results, { models: [unit] })
      expect_write_refused(target, Woods::ExtractionError) { extractor.send(:write_results) }
    end

    it 'still writes snapshots below an index root that is itself a link' do
      alias_root = File.join(@base, 'alias')
      File.symlink(@index, alias_root)
      store = Woods::Temporal::JsonSnapshotStore.new(dir: alias_root)
      store.capture({ git_sha: 'abc123', extracted_at: '2026-01-01' }, [])
      expect(File.exist?(File.join(@index, 'snapshots', 'abc123.json'))).to be(true)
    end
  end
end
