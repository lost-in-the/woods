# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'open3'
require 'pathname'
require 'timeout'
require 'tmpdir'
require 'woods'
require 'woods/console/audit_logger'
require 'woods/coordination/pipeline_lock'
require 'woods/embedding/corpus'
require 'woods/embedding/indexer'
require 'woods/evaluation/ablation_provenance'
require 'woods/extractor'
require 'woods/feedback/store'
require 'woods/gem_mapper'
require 'woods/mcp/bootstrapper'
require 'woods/mcp/index_reader'
require 'woods/mcp/published_lexical_retriever'
require 'woods/mcp/server'
require 'woods/notion/sync_manifest'
require 'woods/operator/pipeline_guard'
require 'woods/operator/status_reporter'
require 'woods/payload_store'
require 'woods/published_index'
require 'woods/rake_helpers'
require 'woods/resilience/index_validator'
require 'woods/session_tracer/file_store'
require 'woods/storage/metadata_store'
require 'woods/watch/daemon'

# Every remaining read, open, append and lock below the index directory goes
# through the guarded primitives (Woods::IndexFile): a link or a special file
# there is refused in each caller's own contract for an unreadable file, and
# nothing of a file outside the index is read back, written or pinned.
RSpec.describe 'Index paths outside the guarded reads' do
  let(:marker) { 'OUTSIDE-INDEX-MARKER' }
  let(:fixture_dir) { File.expand_path('fixtures/woods', __dir__) }

  around do |example|
    Dir.mktmpdir('woods-sweep') do |dir|
      @base = dir
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@index, @outside])
      example.run
    end
  end

  def outside_file(name, content)
    File.join(@outside, name).tap { |path| File.write(path, content) }
  end

  def link_outside(path, content)
    FileUtils.rm_rf(path)
    FileUtils.mkdir_p(File.dirname(path))
    File.symlink(outside_file(File.basename(path), content), path)
  end

  # A generation layout over a copy of the fixture index.
  def publish_fixture
    payload = Woods::PayloadStore.new(@index).create(1)
    FileUtils.cp_r(File.join(fixture_dir, '.'), payload)
    Woods::Generation.new(output_dir: @index).bump!(reason: 'full', payload: Woods::PayloadStore.name_for(1))
    payload
  end

  def outside_marker
    JSON.generate('number' => 1, 'token' => 'outside', 'payload' => 'payloads/gen-1', 'reason' => marker)
  end

  describe 'the generation marker' do
    # Each consumer's outcome, as an error class or a value, for one form of
    # generation.json.
    def outcome
      yield
    rescue StandardError => e
      e.class
    end

    def consumers
      {
        current: outcome { Woods::Generation.new(output_dir: @index).current.number },
        current!: outcome { Woods::Generation.new(output_dir: @index).current!.number },
        reader: outcome { Woods::MCP::IndexReader.new(@index).find_unit('Post')&.fetch('identifier') },
        published_index: outcome { Woods::PublishedIndex.open(@index, &:generation_number) },
        corpus: outcome { Woods::Embedding::Corpus.new(@index).load.size }
      }
    end

    def damaged(form)
      path = File.join(@index, 'generation.json')
      form == :link ? link_outside(path, outside_marker) : File.write(path, '{not json')
      consumers
    end

    it 'is read as before when healthy' do
      publish_fixture
      expect(consumers).to include(current: 1, current!: 1, reader: 'Post', published_index: 1)
    end

    it 'behaves for every consumer as an unparseable marker does when it is a link' do
      publish_fixture
      malformed = damaged(:garbage)
      expect(damaged(:link)).to eq(malformed)
      expect(malformed).to include(current: 0, current!: Woods::Generation::InvalidMarker,
                                   published_index: Woods::PublishedIndex::CorruptPointerError)
    end

    it 'is refused by the lexical retriever as an invalid publication' do
      publish_fixture
      link_outside(File.join(@index, 'generation.json'), outside_marker)
      retriever = Woods::MCP::PublishedLexicalRetriever.allocate
      retriever.instance_variable_set(:@index_dir, Pathname.new(@index))
      expect { retriever.send(:validate_publication!) }.to raise_error(IOError) { |error|
        expect(error.message).not_to include(marker, @base)
      }
    end

    it 'is no published index to the launcher preflight' do
      publish_fixture
      link_outside(File.join(@index, 'generation.json'), outside_marker)
      exe = File.expand_path('../exe/woods-mcp-start', __dir__)
      _out, err, status = Open3.capture3(RbConfig.ruby, exe, @index, stdin_data: '')
      expect(status.success?).to be(false)
      expect(err).to include('Could not resolve a published Woods index')
    end

    it 'stops an incremental run before it touches the payload a linked marker names' do
      stub_const('Rails', double('Rails', root: Pathname.new(@base), logger: double.as_null_object))
      payload = publish_fixture
      link_outside(File.join(@index, 'generation.json'), outside_marker)
      before = Dir.glob('**/*', base: payload.to_s).sort
      expect { Woods::Extractor.new(output_dir: @index).send(:begin_payload!, strict: true) }
        .to raise_error(Woods::ExtractionError, /Cannot read the published generation marker/) { |error|
          expect(error.message).not_to include(marker, @base)
        }
      expect(Dir.glob('**/*', base: payload.to_s).sort).to eq(before)
    end

    it 'gives no generation to the ablation provenance' do
      FileUtils.mkdir_p(File.join(@base, 'app', 'tmp', 'woods'))
      link_outside(File.join(@base, 'app', 'tmp', 'woods', 'generation.json'), outside_marker)
      expect(Woods::Evaluation::AblationProvenance.send(:woods_generation_at, File.join(@base, 'app'))).to be_nil
    end
  end

  describe Woods::PublishedIndex do
    it 'refuses a generation whose payload directory is a link leaving the index' do
      payload = publish_fixture
      FileUtils.mv(payload, File.join(@outside, 'gen-1'))
      File.symlink(File.join(@outside, 'gen-1'), payload)
      expect(described_class.available_generations(@index)).to eq([])
      expect { described_class.open(@index, generation: 1, &:generation_number) }.to raise_error(ArgumentError)
    end

    it 'refuses a payload manifest that is a link, for the listing, the retention lock and the checksum' do
      payload = publish_fixture
      link_outside(payload.join('manifest.json').to_s, File.read(File.join(fixture_dir, 'manifest.json')))
      expect { described_class.open(@index, &:generation_number) }.to raise_error(ArgumentError, /not published/)
      expect { Woods::IndexFile.open_file(payload.join('manifest.json'), File::RDONLY) }
        .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: manifest.json')
      index = described_class.allocate
      index.instance_variable_set(:@payload_dir, payload)
      expect { index.external_dependency_checksum }.to raise_error(Woods::IndexFile::Refused)
    end

    it 'refuses a flat index whose manifest is a link' do
      FileUtils.cp_r(File.join(fixture_dir, '.'), @index)
      link_outside(File.join(@index, 'manifest.json'), File.read(File.join(fixture_dir, 'manifest.json')))
      expect { described_class.open(@index, &:generation_number) }
        .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: manifest.json')
    end
  end

  describe 'retention locks on a payload manifest' do
    it 'ends a refused pin without holding it, so a reload proceeds and the reader recovers' do
      payload = publish_fixture
      reader = Woods::MCP::IndexReader.new(@index)
      reader.find_unit('Post')
      manifest = payload.join('manifest.json')
      saved = manifest.read
      link_outside(manifest.to_s, saved)
      2.times do
        expect { reader.with_pinned_generation { reader.find_unit('Post') } }
          .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: manifest.json')
      end
      Timeout.timeout(5) do
        expect { reader.with_exclusive_reload { nil } }.to raise_error(Woods::IndexFile::Refused)
      end
      File.unlink(manifest)
      manifest.write(saved)
      expect(reader.with_pinned_generation { reader.find_unit('Post')['identifier'] }).to eq('Post')
    end

    it 'never blocks on a FIFO at the manifest name: the reader refuses it' do
      payload = publish_fixture
      FileUtils.rm_f(payload.join('manifest.json'))
      File.mkfifo(payload.join('manifest.json').to_s)
      # The presence check already refuses it; the point is that nothing blocks.
      Timeout.timeout(5) do
        expect { Woods::MCP::IndexReader.new(@index).find_unit('Post') }.to raise_error(StandardError)
      end
    end

    it 'never blocks on a FIFO at the manifest name: retention removes the generation' do
      store = Woods::PayloadStore.new(@index)
      old = store.create(1)
      File.mkfifo(old.join('manifest.json').to_s)
      store.create(2)
      Timeout.timeout(5) { expect(store.prune(keep: 0, protect: 2)).to eq([1]) }
    end
  end

  describe 'served and writer-side manifest and graph reads' do
    before { stub_const('Rails', double('Rails', root: Pathname.new(@base), logger: double.as_null_object)) }

    def static_manifest
      JSON.generate('provenance' => { 'mode' => 'woods_static_ruby_source', 'embeddings' => 'absent' },
                    'woods_version' => '1.0.0', 'note' => marker)
    end

    it 'does not read a linked manifest for the boot, status, gem-map or incremental-writer checks' do
      payload = publish_fixture
      link_outside(payload.join('manifest.json').to_s, static_manifest)
      artifact = Woods::IndexArtifact.new(@index)
      expect(Woods::MCP::Bootstrapper.send(:static_source_map_without_embeddings?, artifact)).to be(false)
      expect(Woods::Operator::StatusReporter.new(output_dir: @index).send(:read_manifest)).to be_nil
      mapper = Woods::GemMapper.new(root: @base, output_dir: @index)
      expect(mapper.send(:current_checksum)).to be_nil
      expect { Woods::Extractor.new(output_dir: @index).send(:ensure_supported_incremental_writer!) }
        .to raise_error(Woods::ExtractionError, /Cannot verify the baseline manifest writer \(Woods::IndexFile::Refused\)/)
    end

    it 'does not hash a linked graph or skip a write over a linked unit file' do
      link_outside(File.join(@index, 'dependency_graph.json'), '{}')
      extractor = Woods::Extractor.new(output_dir: @index)
      expect { extractor.send(:graph_sha) }.to raise_error(Woods::IndexFile::Refused)
      unit = File.join(@index, 'models', 'Post.json')
      link_outside(unit, '{"same":"bytes"}')
      expect(extractor.send(:identical_on_disk?, Pathname.new(unit), '{"same":"bytes"}')).to be(false)
    end
  end

  describe Woods::Watch::Daemon do
    let(:daemon) { described_class.new(output_dir: @index, root: @base, watcher: Object.new, logger: Logger.new(nil)) }

    it 'restores no pending paths and no registered paths from linked files' do
      link_outside(File.join(@index, 'watch_pending.json'), JSON.generate(["app/#{marker}.rb"]))
      link_outside(File.join(@index, 'dependency_graph.json'), JSON.generate('file_map' => { marker => [] }))
      expect(daemon.send(:restore_pending)).to eq([])
      expect(daemon.send(:persisted_registered_paths)).to eq([])
    end

    it 'never opens the claim lock or reads the claim through a link' do
      link_outside(daemon.send(:claim_lock_path), marker)
      link_outside(daemon.send(:claim_path), marker)
      expect(daemon.send(:open_claim_lock)).to be_nil
      expect { daemon.send(:claim_bytes) }.to raise_error(Woods::IndexFile::Refused, /symlink below the index root/)
      expect(File.read(File.join(@outside, File.basename(daemon.send(:claim_lock_path))))).to eq(marker)
    end
  end

  it 'reads no source-input baseline through a link' do
    require 'woods/source_inputs/session'
    baseline = File.join(@index, 'source_inputs.json')
    link_outside(baseline, JSON.generate('note' => marker))
    session = Woods::SourceInputs::Session.allocate
    session.instance_variable_set(:@operation, 'incremental')
    allow(session).to receive(:record_error)
    # Any bytes would parse here: the point is that none are read through the link.
    allow(Woods::SourceInputs::Manifest).to receive(:parse).and_return(:parsed)
    expect(session.send(:read_baseline, baseline)).to be_nil
    expect(session).to have_received(:record_error).with('reason' => 'invalid_source_baseline')
  end

  describe 'embedding inputs' do
    it 'starts from no checkpoint over a linked checkpoint.json' do
      link_outside(File.join(@index, 'checkpoint.json'), JSON.generate('hashes' => { marker => 'x' }))
      indexer = Woods::Embedding::Indexer.allocate
      indexer.instance_variable_set(:@output_dir, @index)
      # Isolate the read from the checkpoint's identity checks.
      allow(indexer).to receive(:checkpoint_hashes) { |data| data['hashes'] }
      expect(indexer.send(:load_checkpoint)).to eq({})
    end
  end

  describe Woods::Resilience::IndexValidator do
    it 'fails validation over a linked unit file instead of reading it' do
      FileUtils.cp_r(File.join(fixture_dir, '.'), @index)
      post = Dir.glob(File.join(@index, 'models', 'Post_*.json')).first
      link_outside(post, File.read(post).sub('Post', marker))
      report = described_class.new(index_dir: @index).validate
      expect(report.valid?).to be(false)
      expect(report.errors.join).to include('symlink below the index root: models/')
      expect(report.errors.join).not_to include(marker)
    end
  end

  describe 'the SQLite metadata database' do
    it 'refuses a database file or journal that is a link, leaving the target untouched' do
      %w[metadata.sqlite3 metadata.sqlite3-wal].each do |name|
        FileUtils.rm_rf(Dir.glob(File.join(@index, 'metadata.sqlite3*')))
        File.write(File.join(@index, 'metadata.sqlite3'), '') unless name == 'metadata.sqlite3'
        link_outside(File.join(@index, name), '')
        expect { Woods::Storage::MetadataStore::SQLite.new(database: File.join(@index, 'metadata.sqlite3')) }
          .to raise_error(Woods::IndexFile::Refused, "symlink below the index root: #{name}")
        expect(File.binread(File.join(@outside, name))).to eq('')
      end
    end

    it 'still opens a regular database' do
      store = Woods::Storage::MetadataStore::SQLite.new(database: File.join(@index, 'metadata.sqlite3'))
      store.store('Post', 'type' => 'model')
      expect(store.find('Post')).to include('type' => 'model')
    end
  end

  describe 'state and lock files' do
    it 'accepts a relative guard state directory and sessions directory, judged at their expanded path' do
      Dir.chdir(@index) do
        guard = Woods::Operator::PipelineGuard.new(state_dir: '.', cooldown: 300)
        guard.record!(:extraction)
        expect(guard.state_status).to eq(:ok)
        store = Woods::SessionTracer::FileStore.new(base_dir: '.')
        store.record('s1', 'path' => '/')
        expect(store.read('s1').size).to eq(1)
      end
      expect(Dir.children(@index)).to include('pipeline_guard.json')
    end

    it 'resolves a relative guard state directory and sessions directory once, at construction' do
      FileUtils.mkdir_p(@outside)
      guard, store = Dir.chdir(@index) do
        [Woods::Operator::PipelineGuard.new(state_dir: '.', cooldown: 300),
         Woods::SessionTracer::FileStore.new(base_dir: '.')]
      end
      Dir.chdir(@outside) do
        guard.record!(:extraction)
        store.record('s1', 'path' => '/')
      end
      expect(Dir.children(@outside)).to eq([])
      expect(Dir.children(@index)).to include('pipeline_guard.json')
      expect(Dir.children(@index).grep(/\.jsonl\z/).size).to eq(1)
    end

    # getcwd is the physical directory, so '.' inside a linked working
    # directory names the real one; the link path itself is refused.
    it "accepts '.' inside a linked working directory and refuses the link path" do
      linked = File.join(@base, 'linked-cwd')
      File.symlink(@index, linked)
      Dir.chdir(linked) { Woods::Operator::PipelineGuard.new(state_dir: '.', cooldown: 300).record!(:extraction) }
      expect(Dir.children(@index)).to include('pipeline_guard.json')
      expect { Woods::Operator::PipelineGuard.new(state_dir: linked, cooldown: 300).record!(:extraction) }
        .to raise_error(Woods::IndexFile::Refused)
    end

    it 'treats a linked pipeline guard state file as corrupt and never writes through it' do
      guard = Woods::Operator::PipelineGuard.new(state_dir: @index, cooldown: 300)
      link_outside(File.join(@index, 'pipeline_guard.json'), JSON.generate('extract' => marker))
      expect(guard.state_status).to eq(:corrupt)
      expect { guard.record!(:extraction) }
        .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: pipeline_guard.json')
      expect(File.read(File.join(@outside, 'pipeline_guard.json'))).to include(marker)
    end

    it 'refuses a linked pipeline guard state file in a directory that is not the configured output_dir' do
      allow(Woods.configuration).to receive(:output_dir).and_return(Pathname.new(@index))
      target = File.join(@outside, 'state.json')
      File.write(target, JSON.generate('extract' => marker))
      FileUtils.mkdir_p(File.join(@base, 'host'))
      File.symlink(target, File.join(@base, 'host', 'pipeline_guard.json'))
      guard = Woods::Operator::PipelineGuard.new(state_dir: File.join(@base, 'host'), cooldown: 300)
      expect(guard.state_status).to eq(:corrupt)
      expect { guard.record!(:extraction) }
        .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: pipeline_guard.json')
      expect(File.read(target)).to eq(JSON.generate('extract' => marker))
    end

    it 'refuses a linked pipeline guard state directory, reading and writing nothing outside' do
      outside_file('pipeline_guard.json', JSON.generate('extraction' => marker))
      File.symlink(@outside, File.join(@index, 'state'))
      guard = Woods::Operator::PipelineGuard.new(state_dir: File.join(@index, 'state'), cooldown: 300)
      expect(guard.state_status).to eq(:state_dir_refused)
      expect(guard.allow?(:extraction)).to be(false)
      expect { guard.record!(:extraction) }
        .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: state')
      expect(Dir.children(@outside)).to eq(['pipeline_guard.json'])
      expect(File.read(File.join(@outside, 'pipeline_guard.json'))).to eq(JSON.generate('extraction' => marker))
    end

    it 'still creates a missing pipeline guard state directory' do
      guard = Woods::Operator::PipelineGuard.new(state_dir: File.join(@index, 'state', 'guard'), cooldown: 300)
      guard.record!(:extraction)
      expect(guard.state_status).to eq(:ok)
    end

    it 'never opens a lock guard or reads a lock through a link' do
      lock = Woods::Coordination::PipelineLock.new(lock_dir: @index, name: 'extraction')
      link_outside(lock.send(:guard_path), marker)
      expect { lock.send(:with_path_guard) { nil } }.to raise_error(Woods::IndexFile::Refused) { |error|
        expect(error.message).not_to include(@base)
        expect(error.cause).to be_nil
      }
      link_outside(lock.instance_variable_get(:@lock_path), JSON.generate('token' => marker))
      expect(lock.send(:lock_ownership)).to eq(:unknown)
    end
  end

  # A host configures where the feedback and audit logs go. Only a path that
  # resolves below the index directory gets the index rules (no link at the
  # name, a regular file, real directories on the way); anywhere else the log
  # is opened as before, so a link to a device such as /dev/stdout still works.
  # An append or in-place write through a hard link changes the other
  # name's content; reads, and writes that rename a new file into place, do
  # not. Seeded payloads share their files with the previous generation.
  describe 'hard links' do
    def hard_link_outside(path, content)
      other = File.join(@outside, "other-#{File.basename(path)}")
      File.write(other, content)
      FileUtils.mkdir_p(File.dirname(path))
      File.link(other, path)
      other
    end

    def expect_untouched(path)
      before = File.binread(path)
      yield
      expect(File.binread(path)).to eq(before)
    end

    it 'refuses to append a feedback or audit log hard-linked below the index' do
      feedback = hard_link_outside(File.join(@index, 'feedback.jsonl'), "#{marker}\n")
      expect_untouched(feedback) do
        store = Woods::Feedback::Store.new(path: File.join(@index, 'feedback.jsonl'), index_dir: @index)
        expect { store.record_rating(query: 'q', score: 3) }
          .to raise_error(Woods::IndexFile::Refused, 'hard-linked file in the index: feedback.jsonl') { |e|
            expect(e.cause).to be_nil
          }
        expect(store.all_entries).to eq([])
      end
      audit = hard_link_outside(File.join(@index, 'audit.jsonl'), "#{marker}\n")
      expect_untouched(audit) do
        logger = Woods::Console::AuditLogger.new(path: File.join(@index, 'audit.jsonl'), index_dir: @index)
        expect { logger.log(tool: 't', params: {}, confirmed: false, result_summary: 'ok') }
          .to raise_error(Woods::IndexFile::Refused, 'hard-linked file in the index: audit.jsonl')
      end
    end

    it 'refuses a hard-linked session lock, and replaces a hard-linked session file without touching its other name' do
      sessions = File.join(@index, 'sessions')
      store = Woods::SessionTracer::FileStore.new(base_dir: sessions)
      store.record('s1', { 'path' => '/a' })
      session_file = Dir.glob(File.join(sessions, '*.jsonl')).first
      other = File.join(@outside, 'other-session.jsonl')
      File.link(session_file, other)
      expect_untouched(other) { store.record('s1', { 'path' => '/b' }) }
      expect(store.read('s1').size).to eq(2)
      File.unlink(File.join(sessions, '.woods-session-store.lock'))
      lock = hard_link_outside(File.join(sessions, '.woods-session-store.lock'), '')
      expect_untouched(lock) do
        expect { store.record('s1', { 'path' => '/c' }) }
          .to raise_error(Woods::IndexFile::Refused, 'hard-linked file in the index: .woods-session-store.lock')
      end
    end

    it 'reads a hard-linked pipeline guard state, and refuses to rewrite it in place' do
      state = hard_link_outside(File.join(@index, 'pipeline_guard.json'), JSON.generate('extraction' => marker))
      guard = Woods::Operator::PipelineGuard.new(state_dir: @index)
      expect_untouched(state) do
        expect(guard.state_status).to eq(:ok)
        expect { guard.record!(:extraction) }
          .to raise_error(Woods::IndexFile::Refused, 'hard-linked file in the index: pipeline_guard.json')
      end
    end

    it 'still reads a seeded, hard-linked unit file and SUMMARY.md, and replaces one without changing the other name' do
      payloads = Woods::PayloadStore.new(@index)
      first = payloads.create(1)
      FileUtils.mkdir_p(first.join('models'))
      File.write(first.join('models', 'Post.json'), '{"v":1}')
      File.write(first.join('SUMMARY.md'), 'summary')
      File.write(first.join('manifest.json'), '{}')
      second = payloads.create(2)
      payloads.clone(first, second)
      expect(File.stat(second.join('models', 'Post.json')).nlink).to be > 1
      expect(File.stat(second.join('SUMMARY.md')).nlink).to be > 1
      expect(Woods::IndexFile.read(second, 'models/Post.json')).to eq('{"v":1}')
      expect(Woods::IndexFile.read(second, 'SUMMARY.md')).to eq('summary')
      Woods::IndexFile.open_file(second.join('manifest.json'), File::RDONLY) { |file| file.flock(File::LOCK_SH) }
      Woods::AtomicFile.write(second.join('models', 'Post.json'), '{"v":2}')
      expect(File.read(first.join('models', 'Post.json'))).to eq('{"v":1}')
      expect(Woods::IndexFile.read(second, 'models/Post.json')).to eq('{"v":2}')
    end

    it 'appends to a hard-linked log outside the index, as given' do
      other = File.join(@outside, 'other.jsonl')
      File.write(other, '')
      log = File.join(@base, 'feedback.jsonl')
      File.link(other, log)
      Woods::Feedback::Store.new(path: log, index_dir: @index).record_rating(query: 'q', score: 5)
      expect(File.read(other)).to include('"score":5')
    end
  end

  describe 'append-only logs' do
    def feedback(path)
      Woods::Feedback::Store.new(path: path, index_dir: @index)
    end

    def audit(path)
      Woods::Console::AuditLogger.new(path: path, index_dir: @index)
    end

    def audit_entry(logger)
      logger.log(tool: 'console_eval', params: {}, confirmed: false, result_summary: 'x')
    end

    it 'refuses a feedback or audit log below the index that is a link, leaving the target untouched' do
      feedback_path = File.join(@index, 'feedback.jsonl')
      audit_path = File.join(@index, 'audit.jsonl')
      link_outside(feedback_path, "#{JSON.generate('type' => 'rating', 'score' => 1)}\n")
      link_outside(audit_path, '')
      store = feedback(feedback_path)
      expect { store.record_rating(query: 'q', score: 5) }
        .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: feedback.jsonl')
      expect { store.all_entries }.to raise_error(Woods::IndexFile::Refused)
      expect { audit_entry(audit(audit_path)) }
        .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: audit.jsonl')
      expect(File.read(File.join(@outside, 'audit.jsonl'))).to eq('')
    end

    it 'refuses a log below the index whose directory is a link' do
      File.symlink(@outside, File.join(@index, 'logs'))
      expect { feedback(File.join(@index, 'logs', 'feedback.jsonl')).record_rating(query: 'q', score: 5) }
        .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: logs')
      expect(Dir.children(@outside)).to be_empty
    end

    it 'refuses a log outside the index whose path resolves below it' do
      FileUtils.mkdir_p(File.join(@index, 'logs'))
      link_outside(File.join(@index, 'logs', 'audit.jsonl'), '')
      alias_dir = File.join(@base, 'alias-logs')
      File.symlink(File.join(@index, 'logs'), alias_dir)
      expect { audit_entry(audit(File.join(alias_dir, 'audit.jsonl'))) }
        .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: audit.jsonl')
    end

    it 'appends to and reads plain logs below the index' do
      store = feedback(File.join(@index, 'feedback.jsonl'))
      store.record_rating(query: 'q', score: 4)
      expect(store.ratings.map { |entry| entry['score'] }).to eq([4])
      logger = audit(File.join(@index, 'audit.jsonl'))
      audit_entry(logger)
      expect(logger.entries.size).to eq(1)
    end

    it 'still appends through a link at a log path outside the index, as before' do
      target = File.join(@outside, 'target.jsonl')
      File.write(target, '')
      link = File.join(@base, 'log-link.jsonl')
      File.symlink(target, link)
      audit_entry(audit(link))
      feedback(link).record_rating(query: 'q', score: 3)
      expect(File.read(target).lines.size).to eq(2)
      expect(feedback(link).ratings.map { |entry| entry['score'] }).to eq([3])
    end

    it 'still appends to the null device outside the index' do
      expect { audit_entry(audit(File::NULL)) }.not_to raise_error
      expect { feedback(File::NULL).record_rating(query: 'q', score: 3) }.not_to raise_error
    end

    it 'refuses a linked feedback log below the index a server serves, wherever the output_dir is configured' do
      allow(Woods.configuration).to receive(:output_dir).and_return(Pathname.new(@index))
      served = File.join(@base, 'served')
      FileUtils.cp_r(fixture_dir, served)
      link_outside(File.join(served, 'feedback.jsonl'), '')
      store = Woods::Feedback::Store.new(path: File.join(served, 'feedback.jsonl'))
      server = Woods::MCP::Server.build(index_dir: served, feedback_store: store, warmup: false)

      rate = server.instance_variable_get(:@tools)['retrieval_rate']

      expect { rate.call(query: 'q', score: 4, server_context: {}) }
        .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: feedback.jsonl')
      expect(File.read(File.join(@outside, 'feedback.jsonl'))).to eq('')
      expect { store.ratings }.to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: feedback.jsonl')
    end

    it 'judges a log against the output_dir configured when it is opened, not when it was built' do
      store = Woods::Feedback::Store.new(path: File.join(@index, 'feedback.jsonl'))
      logger = Woods::Console::AuditLogger.new(path: File.join(@index, 'audit.jsonl'))
      link_outside(File.join(@index, 'feedback.jsonl'), '')
      link_outside(File.join(@index, 'audit.jsonl'), '')
      allow(Woods.configuration).to receive(:output_dir).and_return(Pathname.new(@index))

      expect { store.record_rating(query: 'q', score: 5) }.to raise_error(Woods::IndexFile::Refused)
      expect { audit_entry(logger) }.to raise_error(Woods::IndexFile::Refused)
      expect(File.read(File.join(@outside, 'feedback.jsonl'))).to eq('')
      expect(File.read(File.join(@outside, 'audit.jsonl'))).to eq('')
    end
  end

  it 'discards a linked Notion sync manifest as an unreadable one' do
    path = File.join(@index, 'notion_sync_manifest.json')
    link_outside(path, JSON.generate('version' => 1, 'scopes' => { marker => {} }))
    manifest = Woods::Notion::SyncManifest.new(path: path, database_ids: {})
    expect { expect(manifest.send(:load)).to eq({}) }.to output(/unreadable file/).to_stderr
  end

  it 'starts the server without snapshot tools when the JSON store\'s snapshots/ is a link' do
    link_outside(File.join(@index, 'snapshots', 'x.json'), marker)
    FileUtils.mv(File.join(@index, 'snapshots'), File.join(@outside, 'snapshots-dir'))
    File.symlink(File.join(@outside, 'snapshots-dir'), File.join(@index, 'snapshots'))
    hide_const('SQLite3') if defined?(SQLite3)
    allow(Woods::MCP::Bootstrapper).to receive(:require).and_call_original
    allow(Woods::MCP::Bootstrapper).to receive(:require).with('sqlite3').and_raise(LoadError)
    store = :unset
    original = ENV.fetch('WOODS_SNAPSHOTS', nil)
    ENV['WOODS_SNAPSHOTS'] = 'true'
    expect { store = Woods::MCP::Bootstrapper.build_snapshot_store(@index) }
      .to output(/snapshot tools are off: symlink below the index root: snapshots/).to_stderr
    expect(store).to be_nil
  ensure
    original.nil? ? ENV.delete('WOODS_SNAPSHOTS') : ENV['WOODS_SNAPSHOTS'] = original
  end

  it 'ends woods:stats with one line over a linked manifest' do
    require 'rake'
    payload = publish_fixture
    link_outside(payload.join('manifest.json').to_s, File.read(File.join(fixture_dir, 'manifest.json')))
    previous = [Rake.application, ENV.fetch('WOODS_OUTPUT', nil)]
    ENV['WOODS_OUTPUT'] = @index
    Rake.application = Rake::Application.new
    Rake::Task.define_task(:environment)
    load File.expand_path('../lib/tasks/woods.rake', __dir__)
    expect { Rake::Task['woods:stats'].invoke }
      .to raise_error(SystemExit)
      .and output(/woods:stats refused a file in the index: symlink below the index root: manifest\.json/).to_stderr
  ensure
    Rake.application, output = previous
    output.nil? ? ENV.delete('WOODS_OUTPUT') : ENV['WOODS_OUTPUT'] = output
  end

  it 'ends a rake task with one line on a refused index file' do
    refusal = Woods::IndexFile::Refused.new(:symlink, 'manifest.json')
    message = /woods:stats refused a file in the index: symlink below the index root: manifest\.json/
    expect { Woods::RakeHelpers.woods_abort_on_refused_index_file('woods:stats') { raise refusal } }
      .to raise_error(SystemExit).and output(message).to_stderr
  end
end
