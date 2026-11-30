# frozen_string_literal: true

require 'spec_helper'
require 'pathname'
require 'tmpdir'
require 'fileutils'
require 'active_support'
require 'active_support/notifications'
require 'active_support/core_ext/time'
require 'active_support/core_ext/enumerable'
require 'active_support/core_ext/object/blank'
require 'active_support/core_ext/string/inflections'
require 'woods'
require 'woods/extractor'

RSpec.describe Woods::Extractor, 'concurrent extraction' do
  let(:tmpdir) { Dir.mktmpdir('woods_test') }
  let(:rails_root) { Pathname.new(tmpdir) }
  let(:output_dir) { File.join(tmpdir, 'output') }
  let(:extractor) { described_class.new(output_dir: output_dir) }
  let(:fake_time) { Time.new(2026, 1, 1) }

  before do
    stub_const('Rails', double('Rails'))
    allow(Rails).to receive(:root).and_return(rails_root)
    allow(Rails).to receive(:logger).and_return(double('Logger').as_null_object)
    allow(Rails).to receive(:version).and_return('7.1.0')

    allow(Time).to receive(:current).and_return(fake_time)

    # Stub eager loading and git
    allow(extractor).to receive(:safe_eager_load!)
    allow(extractor).to receive(:git_available?).and_return(false)
  end

  after do
    FileUtils.rm_rf(tmpdir)
    Woods.configuration = Woods::Configuration.new
    Woods::ModelNameCache.reset!
  end

  # ── Configuration defaults ──────────────────────────────────────────

  describe 'concurrent_extraction config flag' do
    it 'defaults to false' do
      config = Woods::Configuration.new
      expect(config.concurrent_extraction).to be false
    end

    it 'can be set to true' do
      Woods.configure { |c| c.concurrent_extraction = true }
      expect(Woods.configuration.concurrent_extraction).to be true
    end
  end

  # ── Sequential vs Concurrent parity ─────────────────────────────────

  describe 'extraction parity' do
    let(:fake_units) do
      user = Woods::ExtractedUnit.new(
        identifier: 'User', type: :model, file_path: '/app/models/user.rb'
      )
      user.source_code = 'class User; end'

      auth = Woods::ExtractedUnit.new(
        identifier: 'AuthService', type: :service, file_path: '/app/services/auth.rb'
      )
      auth.source_code = 'class AuthService; end'

      { models: [user], services: [auth] }
    end

    before do
      Woods::Extractor::EXTRACTORS.each do |type, klass|
        # The packages extractor also answers #package_roots, called after
        # Phase 1 alongside the #extract_all every other extractor needs here.
        stubs = { extract_all: fake_units.fetch(type, []) }
        stubs[:package_roots] = [] if klass == Woods::Extractors::PackageExtractor
        extractor_double = instance_double(klass, **stubs)
        allow(klass).to receive(:new).and_return(extractor_double)
      end

      allow(Woods::ModelNameCache).to receive(:model_names).and_return([])
      allow(Woods::ModelNameCache).to receive(:model_names_regex).and_return(/(?!)/)
    end

    it 'produces the same unit identifiers in both modes' do
      # Sequential
      Woods.configure { |c| c.concurrent_extraction = false }
      sequential_results = extractor.extract_all
      sequential_ids = sequential_results.values.flatten.map(&:identifier).sort

      # Reset for concurrent run
      concurrent_extractor = described_class.new(output_dir: File.join(tmpdir, 'output_concurrent'))
      allow(concurrent_extractor).to receive(:safe_eager_load!)
      allow(concurrent_extractor).to receive(:git_available?).and_return(false)

      Woods.configure { |c| c.concurrent_extraction = true }
      concurrent_results = concurrent_extractor.extract_all
      concurrent_ids = concurrent_results.values.flatten.map(&:identifier).sort

      expect(concurrent_ids).to eq(sequential_ids)
    end

    it 'registers all units in the dependency graph when concurrent' do
      Woods.configure { |c| c.concurrent_extraction = true }
      extractor.extract_all

      graph = extractor.dependency_graph
      graph_hash = graph.to_h
      registered_ids = graph_hash[:nodes].keys

      expect(registered_ids).to include('User', 'AuthService')
    end
  end

  # ── ModelNameCache pre-computation ──────────────────────────────────

  describe 'ModelNameCache pre-computation' do
    before do
      Woods::Extractor::EXTRACTORS.each_value do |klass|
        allow(klass).to receive(:new).and_return(double(extract_all: []))
      end
    end

    it 'warms ModelNameCache before spawning threads in concurrent mode' do
      Woods.configure { |c| c.concurrent_extraction = true }

      cache_warmed_at = nil
      first_thread_at = nil

      allow(Woods::ModelNameCache).to receive(:model_names) do
        cache_warmed_at ||= Process.clock_gettime(Process::CLOCK_MONOTONIC)
        []
      end
      allow(Woods::ModelNameCache).to receive(:model_names_regex).and_return(/(?!)/)

      # Track when the first thread-spawned extractor runs. Also answers
      # #package_roots, which annotate_packages calls on the packages
      # extractor after Phase 1.
      Woods::Extractor::EXTRACTORS.each_value do |klass|
        extractor_double = double(extract_all: [], package_roots: [])
        allow(extractor_double).to receive(:extract_all) do
          first_thread_at ||= Process.clock_gettime(Process::CLOCK_MONOTONIC)
          []
        end
        allow(klass).to receive(:new).and_return(extractor_double)
      end

      extractor.extract_all

      expect(cache_warmed_at).not_to be_nil
      expect(first_thread_at).not_to be_nil
      expect(cache_warmed_at).to be <= first_thread_at
    end
  end

  # ── Error isolation ─────────────────────────────────────────────────

  describe 'concurrent error isolation' do
    before do
      allow(Woods::ModelNameCache).to receive(:model_names).and_return([])
      allow(Woods::ModelNameCache).to receive(:model_names_regex).and_return(/(?!)/)
    end

    it 'fails the run closed when one extractor thread raises' do
      Woods.configure { |c| c.concurrent_extraction = true }

      Woods::Extractor::EXTRACTORS.each do |type, klass|
        if type == :models
          bad_extractor = double('BadExtractor')
          allow(bad_extractor).to receive(:extract_all).and_raise(StandardError, 'boom')
          allow(klass).to receive(:new).and_return(bad_extractor)
        else
          allow(klass).to receive(:new).and_return(double(extract_all: []))
        end
      end

      # Matching sequential behavior: a failed type aborts the run before
      # anything registers or publishes, instead of substituting [] and
      # letting a partial index ship as a complete generation.
      expect { extractor.extract_all }
        .to raise_error(Woods::ExtractionError, /models/)
    end
  end

  # ── Pool width ──────────────────────────────────────────────────────

  describe 'thread pool width' do
    before do
      allow(Woods::ModelNameCache).to receive(:model_names).and_return([])
      allow(Woods::ModelNameCache).to receive(:model_names_regex).and_return(/(?!)/)
    end

    it 'runs no more extractor threads at once than the ActiveRecord pool has connections' do
      Woods.configure { |c| c.concurrent_extraction = true }
      pool = double('pool', size: 3, stat: { busy: 0 })
      allow(pool).to receive(:with_connection) { |&block| block.call }
      # Every full run asks each model's database whether its schema is readable; no model means no question.
      stub_const('ActiveRecord::Base', double('AR', connection_pool: pool, descendants: []))

      lock = Mutex.new
      live = 0
      peak = 0
      Woods::Extractor::EXTRACTORS.each_value do |klass|
        extractor_double = double(extract_all: [], package_roots: [])
        allow(extractor_double).to receive(:extract_all) do
          lock.synchronize do
            live += 1
            peak = [peak, live].max
          end
          sleep 0.002
          lock.synchronize { live -= 1 }
          []
        end
        allow(klass).to receive(:new).and_return(extractor_double)
      end

      extractor.extract_all

      expect(peak).to be <= 3
      expect(peak).to be >= 2
    end

    it 'uses one thread per extractor when there is no ActiveRecord pool to respect' do
      hide_const('ActiveRecord') if defined?(ActiveRecord)
      expect(extractor.send(:concurrent_extraction_workers, 7)).to eq(7)
    end

    describe 'with the pools the connection handler lists' do
      def pool(size:, busy: 0, replica: false)
        double('pool', size: size, stat: { busy: busy }, db_config: double('db_config', replica?: replica))
      end

      # A handler whose list takes no role, as on Rails 6.0.
      def stub_handler(default, listed)
        handler = Object.new
        handler.define_singleton_method(:connection_pool_list) { listed }
        stub_const('ActiveRecord::Base', double('AR', connection_pool: default, connection_handler: handler))
      end

      it 'sizes by the default pool when it is the only one listed' do
        default = pool(size: 4, busy: 1)
        stub_handler(default, [default])
        expect(extractor.send(:concurrent_extraction_workers, 7)).to eq(3)
      end

      it 'sizes by the second pool when it has fewer free connections' do
        stub_handler(pool(size: 5), [pool(size: 5), pool(size: 2)])
        expect(extractor.send(:concurrent_extraction_workers, 7)).to eq(2)
      end

      it 'sizes by the scarcest of mixed pools, counting the connections already leased' do
        stub_handler(pool(size: 5, busy: 1), [pool(size: 3, busy: 1), pool(size: 6)])
        expect(extractor.send(:concurrent_extraction_workers, 7)).to eq(2)
      end

      it 'starts no worker when a second pool has no free connection' do
        stub_handler(pool(size: 5), [pool(size: 1, busy: 1)])
        expect(extractor.send(:concurrent_extraction_workers, 7)).to eq(0)
      end

      it 'leaves a replica pool out, since no extractor reads it' do
        stub_handler(pool(size: 5), [pool(size: 1, busy: 1, replica: true)])
        expect(extractor.send(:concurrent_extraction_workers, 7)).to eq(5)
      end

      it 'sizes by the default pool when the handler cannot list its pools' do
        handler = Object.new
        handler.define_singleton_method(:connection_pool_list) { raise ArgumentError, 'no list' }
        stub_const('ActiveRecord::Base', double('AR', connection_pool: pool(size: 3), connection_handler: handler))
        expect(extractor.send(:concurrent_extraction_workers, 7)).to eq(3)
      end

      it 'sizes by listed writable pools when configured_connection_pool returns nil' do
        stub_handler(nil, [pool(size: 2, busy: 0), pool(size: 1, busy: 1, replica: true)])
        expect(extractor.send(:concurrent_extraction_workers, 7)).to eq(2)
      end

      it 'sizes by listed writable pools when ActiveRecord::Base has no default connection established' do
        not_established = stub_const('ActiveRecord::ConnectionNotEstablished', Class.new(StandardError))
        handler = Object.new
        secondary = pool(size: 3, busy: 1)
        handler.define_singleton_method(:connection_pool_list) { [secondary] }
        ar_base = double('AR', connection_handler: handler)
        allow(ar_base).to receive(:connection_pool).and_raise(not_established)
        stub_const('ActiveRecord::Base', ar_base)

        expect(extractor.send(:concurrent_extraction_workers, 7)).to eq(2)
      end

      it 'runs every extractor on the calling thread when a second pool has no free connection' do
        Woods.configure { |c| c.concurrent_extraction = true }
        allow(Woods::ModelNameCache).to receive_messages(model_names: [], model_names_regex: /(?!)/)
        default = pool(size: 5)
        allow(default).to receive(:with_connection) { |&block| block.call }
        stub_handler(default, [default, pool(size: 1, busy: 1)])
        allow(Woods::Extractors::TableCatalog).to receive(:schema_readability).and_return([])

        threads = Queue.new
        Woods::Extractor::EXTRACTORS.each_value do |klass|
          extractor_double = double(package_roots: [])
          allow(extractor_double).to receive(:extract_all) do
            threads << Thread.current
            []
          end
          allow(klass).to receive(:new).and_return(extractor_double)
        end

        extractor.extract_all

        seen = Array.new(threads.size) { threads.pop }
        expect(seen).not_to be_empty
        expect(seen.uniq).to eq([Thread.current])
      end
    end
  end

  # ── Served-pool tracking across eager load ──────────────────────────

  describe 'served-pool tracking across eager load' do
    let(:not_established) { stub_const('ActiveRecord::ConnectionNotEstablished', Class.new(StandardError)) }
    let(:checkout_timeout) { stub_const('ActiveRecord::ConnectionTimeoutError', Class.new(not_established)) }
    let(:secondary_pool) { Object.new }

    before do
      allow(Woods::ModelNameCache).to receive_messages(model_names: [], model_names_regex: /(?!)/)
      allow(Woods::Extractors::TableCatalog).to receive(:schema_readability).and_return([])

      Woods::Extractor::EXTRACTORS.each do |type, klass|
        extractor_double = double(package_roots: [])
        if type == :models
          allow(extractor_double).to receive(:extract_all) do
            Woods::SourceInputs::ConsumerErrors.record_read_failure(
              extractor_double, checkout_timeout.new('could not obtain a connection'), secondary_pool
            )
            []
          end
        else
          allow(extractor_double).to receive(:extract_all).and_return([])
        end
        allow(klass).to receive(:new).and_return(extractor_double)
      end
    end

    it 'treats a secondary pool queried during eager load as served if a later schema read on it fails' do
      connection = double('Connection', pool: secondary_pool)
      allow(extractor).to receive(:safe_eager_load!) do
        ActiveSupport::Notifications.instrument('sql.active_record', connection: connection) { nil }
      end

      expect { extractor.extract_all }
        .to raise_error(Woods::ExtractionError, /Database reads failed for models/)
    end

    it 'does not refuse when the failed secondary pool never answered during eager load or extraction' do
      expect { extractor.extract_all }.not_to raise_error
    end
  end
end
