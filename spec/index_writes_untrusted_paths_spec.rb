# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'pathname'
require 'set'
require 'tmpdir'
require 'woods'
require 'woods/atomic_file'
require 'woods/coordination/pipeline_lock'
require 'woods/dependency_graph'
require 'woods/embedding/indexer'
require 'woods/extractor'
require 'woods/flow_precomputer'
require 'woods/index_artifact'
require 'woods/mcp/tasks/store'
require 'woods/payload_store'
require 'woods/session_tracer/file_store'
require 'woods/temporal/json_snapshot_store'
require 'woods/watch/status'
require 'woods/watch/supervision_status'

# Before Woods creates, writes or deletes below the index root, every
# existing directory component must be a real directory or a link whose real
# path stays inside the root (Woods::IndexFile.writable_directory). A linked
# directory that leaves the index is refused, naming the index-relative path,
# and nothing in the directory it points at is created, changed or removed.
RSpec.describe 'Index writes refuse untrusted directories' do
  let(:marker) { 'OUTSIDE-INDEX-MARKER' }

  around do |example|
    Dir.mktmpdir('woods-untrusted-writes') do |dir|
      @base = dir
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@index, @outside])
      example.run
    end
  end

  # Every entry below the outside directory, dotfiles (temp files) included,
  # with its content, so a write, a rename or a delete there shows.
  def listing
    Dir.glob('**/*', File::FNM_DOTMATCH, base: @outside).sort.map do |relative|
      path = File.join(@outside, relative)
      [relative, File.file?(path) ? File.binread(path) : :directory]
    end
  end

  # Link +relative+ below the index to the outside directory, seeded with
  # entries at the names a write or a prune would touch.
  def link_outside(relative, seed = {})
    seed.each do |name, content|
      path = File.join(@outside, name)
      FileUtils.mkdir_p(File.dirname(path))
      content == :directory ? FileUtils.mkdir_p(path) : File.write(path, content)
    end
    FileUtils.mkdir_p(File.dirname(File.join(@index, relative)))
    File.symlink(@outside, File.join(@index, relative))
  end

  def link_inside(relative)
    kept = File.join(@index, "kept-#{File.basename(relative)}")
    FileUtils.mkdir_p(kept)
    FileUtils.mkdir_p(File.dirname(File.join(@index, relative)))
    File.symlink(kept, File.join(@index, relative))
  end

  def expect_refused(message, error_class = Woods::IndexFile::Refused, &block)
    before = listing
    expect(&block).to raise_error(error_class) { |error|
      expect(error.message).to include(message)
      expect(error.message).not_to include(@base)
      expect(error.cause).to be_nil
    }
    expect(listing).to eq(before)
  end

  describe Woods::PayloadStore do
    let(:store) { described_class.new(@index) }

    it 'creates a payload, also through a payloads/ link resolving inside the index' do
      link_inside('payloads')
      expect(store.create(1).join('x').tap { |path| path.write('{}') }.read).to eq('{}')
    end

    it 'refuses to create, rename into or prune a payloads/ link resolving outside the index' do
      link_outside('payloads', 'gen-1/manifest.json' => marker, 'gen-2/manifest.json' => marker)
      expect_refused('index path leaves the index root: payloads') { store.create(2) }
      expect_refused('index path leaves the index root: payloads') { store.prune(keep: 0, protect: 3) }
    end
  end

  describe Woods::Extractor do
    let(:logger) { double('Logger').as_null_object }
    let(:extractor) { described_class.new(output_dir: @index) }

    before do
      stub_const('Rails', double('Rails', root: Pathname.new(@base), logger: logger))
      @original_config = Woods.configuration
      Woods.configuration = Woods::Configuration.new
    end

    after { Woods.configuration = @original_config }

    def publish_generation
      directory = Woods::PayloadStore.new(@index).create(1)
      directory.join('manifest.json').write(JSON.generate(woods_version: '2.0.0', total_units: 0, counts: {}))
      directory.join('dependency_graph.json').write(JSON.generate(nodes: {}, edges: {}, reverse: {}, file_map: {}))
      Woods::Generation.new(output_dir: @index).bump!(reason: 'full', payload: Woods::PayloadStore.name_for(1))
    end

    def marker_identity
      current = Woods::Generation.new(output_dir: @index).current
      [current.number, current.token, current.payload]
    end

    [true, false].each do |strict|
      it "refuses to stage a payload under a linked payloads/ (strict: #{strict}), keeping the generation" do
        publish_generation
        FileUtils.mv(File.join(@index, 'payloads'), File.join(@outside, 'moved'))
        File.symlink(File.join(@outside, 'moved'), File.join(@index, 'payloads'))
        before = marker_identity
        expect_refused('index path leaves the index root: payloads', Woods::ExtractionError) do
          extractor.send(:begin_payload!, strict: strict)
        end
        expect(marker_identity).to eq(before)
      end
    end

    it 'refuses to write or sweep a full run\'s type directory linked outside the index on a flat publish' do
      link_outside('models', 'Post.json' => marker, 'Gone.json' => marker)
      unit = Woods::ExtractedUnit.new(type: :model, identifier: 'Post', file_path: 'app/models/post.rb')
      extractor.instance_variable_set(:@results, { models: [unit] })
      expect_refused('symlink below the index root: models', Woods::ExtractionError) do
        extractor.send(:write_results)
      end
      # The orphan sweep is cleanup and logs its failures; it removes nothing.
      before = listing
      extractor.send(:sweep_orphaned_unit_files)
      expect(listing).to eq(before)
      expect(logger).to have_received(:error)
        .with(/Orphaned-unit sweep failed: .*symlink below the index root: models/)
      expect_refused('symlink below the index root: models', Woods::ExtractionError) do
        extractor.send(:regenerate_type_index, :models)
      end
    end

    it 'refuses to remove a unit file through a type directory linked outside the index' do
      filename = Woods::Extractor.new(output_dir: @index).send(:collision_safe_filename, 'Post')
      link_outside('models', filename => marker)
      expect_refused('symlink below the index root: models', Woods::ExtractionError) do
        extractor.send(:remove_unit_of_type, 'Post', :model, Set.new)
      end
    end

    it 'refuses a type directory linked outside the index on a flat publish' do
      link_outside('models', 'Post.json' => marker)
      unit = Woods::ExtractedUnit.new(type: :model, identifier: 'Post', file_path: 'app/models/post.rb')
      unit.source_code = 'class Post; end'
      expect_refused('symlink below the index root: models', Woods::ExtractionError) do
        extractor.send(:register_and_write, :models, [unit], Set.new)
      end
    end
    it 'renames a payload whose generation moved, replacing a leftover directory at the new name' do
      store = Woods::PayloadStore.new(@index)
      stage = store.create(2)
      stage.join('manifest.json').write('{}')
      store.create(3).join('leftover.json').write('{}')
      extractor.instance_variable_set(:@payload_dir, stage)
      extractor.instance_variable_set(:@payload_store, store)
      expect(extractor.send(:rename_payload, 3)).to eq(store.path_for(3))
      expect(Dir.children(store.path_for(3))).to eq(['manifest.json'])
      expect(File.exist?(stage)).to be(false)
    end

    it 'renames a payload whose generation moved without following a link at the new name' do
      stage = Woods::PayloadStore.new(@index).create(2)
      stage.join('manifest.json').write('{}')
      extractor.instance_variable_set(:@payload_dir, stage)
      extractor.instance_variable_set(:@payload_store, Woods::PayloadStore.new(@index))
      destination = File.join(@index, 'payloads', Woods::PayloadStore.name_for(3).delete_prefix('payloads/'))
      allow(FileUtils).to receive(:rm_rf).and_call_original
      allow(FileUtils).to receive(:rm_rf).with(destination).and_wrap_original do |original, *args|
        original.call(*args)
        File.symlink(@outside, destination)
      end
      before = listing
      expect { extractor.send(:rename_payload, 3) }.to raise_error(SystemCallError)
      expect(listing).to eq(before)
      expect(File.exist?(stage.join('manifest.json'))).to be(true)
    end
  end

  describe Woods::FlowPrecomputer do
    it 'refuses to write flows/ linked outside the index' do
      link_outside('flows', 'flow_index.json' => marker)
      precomputer = described_class.new(units: [], graph: Woods::DependencyGraph.new, output_dir: @index)
      expect_refused('symlink below the index root: flows', Woods::ExtractionError) { precomputer.precompute }
    end

    # The flow reads refuse any link below the payload, so the write does too.
    it 'refuses flows/ that is a link even when it resolves inside the index' do
      link_inside('flows')
      precomputer = described_class.new(units: [], graph: Woods::DependencyGraph.new, output_dir: @index)
      expect_refused('symlink below the index root: flows', Woods::ExtractionError) { precomputer.precompute }
    end
  end

  describe Woods::Temporal::JsonSnapshotStore do
    it 'refuses snapshots/ linked outside the index' do
      link_outside('snapshots', 'aaa111.json' => marker)
      expect_refused('symlink below the index root: snapshots') { described_class.new(dir: @index) }
    end
  end

  describe Woods::MCP::Tasks::Store do
    it 'refuses to write or sweep tasks/ linked outside the index' do
      old = File.join(@outside, 'abc.json')
      link_outside('tasks', 'abc.json' => marker)
      File.utime(Time.now - (30 * 86_400), Time.now - (30 * 86_400), old)
      store = described_class.new(@index)
      expect_refused('symlink below the index root: tasks') { store.create!(tool: 'pipeline_extract') }
      expect_refused('symlink below the index root: tasks') { store.send(:sweep_expired!) }
    end
  end

  # Every lock family creates its file only in a directory already judged:
  # tasks/ and sessions/ must be real directories, and the pipeline lock,
  # its guard file and the daemon claim live in the index root, which may
  # itself be a link (like every index path, below it).
  describe 'lock directories' do
    it 'creates no task lock through a tasks/ directory swapped for a link' do
      store = Woods::MCP::Tasks::Store.new(@index)
      task = store.create!(tool: 'pipeline_extract')
      FileUtils.mv(File.join(@index, 'tasks'), File.join(@outside, 'tasks'))
      File.symlink(File.join(@outside, 'tasks'), File.join(@index, 'tasks'))
      before = listing
      expect_refused('symlink below the index root: tasks') { store.complete!(task.id, result: {}) }
      expect(listing).to eq(before)
    end

    it 'creates the pipeline lock and its guard inside an index root reached through a link' do
      alias_root = File.join(@base, 'alias')
      File.symlink(@index, alias_root)
      lock = Woods::Coordination::PipelineLock.new(lock_dir: alias_root, name: 'extraction', index_root: true)
      lock.with_lock { expect(File.exist?(File.join(@index, 'extraction.lock'))).to be(true) }
      expect(Dir.children(@index)).to include(Woods::Coordination::PipelineLock.guard_filename('extraction'))
      expect(Dir.children(@outside)).to be_empty
    end

    it 'refuses a lock directory of its own that is a link, creating nothing through it' do
      File.symlink(@outside, File.join(@index, 'locks'))
      lock = Woods::Coordination::PipelineLock.new(lock_dir: File.join(@index, 'locks'), name: 'extraction')
      expect_refused('symlink below the index root: locks') { lock.acquire }
      expect(Dir.children(@outside)).to be_empty
    end

    it 'creates a missing lock directory of its own' do
      lock = Woods::Coordination::PipelineLock.new(lock_dir: File.join(@index, 'locks'), name: 'extraction')
      lock.with_lock { expect(File.exist?(File.join(@index, 'locks', 'extraction.lock'))).to be(true) }
    end

    it 'builds every packaged writer lock for an index root, which may be reached through a link' do
      require 'woods/mcp/server'
      require 'woods/mcp/bootstrapper'
      require 'woods/watch/daemon'
      alias_root = File.join(@base, 'alias')
      File.symlink(@index, alias_root)
      daemon = Woods::Watch::Daemon.allocate.tap { |d| d.instance_variable_set(:@output_dir, alias_root) }
      [Woods::MCP::Server.send(:build_extraction_lock, alias_root),
       Woods::MCP::Bootstrapper.send(:reload_extraction_lock, alias_root),
       daemon.send(:default_lock)].each do |lock|
        expect(lock.acquire).to be(true)
        lock.release
      end
      expect(Dir.children(@outside)).to be_empty
    end

    it 'builds no other lock in lib without saying it is an index root' do
      calls = Dir[File.expand_path('../lib/**/*.rb', __dir__)].flat_map do |path|
        code = File.read(path).gsub(/^\s*#.*$/, '')
        code.scan(/PipelineLock\.new\((?:[^()]|\([^()]*\))*\)/m).map { |call| [path, call] }
      end
      expect(calls.size).to be >= 5
      expect(calls.reject { |_, call| call.include?('index_root: true') }).to eq([])
    end
  end

  describe Woods::SessionTracer::FileStore do
    it 'refuses a sessions directory linked outside its parent' do
      link_outside('sessions', 'b64.x.jsonl' => marker)
      expect_refused('symlink below the index root: sessions') do
        described_class.new(base_dir: File.join(@index, 'sessions'))
      end
    end

    it 'refuses a sessions directory that is a link even when it resolves inside its parent' do
      link_inside('sessions')
      expect_refused('symlink below the index root: sessions') do
        described_class.new(base_dir: File.join(@index, 'sessions'))
      end
    end

    it 'refuses a linked sessions directory whose parent is not the configured output_dir' do
      allow(Woods.configuration).to receive(:output_dir).and_return(Pathname.new(@index))
      FileUtils.mkdir_p(File.join(@base, 'host'))
      File.symlink(@outside, File.join(@base, 'host', 'sessions'))
      before = Dir.children(@outside)
      expect_refused('symlink below the index root: sessions') do
        described_class.new(base_dir: File.join(@base, 'host', 'sessions'))
      end
      expect(Dir.children(@outside)).to eq(before)
    end

    it 'refuses every operation once its directory is swapped for a link' do
      store = described_class.new(base_dir: File.join(@index, 'sessions'))
      store.record('s1', 'path' => '/posts')
      FileUtils.mv(File.join(@index, 'sessions'), File.join(@base, 'kept-sessions'))
      File.write(File.join(@outside, 's1.jsonl'), "#{JSON.generate('path' => marker)}\n")
      File.symlink(@outside, File.join(@index, 'sessions'))
      [-> { store.record('s1', 'path' => '/x') }, -> { store.read('s1') }, -> { store.sessions },
       -> { store.clear('s1') }, -> { store.clear_all }].each do |operation|
        expect_refused('symlink below the index root: sessions') { operation.call }
      end
    end

    it 'records in a real sessions directory' do
      store = described_class.new(base_dir: File.join(@index, 'sessions'))
      store.record('s1', 'path' => '/posts')
      expect(store.read('s1')).to eq([{ 'path' => '/posts' }])
    end
  end

  describe Woods::IndexArtifact do
    let(:artifact) { described_class.new(@index) }

    it 'refuses to create a dump, write its config, promote it or prune under a linked dumps/' do
      dump = artifact.new_dump_dir
      FileUtils.mv(File.join(@index, 'dumps'), File.join(@outside, 'dumps'))
      File.write(File.join(@outside, 'dumps', 'latest'), marker)
      File.symlink(File.join(@outside, 'dumps'), File.join(@index, 'dumps'))
      expect_refused('index path leaves the index root: dumps') { artifact.new_dump_dir(now: Time.now.utc + 60) }
      expect_refused('index path leaves the index root: dumps') { artifact.write_dump_config(dump, 'a' => 1) }
      expect_refused('index path leaves the index root: dumps') { artifact.promote(dump) }
      indexer = Woods::Embedding::Indexer.allocate
      indexer.instance_variable_set(:@dump_retention_count, 1)
      expect_refused('index path leaves the index root: dumps') { indexer.send(:prune_old_dumps, artifact) }
    end

    it 'creates, configures and promotes a dump through a dumps/ link resolving inside the index' do
      link_inside('dumps')
      dump = artifact.new_dump_dir
      artifact.write_dump_config(dump, 'a' => 1)
      artifact.promote(dump)
      expect(artifact.latest_dump_path.basename).to eq(dump.basename)
      expect(artifact.read_config).to eq('a' => 1)
    end
  end

  describe Woods::Watch::SupervisionStatus do
    # At this version the writer already refuses any link there, contained or not.
    it 'still refuses watch_supervisors/ linked outside the index' do
      token = 'a' * 32
      link_outside('watch_supervisors', "#{'c' * 32}.json" => marker)
      status = described_class.new(index: @index, token: token)
      before = listing
      expect { status.write(state: 'ready', reason: 'reconciled', child_pid: Process.pid, attempt: 'b' * 32) }
        .to raise_error(ArgumentError, 'invalid supervision directory')
      expect(listing).to eq(before)
    end
  end

  # The write rule follows each family's read rule: through a link that
  # resolves inside the index, a family either writes and reads back, or
  # refuses the write. A write never succeeds where the read would refuse.
  describe 'the write-then-read round trip through a contained link' do
    before { stub_const('Rails', double('Rails', root: Pathname.new(@base), logger: double.as_null_object)) }

    def session_store(base_dir)
      Woods::SessionTracer::FileStore.new(base_dir: base_dir)
    end

    # @return [Symbol] :both, or :write_refused; raises when the read refuses after a write
    def round_trip(write, read)
      begin
        write.call
      rescue Woods::IndexFile::Refused, Woods::ExtractionError, ArgumentError
        return :write_refused
      end
      read.call
      :both
    end

    families = {
      'payloads' => [:both, lambda {
        store = Woods::PayloadStore.new(@index)
        [-> { store.create(1).join('manifest.json').write('{}') },
         -> { Woods::IndexFile.read(Woods::IndexFile.contained_directory(@index, 'payloads/gen-1'), 'manifest.json') }]
      }],
      'dumps' => [:both, lambda {
        artifact = Woods::IndexArtifact.new(@index)
        [-> { artifact.promote(artifact.new_dump_dir.tap { |dump| artifact.write_dump_config(dump, 'a' => 1) }) },
         -> { raise 'config not read back' unless artifact.read_config == { 'a' => 1 } }]
      }],
      'flows' => [:write_refused, lambda {
        [-> { Woods::FlowPrecomputer.new(units: [], graph: Woods::DependencyGraph.new, output_dir: @index).precompute },
         -> { Woods::IndexFile.read(@index, 'flows/flow_index.json') }]
      }],
      'snapshots' => [:write_refused, lambda {
        [-> { Woods::Temporal::JsonSnapshotStore.new(dir: @index).capture({ git_sha: 'aaa111' }, []) },
         -> { Woods::IndexFile.read(@index, 'snapshots/aaa111.json') }]
      }],
      'tasks' => [:write_refused, lambda {
        store = Woods::MCP::Tasks::Store.new(@index)
        task = nil
        [-> { task = store.create!(tool: 'pipeline_extract') }, -> { store.get(task.id) }]
      }],
      'sessions' => [:write_refused, lambda {
        store = nil
        [-> { (store = session_store(File.join(@index, 'sessions'))).record('s', {}) },
         -> { store.read('s') }]
      }],
      'watch_supervisors' => [:write_refused, lambda {
        status = Woods::Watch::SupervisionStatus.new(index: @index, token: 'a' * 32)
        [-> { status.write(state: 'ready', reason: 'reconciled', child_pid: Process.pid, attempt: 'b' * 32) },
         -> { Woods::Watch::SupervisionStatus.read(@index) }]
      }],
      'models' => [:write_refused, lambda {
        extractor = Woods::Extractor.new(output_dir: @index)
        unit = Woods::ExtractedUnit.new(type: :model, identifier: 'Post', file_path: 'app/models/post.rb')
        extractor.instance_variable_set(:@results, { models: [unit] })
        [-> { extractor.send(:write_results) }, -> { Woods::IndexFile.read(@index, 'models/_index.json') }]
      }]
    }

    families.each do |name, (expected, setup)|
      it "#{expected == :both ? 'writes and reads back' : 'refuses the write'} for #{name}/" do
        link_inside(name)
        write, read = instance_exec(&setup)
        expect(round_trip(write, read)).to eq(expected)
        expect(Dir.children(File.join(@index, "kept-#{name}"))).to be_empty if expected == :write_refused
      end
    end
  end

  # A root-level file is written to a temp file and renamed into place, so a
  # link at its own name is replaced, never written through.
  describe 'a root-level file that is a link' do
    def link_file(name)
      File.write(File.join(@outside, name), marker)
      File.symlink(File.join(@outside, name), File.join(@index, name))
    end

    it 'replaces a linked checkpoint.json and watch_status.json instead of writing through them' do
      link_file('checkpoint.json')
      link_file(Woods::Watch::Status::FILENAME)
      before = listing
      Woods::AtomicFile.write(File.join(@index, 'checkpoint.json'), '{}')
      Woods::Watch::Status.new(output_dir: @index).write(state: :running, generation: 1)
      expect(listing).to eq(before)
      expect(File.symlink?(File.join(@index, 'checkpoint.json'))).to be(false)
      expect(File.read(File.join(@index, 'checkpoint.json'))).to eq('{}')
      expect(File.symlink?(File.join(@index, Woods::Watch::Status::FILENAME))).to be(false)
    end
  end

  it 'writes through an index root that is itself a link' do
    alias_root = File.join(@base, 'alias')
    File.symlink(@index, alias_root)
    Woods::PayloadStore.new(alias_root).create(1)
    Woods::IndexArtifact.new(alias_root).new_dump_dir
    Woods::MCP::Tasks::Store.new(alias_root).create!(tool: 'pipeline_extract')
    Woods::Temporal::JsonSnapshotStore.new(dir: alias_root)
    Woods::FlowPrecomputer.new(units: [], graph: Woods::DependencyGraph.new, output_dir: alias_root).precompute
    Woods::SessionTracer::FileStore.new(base_dir: File.join(alias_root, 'sessions'))
                                   .record('s1', 'path' => '/')
    expect(Dir.children(@index)).to include('payloads', 'dumps', 'tasks', 'snapshots', 'flows', 'sessions')
  end

  it 'stages an incremental payload through an index root that is itself a link' do
    stub_const('Rails', double('Rails', root: Pathname.new(@base), logger: double('Logger').as_null_object))
    alias_root = File.join(@base, 'alias')
    File.symlink(@index, alias_root)
    payload = Woods::PayloadStore.new(alias_root).create(1)
    payload.join('SUMMARY.md').write('seeded')
    Woods::Generation.new(output_dir: alias_root).bump!(reason: 'full', payload: Woods::PayloadStore.name_for(1))
    extractor = Woods::Extractor.new(output_dir: alias_root)
    extractor.send(:begin_payload!, strict: true)
    expect(extractor.payload_dir.join('SUMMARY.md').read).to eq('seeded')
  end
end
