# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'timeout'
require 'woods/watch/daemon'
require 'woods/payload_store'
require 'woods/extraction_identities'
require 'woods/source_references/pass'

RSpec.describe Woods::Watch::Daemon do
  let(:root) { Dir.mktmpdir('woods_watch_root') }
  let(:output_dir) { Dir.mktmpdir('woods_watch_out') }
  # The real extractor bumps the generation as the last write of a successful
  # run (that is the contract the daemon reads), so the stub does too.
  let(:extractor) do
    instance_spy('Woods::Extractor').tap do |double|
      allow(double).to receive(:extract_changed) { publish_generation('incremental') && ['Thing'] }
      allow(double).to receive(:extract_all) { publish_generation('full') && {} }
    end
  end
  let(:reloader) do
    instance_double(Woods::Watch::Daemon::RailsReloader, enabled?: true, reload!: true, once_owned?: false)
  end

  after { FileUtils.rm_rf([root, output_dir]) }

  # catch_up is off by default here so the behaviour under test is the batch
  # the example hands over, not the state of the tmpdir. The startup
  # reconciliation has its own describe block below.
  def build(**overrides)
    described_class.new(
      output_dir: output_dir,
      root: root,
      extractor_factory: -> { extractor },
      reloader: reloader,
      debounce: 0,
      catch_up: false,
      boot_snapshot: Woods::Watch::BootSnapshot.new(root: root),
      **overrides
    )
  end

  it 'includes every logical shared-directory alias during startup catch-up' do
    Dir.mktmpdir('woods_catch_up_shared') do |shared|
      File.write(File.join(shared, 'user.rb'), 'source')
      FileUtils.mkdir_p(File.join(root, 'app'))
      File.symlink(shared, File.join(root, 'a_shared'))
      File.symlink(shared, File.join(root, 'app/models'))
      expect(build.send(:uncovered_paths)).to include(File.join(root, 'app/models/user.rb'))
    end
  end

  def publish_generation(reason, payload: nil, extra_roots: [])
    generation = Woods::Generation.new(output_dir: output_dir)
    key = Woods::SourceInputs::PrivateKey.new(output_dir: output_dir, create: true)
    scopes = Woods::SourceInputs::Scopes.new(extra_roots: extra_roots)
    snapshot = Woods::SourceInputs::Scanner.new(root: root, output_dir: output_dir, key: key, scopes: scopes).call
    manifest = build_manifest(snapshot, generation.current.number + 1)
    File.write(File.join(output_dir, payload || '', 'source_inputs.json'), JSON.generate(manifest.data))
    generation.bump!(reason: reason, payload: payload)
  end

  def build_manifest(snapshot, number)
    scopes = snapshot.fetch('scope_paths').transform_values do |paths|
      paths.to_h { |path| [path, snapshot.fetch('files').fetch(path)] }
    end
    Woods::SourceInputs::Manifest.build(snapshot: snapshot, scopes: scopes, boot_verified: true, generation: number)
  end

  def touch(relative)
    path = File.join(root, relative)
    FileUtils.mkdir_p(File.dirname(path))
    FileUtils.touch(path)
    relative
  end

  def status
    # AtomicFile.read, not File.read: this suite runs with a US-ASCII default
    # external encoding, and the daemon writes status reasons containing em
    # dashes. Reading them the naive way is the bug this helper would otherwise
    # reproduce rather than test around.
    JSON.parse(Woods::AtomicFile.read(File.join(output_dir, Woods::Watch::Status::FILENAME)))
  end

  def write_graph_with_paths(paths)
    File.write(
      File.join(output_dir, 'dependency_graph.json'),
      JSON.generate('file_map' => paths.to_h { |path| [path, ['SomeUnit']] })
    )
  end

  describe 'poll interval' do
    it 'forwards the configured interval to the initial watcher' do
      allow(Woods::Watch::Watcher).to receive(:build)
      build(poll_interval: 2.5).send(:build_watcher)
      expect(Woods::Watch::Watcher).to have_received(:build).with(hash_including(poll_interval: 2.5))
    end

    [0, -1, Float::NAN, Float::INFINITY].each do |invalid|
      it "rejects invalid interval #{invalid.inspect}" do
        expect { build(poll_interval: invalid) }.to raise_error(ArgumentError, /poll_interval/)
      end
    end
  end

  describe 'classification' do
    it 'does nothing for paths no extractor cares about' do
      result = build.process(['NOTES.md'])

      expect(result[:action]).to eq(:ignore)
      expect(extractor).not_to have_received(:extract_changed)
    end

    it 'extracts directly for files Woods reads as bytes' do
      touch('config/locales/en.yml')

      result = build.process(['config/locales/en.yml'])

      expect(result[:action]).to eq(:incremental)
      expect(reloader).not_to have_received(:reload!)
      expect(extractor).to have_received(:extract_changed)
    end

    it 'reloads before extracting when an autoloaded constant changed' do
      touch('app/models/user.rb')

      result = build.process(['app/models/user.rb'])

      expect(reloader).to have_received(:reload!)
      expect(result[:action]).to eq(:incremental)
    end
  end

  describe 'declared source roots (F15, N-ra-1)' do
    it 'reloads and extracts a Ruby file under a root the published index declares, on its own' do
      publish_generation('full', extra_roots: ['domain'])
      touch('domain/billing/ledger.rb')

      result = build.process(['domain/billing/ledger.rb'])

      expect(result[:action]).to eq(:incremental)
      expect(reloader).to have_received(:reload!)
      expect(extractor).to have_received(:extract_changed) do |paths|
        expect(paths).to include(a_string_ending_with('domain/billing/ledger.rb'))
      end
    end

    it 'still ignores the same path when the index declares no such root' do
      publish_generation('full')
      touch('domain/billing/ledger.rb')

      result = build.process(['domain/billing/ledger.rb'])

      expect(result[:action]).to eq(:ignore)
      expect(extractor).not_to have_received(:extract_changed)
    end
  end

  describe 'restart triggers' do
    it 'refuses to extract when boot-captured state changed' do
      result = build.process(['config/initializers/redis.rb'])

      expect(result[:action]).to eq(:restart)
      expect(result[:state]).to eq(:degraded)
      expect(result[:reason]).to include('config/initializers/redis.rb')
      expect(extractor).not_to have_received(:extract_changed)
    end

    it 'escalates a reload to a restart when the app cannot reload' do
      allow(reloader).to receive(:enabled?).and_return(false)

      result = build.process(['app/models/user.rb'])

      expect(result[:action]).to eq(:restart)
      expect(reloader).not_to have_received(:reload!)
    end

    it 'restarts for an edit the once loader owns, since reload! never touches that constant (F14)' do
      allow(reloader).to receive(:once_owned?).with(File.join(root, 'app/once/setting.rb')).and_return(true)

      result = build.process(['app/once/setting.rb'])

      expect(result[:action]).to eq(:restart)
      expect(result[:state]).to eq(:degraded)
      expect(result[:reason]).to include('autoload_once_paths', 'app/once/setting.rb')
      expect(reloader).not_to have_received(:reload!)
      expect(extractor).not_to have_received(:extract_changed)
    end

    it 'restarts when Rails registers a custom source directory with the once loader' do
      path = touch('domain/invoice.rb')
      config = double('config', autoload_once_paths: [File.join(root, 'domain')])
      stub_const('Rails', double('Rails', root: Pathname.new(root), application: double('app', config: config)))
      allow(reloader).to receive(:once_owned?).with(File.join(root, path)).and_return(true)

      result = build.process([path])

      expect(result[:action]).to eq(:restart)
      expect(result[:reason]).to include('autoload_once_paths', path)
      expect(reloader).not_to have_received(:reload!)
      expect(extractor).not_to have_received(:extract_changed)
    end

    it 'names the changed paths when the restart comes from reloading being disabled' do
      allow(reloader).to receive(:enabled?).and_return(false)

      result = build.process(['app/models/user.rb'])

      expect(result[:reason]).to include('reloading disabled', 'app/models/user.rb')
    end

    it 'restarts for a config Ruby helper this process loaded at boot, naming it (F3)' do
      daemon = build
      daemon.loaded_boot_paths = ['config/time_zone.rb']

      result = daemon.process(['config/time_zone.rb'])

      expect(result[:action]).to eq(:restart)
      expect(result[:reason]).to include('config/time_zone.rb')
      expect(extractor).not_to have_received(:extract_changed)
    end

    it 'keeps the policy answer for a loaded file the policy classifies itself (routes reload, not restart)' do
      daemon = build
      daemon.loaded_boot_paths = ['config/routes.rb', 'config/time_zone.rb']

      result = daemon.process(['config/routes.rb'])

      expect(result[:action]).to eq(:incremental)
      expect(reloader).to have_received(:reload!)
    end

    it 'still ignores a config Ruby helper this process never loaded' do
      daemon = build
      daemon.loaded_boot_paths = ['config/time_zone.rb']

      result = daemon.process(['config/other_helper.rb'])

      expect(result[:action]).to eq(:ignore)
    end

    it 'records the restart in the status file so a reader can see why' do
      build.process(['Gemfile.lock'])

      expect(status['state']).to eq('degraded')
      expect(status['reason']).to include('restart required')
    end
  end

  describe 'reconciliation diagnostics (N-ra-2)' do
    let(:pruned) do
      [{ identifier: 'LegacyController', type: :controller,
         reason: 'still resolves; once-owned subclass of a base the main loader reloaded' }]
    end

    it 'reports a degraded cycle naming a pruned unit whose class still resolves' do
      allow(extractor).to receive(:pruned_resolvable_classes).and_return(pruned)

      result = build.process(['app/models/post.rb'])

      expect(result[:action]).to eq(:incremental)
      expect(result[:state]).to eq(:degraded)
      expect(result[:reason]).to include('LegacyController', 'once-owned', 'restart')
    end

    it 'keeps reporting the pruned unit on later cycles, since none of them restores it' do
      allow(extractor).to receive(:pruned_resolvable_classes).and_return(pruned, [])
      daemon = build

      daemon.process(['app/models/post.rb'])
      result = daemon.process(['app/models/comment.rb'])

      expect(result[:state]).to eq(:degraded)
      expect(result[:reason]).to include('LegacyController')
    end
  end

  describe 'failure posture' do
    { incremental: 100, full: 1 }.each do |mode, threshold|
      it "retains the generation and pending paths after a #{mode} identity collision" do
        error = Woods::IdentityCollisionError.new('same-type identifier collision')
        method = mode == :full ? :extract_all : :extract_changed
        allow(extractor).to receive(method).and_raise(error)
        paths = [touch('app/models/first.rb'), touch('app/models/second.rb')]
        daemon = build(full_extraction_threshold: threshold)
        generation = daemon.generation.current.number

        expect(daemon.process(paths)).to include(state: :degraded)
        expect(extractor).to have_received(method)
        expect(status['reason']).to include('same-type identifier collision')
        expect(daemon.generation.current.number).to eq(generation)

        allow(extractor).to receive(method) { publish_generation('retry') && [] }
        expect(daemon.process([touch('app/models/third.rb')])[:state]).to eq(:running)
        if mode == :incremental
          expect(extractor).to have_received(:extract_changed)
            .with(array_including(*paths.map { |path| File.join(root, path) }, File.join(root, 'app/models/third.rb')))
        end
      end
    end

    it 'retains a failed reference baseline batch without silently starting a full extraction' do
      error = Woods::SourceReferences::RebuildRequired.new('Run bin/rails woods:extract once for a full extraction')
      allow(extractor).to receive(:extract_changed).and_raise(error)
      path = touch('app/models/user.rb')
      daemon = build
      generation = daemon.generation.current.number

      expect(daemon.process([path])[:state]).to eq(:degraded)
      expect(status['reason']).to include('full extraction')
      expect(daemon.generation.current.number).to eq(generation)
      expect(extractor).not_to have_received(:extract_all)

      allow(extractor).to receive(:extract_changed) { publish_generation('retry') && ['Thing'] }
      other = touch('app/models/other.rb')
      expect(daemon.process([other])[:state]).to eq(:running)
      expect(extractor).to have_received(:extract_changed)
        .with(array_including(File.join(root, path), File.join(root, other)))
    end

    it 'degrades rather than crashing when a mid-edit syntax error breaks the reload' do
      # SyntaxError is a ScriptError, not a StandardError — rescuing only the
      # latter would let a half-typed file kill the daemon.
      allow(reloader).to receive(:reload!).and_raise(SyntaxError, 'unexpected end')
      touch('app/models/user.rb')

      result = nil
      expect { result = build.process(['app/models/user.rb']) }.not_to raise_error

      expect(result[:state]).to eq(:degraded)
      expect(result[:reason]).to include('SyntaxError')
      expect(extractor).not_to have_received(:extract_changed)
    end

    it 'degrades rather than crashing when extraction itself raises' do
      allow(extractor).to receive(:extract_changed).and_raise(StandardError, 'boom')
      touch('config/locales/en.yml')

      result = build.process(['config/locales/en.yml'])

      expect(result[:state]).to eq(:degraded)
      expect(result[:reason]).to include('boom')
    end

    it 'never advances the generation over work that did not land' do
      allow(extractor).to receive(:extract_changed).and_raise(StandardError, 'boom')
      touch('config/locales/en.yml')
      daemon = build

      before = daemon.generation.current.number
      daemon.process(['config/locales/en.yml'])

      expect(daemon.generation.current.number).to eq(before)
    end

    it 'keeps working after a failure once the cause is gone' do
      touch('app/models/user.rb')
      daemon = build

      allow(reloader).to receive(:reload!).and_raise(SyntaxError, 'unexpected end')
      expect(daemon.process(['app/models/user.rb'])[:state]).to eq(:degraded)

      allow(reloader).to receive(:reload!).and_return(true)
      expect(daemon.process(['app/models/user.rb'])[:state]).to eq(:running)
    end
  end

  describe 'configuration drift from the baseline' do
    let(:logger) { instance_spy(Logger) }
    let(:drift) { Woods::ExtractionConfigChanged.new('Extraction configuration differs (settings_readers)') }

    before { touch('config/locales/en.yml') }

    it 'escalates a refused incremental to one full extraction and logs why' do
      allow(extractor).to receive(:extract_changed).and_raise(drift)

      result = build(logger: logger).process(['config/locales/en.yml'])

      expect(result).to include(action: :full, state: :running)
      expect(extractor).to have_received(:extract_all).once
      expect(logger).to have_received(:warn).with(/configuration changed.*full extraction/i)
    end

    it 'leaves any other refused incremental degraded without a full extraction' do
      allow(extractor).to receive(:extract_changed).and_raise(Woods::ExtractionError, 'unrelated refusal')

      result = build.process(['config/locales/en.yml'])

      expect(result[:state]).to eq(:degraded)
      expect(extractor).not_to have_received(:extract_all)
    end

    it 'keeps the full obligation once, without looping, when the escalated run fails' do
      allow(extractor).to receive(:extract_changed).and_raise(drift)
      allow(extractor).to receive(:extract_all).and_raise(StandardError, 'full boom')
      daemon = build

      expect(daemon.process(['config/locales/en.yml'])[:state]).to eq(:degraded)
      expect(extractor).to have_received(:extract_all).once

      allow(extractor).to receive(:extract_all) { publish_generation('full') && {} }
      daemon.send(:drain)

      expect(extractor).to have_received(:extract_changed).once
      expect(extractor).to have_received(:extract_all).twice
      expect(status['state']).to eq('running')
    end
  end

  describe 'storm handling' do
    it 'falls back to a full extraction above the threshold' do
      paths = Array.new(6) { |i| touch("app/services/svc_#{i}.rb") }

      result = build(full_extraction_threshold: 3).process(paths)

      expect(result[:action]).to eq(:full)
      expect(extractor).to have_received(:extract_all)
      expect(extractor).not_to have_received(:extract_changed)
    end

    it 'stays incremental at or below the threshold' do
      paths = Array.new(3) { |i| touch("app/services/svc_#{i}.rb") }

      result = build(full_extraction_threshold: 3).process(paths)

      expect(result[:action]).to eq(:incremental)
      expect(extractor).not_to have_received(:extract_all)
    end
  end

  describe 'publishing' do
    # The extractor owns the bump; the daemon reports it. Two bumps per cycle
    # would make the counter lie about how many times the index moved.
    it 'reports the generation the extraction published' do
      touch('config/locales/en.yml')
      daemon = build

      result = nil
      expect { result = daemon.process(['config/locales/en.yml']) }
        .to change { daemon.generation.current.number }.by(1)
      expect(result[:generation]).to eq(daemon.generation.current.number)
    end

    it 'does not mint a generation of its own when extraction publishes none' do
      allow(extractor).to receive(:extract_changed).and_return(['Thing'])
      touch('config/locales/en.yml')
      daemon = build

      expect { daemon.process(['config/locales/en.yml']) }
        .not_to(change { daemon.generation.current.number })
    end

    it 'leaves the generation alone when nothing was relevant' do
      touch('config/locales/en.yml')
      daemon = build
      daemon.process(['config/locales/en.yml'])

      expect { daemon.process(['NOTES.md']) }.not_to(change { daemon.generation.current.number })
    end

    it 'reports a running state with the current generation' do
      touch('config/locales/en.yml')
      daemon = build
      daemon.process(['config/locales/en.yml'])

      expect(status).to include('state' => 'running', 'last_action' => 'incremental')
      expect(status['generation']).to eq(daemon.generation.current.number)
    end

    # The extractor publishes generation.json before the daemon can
    # write the cycle's outcome. While a cycle runs, the status says so, so a
    # reader that sees a newer generation than the status names knows the
    # status is about to catch up rather than reading the previous cycle as
    # the current one.
    it 'says a cycle is extracting while it runs, and clears it with the outcome' do
      touch('config/locales/en.yml')
      during = nil
      allow(extractor).to receive(:extract_changed) do
        during = status
        publish_generation('incremental') && ['Thing']
      end
      daemon = build
      before = daemon.generation.current.number
      daemon.process(['config/locales/en.yml'])

      expect(during).to include('cycle' => 'extracting', 'generation' => before)
      expect(during['cycle_started_at']).to be_a(String)
      expect(status).not_to have_key('cycle')
      expect(status['generation']).to eq(before + 1)
    end
  end

  # The lock-acquire rescue used to wrap the whole cycle, including #release
  # in the ensure that follows a successful #run_extraction. A release that
  # raised there was indistinguishable from an acquire failure: it mislabeled
  # a completed, successful cycle as "could not take the extraction lock" and
  # carried the batch forward — discarding a good outcome over a lock file
  # that only failed to *delete*, not to matter.
  describe 'a lock release failure after a successful cycle' do
    it 'keeps the successful outcome and does not carry paths forward' do
      lock = instance_double(Woods::Coordination::PipelineLock, acquire: true)
      allow(lock).to receive(:release).and_raise(StandardError, 'release boom')
      touch('config/locales/en.yml')
      daemon = build(lock: lock)

      result = daemon.process(['config/locales/en.yml'])

      expect(result[:action]).to eq(:incremental)
      expect(result[:state]).to eq(:running)
      expect(daemon.send(:pending_empty?)).to be(true)
    end
  end

  # INF-2. Carried-forward work is retried by the heartbeat thread itself, so
  # until the retried extraction returned nothing touched the lock or
  # restamped the status. A retried storm past LOCK_STALE_TIMEOUT (600s) has
  # its live lock retired by any waiting writer — the two-concurrent-writers
  # clobber the lock exists to prevent.
  describe 'a retry that outlives the heartbeat interval' do
    let(:lock) do
      instance_double(
        Woods::Coordination::PipelineLock, acquire: true, release: true, touch: true, stale_timeout: 600
      )
    end

    let(:blocking_extractor) do
      gate = extraction_gate
      instance_spy('Woods::Extractor').tap do |double|
        allow(double).to receive(:extract_changed) do
          gate[:in_flight] = true
          sleep(0.01) until gate[:released]
          ['Thing']
        end
        allow(double).to receive(:extract_all) { {} }
      end
    end

    let(:extraction_gate) { { in_flight: false, released: false } }

    it 'keeps touching the lock while the retried extraction is in flight' do
      touch('config/locales/en.yml')
      touches = Queue.new
      allow(lock).to receive(:touch) { touches << true }
      daemon = build(lock: lock, extractor_factory: -> { blocking_extractor })
      daemon.send(:carry_forward, Woods::ChangeSet.new(paths: ['config/locales/en.yml'], root: root))
      allow(daemon).to receive(:heartbeat_tick).and_return(0.01)

      heartbeat = daemon.send(:start_heartbeat)
      begin
        Timeout.timeout(5) { sleep(0.01) until extraction_gate[:in_flight] }
        # A second touch after the extraction parked proves the heartbeat is not
        # inside it. Waiting on the count, not a fixed sleep, keeps a starved
        # runner from failing it.
        Timeout.timeout(30) { sleep(0.01) until touches.size >= 2 }

        expect(extraction_gate[:released]).to be(false)
      ensure
        extraction_gate[:released] = true
        daemon.stop
        heartbeat.join(5)
      end
    end
  end

  # `Extractor#publish_generation` rescues its own failures so a good index is
  # not thrown away over an unwritable marker. That is right, but the marker is
  # the freshness contract: without it every reader keeps serving the previous
  # index while the daemon reports `running`, and the next incremental may be a
  # no-op that bumps nothing either. Not raising was right; not noticing was
  # not.
  describe 'an extraction that writes units without publishing a generation' do
    let(:silent_extractor) do
      instance_spy('Woods::Extractor').tap do |double|
        allow(double).to receive(:extract_changed).and_return(['Thing'])
        allow(double).to receive(:extract_all).and_return({})
      end
    end

    it 'reports degraded rather than running' do
      result = build(extractor_factory: -> { silent_extractor }).process([touch('app/models/user.rb')])

      expect(result[:state]).to eq(:degraded)
      expect(result[:reason]).to include('generation did not advance')
      expect(status['state']).to eq('degraded')
    end

    it 'carries the paths forward so a later cycle republishes them' do
      daemon = build(extractor_factory: -> { silent_extractor })
      path = touch('app/models/user.rb')
      daemon.process([path])

      # The next cycle bumps normally; the carried path rides along with it.
      allow(silent_extractor).to receive(:extract_changed) do |paths|
        publish_generation('incremental')
        paths
      end
      result = daemon.process([])

      expect(result[:state]).to eq(:running)
      expect(result[:touched]).to include(File.join(root, path))
    end

    # A no-op incremental deliberately does not bump. Reading that as a broken
    # publish would degrade the daemon on every ignorable batch.
    it 'stays running when the extractor wrote nothing at all' do
      allow(silent_extractor).to receive(:extract_changed).and_return([])

      result = build(extractor_factory: -> { silent_extractor }).process([touch('app/models/user.rb')])

      expect(result[:state]).to eq(:running)
    end
  end

  describe '#run' do
    let(:fake_watcher) { FakeWatcher.new }

    # Delivers one canned batch, then lets the daemon stop it.
    class FakeWatcher # rubocop:disable Lint/ConstantDefinitionInBlock
      attr_reader :batches, :stopped

      def initialize
        @batches = []
        @stopped = false
      end

      def queue(paths)
        @batches << paths
      end

      def start(&on_change)
        @batches.each do |batch|
          break if @stopped

          on_change.call(batch)
        end
      end

      def stop
        @stopped = true
      end
    end

    it 'processes batches the watcher delivers and reports why it ended' do
      touch('config/locales/en.yml')
      fake_watcher.queue(['config/locales/en.yml'])

      expect(build(watcher: fake_watcher).run).to eq(:stopped)
      expect(extractor).to have_received(:extract_changed)
    end

    it 'stops the watcher and reports a restart when boot state changes' do
      fake_watcher.queue(['config/initializers/redis.rb'])
      fake_watcher.queue(['config/locales/en.yml'])
      daemon = build(watcher: fake_watcher)
      touch('config/initializers/redis.rb')

      expect(daemon.run).to eq(:restart_required)
      expect(fake_watcher.stopped).to be(true)
      # The second batch must not be processed after a restart is demanded.
      expect(extractor).not_to have_received(:extract_changed)
    end

    it 'leaves a stopped status behind so a reader knows nothing is maintaining the index' do
      build(watcher: fake_watcher).run

      expect(status['state']).to eq('stopped')
    end
  end

  # Callers stand down when a daemon is alive, so "alive" has to mean "covered".
  # A daemon that only ever reacts to events it personally witnessed is blind to
  # anything that changed before it started — and the documented hook pattern
  # (start a daemon, then sync) hits exactly that.
  describe 'startup catch-up' do
    let(:fake_watcher) { FakeWatcher.new }

    it 'publishes one full generation for boot-covered restart triggers and stays up' do
      touch('Gemfile.lock')
      daemon = build(watcher: fake_watcher, catch_up: true)

      expect(daemon.run).to eq(:stopped)
      expect(extractor).to have_received(:extract_all).once
      expect(daemon.generation.current.number).to eq(1)
    end

    it 'does not repeat the full catch-up on the next boot' do
      touch('Gemfile.lock')
      build(watcher: fake_watcher, catch_up: true).run

      build(watcher: FakeWatcher.new, catch_up: true).run

      expect(extractor).to have_received(:extract_all).once
    end

    it 'requires restart without an explicit environment-boot snapshot' do
      touch('Gemfile.lock')

      result = build(watcher: fake_watcher, catch_up: true, boot_snapshot: nil).run

      expect(result).to eq(:restart_required)
      expect(extractor).not_to have_received(:extract_all)
    end

    it 'detects boot changes even when a newer generation hides their mtime' do
      path = touch('config/initializers/boot.rb')
      snapshot = Woods::Watch::BootSnapshot.new(root: root)
      File.write(File.join(root, path), '# changed during environment initialization')
      publish_generation('another writer')

      result = build(watcher: fake_watcher, catch_up: true, boot_snapshot: snapshot).run

      expect(result).to eq(:restart_required)
      expect(extractor).not_to have_received(:extract_all)
      expect(JSON.parse(File.read(File.join(output_dir, 'watch_pending.json'))))
        .to include(File.join(root, path))
    end

    it 'keeps a full reconciliation obligation after extraction fails' do
      touch('Gemfile.lock')
      daemon = build(catch_up: true)
      allow(extractor).to receive(:extract_all).and_raise(SyntaxError, 'half edited')
      daemon.send(:catch_up)
      expect(daemon.generation.current.number).to eq(0)

      allow(extractor).to receive(:extract_all) { publish_generation('full') && {} }
      daemon.send(:drain)

      expect(extractor).to have_received(:extract_all).twice
      expect(daemon.generation.current.number).to eq(1)
      expect(status['state']).to eq('running')
    end

    it 'keeps a full reconciliation obligation after lock contention' do
      touch('Gemfile.lock')
      lock = double('lock', acquire: false, release: nil)
      daemon = build(catch_up: true, lock: lock)
      daemon.send(:catch_up)
      expect(extractor).not_to have_received(:extract_all)

      allow(lock).to receive(:acquire).and_return(true)
      daemon.send(:drain)

      expect(extractor).to have_received(:extract_all).once
      expect(daemon.generation.current.number).to eq(1)
    end

    it 'keeps a full reconciliation obligation when publication fails' do
      touch('Gemfile.lock')
      daemon = build(catch_up: true)
      allow(extractor).to receive(:extract_all).and_return({})
      daemon.send(:catch_up)
      expect(status['state']).to eq('degraded')

      allow(extractor).to receive(:extract_all) { publish_generation('full') && {} }
      daemon.send(:drain)

      expect(extractor).to have_received(:extract_all).twice
      expect(daemon.generation.current.number).to eq(1)
    end

    it 'fully reconciles boot-covered code when reloading is disabled' do
      touch('app/models/user.rb')
      allow(reloader).to receive(:enabled?).and_return(false)

      expect(build(watcher: fake_watcher, catch_up: true).run).to eq(:stopped)
      expect(extractor).to have_received(:extract_all).once
      expect(build.process(['app/models/user.rb'])[:action]).to eq(:restart)
    end

    it 'reconciles a carried restart-trigger deletion on the next fresh boot' do
      path = touch('config/initializers/removed.rb')
      daemon = build(watcher: fake_watcher)
      File.unlink(File.join(root, path))
      fake_watcher.queue([path])
      expect(daemon.run).to eq(:restart_required)
      publish_generation('another writer')

      successor = build(watcher: FakeWatcher.new, catch_up: true)
      expect(successor.run).to eq(:stopped)
      expect(extractor).to have_received(:extract_all).once
      expect(successor.generation.current.number).to eq(2)
    end

    it 'reconciles changes that predate startup' do
      publish_generation('full')
      touch('app/services/before_the_daemon.rb')

      build(watcher: fake_watcher, catch_up: true).run

      expect(extractor).to have_received(:extract_changed) do |paths|
        expect(paths).to include(a_string_ending_with('app/services/before_the_daemon.rb'))
      end
    end

    it 'fully reconciles a once-owned edit the boot snapshot covers, like any restart trigger (F14)' do
      touch('app/once/setting.rb')
      allow(reloader).to receive(:once_owned?).with(a_string_ending_with('app/once/setting.rb')).and_return(true)

      result = build(watcher: fake_watcher, catch_up: true).run

      expect(result).to eq(:stopped)
      expect(extractor).to have_received(:extract_all).once
      expect(extractor).not_to have_received(:extract_changed)
    end

    it 'requires a restart for a once-owned edit made after the boot snapshot (F14)' do
      allow(reloader).to receive(:once_owned?).with(a_string_ending_with('app/once/setting.rb')).and_return(true)
      daemon = build(watcher: fake_watcher, catch_up: true)
      touch('app/once/setting.rb')

      expect(daemon.run).to eq(:restart_required)
      expect(extractor).not_to have_received(:extract_all)
      expect(extractor).not_to have_received(:extract_changed)
    end

    it 'does nothing when every file predates the last successful extraction' do
      touch('app/services/already_indexed.rb')
      publish_generation('full')

      build(watcher: fake_watcher, catch_up: true).run

      expect(extractor).not_to have_received(:extract_changed)
      expect(extractor).not_to have_received(:extract_all)
    end

    it 'treats a missing index as everything being uncovered' do
      Array.new(4) { |i| touch("app/services/svc_#{i}.rb") }

      build(watcher: fake_watcher, catch_up: true, full_extraction_threshold: 2).run

      # No generation file at all means no index, and the storm threshold
      # correctly turns "every file" into one full extraction.
      expect(extractor).to have_received(:extract_all)
    end

    it 'can be turned off for a host that syncs by another route' do
      touch('app/services/before_the_daemon.rb')

      build(watcher: fake_watcher, catch_up: false).run

      expect(extractor).not_to have_received(:extract_changed)
    end

    it 'reconciles a deletion that predates startup' do
      # The index claims a path that no longer exists. Nothing on disk moved,
      # so the mtime scan alone would call the index current — TreeScan only
      # walks files that exist.
      publish_generation('full')
      write_graph_with_paths([File.join(root, 'app/services/deleted_service.rb')])

      build(watcher: fake_watcher, catch_up: true).run

      # An *empty* change set, deliberately: it reaches the ghosts through the
      # extractor's bounded sweep. Naming the path would make the deletion
      # authoritative for unit types the sweep exists to protect (nominal
      # paths, class-based units).
      expect(extractor).to have_received(:extract_changed).with([])
    end

    it 'fully reconciles an initializer deleted before the fresh boot snapshot' do
      publish_generation('full')
      write_graph_with_paths(['config/initializers/removed.rb', 'app/models/schema_migration.rb'])
      snapshot = Woods::Watch::BootSnapshot.new(root: root)

      expect(build(watcher: fake_watcher, catch_up: true, boot_snapshot: snapshot).run).to eq(:stopped)

      expect(extractor).to have_received(:extract_all).once
      expect(extractor).not_to have_received(:extract_changed)
    end

    it 'requires restart for a vanished boot input without a boot snapshot' do
      publish_generation('full')
      write_graph_with_paths(['config/initializers/removed.rb'])

      expect(build(watcher: fake_watcher, catch_up: true, boot_snapshot: nil).run).to eq(:restart_required)
      expect(extractor).not_to have_received(:extract_changed)
    end

    it 'ignores vanished paths outside the watched root' do
      # Framework units and indexes restored from CI artifacts register paths
      # under other roots; neither is a deletion in this worktree.
      publish_generation('full')
      write_graph_with_paths(['/somewhere/else/app/models/thing.rb'])

      build(watcher: fake_watcher, catch_up: true).run

      expect(extractor).not_to have_received(:extract_changed)
    end

    # INF-10. "Alive means covered" is the daemon's stated contract, and
    # callers stand down on it. A generation marker that survives while its
    # payload directory does not (a partial restore from a CI artifact, an
    # external cleanup targeting the large directories) used to read as "index
    # is current at startup" — while every reader resolved to a rootward
    # fallback holding no index.
    it 'treats a generation whose payload directory is gone as no index at all' do
      Array.new(4) { |i| touch("app/services/svc_#{i}.rb") }
      payload = Woods::PayloadStore.new(output_dir).create(1)
      Woods::Generation.new(output_dir: output_dir)
                       .bump!(reason: 'full', payload: Woods::PayloadStore.name_for(1))
      FileUtils.rm_rf(payload)

      build(watcher: fake_watcher, catch_up: true, full_extraction_threshold: 2).run

      expect(extractor).to have_received(:extract_all)
    end

    it 'still stands down when the payload directory the pointer names is present' do
      touch('app/services/already_indexed.rb')
      Woods::PayloadStore.new(output_dir).create(1)
      publish_generation('full', payload: Woods::PayloadStore.name_for(1))

      build(watcher: fake_watcher, catch_up: true).run

      expect(extractor).not_to have_received(:extract_changed)
      expect(extractor).not_to have_received(:extract_all)
    end
  end

  # catch_up used to run to completion BEFORE the watcher backend even
  # existed. A file saved while that (potentially minutes-long, storm-sized)
  # run was in flight was lost twice over: no watcher yet to report it as an
  # event, and PollingWatcher takes its baseline snapshot inside #start —
  # after the save — so the first diff already excludes it. Worse, the save's
  # mtime predates the generation bump catch_up's own extraction publishes at
  # the end, so a *later* restart's watermark check reads the file as already
  # covered. Starting the watcher first, before catch_up runs, closes the
  # window.
  describe 'production watcher readiness' do
    [false, true].each do |fallback|
      it "waits for the polling baseline and captures live restart edits (fallback: #{fallback})" do
        path = File.join(root, touch('config/initializers/boot.rb'))
        polling = Woods::Watch::PollingWatcher.new(root: root, interval: 0.001)
        backend = polling
        if fallback
          listen = double('listen')
          allow(listen).to receive(:to).and_raise(Errno::ENOSPC)
          backend = Woods::Watch::ListenWatcher.new(root: root, listen_class: listen)
          allow(Woods::Watch::Watcher).to receive(:build).and_return(polling)
        end
        baseline_entered = Queue.new
        release_baseline = Queue.new
        extraction_entered = Queue.new
        release_extraction = Queue.new
        live_event = Queue.new
        allow(polling).to receive(:primed_now?).and_wrap_original do |original|
          if baseline_entered.empty?
            baseline_entered << true
            release_baseline.pop
          end
          original.call
        end
        daemon = build(watcher: backend, catch_up: true)
        # A positional options hash keeps this RSpec wrapper compatible with
        # Ruby 3.0/3.1; the real method still receives keyword arguments.
        allow(daemon).to receive(:enqueue).and_wrap_original do |original, paths, options = {}|
          original.call(paths, **options)
          live_event << true if paths.include?(path) && !options[:startup]
        end
        allow(extractor).to receive(:extract_all) do
          extraction_entered << true
          release_extraction.pop
          publish_generation('full')
          {}
        end
        thread = Thread.new { daemon.run }
        Timeout.timeout(5) { sleep(0.001) until baseline_entered.size == 1 }
        expect(extractor).not_to have_received(:extract_all)
        release_baseline << true
        Timeout.timeout(5) { extraction_entered.pop }
        File.write(path, '# changed after the baseline')
        Timeout.timeout(5) { live_event.pop }
        release_extraction << true

        expect(Timeout.timeout(5) { thread.value }).to eq(:restart_required)
        expect(JSON.parse(File.read(File.join(output_dir, 'watch_pending.json')))).to include(path)
      ensure
        release_baseline << true if release_baseline
        release_extraction << true if release_extraction
        daemon&.stop
        thread&.join(5)
      end
    end

    it 'propagates a baseline failure without waiting or extracting' do
      touch('Gemfile.lock')
      polling = Woods::Watch::PollingWatcher.new(root: root)
      allow(polling).to receive(:primed_now?).and_raise(Errno::EACCES)
      daemon = build(watcher: polling, catch_up: true)

      expect { Timeout.timeout(5) { daemon.run } }.to raise_error(Errno::EACCES)
      expect(extractor).not_to have_received(:extract_all)
    end

    it 'bounds a backend that never signals readiness' do
      stub_const('Woods::Watch::Daemon::WATCHER_STARTUP_TIMEOUT', 0.02)
      stub_const('Woods::Watch::Daemon::HEARTBEAT_SHUTDOWN_TIMEOUT', 0.02)
      polling = Woods::Watch::PollingWatcher.new(root: root)
      allow(polling).to receive(:primed_now?) { sleep(10) }

      expect { Timeout.timeout(1) { build(watcher: polling).run } }
        .to raise_error(Woods::Watch::WatcherError, /startup timeout/)
    end
  end

  describe 'catch-up ordering versus the watcher' do
    # Signals when #start is invoked and hands the captured on_change block
    # back to the example, then blocks — like a real watcher's event loop —
    # until #stop flips the flag.
    class LiveWatcher # rubocop:disable Lint/ConstantDefinitionInBlock
      attr_reader :on_change

      def initialize
        @started = Queue.new
        @stopped = false
      end

      def start(&on_change)
        @on_change = on_change
        @started << true
        sleep(0.02) until @stopped
      end

      def stop
        @stopped = true
      end

      # Bounded so a daemon that never starts the watcher at all (the bug
      # this spec proves against) fails this example with a clear timeout
      # instead of hanging the suite.
      def wait_until_started(timeout: 5)
        Timeout.timeout(timeout) { @started.pop }
      end
    end

    it 'establishes startup obligations before a live callback can extract' do
      touch('Gemfile.lock')
      touch('config/locales/en.yml')
      live_watcher = LiveWatcher.new
      daemon = build(watcher: live_watcher, catch_up: true)
      allow(daemon).to receive(:catch_up).and_wrap_original do |original|
        live_watcher.wait_until_started
        live_watcher.on_change.call([File.join(root, 'config/locales/en.yml')])
        expect(extractor).not_to have_received(:extract_changed)
        original.call
      end
      allow(extractor).to receive(:extract_all) do
        daemon.stop
        publish_generation('full')
        {}
      end

      expect(daemon.run).to eq(:stopped)
      expect(extractor).to have_received(:extract_all).once
      expect(extractor).not_to have_received(:extract_changed)
    ensure
      daemon&.stop
    end

    it 'restarts for a live edit of the same initializer during full catch-up' do
      path = touch('config/initializers/boot.rb')
      live_watcher = LiveWatcher.new
      entered = Queue.new
      release = Queue.new
      allow(extractor).to receive(:extract_all) do
        entered << true
        release.pop
        publish_generation('full')
        {}
      end
      daemon = build(watcher: live_watcher, catch_up: true)
      run_thread = Thread.new { daemon.run }
      live_watcher.wait_until_started
      Timeout.timeout(5) { entered.pop }
      File.write(File.join(root, path), '# edited while catch-up runs')
      live_watcher.on_change.call([File.join(root, path)])
      release << true

      expect(Timeout.timeout(5) { run_thread.value }).to eq(:restart_required)
      pending = JSON.parse(File.read(File.join(output_dir, 'watch_pending.json')))
      expect(pending).to include(File.join(root, path))
      # The predecessor's publication is newer than the edit, but the pending
      # obligation makes the next fresh boot reconcile it anyway.
      allow(extractor).to receive(:extract_all) { publish_generation('full') && {} }
      expect(build(watcher: FakeWatcher.new, catch_up: true).run).to eq(:stopped)
      expect(extractor).to have_received(:extract_all).twice
    ensure
      allow(extractor).to receive(:extract_all) { publish_generation('full') && {} }
      release << true if release
      daemon&.stop
      run_thread&.join(5)
    end

    it 'processes a path the watcher delivers while catch-up is still running' do
      publish_generation('full')
      touch('app/services/predates_daemon.rb')
      live_watcher = LiveWatcher.new
      catch_up_entered = Queue.new
      release_catch_up = Queue.new
      second_cycle_done = Queue.new
      call_count = 0

      allow(extractor).to receive(:extract_changed) do |paths|
        call_count += 1
        if call_count == 1
          catch_up_entered << true
          release_catch_up.pop
        end
        publish_generation('incremental')
        second_cycle_done << true if call_count == 2
        paths
      end

      daemon = build(watcher: live_watcher, catch_up: true)
      run_thread = Thread.new { daemon.run }

      # Proves the watcher was started ahead of catch_up (the fix), not only
      # after it returns (the bug): under the bug #start is never called
      # until catch_up's blocked extraction unblocks, which nothing does
      # until after this returns — so the bug reproduces as a timeout here.
      live_watcher.wait_until_started
      Timeout.timeout(5) { catch_up_entered.pop }

      live_path = touch('app/services/live_during_catchup.rb')
      # Stands in for the watcher's own thread delivering a real event while
      # catch_up's extraction is still in flight.
      live_watcher.on_change.call([File.join(root, live_path)])

      release_catch_up << true
      # Wait for the drain loop to actually pick up the live path before
      # stopping — #stop's @stop_reason is checked at the top of the same
      # loop, so stopping any earlier races it out from under the assertion
      # rather than exercising the daemon's own carry-forward behaviour.
      Timeout.timeout(5) { second_cycle_done.pop }
      daemon.stop
      raise 'daemon did not stop' unless run_thread.join(5)

      expect(extractor).to have_received(:extract_changed)
        .with(array_including(a_string_ending_with('live_during_catchup.rb')))
    end
  end

  # The debounce is only worth having if events landing inside the window join
  # the cycle rather than queueing behind it.
  describe 'debounce coalescing' do
    it 'folds events that arrive during the settle window into one cycle' do
      first = touch('app/services/saved.rb')
      second = touch('app/services/formatted.rb')

      daemon = build(debounce: 0.2)
      # Stand in for the formatter's write landing mid-window. The real path is
      # the watcher thread calling #enqueue while the drain loop sleeps in
      # #settle; what matters is that the cycle after the window picks it up
      # instead of leaving it for a second cycle.
      allow(daemon).to receive(:settle) { daemon.send(:enqueue, [second]) }

      daemon.send(:enqueue, [first])
      daemon.send(:drain)

      expect(extractor).to have_received(:extract_changed).once do |paths|
        expect(paths).to contain_exactly(
          a_string_ending_with('app/services/saved.rb'),
          a_string_ending_with('app/services/formatted.rb')
        )
      end
    end

    it 'counts only actionable paths towards the storm threshold' do
      paths = Array.new(6) { |i| touch("notes/note_#{i}.md") } + [touch('app/models/user.rb')]

      result = build(full_extraction_threshold: 3).process(paths)

      # Six markdown files plus one model is a one-model change.
      expect(result[:action]).to eq(:incremental)
      expect(extractor).not_to have_received(:extract_all)
    end
  end

  # `listen` delivers callbacks from its own thread pool, so two batches can
  # race into `drain`. The guard has to be an atomic test-and-set — a plain
  # boolean is check-then-act, and both threads can read false before either
  # writes true.
  describe 'drain concurrency' do
    it 'never runs two cycles at once and loses nothing when a drain is refused' do
      in_extraction = Queue.new
      release = Queue.new
      concurrent = { now: 0, max: 0 }
      tally = Mutex.new

      allow(extractor).to receive(:extract_changed) do |paths|
        tally.synchronize do
          concurrent[:now] += 1
          concurrent[:max] = [concurrent[:max], concurrent[:now]].max
        end
        in_extraction << true
        release.pop
        tally.synchronize { concurrent[:now] -= 1 }
        publish_generation('incremental')
        paths
      end

      daemon = build
      first = touch('app/services/one.rb')
      second = touch('app/services/two.rb')

      holder = Thread.new do
        daemon.send(:enqueue, [first])
        daemon.send(:drain)
      end
      in_extraction.pop # the first drain is mid-extraction, holding the guard

      racer = Thread.new do
        daemon.send(:enqueue, [second])
        daemon.send(:drain)
      end
      # The racing drain must return promptly — refused, not queued behind the
      # lock, and above all not running a second cycle in parallel.
      expect(racer.join(2)).not_to be_nil

      release << true
      # The holder's loop picks up the batch the refused drain enqueued.
      in_extraction.pop
      release << true
      expect(holder.join(2)).not_to be_nil

      expect(concurrent[:max]).to eq(1)
      expect(extractor).to have_received(:extract_changed).twice
    end
  end

  # A host callback that forks on the thread running #run leaves a child that
  # unwinds the same run: its cycle publishes status, and its shutdown
  # persists pending paths, publishes `stopped` and releases the claim. The
  # extractor during start-up catch-up is such a callback. Every one of those
  # writes belongs to the process that claimed the index.
  describe 'a child forked on the thread running #run', if: Process.respond_to?(:fork) do
    let(:lock) do
      instance_double(Woods::Coordination::PipelineLock, acquire: true, release: true, touch: true, stale_timeout: 600)
    end

    def claim_file
      File.join(output_dir, described_class::CLAIM_FILENAME)
    end

    def pending_file
      File.join(output_dir, 'watch_pending.json')
    end

    # Forks inside the catch-up extraction. The parent records what the
    # child left behind and then publishes; the child does what +in_child+
    # says and then unwinds the rest of the run on its own.
    def fork_during_catch_up(in_child, &parent)
      hook = lambda do
        child = fork
        next in_child.call if child.nil?

        Process.wait(child)
        parent.call
        publish_generation('incremental') && ['Thing']
      end
      allow(extractor).to receive(:extract_changed) { hook.call }
      allow(extractor).to receive(:extract_all) { hook.call && {} }
    end

    def run_once_in_parent(daemon)
      parent = Process.pid
      daemon.run
    ensure
      exit!(0) unless Process.pid == parent
    end

    { 'returns normally' => :return, 'raises' => :raise, 'calls exit!' => :exit! }.each do |exit_kind, mode|
      it "leaves the claim, status and pending paths to the parent when the child #{exit_kind}" do
        touch('config/locales/en.yml')
        seen = {}
        leave = lambda do
          exit!(0) if mode == :exit!
          raise 'the child failed' if mode == :raise

          ['Thing']
        end
        fork_during_catch_up(leave) do
          seen.merge!(claim: File.exist?(claim_file), state: status['state'], pid: status['pid'],
                      pending: File.exist?(pending_file))
        end

        result = run_once_in_parent(build(watcher: FakeWatcher.new, lock: lock, catch_up: true,
                                          conservative_claims: true))

        expect(seen).to eq(claim: true, state: 'running', pid: Process.pid, pending: false)
        expect(result).to eq(:stopped)
        expect(File.exist?(claim_file)).to be(false)
        expect(status).to include('state' => 'stopped', 'pid' => Process.pid)
        expect(JSON.parse(File.read(pending_file))).to eq([])
      end
    end

    it 'does not let the child believe it owns the claim, and a daemon there stands down' do
      touch('config/locales/en.yml')
      daemon = build(watcher: FakeWatcher.new, lock: lock, catch_up: true, conservative_claims: true)
      reader, writer = IO.pipe
      report = lambda do
        writer.write(JSON.generate(owns_claim: daemon.send(:own_claim?),
                                   second_daemon: build(watcher: FakeWatcher.new, conservative_claims: true).run))
        exit!(0)
      end
      seen = nil
      fork_during_catch_up(report) do
        writer.close
        seen = JSON.parse(reader.read)
      end

      run_once_in_parent(daemon)

      expect(seen).to eq('owns_claim' => false, 'second_daemon' => 'already_running')
    end
  end

  # Carried paths survived within a run but were dropped at shutdown, and the
  # mtime watermark does not cover them: if another writer bumps the generation
  # after the daemon carried a path forward, the watermark is newer than that
  # file and catch-up skips it — lost for good, with the status saying running.
  describe 'pending paths across a restart' do
    let(:fake_watcher) { FakeWatcher.new }

    def pending_file
      File.join(output_dir, 'watch_pending.json')
    end

    it 'persists what a degraded cycle carried forward' do
      touch('config/locales/en.yml')
      allow(extractor).to receive(:extract_changed).and_raise(StandardError, 'boom')
      daemon = build(watcher: fake_watcher)
      fake_watcher.queue(['config/locales/en.yml'])

      daemon.run

      expect(JSON.parse(File.read(pending_file)))
        .to include(a_string_ending_with('config/locales/en.yml'))
    end

    it 'replays them at the next startup even when the watermark has moved past' do
      relative = touch('config/locales/en.yml')
      File.write(pending_file, JSON.generate([File.join(root, relative)]))
      # A later writer bumped the generation, so the watermark is newer than the
      # carried file and the mtime scan alone would find nothing.
      sleep 0.01
      publish_generation('full')

      build(watcher: fake_watcher, catch_up: true).run

      expect(extractor).to have_received(:extract_changed) do |paths|
        expect(paths).to include(a_string_ending_with('config/locales/en.yml'))
      end
    end

    it 'clears the file once the work lands' do
      touch('config/locales/en.yml')
      build(watcher: fake_watcher).run

      expect(JSON.parse(File.read(pending_file))).to be_empty
    end

    # Thread#kill bypasses rescue blocks, so a batch #process already drained
    # from @pending (the popped-but-not-yet-carried-forward window) evaporated
    # if the thread running it was killed mid-cycle — persist_pending then had
    # nothing left to write and clobbered the durable file with []. #process
    # now guards the drained batch with its own ensure, independent of what
    # killed the thread running it.
    #
    # The kill goes through the daemon's own stop path, never a kill and join
    # written here: Thread#kill only schedules that ensure, so a join in the
    # example would supply the wait the daemon itself has to make.
    it 'survives the thread that drained it being killed mid-cycle' do
      stub_const('Woods::Watch::Daemon::HEARTBEAT_SHUTDOWN_TIMEOUT', 0.05)
      entered = Queue.new
      release = Queue.new
      allow(extractor).to receive(:extract_changed) do |paths|
        entered << true
        release.pop
        paths
      end

      relative = touch('config/locales/en.yml')
      daemon = build

      worker = Thread.new { daemon.send(:process, [relative]) }
      Timeout.timeout(5) { entered.pop } # wait until the batch is mid-extraction

      daemon.send(:stop_retry, worker)
      daemon.send(:persist_pending)

      expect(JSON.parse(File.read(pending_file)))
        .to include(a_string_ending_with('config/locales/en.yml'))
    end

    it 'persists paths recovered by watcher cleanup after a forced stop' do
      relative = touch('config/locales/en.yml')
      daemon = build
      worker = double('watcher thread')
      # A timed join expires while extraction is blocked. Killing the thread
      # schedules its ensure; only joining again guarantees recovery completed.
      allow(worker).to receive(:join).with(described_class::HEARTBEAT_SHUTDOWN_TIMEOUT).and_return(nil)
      allow(worker).to receive(:kill).and_return(worker)
      allow(worker).to receive(:join).with(no_args) do
        daemon.send(:carry_forward, Woods::ChangeSet.new(paths: [relative], root: root))
        worker
      end

      daemon.send(:shut_down, nil, worker)

      expect(JSON.parse(File.read(pending_file)))
        .to include(File.join(root, relative))
    end

    it 'persists paths recovered by retry cleanup after a forced stop, before releasing the claim' do
      relative = touch('config/locales/en.yml')
      daemon = build
      steps = []
      retry_thread = double('retry thread')
      allow(retry_thread).to receive(:join).with(described_class::HEARTBEAT_SHUTDOWN_TIMEOUT).and_return(nil)
      allow(retry_thread).to receive(:kill).and_return(retry_thread)
      allow(retry_thread).to receive(:join).with(no_args) do
        daemon.send(:carry_forward, Woods::ChangeSet.new(paths: [relative], root: root))
        steps << :retry_cleanup
        retry_thread
      end
      %i[persist_pending release_claim].each do |step|
        allow(daemon).to receive(step).and_wrap_original do |original|
          steps << step
          original.call
        end
      end
      daemon.instance_variable_set(:@retry_thread, retry_thread)

      daemon.send(:shut_down, nil, nil)

      expect(steps).to eq(%i[retry_cleanup persist_pending release_claim])
      expect(JSON.parse(File.read(pending_file)))
        .to include(File.join(root, relative))
    end

    # The whole loop: a cycle contends for the writer lock and carries its
    # path, the heartbeat retries it, and the daemon is stopped while that
    # retried extraction is still running. Nothing here kills or joins a
    # thread itself; the extraction never returns, so only the daemon's own
    # shutdown can end it.
    def stop_during_retry(relative)
      extracting = Queue.new
      live_watcher = LiveWatcher.new
      daemon = daemon_with_endless_retry(live_watcher, extracting)

      runner = Thread.new { daemon.run }
      live_watcher.wait_until_started
      live_watcher.on_change.call([File.join(root, relative)])
      worker = Timeout.timeout(5) { extracting.pop }
      expect(worker).to equal(daemon.instance_variable_get(:@retry_thread))

      daemon.stop
      expect(Timeout.timeout(5) { runner.value }).to eq(:stopped)
    ensure
      daemon&.stop
      worker&.kill
    end

    # The first acquire contends, so the cycle carries its path; the
    # heartbeat's retry then takes the lock and extracts until killed.
    # +extracting+ receives the thread running that extraction.
    def daemon_with_endless_retry(watcher, extracting)
      stub_const('Woods::Watch::Daemon::HEARTBEAT_SHUTDOWN_TIMEOUT', 0.05)
      blocking = instance_spy('Woods::Extractor')
      allow(blocking).to receive(:extract_changed) do
        extracting << Thread.current
        sleep
      end
      lock = instance_double(Woods::Coordination::PipelineLock, release: true, touch: true, stale_timeout: 600)
      allow(lock).to receive(:acquire).and_return(false, true)
      build(watcher: watcher, lock: lock, extractor_factory: -> { blocking }).tap do |daemon|
        allow(daemon).to receive(:heartbeat_tick).and_return(0.01)
      end
    end

    it 'keeps the path of a retried extraction the stop interrupted' do
      relative = touch('config/locales/en.yml')

      stop_during_retry(relative)

      expect(JSON.parse(File.read(pending_file))).to eq([File.join(root, relative)])
    end

    # The interrupted state that matters: the contending writer published
    # after the save, so the published source manifest already records the
    # file's current digest and start-up catch-up reads it as unchanged. The
    # pending file is the only record that the edit was never extracted.
    it 'extracts that path at the next startup even when its digest matches the published index' do
      relative = touch('config/locales/en.yml')
      publish_generation('full')
      expect(build.send(:catch_up_scan).paths).not_to include(File.join(root, relative))

      stop_during_retry(relative)
      build(watcher: FakeWatcher.new, catch_up: true).run

      expect(extractor).to have_received(:extract_changed) do |paths|
        expect(paths).to include(File.join(root, relative))
      end
    end
  end

  # PipelineLock stops two daemons interleaving writes; nothing stopped them
  # both existing, doubling the extraction work and making one status file
  # answer for two processes.
  describe 'a second daemon on one index' do
    it 'stands down for a trusted foreign daemon even when its pid equals this process (#321)' do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with('WOODS_WATCH_TRUST_FOREIGN_HOST').and_return('1')
      status = Woods::Watch::Status.new(output_dir: output_dir)
      status.write(state: :running, host: 'another-container', pid: Process.pid)
      original_bytes = File.binread(status.path)

      expect(build.run).to eq(:already_running)
      expect(File.binread(status.path)).to eq(original_bytes)
    end

    it 'stands down when another live daemon holds the index' do
      allow_any_instance_of(Woods::Watch::Status).to receive(:alive?).and_return(true)
      allow_any_instance_of(Woods::Watch::Status)
        .to receive(:read).and_return({ 'state' => 'running', 'pid' => Process.pid + 100_000 })

      expect(build.run).to eq(:already_running)
    end

    it 'starts anyway when WOODS_IGNORE_WATCH is set' do
      allow_any_instance_of(Woods::Watch::Status).to receive(:alive?).and_return(true)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with('WOODS_IGNORE_WATCH').and_return('1')

      daemon = build(idle_timeout: 0.01)
      expect(daemon.run).not_to eq(:already_running)
    end

    # A crashed predecessor must not lock the index out — alive? requires the
    # recorded pid to still exist, so an ordinary start is unaffected.
    it 'starts when no daemon is recorded' do
      daemon = build(idle_timeout: 0.01)
      expect(daemon.run).not_to eq(:already_running)
    end

    # Standing down must leave no trace. #run's ensure used to fire on the
    # early return too, so the daemon that correctly refused to start still
    # persisted an empty pending file over the live daemon's carried paths and
    # published `stopped` under its own pid over the live `running` record —
    # read as dead for up to HEARTBEAT_INTERVAL, long enough for a
    # `watch_status || start` hook to boot a third daemon and for
    # `woods:incremental` to stop standing down.
    it 'leaves the live daemon record and its carried paths untouched when standing down' do
      status_path = File.join(output_dir, Woods::Watch::Status::FILENAME)
      pending_path = File.join(output_dir, 'watch_pending.json')
      # A real record for a live foreign daemon: the parent process is alive by
      # definition, on this host, and not this pid.
      Woods::AtomicFile.write(status_path, JSON.generate(
                                             'state' => 'running', 'reason' => nil, 'generation' => 3,
                                             'pid' => Process.ppid,
                                             'host' => Woods::Watch::Status.host_identity,
                                             'updated_at' => Time.now.utc.iso8601
                                           ))
      Woods::AtomicFile.write(pending_path,
                              JSON.generate([File.join(root, 'app/models/carried.rb')]))
      status_before = File.binread(status_path)
      pending_before = File.binread(pending_path)

      expect(build.run).to eq(:already_running)

      expect(File.binread(status_path)).to eq(status_before)
      expect(File.binread(pending_path)).to eq(pending_before)
    end
  end

  # another_daemon_alive? reads Status, which nothing has published to yet
  # the FIRST time two daemons start concurrently — so the check alone lets
  # both pass and both publish `running`. Startup must claim the index
  # atomically, not just check-then-publish.
  describe 'startup claim atomicity (verified P1 TOCTOU fix)' do
    def build_racer(**overrides)
      described_class.new(
        output_dir: output_dir, root: root, extractor_factory: -> { extractor },
        reloader: reloader, debounce: 0, catch_up: false, idle_timeout: 0.05, **overrides
      )
    end

    it 'lets exactly one of two daemons racing startup win; the loser reports :already_running' do
      results = Queue.new

      threads = Array.new(2) do
        Thread.new { results << Timeout.timeout(10) { build_racer.run } }
      end
      threads.each_with_index do |thread, i|
        raise "racer thread #{i} did not finish" unless thread.join(10)
      end

      outcomes = Array.new(2) { results.pop(true) }
      expect(outcomes.count(:already_running)).to eq(1)
      expect(outcomes - [:already_running]).to eq([:idle])
    end

    it 'does not block a fresh daemon behind a stale claim left by a dead pid' do
      FileUtils.mkdir_p(output_dir)
      dead_pid = Process.spawn('true')
      Process.wait(dead_pid)
      claim_path = File.join(output_dir, Woods::Watch::Daemon::CLAIM_FILENAME)
      File.write(claim_path, JSON.generate(pid: dead_pid, host: Woods::Watch::Status.host_identity))

      reason = Timeout.timeout(10) { build_racer.run }

      expect(reason).not_to eq(:already_running)
    end

    # A killed watcher that nothing reaps stays a zombie, and signal 0 still
    # finds it. Its status record and claim must not keep a new watcher out
    # (#993).
    it 'does not stand down for a zombie predecessor recorded in the status and claim files',
       if: RUBY_PLATFORM.include?('linux') && Process.respond_to?(:fork) do
      FileUtils.mkdir_p(output_dir)
      zombie = fork { exit!(0) }
      begin
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
        until File.read("/proc/#{zombie}/status")[/^State:\s*(\S)/, 1] == 'Z'
          raise 'child never became a zombie' if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

          sleep 0.01
        end
        Woods::Watch::Status.new(output_dir: output_dir).write(state: :running, pid: zombie)
        claim_path = File.join(output_dir, Woods::Watch::Daemon::CLAIM_FILENAME)
        File.write(claim_path, JSON.generate(pid: zombie, host: Woods::Watch::Status.host_identity))

        reason = Timeout.timeout(10) { build_racer.run }

        expect(reason).not_to eq(:already_running)
      ensure
        Process.wait(zombie)
      end
    end

    it 'reads a claim with a multibyte host under a US-ASCII default external encoding' do
      FileUtils.mkdir_p(output_dir)
      claim_path = File.join(output_dir, Woods::Watch::Daemon::CLAIM_FILENAME)
      File.write(claim_path, JSON.generate(pid: Process.pid, host: 'ledger-café'))

      reason = with_posix_default_external { Timeout.timeout(10) { build_racer.run } }

      expect(reason).not_to eq(:already_running)
    end

    # A pid is only meaningful inside the namespace that issued it — the same
    # reasoning {Status#alive?} already applies to the status file. Without
    # mirroring it here, a dead container daemon's claim (container pid 47)
    # reads as live forever to a host-side daemon, because host pid 47 almost
    # always exists too.
    it 'does not trust a cross-host claim on pid evidence alone, even when the pid is locally alive' do
      FileUtils.mkdir_p(output_dir)
      claim_path = File.join(output_dir, Woods::Watch::Daemon::CLAIM_FILENAME)
      File.write(claim_path, JSON.generate(pid: Process.pid, host: 'a-different-namespace'))

      reason = Timeout.timeout(10) { build_racer.run }

      expect(reason).not_to eq(:already_running)
    end

    # A restarted container keeps its hostname, and its processes start from
    # the same pid sequence, so the claim a killed watcher left behind can
    # name the pid of the watcher now starting. That pid is alive because it
    # is this process; no other live daemon can hold such a claim.
    describe 'a claim recorded under this process own pid' do
      let(:claim_path) { File.join(output_dir, Woods::Watch::Daemon::CLAIM_FILENAME) }
      let(:host) { Woods::Watch::Status.host_identity }

      def write_claim(**fields)
        FileUtils.mkdir_p(output_dir)
        File.write(claim_path, JSON.generate(fields))
        File.binread(claim_path)
      end

      def managed_claim(pid:, host:)
        File.write("#{claim_path}.lease", "#{'e' * 32}\n")
        write_claim(pid: pid, host: host, token: 'c' * 64, lease_version: 2, lease_id: 'e' * 32)
      end

      it 'reclaims it on the same host and runs' do
        write_claim(pid: Process.pid, host: host)

        expect(Timeout.timeout(10) { build_racer.run }).to eq(:idle)
      end

      it 'reclaims it on the same host under managed ownership' do
        stale = managed_claim(pid: Process.pid, host: host)
        daemon = build(conservative_claims: true)

        expect(daemon.send(:claim_startup?)).to be true
        expect(File.binread(claim_path)).not_to eq(stale)
      ensure
        daemon&.send(:release_claim)
      end

      it 'leaves a foreign-host claim to the foreign-host rule under managed ownership' do
        bytes = managed_claim(pid: Process.pid, host: 'another-container')

        expect(build(conservative_claims: true).send(:claim_startup?)).to be false
        expect(File.binread(claim_path)).to eq(bytes)
      end

      it 'still refuses a claim held by another live pid on the same host' do
        bytes = write_claim(pid: Process.ppid, host: host)

        expect(Timeout.timeout(10) { build_racer.run }).to eq(:already_running)
        expect(File.binread(claim_path)).to eq(bytes)
      end

      it 'still refuses a second daemon in a process whose first daemon holds the claim' do
        first = build_racer
        expect(first.send(:claim_startup?)).to be true
        held = File.binread(claim_path)

        expect(Timeout.timeout(10) { build_racer.run }).to eq(:already_running)
        expect(first.send(:claim_startup?)).to be false
        expect(File.binread(claim_path)).to eq(held)
      ensure
        first&.send(:release_claim)
      end

      it 'reclaims it again once the daemon in this process has released the claim' do
        first = build_racer
        first.send(:claim_startup?)
        first.send(:release_claim)
        write_claim(pid: Process.pid, host: host)

        expect(Timeout.timeout(10) { build_racer.run }).to eq(:idle)
      end
    end

    it 'preserves WOODS_IGNORE_WATCH even when a live claim is already on disk' do
      FileUtils.mkdir_p(output_dir)
      claim_path = File.join(output_dir, Woods::Watch::Daemon::CLAIM_FILENAME)
      File.write(claim_path, JSON.generate(pid: Process.pid, host: Woods::Watch::Status.host_identity))
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with('WOODS_IGNORE_WATCH').and_return('1')

      reason = Timeout.timeout(10) { build_racer.run }

      expect(reason).not_to eq(:already_running)
    end

    # `tmp_path` is assigned only after `mkdir_p` succeeds, so a raise from
    # `mkdir_p` itself used to leave `ensure`'s `FileUtils.rm_f(tmp_path)`
    # running against `nil` — a TypeError that replaced whatever `mkdir_p`
    # actually raised.
    it 'does not mask a create_claim mkdir failure with an unrelated TypeError' do
      allow(FileUtils).to receive(:mkdir_p).and_raise(Errno::EACCES, 'denied')

      expect { build.send(:create_claim) }.to raise_error(Errno::EACCES)
    end

    # Two starters can both read the same dead-pid claim and both judge it
    # stale before either deletes it. Without a re-check immediately before
    # the delete, the second starter's `rm_f` can remove the claim the first
    # starter already replaced with its own live one.
    # The reclaim-then-create loop runs under an exclusive flock on a
    # sidecar file, so two starters cannot interleave a staleness check
    # with each other's delete and create.
    it 'holds the claim lock for the whole reclaim-and-create loop' do
      daemon = build
      lock_path = "#{File.join(output_dir, Woods::Watch::Daemon::CLAIM_FILENAME)}.lock"
      locked_during_create = nil
      allow(daemon).to receive(:create_claim) do
        File.open(lock_path, File::RDWR | File::CREAT) do |probe|
          locked_during_create = (probe.flock(File::LOCK_EX | File::LOCK_NB) == false)
        end
        true
      end

      expect(daemon.send(:claim_startup?)).to be true
      expect(locked_during_create).to be true

      File.open(lock_path, File::RDWR) do |after|
        expect(after.flock(File::LOCK_EX | File::LOCK_NB)).to eq(0)
      end
    end

    it 'warns and still claims when the filesystem refuses the claim lock' do
      logger = instance_double(Logger, info: nil, warn: nil, error: nil, debug: nil)
      daemon = build(logger: logger)
      allow_any_instance_of(File).to receive(:flock).and_raise(Errno::ENOTSUP)

      expect(daemon.send(:claim_startup?)).to be true
      expect(logger).to have_received(:warn).with(/claim lock unavailable/)
    end

    it 'does not delete a claim that was replaced between the staleness check and the delete' do
      FileUtils.mkdir_p(output_dir)
      dead_pid = Process.spawn('true')
      Process.wait(dead_pid)
      claim_path = File.join(output_dir, Woods::Watch::Daemon::CLAIM_FILENAME)
      File.write(claim_path, JSON.generate(pid: dead_pid, host: Woods::Watch::Status.host_identity))

      daemon = build
      raced = false
      winner_content = JSON.generate(pid: Process.pid, host: Woods::Watch::Status.host_identity)
      allow(Woods::IndexFile).to receive(:binread).and_wrap_original do |original, root, relative|
        result = original.call(root, relative)
        if File.join(root, relative) == claim_path && !raced
          raced = true
          # Simulate a second starter's create_claim winning the race right
          # after we've read (and judged stale) the original claim.
          FileUtils.rm_f(claim_path)
          File.write(claim_path, winner_content)
        end
        result
      end

      expect(daemon.send(:reclaim_if_stale)).to be false
      expect(File.read(claim_path)).to eq(winner_content)
    end

    # `File.link` raises EPERM/ENOTSUP (rather than the documented EEXIST)
    # on filesystems that don't support hard links at all — some bind
    # mounts and network shares. Without a fallback, the daemon can never
    # start on those filesystems even with no competing claim.
    it 'falls back to an exclusive create when the filesystem rejects File.link' do
      allow(File).to receive(:link).and_raise(Errno::EPERM, 'Operation not permitted')

      daemon = build
      expect(daemon.send(:create_claim)).to be true

      claim_path = File.join(output_dir, Woods::Watch::Daemon::CLAIM_FILENAME)
      recorded = JSON.parse(File.read(claim_path))
      expect(recorded['pid']).to eq(Process.pid)
    end

    it 'still refuses a second claim after the File.link fallback (EEXIST from the exclusive create)' do
      allow(File).to receive(:link).and_raise(Errno::ENOTSUP, 'Operation not supported')

      first = build
      expect(first.send(:create_claim)).to be true

      second = build
      expect(second.send(:create_claim)).to be false
    end

    # INF-11. `release_claim` rm_f'd unconditionally whenever @claimed was
    # set, so a daemon whose claim had been replaced (by the no-hardlink
    # fallback's torn-read window, or any future reclaim bug) deleted its
    # *successor's* live claim at shutdown, letting a third starter in while
    # the successor was still running. `PipelineLock#release` and
    # `reclaim_if_stale` both verify before deleting; this was the gap.
    describe 'releasing a claim' do
      let(:claim_path) { File.join(output_dir, Woods::Watch::Daemon::CLAIM_FILENAME) }

      it 'removes its own claim' do
        daemon = build
        daemon.send(:create_claim)

        daemon.send(:release_claim)

        expect(File.exist?(claim_path)).to be false
      end

      it 'leaves a claim another process replaced ours with' do
        daemon = build
        daemon.send(:create_claim)
        successor = JSON.generate(pid: Process.pid + 1, host: Woods::Watch::Status.host_identity)
        File.write(claim_path, successor)

        daemon.send(:release_claim)

        expect(File.read(claim_path)).to eq(successor)
      end

      it 'leaves a claim recorded on a different host' do
        daemon = build
        daemon.send(:create_claim)
        foreign = JSON.generate(pid: Process.pid, host: 'some-other-container')
        File.write(claim_path, foreign)

        daemon.send(:release_claim)

        expect(File.read(claim_path)).to eq(foreign)
      end

      it 'removes an unparseable claim rather than leaking it' do
        daemon = build
        daemon.send(:create_claim)
        File.write(claim_path, 'torn{')

        daemon.send(:release_claim)

        expect(File.exist?(claim_path)).to be false
      end

      it 'is a no-op when this daemon never claimed' do
        File.write(claim_path, JSON.generate(pid: Process.pid, host: Woods::Watch::Status.host_identity))

        build.send(:release_claim)

        expect(File.exist?(claim_path)).to be true
      end
    end
  end

  # Every cycle writes generation.json and status.json, so watching the output
  # directory means each cycle manufactures the events that trigger the next.
  describe 'the output directory' do
    it 'is ignored when it sits inside the watched tree' do
      inside = File.join(root, '.woods')
      FileUtils.mkdir_p(inside)
      daemon = described_class.new(
        output_dir: inside, root: root, extractor_factory: -> { extractor },
        reloader: reloader, debounce: 0, catch_up: false
      )

      expect(daemon.send(:ignored_directories)).to include('.woods')
    end

    it 'is left alone when it sits outside the watched tree' do
      expect(build.send(:ignored_directories))
        .to eq(Woods::Watch::Watcher::DEFAULT_IGNORED_DIRECTORIES)
    end
  end

  # start_watching's polling fallback reassigns @watcher mid-run (daemon.rb
  # ~565-574). A local `watcher` variable captured before the fallback goes
  # stale — the heartbeat's idle-stop kept acting on the discarded pre-fallback
  # watcher instead of the one actually running, so an idle daemon that fell
  # back to polling never actually stopped.
  describe 'watcher fallback keeps @watcher current' do
    # Raises on #start every time, forcing start_watching's fallback path.
    class RaisingWatcher # rubocop:disable Lint/ConstantDefinitionInBlock
      def start(&_on_change)
        raise Woods::Watch::WatcherError, 'inotify exhausted'
      end

      def stop; end
    end

    # Blocks in #start (like a real watcher's event loop) until #stop flips
    # the flag — the same shape as the FakeWatcher/idle_watcher fixtures
    # elsewhere in this file.
    class BlockingWatcher # rubocop:disable Lint/ConstantDefinitionInBlock
      attr_reader :stop_count

      def initialize
        @stopped = false
        @stop_count = 0
      end

      def start(&_on_change)
        sleep(0.02) until @stopped
      end

      def stop
        @stop_count += 1
        @stopped = true
      end
    end

    it 'stops the fallback watcher on idle, not the watcher captured before the fallback' do
      initial_watcher = RaisingWatcher.new
      fallback_watcher = BlockingWatcher.new
      allow(Woods::Watch::Watcher).to receive(:build).and_return(fallback_watcher)

      daemon = build(watcher: initial_watcher, idle_timeout: 0.1)

      reason = Timeout.timeout(5) { daemon.run }

      expect(reason).to eq(:idle)
      # >= 1, not ==: shutdown's own `@watcher&.stop` runs unconditionally
      # after the heartbeat's idle-stop already called it once — a harmless
      # second call to an idempotent #stop. What matters is that it is the
      # fallback watcher receiving it at all, not the stale pre-fallback one.
      expect(fallback_watcher.stop_count).to be >= 1
    end

    # INF-1. The fallback is reached exactly when listen cannot start — the
    # large-tree case — and it rebuilt the watcher without `ignored:`, so the
    # output directory came back into scope. A WOODS_OUTPUT under the root but
    # outside DEFAULT_IGNORED_DIRECTORIES then makes every cycle manufacture
    # the events that trigger the next one: the loop ignored_directories
    # exists to break, re-armed on the polling path.
    it 'passes the ignore list, including the output dir, to the fallback watcher' do
      inside = File.join(root, '.woods')
      FileUtils.mkdir_p(inside)
      fallback_watcher = BlockingWatcher.new
      allow(Woods::Watch::Watcher).to receive(:build).and_return(fallback_watcher)

      daemon = described_class.new(
        output_dir: inside, root: root, extractor_factory: -> { extractor },
        reloader: reloader, debounce: 0, catch_up: false,
        watcher: RaisingWatcher.new, idle_timeout: 0.1, poll_interval: 2.5
      )

      Timeout.timeout(5) { daemon.run }

      expect(Woods::Watch::Watcher).to have_received(:build)
        .with(hash_including(ignored: array_including('.woods'), force_polling: true, poll_interval: 2.5))
    end
  end

  # A stop and a restart shared one @stop_reason with a plain write each, so
  # whichever landed last won; and a stop that arrived before @watcher existed
  # reached no watcher, so the one built afterwards ran with nothing to stop it.
  describe 'a stop is final' do
    let(:fake_watcher) { FakeWatcher.new }

    # Blocks in #start until #stop, like a real backend's event loop, and
    # counts how often it was started.
    class StopCountingWatcher # rubocop:disable Lint/ConstantDefinitionInBlock
      attr_reader :starts

      def initialize
        @stopped = false
        @starts = 0
      end

      def start(&_on_change)
        @starts += 1
        sleep(0.02) until @stopped
      end

      def stop
        @stopped = true
      end
    end

    it 'keeps a watcher built after the stop from starting' do
      built = StopCountingWatcher.new
      allow(Woods::Watch::Watcher).to receive(:build).and_return(built)
      daemon = build

      daemon.stop

      expect(Timeout.timeout(5) { daemon.run }).to eq(:stopped)
      expect(built.starts).to eq(0)
      expect(status['state']).to eq('stopped')
    end

    it 'reports a stop that lands mid-cycle even when the cycle then demands a restart' do
      policy = Woods::ReloadPolicy.new
      daemon = build(watcher: fake_watcher, policy: policy)
      allow(policy).to receive(:classify_all).and_wrap_original do |original, *args|
        daemon.stop
        original.call(*args)
      end
      fake_watcher.queue(['config/initializers/redis.rb'])

      expect(Timeout.timeout(5) { daemon.run }).to eq(:stopped)
      expect(status['reason']).to eq('stopped')
    end
  end

  describe 'interruptible heartbeat shutdown' do
    it 'wakes and exits promptly during a long heartbeat interval' do
      lock = instance_double(Woods::Coordination::PipelineLock, acquire: true, release: true, touch: true,
                                                                stale_timeout: 600)
      daemon = build(watcher: FakeWatcher.new, lock: lock)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect(daemon.run).to eq(:stopped)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(elapsed).to be < 1.0
    end

    it 'still restamps status and touches the lock on natural heartbeat ticks' do
      lock = instance_double(Woods::Coordination::PipelineLock, acquire: true, release: true, touch: true,
                                                                stale_timeout: 600)
      stub_const("#{described_class}::HEARTBEAT_INTERVAL", 0.05)

      touches = Queue.new
      allow(lock).to receive(:touch) do
        touches << true
        true
      end

      release = Queue.new
      watcher = double('BlockingWatcher')
      allow(watcher).to receive(:start) { release.pop }
      allow(watcher).to receive(:stop) { release << true }

      daemon = build(watcher: watcher, lock: lock)
      thread = Thread.new { daemon.run }

      begin
        Timeout.timeout(2) { touches.pop }
      ensure
        daemon.stop
        expect(Timeout.timeout(2) { thread.value }).to eq(:stopped)
      end
      expect(lock).to have_received(:touch).at_least(:once)
    end
  end

  describe Woods::Watch::Daemon::RailsReloader do
    subject(:rails_reloader) { described_class.new }

    let(:once_root) { File.join(root, 'app', 'once') }
    let(:owned) { File.join(once_root, 'setting.rb') }
    let(:config) { double('Config', autoload_once_paths: [once_root]) }

    def stub_rails(once_loader)
      autoloaders = double('Autoloaders', once: once_loader)
      stub_const('Rails', double('Rails', application: double('Application', config: config), autoloaders: autoloaders))
    end

    it 'asks the once loader for the path where cpath_expected_at exists' do
      loader = double('once loader')
      allow(loader).to receive(:cpath_expected_at) { |path| path == owned ? 'Setting' : nil }
      stub_rails(loader)

      expect(rails_reloader.once_owned?(owned)).to be(true)
      expect(rails_reloader.once_owned?(File.join(root, 'app/models/user.rb'))).to be(false)
    end

    it 'asks the once loader about the registered spelling of a resolved path' do
      physical = File.join(root, 'components/domain')
      FileUtils.mkdir_p(physical)
      FileUtils.mkdir_p(File.dirname(once_root))
      File.symlink(physical, once_root)
      loader = double('once loader', dirs: [once_root])
      allow(loader).to receive(:cpath_expected_at) { |path| path == owned ? 'Setting' : nil }
      stub_rails(loader)

      expect(rails_reloader.once_owned?(owned)).to be(true)
      expect(rails_reloader.once_owned?(File.join(physical, 'setting.rb'))).to be(true)
      expect(rails_reloader.once_owned?(File.join(physical, 'ignored.rb'))).to be(false)
      expect(rails_reloader.once_owned?("#{physical}_other/setting.rb")).to be(false)

      stub_rails(double('legacy loader'))
      expect(rails_reloader.once_owned?(File.join(physical, 'deleted.rb'))).to be(true)
    end

    it 'uses loader registrations for deleted files outside the configured once paths' do
      directory = File.join(root, 'domain')
      loader = double('once loader', dirs: [directory])
      allow(loader).to receive(:cpath_expected_at) do |path|
        raise Errno::ENOENT, 'missing file' if path.end_with?('deleted.rb')
      end
      stub_rails(loader)

      expect(rails_reloader.once_owned?(File.join(directory, 'deleted.rb'))).to be(true)
      expect(rails_reloader.once_owned?(File.join(directory, 'ignored.rb'))).to be(false)
      expect(rails_reloader.once_owned?(File.join(root, 'other/deleted.rb'))).to be(false)
    end

    it 'falls back to the configured once paths below Zeitwerk 2.6.2 or when the file is gone' do
      stub_rails(double('zeitwerk 2.2 loader'))
      expect(rails_reloader.once_owned?(owned)).to be(true)
      expect(rails_reloader.once_owned?(File.join(root, 'app/models/user.rb'))).to be(false)

      raising = double('once loader')
      allow(raising).to receive(:cpath_expected_at).and_raise(StandardError, 'does not exist')
      stub_rails(raising)
      expect(rails_reloader.once_owned?(owned)).to be(true)
    end

    it 'answers false without a booted application' do
      stub_const('Rails', double('Rails', application: nil))

      expect(rails_reloader.once_owned?(owned)).to be(false)
    end
  end
end
