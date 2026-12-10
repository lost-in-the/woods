# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'securerandom'
require 'tmpdir'
require 'woods'
require 'woods/console/audit_logger'
require 'woods/coordination/pipeline_lock'
require 'woods/feedback/store'
require 'woods/atomic_file'
require 'woods/generation'
require 'woods/dependency_graph'
require 'woods/flow_precomputer'
require 'woods/published_index'
require 'woods/payload_store'
require 'woods/generation_pins'
require 'woods/mcp/server'
require 'woods/mcp/tasks/store'
require 'woods/notion/sync_manifest'
require 'woods/operator/pipeline_guard'
require 'woods/operator/status_reporter'
require 'woods/resilience/index_validator'
require 'woods/session_tracer/file_store'
require 'woods/storage/metadata_store'
require 'woods/unblocked/sync_manifest'
require 'woods/watch/claim_lease'

# The sweep: every remaining read of, append to, or lock-file open below the
# index directory goes through Woods::IndexFile. A final-component symlink
# (to a file outside the index holding a marker) is refused or treated as
# unreadable in that reader's own contract, never followed, never written
# through, and the outside file is left as it was.
RSpec.describe 'Index sweep: no bare read, append or lock open follows a link' do
  let(:marker) { 'OUTSIDE-INDEX-MARKER' }

  around do |example|
    Dir.mktmpdir('woods-sweep') do |dir|
      @base = dir
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@index, @outside])
      example.run
    end
  end

  # Replace +path+ with a link to an outside file holding +content+.
  def link_outside(path, content = JSON.generate('note' => marker))
    target = File.join(@outside, File.basename(path))
    File.write(target, content)
    FileUtils.rm_f(path)
    FileUtils.mkdir_p(File.dirname(path))
    File.symlink(target, path)
    target
  end

  def expect_untouched(target)
    before = File.binread(target)
    yield
    expect(File.binread(target)).to eq(before)
  end

  describe Woods::Generation do
    let(:generation) { described_class.new(output_dir: @index) }

    it 'reads no marker through a symlinked generation.json' do
      link_outside(File.join(@index, 'generation.json'), JSON.generate('number' => 7, 'token' => marker))
      expect(generation.current.number).to eq(0)
      expect { generation.current! }
        .to raise_error(described_class::InvalidMarker, /symlink below the index root: generation\.json/)
      expect { generation.bump!(reason: 'full') }.to raise_error(described_class::InvalidMarker)
    end
  end

  describe 'appends and locks' do
    it 'never appends feedback or an audit line through a link' do
      feedback = link_outside(File.join(@index, 'feedback.jsonl'), "#{marker}\n")
      expect_untouched(feedback) do
        store = Woods::Feedback::Store.new(path: File.join(@index, 'feedback.jsonl'), index_dir: @index)
        expect { store.record_rating(query: 'q', score: 3) }.to raise_error(Woods::IndexFile::Refused)
        expect { store.all_entries }.to raise_error(Woods::IndexFile::Refused)
      end
      audit = link_outside(File.join(@index, 'audit.jsonl'), "#{marker}\n")
      expect_untouched(audit) do
        logger = Woods::Console::AuditLogger.new(path: File.join(@index, 'audit.jsonl'), index_dir: @index)
        expect { logger.log(tool: 't', params: {}, confirmed: false, result_summary: 'ok') }
          .to raise_error(Woods::IndexFile::Refused)
      end
    end

    it 'appends a plain feedback and audit log below the index, and one in a real directory below it' do
      Woods::Feedback::Store.new(path: File.join(@index, 'feedback.jsonl'), index_dir: @index)
                            .record_rating(query: 'q', score: 3)
      logger = Woods::Console::AuditLogger.new(path: File.join(@index, 'logs', 'audit.jsonl'), index_dir: @index)
      logger.log(tool: 't', params: {}, confirmed: false, result_summary: 'ok')
      expect(File.read(File.join(@index, 'feedback.jsonl'))).to include('"score":3')
      expect(logger.entries.size).to eq(1)
    end

    it 'refuses a log below a directory link out of the index, creating nothing through it' do
      File.symlink(@outside, File.join(@index, 'logs'))
      logger = Woods::Console::AuditLogger.new(path: File.join(@index, 'logs', 'audit.jsonl'), index_dir: @index)
      expect { logger.log(tool: 't', params: {}, confirmed: false, result_summary: 'ok') }
        .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: logs') { |e| expect(e.cause).to be_nil }
      expect(Dir.children(@outside)).to eq([])
    end

    # A host may send a log anywhere outside the index, /dev/stdout included
    # (a link to a device in every container): opened as given there.
    it 'appends to a log at a link or a device outside the index, as given' do
      target = File.join(@outside, 'real.jsonl')
      File.write(target, '')
      link = File.join(@base, 'feedback-link.jsonl')
      File.symlink(target, link)
      store = Woods::Feedback::Store.new(path: link, index_dir: @index)
      store.record_rating(query: 'q', score: 4)
      expect(store.ratings.size).to eq(1)
      expect(File.read(target)).to include('"score":4')
      logger = Woods::Console::AuditLogger.new(path: '/dev/null', index_dir: @index)
      expect { logger.log(tool: 't', params: {}, confirmed: false, result_summary: 'ok') }.not_to raise_error
      Woods::Feedback::Store.new(path: '/dev/null', index_dir: @index).record_rating(query: 'q', score: 1)
    end

    # A guard state file and a session store are judged against their own
    # directory wherever it is: a server or task can work on an index that is
    # not the configured output directory.
    it 'refuses a linked guard state file and a linked sessions directory outside the configured output dir' do
      expect(File.expand_path(Woods.configuration.output_dir.to_s)).not_to eq(File.expand_path(@base))
      state_dir = File.join(@base, 'state')
      state = link_outside(File.join(state_dir, 'pipeline_guard.json'), JSON.generate('extraction' => marker))
      guard = Woods::Operator::PipelineGuard.new(state_dir: state_dir)
      expect_untouched(state) do
        expect(guard.state_status).to eq(:corrupt)
        expect { guard.record!(:extraction) }.to raise_error(Woods::IndexFile::Refused)
      end
      sessions = File.join(@base, 'linked-sessions')
      File.symlink(@outside, sessions)
      expect { Woods::SessionTracer::FileStore.new(base_dir: sessions) }
        .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: linked-sessions') { |e|
          expect(e.cause).to be_nil
        }
      expect(Dir.children(@outside)).to eq(['pipeline_guard.json'])
    end

    it 'refuses a guard state directory that is a link, writing and reading nothing through it' do
      state_dir = File.join(@index, 'state')
      File.symlink(@outside, state_dir)
      File.write(File.join(@outside, 'pipeline_guard.json'), JSON.generate('extraction' => marker))
      guard = Woods::Operator::PipelineGuard.new(state_dir: state_dir)
      expect_untouched(File.join(@outside, 'pipeline_guard.json')) do
        expect { guard.record!(:extraction) }
          .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: state') { |e|
            expect(e.cause).to be_nil
          }
        expect(guard.state_status).to eq(:state_dir_refused)
        expect(guard.allow?(:extraction)).to be(false)
      end
      expect(Dir.children(@outside)).to eq(['pipeline_guard.json'])
      File.unlink(state_dir)
      File.symlink(File.join(@base, 'gone'), state_dir)
      expect { guard.record!(:extraction) }.to raise_error(Woods::IndexFile::Refused)
      expect(File.exist?(File.join(@base, 'gone'))).to be(false)
    end

    it 'creates and keeps guard state in a real state directory' do
      guard = Woods::Operator::PipelineGuard.new(state_dir: File.join(@index, 'state'))
      guard.record!(:extraction)
      expect(guard.state_status(:extraction)).to eq(:ok)
      expect(File.directory?(File.join(@index, 'state'))).to be(true)
    end

    it 'refuses a sessions directory below the index that is a link, in or out of it' do
      File.symlink(@outside, File.join(@index, 'sessions'))
      expect { Woods::SessionTracer::FileStore.new(base_dir: File.join(@index, 'sessions')) }
        .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: sessions')
      FileUtils.mkdir_p(File.join(@index, 'kept-sessions'))
      File.unlink(File.join(@index, 'sessions'))
      File.symlink(File.join(@index, 'kept-sessions'), File.join(@index, 'sessions'))
      expect { Woods::SessionTracer::FileStore.new(base_dir: File.join(@index, 'sessions')) }
        .to raise_error(Woods::IndexFile::Refused)
      expect(Dir.children(@outside)).to eq([])
      Woods::SessionTracer::FileStore.new(base_dir: File.join(@index, 'real-sessions')).record('s1', { 'path' => '/' })
      expect(File.directory?(File.join(@index, 'real-sessions'))).to be(true)
    end

    # The probe: a server serves index X while the configured output
    # directory is elsewhere, and X/feedback.jsonl is a link out of X.
    it 'refuses a feedback log linked out of the index a server serves' do
      served = File.join(@base, 'served')
      FileUtils.cp_r(File.expand_path('fixtures/woods', __dir__), served)
      outside = link_outside(File.join(served, 'feedback.jsonl'), "#{marker}\n")
      store = Woods::Feedback::Store.new(path: File.join(served, 'feedback.jsonl'))
      Woods::MCP::Server.build(index_dir: served, feedback_store: store, warmup: :before_handshake)
      expect_untouched(outside) do
        expect { store.record_rating(query: 'q', score: 3) }.to raise_error(Woods::IndexFile::Refused)
      end
    end

    it 'judges a feedback log against the configured output directory as it is when the log is opened' do
      outside = link_outside(File.join(@index, 'feedback.jsonl'), "#{marker}\n")
      store = Woods::Feedback::Store.new(path: File.join(@index, 'feedback.jsonl'))
      previous = Woods.configuration.instance_variable_get(:@output_dir)
      Woods.configuration.output_dir = @index
      expect_untouched(outside) do
        expect { store.record_rating(query: 'q', score: 3) }.to raise_error(Woods::IndexFile::Refused)
      end
    ensure
      Woods.configuration.instance_variable_set(:@output_dir, previous)
    end

    it 'refuses a linked pipeline lock guard, and reads no holder through a linked lock' do
      lock = Woods::Coordination::PipelineLock.new(lock_dir: @index, name: 'extraction')
      guard = link_outside(lock.send(:guard_path), '')
      expect_untouched(guard) { expect { lock.acquire }.to raise_error(Woods::IndexFile::Refused) }
      File.unlink(lock.send(:guard_path))
      link_outside(File.join(@index, 'extraction.lock'), JSON.generate('pid' => 1, 'host' => marker))
      expect(lock.holder).to be_nil
    end

    it 'refuses linked generation pin state and its lock' do
      pins = JSON.generate('version' => 1, 'generations' => [9])
      link_outside(File.join(@index, Woods::GenerationPins::FILENAME), pins)
      expect { Woods::GenerationPins.new(@index).pins }.to raise_error(IOError, /symlink below the index root/)
      File.unlink(File.join(@index, Woods::GenerationPins::FILENAME))
      lock = link_outside(File.join(@index, Woods::GenerationPins::LOCK_FILENAME), '')
      expect_untouched(lock) do
        expect { Woods::GenerationPins.new(@index).synchronize { nil } }.to raise_error(Woods::IndexFile::Refused)
      end
    end

    it 'refuses a linked task lock and session store lock' do
      store = Woods::MCP::Tasks::Store.new(@index)
      task = store.create!(tool: 'pipeline_extract')
      lock = link_outside(File.join(@index, 'tasks', "#{task.id}.json.lock"), '')
      expect_untouched(lock) { expect { store.complete!(task.id, result: {}) }.to raise_error(IOError) }

      sessions = File.join(@index, 'sessions')
      FileUtils.mkdir_p(sessions)
      session_lock = link_outside(File.join(sessions, '.woods-session-store.lock'), '')
      expect_untouched(session_lock) do
        expect { Woods::SessionTracer::FileStore.new(base_dir: sessions).read('s1') }
          .to raise_error(Woods::IndexFile::Refused)
      end
    end

    it 'judges a linked pipeline guard state as corrupt, and never writes through it' do
      guard = Woods::Operator::PipelineGuard.new(state_dir: @index)
      state = link_outside(File.join(@index, 'pipeline_guard.json'), JSON.generate('extract' => marker))
      expect_untouched(state) do
        expect(guard.state_status).to eq(:corrupt)
        expect { guard.record!(:extract) }.to raise_error(Woods::IndexFile::Refused)
      end
    end
  end

  # Every lock file is created in a directory that is judged first: the
  # index writer, gem map and self-map locks, their path guards, generation
  # pins and the watch claim live directly in the index root, which may
  # itself be a link (its target is the index); task locks below tasks/, the
  # session lock below the sessions directory and a pipeline lock built for
  # a directory of its own refuse a linked directory, so nothing is created
  # outside the index.
  describe 'lock directories' do
    let(:alias_root) { File.join(@base, 'alias').tap { |path| File.symlink(@index, path) } }

    def created_entries
      Dir.children(@index).sort
    end

    it 'creates the pipeline lock and its path guard directly in the index root' do
      lock = Woods::Coordination::PipelineLock.for_index(alias_root)
      expect(lock.acquire).to be(true)
      expect(created_entries).to include('extraction.lock')
      expect(created_entries.grep(/guard/)).not_to be_empty
      expect(Dir.glob(File.join(@index, '*')).select { |path| File.directory?(path) }).to eq([])
    ensure
      lock&.release
    end

    it 'creates the generation pin lock directly in the index root' do
      Woods::GenerationPins.new(alias_root).synchronize { nil }
      expect(created_entries).to eq([Woods::GenerationPins::LOCK_FILENAME])
    end

    it 'creates the watch claim lock directly in the index root' do
      Woods::Watch::ClaimLease.new(alias_root).coordinate { nil }
      expect(created_entries).to eq(["#{Woods::Watch::ClaimLease::CLAIM}.lock"])
      expect(Dir.children(@outside)).to eq([])
    end

    it 'creates no task lock below a linked tasks directory' do
      store = Woods::MCP::Tasks::Store.new(@index)
      task = store.create!(tool: 'pipeline_extract')
      FileUtils.mv(File.join(@index, 'tasks'), File.join(@index, 'kept-tasks'))
      File.symlink(@outside, File.join(@index, 'tasks'))
      expect { store.complete!(task.id, result: {}) }.to raise_error(IOError)
      expect(Dir.children(@outside)).to eq([])
    end

    it 'creates no session lock below a linked sessions directory' do
      File.symlink(@outside, File.join(@index, 'sessions'))
      expect { Woods::SessionTracer::FileStore.new(base_dir: File.join(@index, 'sessions')).read('s1') }
        .to raise_error(Woods::IndexFile::Refused)
      expect(Dir.children(@outside)).to eq([])
    end

    it 'judges the sessions directory again before every operation' do
      sessions = File.join(@index, 'sessions')
      store = Woods::SessionTracer::FileStore.new(base_dir: sessions)
      FileUtils.mv(sessions, File.join(@index, 'kept-sessions'))
      File.symlink(@outside, sessions)
      File.write(File.join(@outside, 's1.jsonl'), "#{JSON.generate('note' => marker)}\n")
      expect_untouched(File.join(@outside, 's1.jsonl')) do
        expect { store.record('s1', 'path' => '/') }.to raise_error(Woods::IndexFile::Refused)
        expect { store.read('s1') }.to raise_error(Woods::IndexFile::Refused)
        expect { store.sessions }.to raise_error(Woods::IndexFile::Refused)
        expect { store.clear('s1') }.to raise_error(Woods::IndexFile::Refused)
        expect { store.clear_all }.to raise_error(Woods::IndexFile::Refused)
      end
      expect(Dir.children(@outside)).to eq(['s1.jsonl'])
    end

    it 'accepts a relative guard state directory and sessions directory, judged at their expanded path' do
      Dir.chdir(@index) do
        guard = Woods::Operator::PipelineGuard.new(state_dir: '.')
        guard.record!(:extraction)
        expect(guard.state_status(:extraction)).to eq(:ok)
        store = Woods::SessionTracer::FileStore.new(base_dir: '.')
        store.record('s1', 'path' => '/')
        expect(store.read('s1').size).to eq(1)
      end
      expect(Dir.children(@index)).to include('pipeline_guard.json')
    end

    it 'resolves a relative guard state directory and sessions directory once, at construction' do
      guard, store = Dir.chdir(@index) do
        [Woods::Operator::PipelineGuard.new(state_dir: '.'), Woods::SessionTracer::FileStore.new(base_dir: '.')]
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
      Dir.chdir(linked) { Woods::Operator::PipelineGuard.new(state_dir: '.').record!(:extraction) }
      expect(Dir.children(@index)).to include('pipeline_guard.json')
      expect { Woods::Operator::PipelineGuard.new(state_dir: linked).record!(:extraction) }
        .to raise_error(Woods::IndexFile::Refused)
    end

    it 'refuses a pipeline lock directory of its own that is a link, creating nothing through it' do
      lock_dir = File.join(@index, 'locks')
      File.symlink(@outside, lock_dir)
      lock = Woods::Coordination::PipelineLock.new(lock_dir: lock_dir, name: 'embedder')
      expect { lock.acquire }.to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: locks')
      File.unlink(lock_dir)
      File.symlink(File.join(@base, 'gone'), lock_dir)
      expect { lock.acquire }.to raise_error(Woods::IndexFile::Refused)
      expect(Dir.children(@outside)).to eq([])
      expect(File.exist?(File.join(@base, 'gone'))).to be(false)
    end

    it 'creates and takes a pipeline lock in a real directory of its own' do
      lock = Woods::Coordination::PipelineLock.new(lock_dir: File.join(@index, 'locks'), name: 'embedder')
      expect(lock.acquire).to be(true)
      expect(Dir.children(File.join(@index, 'locks'))).to include('embedder.lock')
    ensure
      lock&.release
    end

    it 'builds every pipeline lock in lib as an index-root lock or through for_index' do
      root = File.expand_path('..', __dir__)
      sites = Dir.chdir(root) do
        Dir['lib/**/*.rb'].flat_map do |path|
          File.readlines(path).each_with_index.filter_map do |line, index|
            next if line.lstrip.start_with?('#')

            "#{path}:#{index + 1}" if line.include?('PipelineLock.new(') && !line.include?('index_root: true')
          end
        end
      end
      expect(sites).to eq([])
    end
  end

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
          .to raise_error(Woods::IndexFile::Refused, /hard-linked file in the index/)
      end
    end

    it 'refuses a hard-linked session lock, and replaces a hard-linked session file without touching its other name' do
      sessions = File.join(@index, 'sessions')
      store = Woods::SessionTracer::FileStore.new(base_dir: sessions)
      store.record('s1', { 'path' => '/a' })
      session_file = Dir.glob(File.join(sessions, '*.jsonl')).first
      other = File.join(@outside, 'other-session.jsonl')
      File.link(session_file, other)
      before = File.binread(other)
      store.record('s1', { 'path' => '/b' })
      expect(File.binread(other)).to eq(before)
      expect(store.read('s1').size).to eq(2)
      File.unlink(File.join(sessions, '.woods-session-store.lock'))
      hard_link_outside(File.join(sessions, '.woods-session-store.lock'), '')
      expect { store.read('s1') }.to raise_error(Woods::IndexFile::Refused, /hard-linked file in the index/)
    end

    it 'reads a hard-linked pipeline guard state, and refuses to rewrite it in place' do
      state = hard_link_outside(File.join(@index, 'pipeline_guard.json'), JSON.generate('extraction' => marker))
      guard = Woods::Operator::PipelineGuard.new(state_dir: @index)
      expect_untouched(state) do
        expect(guard.state_status).to eq(:ok)
        expect { guard.record!(:extraction) }.to raise_error(Woods::IndexFile::Refused, /hard-linked file/)
      end
    end

    it 'still reads a seeded, hard-linked unit file and replaces it without changing the previous generation' do
      payloads = Woods::PayloadStore.new(@index)
      first = payloads.create(1)
      FileUtils.mkdir_p(first.join('models'))
      File.write(first.join('models', 'Post.json'), '{"v":1}')
      File.write(first.join('manifest.json'), '{}')
      second = payloads.create(2)
      payloads.clone(first, second)
      expect(File.stat(second.join('models', 'Post.json')).nlink).to be > 1
      expect(Woods::IndexFile.read(second, 'models/Post.json')).to eq('{"v":1}')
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

  # A parser's message can quote the file's bytes, so a malformed index
  # file is named by the error class only, with no parse error as cause.
  describe 'malformed index files' do
    let(:bytes) { %({"a": #{marker}}) }

    def expect_no_bytes(error_class, &block)
      expect(&block).to raise_error(error_class) { |e|
        expect(e.message).not_to include(marker)
        expect(e.cause).to be_nil
      }
    end

    it 'names no bytes of a malformed generation marker, commit table or previous flow index' do
      File.write(File.join(@index, 'generation.json'), bytes)
      expect_no_bytes(Woods::Generation::InvalidMarker) { Woods::Generation.new(output_dir: @index).current! }
      File.write(File.join(@index, 'generation.json'), JSON.generate('number' => 0))
      File.write(File.join(@index, 'git_commits.json'), bytes)
      expect_no_bytes(Woods::PublishedIndex::CorruptArtifactError) do
        Woods::PublishedIndex::CommitTable.load(@index)
      end
      FileUtils.mkdir_p(File.join(@index, 'flows'))
      File.write(File.join(@index, 'flows', 'flow_index.json'), bytes)
      precomputer = Woods::FlowPrecomputer.new(units: [], graph: Woods::DependencyGraph.new, output_dir: @index)
      expect_no_bytes(Woods::ExtractionError) { precomputer.recompute_delta(touched_units: []) }
    end
  end

  describe 'record and manifest reads' do
    it 'discards linked sync manifests as unreadable' do
      link_outside(File.join(@index, 'notion_sync.json'), JSON.generate('version' => 1, 'note' => marker))
      expect do
        manifest = Woods::Notion::SyncManifest.new(path: File.join(@index, 'notion_sync.json'), database_ids: {})
        expect(manifest.instance_variable_get(:@pages)).to eq({})
      end.to output(/unreadable file: Woods::IndexFile::Refused/).to_stderr
      link_outside(File.join(@index, 'unblocked_sync.json'), JSON.generate('version' => 2))
      expect do
        Woods::Unblocked::SyncManifest.new(path: File.join(@index, 'unblocked_sync.json'), collection_id: 'c')
      end.to output(/unreadable file: Woods::IndexFile::Refused/).to_stderr
    end

    it 'reports an index with a linked unit file as invalid, naming only the relative path' do
      index = File.join(@base, 'validated')
      FileUtils.cp_r(File.expand_path('fixtures/woods', __dir__), index)
      link_outside(File.join(index, 'models', 'Post_a5554622.json'),
                   JSON.generate('identifier' => 'Post', 'source_code' => marker))
      report = Woods::Resilience::IndexValidator.new(index_dir: index).validate
      expect(report.valid?).to be(false)
      expect(report.errors.join).to include('symlink below the index root: models/Post_a5554622.json')
      expect(report.errors.join).not_to include(marker, @base)
    end

    it 'opens no SQLite metadata database or journal through a link, and still opens below a linked root' do
      database = File.join(@index, 'metadata.sqlite3')
      outside_db = link_outside(database, '')
      expect_untouched(outside_db) do
        expect { Woods::Storage::MetadataStore::SQLite.new(database: database) }
          .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: metadata.sqlite3')
      end
      File.unlink(database)
      journal = link_outside("#{database}-wal", '')
      expect_untouched(journal) do
        expect { Woods::Storage::MetadataStore::SQLite.new(database: database) }
          .to raise_error(Woods::IndexFile::Refused, /metadata\.sqlite3-wal/)
      end
      File.unlink("#{database}-wal")
      alias_root = File.join(@base, 'alias')
      File.symlink(@index, alias_root)
      Woods::Storage::MetadataStore::SQLite.new(database: File.join(alias_root, 'metadata.sqlite3'))
      expect(File.file?(database)).to be(true)
    end

    it 'reads no status manifest through a link' do
      File.write(File.join(@index, 'generation.json'), JSON.generate('number' => 0))
      link_outside(File.join(@index, 'manifest.json'), JSON.generate('git_sha' => marker))
      expect(Woods::Operator::StatusReporter.new(output_dir: @index).send(:read_manifest)).to be_nil
    end
  end
end
