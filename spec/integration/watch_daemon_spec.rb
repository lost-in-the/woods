# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'json'
require 'fileutils'
require 'open3'

# End-to-end daemon behaviour against a real booted app (#164, phase 2).
#
# The unit specs drive `Daemon#process` with a stubbed extractor and prove the
# control flow — classification, restart triggers, failure posture, storm
# fallback. This file proves the thing they can't: that a cycle against a real
# Rails app actually produces a correct index, and how long that takes.
#
# The latency numbers it prints are the measured half of #164's success
# criterion 2. They are fixture-app numbers; a large host app is a separate,
# unmet, validation (see docs/INCREMENTAL_EXTRACTION.md).
#
# Tagged :booted_app — excluded from the default `rake spec`.
RSpec.describe 'Watch daemon against a booted app', :booted_app do
  def once_subclass_supported?
    Gem::Version.new(Rails.version) >= Gem::Version.new('7.0')
  end

  before(:all) do
    require 'rails'
    require 'active_record/railtie'
    require 'action_controller/railtie'
    require 'action_mailer/railtie'
    require 'active_job/railtie'
    require 'logger'

    @pristine_root = Dir.mktmpdir('woods_watch_pristine')
    FileUtils.cp_r(File.join(File.expand_path('../dummy', __dir__), '.'), @pristine_root)
    @app_root = Dir.mktmpdir('woods_watch_app')
    FileUtils.cp_r(File.join(@pristine_root, '.'), @app_root)

    @db_dir = Dir.mktmpdir('woods_watch_db')
    ENV['WOODS_DUMMY_DB'] = File.join(@db_dir, 'dummy.sqlite3')

    unless defined?(WoodsDummyApplication)
      app_class = Class.new(Rails::Application) do
        config.eager_load = false
        config.logger = Logger.new(IO::NULL)
      end
      Object.const_set(:WoodsDummyApplication, app_class)
      WoodsDummyApplication.config.root = @app_root
      WoodsDummyApplication.config.secret_key_base = 'woods-dummy-secret'
      # A directory the once loader owns (F14): constants under it are never
      # reloaded, so the daemon must restart for an edit there.
      [@pristine_root, @app_root].each do |base|
        FileUtils.mkdir_p(File.join(base, 'app/once'))
        File.write(File.join(base, 'app/once/once_setting.rb'), "class OnceSetting\n  def call = :before\nend\n")
        # A once-owned subclass of a reloadable base (N-ra-2): a main-loader
        # reload leaves it pointing at the old ApplicationController object.
        # Rails 6.x also eager loads app/once through the main loader, so the
        # file would be re-evaluated against the new base after a reload
        # (superclass mismatch); the shape is only exercised from 7.0 on.
        if once_subclass_supported?
          File.write(File.join(base, 'app/once/legacy_controller.rb'),
                     "class LegacyController < ApplicationController\n  def index = head(:ok)\nend\n")
        end
      end
      WoodsDummyApplication.config.autoload_once_paths << File.join(@app_root, 'app/once')
      WoodsDummyApplication.initialize!
    end

    # Rails applications are singletons and every :booted_app spec shares this
    # constant, so a mismatch means another one booted first and this file is
    # running against its root. Fail loudly rather than quietly testing nothing.
    BootedAppRoot.assert!(@app_root)

    ActiveRecord::Base.establish_connection(:test)
    ActiveRecord::Schema.verbose = false
    ActiveRecord::Schema.define do
      create_table :posts, force: true do |t|
        t.string :title
        t.integer :status, default: 0
        t.timestamps
      end
      create_table :comments, force: true do |t|
        t.references :post
        t.text :body
        t.timestamps
      end
    end
    Rails.application.eager_load!
    # The once loader is not eager loaded; resolve the subclass so the baseline index carries it.
    LegacyController.name if once_subclass_supported?

    require 'woods'
    require 'woods/extractor'
    require 'woods/watch/daemon'
    require 'woods/mcp/server'
    @original_woods_config = Woods.configuration
    Woods.configuration = Woods::Configuration.new
    Woods.configuration.concurrent_extraction = false
    Woods.configuration.pretty_json = false
  end

  after(:all) do
    Woods.configuration = @original_woods_config if defined?(@original_woods_config)
    ActiveRecord::Base.remove_connection if defined?(ActiveRecord::Base)
    [@app_root, @pristine_root, @db_dir].compact.each { |dir| FileUtils.rm_rf(dir) }
    ENV.delete('WOODS_DUMMY_DB')
  end

  before do
    FileUtils.rm_rf(Dir[File.join(@app_root, '*')])
    FileUtils.cp_r(File.join(@pristine_root, '.'), @app_root)

    @index_dir = Dir.mktmpdir('woods_watch_index')
    Woods::Extractor.new(output_dir: @index_dir).extract_all
  end

  after { FileUtils.rm_rf(@index_dir) if @index_dir }

  include IndexComparison

  def write_file(relative, contents)
    path = File.join(@app_root, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, contents)
    relative
  end

  # A daemon with reloading stubbed out. The dummy app boots with
  # `eager_load = false` but no reloader wired, and reload semantics are not
  # what this file measures — index correctness and latency are.
  def daemon(**overrides)
    Woods::Watch::Daemon.new(
      output_dir: @index_dir,
      root: @app_root,
      reloader: instance_double(Woods::Watch::Daemon::RailsReloader, enabled?: true, reload!: true, once_owned?: false),
      debounce: 0,
      **overrides
    )
  end

  def full_extraction
    dir = Dir.mktmpdir('woods_watch_full')
    (@scratch ||= []) << dir
    Woods::Extractor.new(output_dir: dir).extract_all
    dir
  end

  after { (@scratch || []).each { |dir| FileUtils.rm_rf(dir) } }

  describe 'startup after another writer publishes' do
    [%w[write_source_inputs no_reference], %w[sync_payload no_reference],
     %w[write_source_inputs reference], %w[sync_payload reference]].each do |boundary, ownership|
      it "recovers a source edit at #{boundary} with #{ownership}" do
        fixture = File.expand_path('../fixtures/watch_publication/boot.rb', __dir__)
        stdout, stderr, status = Open3.capture3({ 'RAILS_ENV' => 'test', 'WOODS_NO_UPDATE_CHECK' => '1' },
                                                RbConfig.ruby, '-Ilib', fixture, boundary, ownership)
        expect(status.success?).to be(true), "#{stdout}\n#{stderr}"
        data = JSON.parse(stdout.lines.last)
        refused = boundary == 'write_source_inputs' && ownership == 'reference'
        expect(data.fetch('error').nil?).to be(!refused)
        expect(data.fetch('published')).to eq(data.fetch('prior') + (refused ? 0 : 1))
        expect(data.fetch('recovered')).to eq(data.fetch('published') + 1)
        expect(data.fetch('after_restart')).to eq(data.fetch('recovered'))
        expect(data.fetch('result')).to eq('stopped')
        expect(data.fetch('units').size).to eq(1)
        expect(data.fetch('units').first.fetch('source_code')).to include('edited during publication')
      end
    end
  end

  describe 'a single-file cycle' do
    it 'lands the index in exactly the state a full extraction would' do
      write_file('app/services/checkout_service.rb', "class CheckoutService\n  def call = Post.count\nend\n")

      result = daemon.process(['app/services/checkout_service.rb'])

      expect(result[:state]).to eq(:running)
      expect(result[:action]).to eq(:incremental)
      found = differences(@index_dir, full_extraction)
      expect(found).to(be_empty, "daemon cycle diverged:\n  #{found.join("\n  ")}")
    end

    it 'publishes a generation a reader can see' do
      write_file('config/locales/de.yml', "de:\n  hello: Hallo\n")
      instance = daemon

      before = instance.generation.current.number
      instance.process(['config/locales/de.yml'])

      published = Woods::Generation.new(output_dir: @index_dir).current
      expect(published.number).to eq(before + 1)
      expect(published.reason).to eq('incremental')
    end

    # Criterion 2 wants a single-file change reflected in the index within 5s
    # p95. This measures the extraction half of that — the watcher and
    # debounce sit in front of it and are bounded by configuration, not by the
    # app's size.
    it 'completes well inside the latency budget on the fixture app' do
      durations = Array.new(5) do |i|
        write_file("app/services/timed_#{i}_service.rb", "class Timed#{i}Service\n  def call = :ok\nend\n")
        daemon.process(["app/services/timed_#{i}_service.rb"])[:duration_ms]
      end

      p95 = durations.sort[(durations.size * 0.95).ceil - 1]
      RSpec.configuration.reporter.message(
        "[watch] single-file cycle on the fixture app: #{durations.inspect} ms (p95 #{p95} ms)"
      )

      expect(p95).to be < 5_000
    end

    it 'reuses the cached graph and PageRank across consecutive saves through the default daemon' do
      instance = daemon
      start_gen = instance.generation.current.number

      write_file('app/services/checkout_service.rb', "class CheckoutService\n  def call = Post.count\nend\n")
      first = instance.process(['app/services/checkout_service.rb'])
      expect(first[:state]).to eq(:running)
      expect(first[:action]).to eq(:incremental)

      # Save #2 edits the body without altering dependency edges; the default
      # daemon's reused extractor must keep the in-memory graph and PageRank.
      write_file(
        'app/services/checkout_service.rb',
        "class CheckoutService\n  # updated\n  def call = Post.count\nend\n"
      )
      from_h_calls = 0
      pagerank_calls = 0
      allow(Woods::DependencyGraph).to receive(:from_h).and_wrap_original do |orig, *args, **kwargs|
        from_h_calls += 1
        orig.call(*args, **kwargs)
      end
      allow_any_instance_of(Woods::DependencyGraph).to receive(:compute_pagerank).and_wrap_original do |orig, *args|
        pagerank_calls += 1
        orig.call(*args)
      end

      second = instance.process(['app/services/checkout_service.rb'])
      expect(second[:state]).to eq(:running)
      expect(second[:action]).to eq(:incremental)
      expect(from_h_calls).to eq(0)
      expect(pagerank_calls).to eq(0)
      expect(instance.generation.current.number).to eq(start_gen + 2)

      found = differences(@index_dir, full_extraction)
      expect(found).to(be_empty, "second daemon save diverged:\n  #{found.join("\n  ")}")
    end

    it 'reuses the cached graph across repeated edits to a relative-path unit without diverging' do
      instance = daemon

      write_file('config/locales/de.yml', "de:\n  hello: Hallo\n")
      expect(instance.process(['config/locales/de.yml'])[:state]).to eq(:running)

      write_file('config/locales/de.yml', "de:\n  hello: Guten Tag\n")
      expect(Woods::DependencyGraph).not_to receive(:from_h)

      second = instance.process(['config/locales/de.yml'])
      expect(second[:state]).to eq(:running)
      expect(differences(@index_dir, full_extraction)).to be_empty
    end
  end

  describe 'a cold start with no index' do
    { 'an empty output directory' => nil, 'an unpublished payload left by a killed run' => 'payloads/gen-1' }
      .each do |shape, leftover|
        it "builds the first index by one full extraction over #{shape}, matching woods:extract" do
          cold = Dir.mktmpdir('woods_watch_cold')
          (@scratch ||= []) << cold
          FileUtils.mkdir_p(File.join(cold, leftover)) if leftover
          snapshot = Woods::Watch::BootSnapshot.new(root: @app_root)
          watch = daemon(output_dir: cold, catch_up: true, boot_snapshot: snapshot)

          watch.send(:catch_up)

          expect(Woods::Generation.new(output_dir: cold).current.number).to eq(1)
          expect(differences(cold, full_extraction)).to be_empty
        end
      end
  end

  describe 'a storm' do
    it 'falls back to a full extraction and still matches' do
      paths = Array.new(8) do |i|
        write_file("app/services/storm_#{i}_service.rb", "class Storm#{i}Service\n  def call = :ok\nend\n")
      end

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = daemon(full_extraction_threshold: 4).process(paths)
      elapsed = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round

      RSpec.configuration.reporter.message("[watch] #{paths.size}-file storm → full extraction in #{elapsed} ms")

      expect(result[:action]).to eq(:full)
      expect(differences(@index_dir, full_extraction)).to be_empty
    end

    it 're-extracts a late batch the full run already captured incrementally, and still matches' do
      paths = Array.new(8) do |i|
        write_file("app/services/storm_#{i}_service.rb", "class Storm#{i}Service\n  def call = :ok\nend\n")
      end
      watch = daemon(full_extraction_threshold: 4)
      expect(watch.process(paths)[:action]).to eq(:full)

      expect(watch.process(paths)[:action]).to eq(:incremental)
      expect(differences(@index_dir, full_extraction)).to be_empty
    end
  end

  # #164 success criterion 3: "with a daemon running, no MCP response is ever
  # served from a cache older than the current published generation — verified
  # by a test that extracts, then queries a long-lived server *without* calling
  # reload, and asserts fresh data."
  describe 'the MCP freshness contract' do
    it 'serves fresh data from a long-lived reader with no reload call' do
      require 'woods/mcp/index_reader'
      reader = Woods::MCP::IndexReader.new(@index_dir)

      expect(reader.find_unit('FreshService')).to be_nil

      write_file('app/services/fresh_service.rb', "class FreshService
  def call = :ok
end
")
      daemon.process(['app/services/fresh_service.rb'])

      # No reader.reload! anywhere in this example — that is the point.
      expect(reader.find_unit('FreshService')).not_to be_nil
      expect(reader.loaded_generation).to eq(Woods::Generation.new(output_dir: @index_dir).current.number)
    end

    it 'keeps serving the last good answer when the daemon is degraded' do
      require 'woods/mcp/index_reader'
      reader = Woods::MCP::IndexReader.new(@index_dir)
      expect(reader.find_unit('Post')).not_to be_nil

      failing = instance_double(Woods::Watch::Daemon::RailsReloader, enabled?: true, once_owned?: false)
      allow(failing).to receive(:reload!).and_raise(SyntaxError, 'unexpected end-of-input')
      write_file('app/models/post.rb', "class Post < ApplicationRecord
  # half-edited")
      daemon(reloader: failing).process(['app/models/post.rb'])

      # The index is frozen, not broken — and woods_status says why.
      expect(reader.find_unit('Post')).not_to be_nil
      status = Woods::MCP::Server.build_status(reader: reader, retriever: nil, index_dir: @index_dir)
      expect(status[:watch][:state]).to eq('degraded')
      expect(status[:watch][:reason]).to include('SyntaxError')
    end

    it 'reports the generation an extraction published in woods_status' do
      require 'woods/mcp/server'
      reader = Woods::MCP::IndexReader.new(@index_dir)

      write_file('config/locales/fr.yml', "fr:
  hello: Bonjour
")
      daemon.process(['config/locales/fr.yml'])

      status = Woods::MCP::Server.build_status(reader: reader, retriever: nil, index_dir: @index_dir)
      expect(status[:index][:generation]).to eq(Woods::Generation.new(output_dir: @index_dir).current.number)
      expect(status[:index][:generation_reason]).to eq('incremental')
    end
  end

  # The only collaborator every other example in this file — and every unit
  # spec — replaces with a double.
  #
  # `RailsReloader` is the daemon's whole contact with Rails' reloading
  # machinery, and it is the one class in the change whose behaviour is
  # genuinely Rails-version-sensitive: `enable_reloading` does not exist before
  # 7.1, and `reload!`'s locking lives in Rails, not here. Stubbed everywhere,
  # it ran on zero of the seven matrix rows. It runs on all of them now — and
  # the first run disproved a comment this class used to carry.
  #
  # Placed in this file rather than its own so it rides an existing boot: a new
  # `:booted_app` file is a new CI step and a new Rails application per row.
  # Defined order: the N-ra-2 example needs the once-owned subclass still attached
  # to its base, and every real reload below detaches it for the process lifetime.
  describe 'the real Rails reloader', order: :defined do
    subject(:reloader) { Woods::Watch::Daemon::RailsReloader.new }

    # A real reload unloads every autoloaded constant, so anything that ran
    # `eager_load!` at boot — which is how `ActiveRecord::Base.descendants` is
    # populated for `ModelExtractor` — is left holding an empty descendant set
    # until something references a model again. Every other example here
    # extracts. Put the constants back.
    after { Rails.application.eager_load! }

    def post_source
      File.read(File.join(@app_root, 'app/models/post.rb'))
    end

    it 'names a once-owned subclass that an unrelated reload detached and reconciliation pruned (N-ra-2)' do
      skip 'once-owned subclass fixture is unsupported before Rails 7.0' unless once_subclass_supported?
      expect(Woods::MCP::IndexReader.new(@index_dir).find_unit('LegacyController')).not_to be_nil
      instance = Woods::Watch::Daemon.new(output_dir: @index_dir, root: @app_root,
                                          reloader: reloader, debounce: 0, catch_up: false)
      write_file('app/models/post.rb', "#{post_source}\n# unrelated edit\n")

      result = instance.process(['app/models/post.rb'])

      expect(result[:state]).to eq(:degraded)
      expect(result[:reason]).to include('LegacyController', 'once-owned', 'restart')
    end

    it 'picks up changed source, which is the property `enabled?` promises' do
      expect(reloader.enabled?).to be(true)
      expect(Post.new).not_to respond_to(:woods_reload_probe)

      File.write(File.join(@app_root, 'app/models/post.rb'),
                 post_source.sub(/^class Post.*\n/) { |line| "#{line}  def woods_reload_probe = :fresh\n" })
      reloader.reload!

      # Not "reload! didn't raise" — that passes against a no-op. The constant
      # has to actually reflect the bytes on disk, because extracting against a
      # class that no longer matches its source is the exact failure the
      # `:reload` classification exists to prevent.
      expect(Post.new.woods_reload_probe).to eq(:fresh)
    end

    # This pins the reason `reload!` is a bare call rather than wrapped in
    # `ActiveSupport::Dependencies.interlock`. It carried such a wrapper until
    # this example was written: `interlock.respond_to?(:done)` — and `Interlock`
    # has never had a `#done`. The guard was false on every Rails version, so
    # the wrapper was unreachable, and the comment above it described locking
    # that was not happening. It is not needed, because Rails takes the unload
    # lock itself; but "not needed" and "silently skipped" are different states
    # to be in, and only running the thing told them apart.
    it 'reloads under the interlock unload lock, taken by Rails itself' do
      interlock = ActiveSupport::Dependencies.interlock
      taken = []
      interlock.singleton_class.prepend(Module.new do
        define_method(:start_unloading) do
          taken << :start_unloading
          super()
        end
      end)

      reloader.reload!

      expect(taken).to include(:start_unloading)
    end

    it 'reports reloading disabled when the app is configured that way' do
      config = Rails.application.config
      original = config.cache_classes
      begin
        # Set through `cache_classes` on purpose: from 7.1 on `enable_reloading`
        # is *defined* as `!cache_classes`, so this drives the 7.1+ branch
        # through to the same state the pre-7.1 branch reads directly. One
        # assertion, both spellings, every row.
        config.cache_classes = true
        expect(reloader.enabled?).to be(false)
      ensure
        config.cache_classes = original
      end
    end

    it 'does not list routes among the config Ruby it loaded at boot, so a routes edit still reloads (F3)' do
      instance = Woods::Watch::Daemon.new(output_dir: @index_dir, root: @app_root,
                                          reloader: reloader, debounce: 0, catch_up: false)

      expect(instance.send(:loaded_boot_paths).grep(%r{\Aconfig/routes})).to be_empty
      write_file('config/routes.rb', "#{File.read(File.join(@app_root, 'config/routes.rb'))}\n# routes edit\n")
      expect(instance.process(['config/routes.rb'])[:action]).to eq(:incremental)
    end

    it 'restarts for an edit the once loader owns instead of publishing a stale unit (F14)' do
      expect(reloader.once_owned?(File.join(@app_root, 'app/once/once_setting.rb'))).to be(true)
      expect(reloader.once_owned?(File.join(@app_root, 'app/models/post.rb'))).to be(false)
      write_file('app/once/once_setting.rb', "class OnceSetting\n  def call = :after\nend\n")
      instance = Woods::Watch::Daemon.new(output_dir: @index_dir, root: @app_root,
                                          reloader: reloader, debounce: 0, catch_up: false)

      result = instance.process(['app/once/once_setting.rb'])

      expect(result[:action]).to eq(:restart)
      expect(result[:state]).to eq(:degraded)
      expect(result[:reason]).to include('autoload_once_paths', 'app/once/once_setting.rb')
    end

    it 'escalates a reload-class change to a restart when reloading is off' do
      config = Rails.application.config
      original = config.cache_classes
      begin
        config.cache_classes = true
        instance = Woods::Watch::Daemon.new(output_dir: @index_dir, root: @app_root,
                                            reloader: reloader, debounce: 0, catch_up: false)

        result = instance.process(['app/models/post.rb'])

        expect(result[:action]).to eq(:restart)
        expect(result[:state]).to eq(:degraded)
      ensure
        config.cache_classes = original
      end
    end
  end

  describe 'degraded operation' do
    it 'leaves the index intact and the generation frozen when a reload fails' do
      write_file('app/services/broken_service.rb', "class BrokenService\n  def call\n") # deliberately unterminated
      failing_reloader = instance_double(Woods::Watch::Daemon::RailsReloader, enabled?: true, once_owned?: false)
      allow(failing_reloader).to receive(:reload!).and_raise(SyntaxError, 'unexpected end-of-input')
      broken = daemon(reloader: failing_reloader)

      before_generation = broken.generation.current.number
      before_units = unit_snapshot(@index_dir)

      result = broken.process(['app/services/broken_service.rb'])

      expect(result[:state]).to eq(:degraded)
      expect(broken.generation.current.number).to eq(before_generation)
      expect(unit_snapshot(@index_dir)).to eq(before_units)

      status = JSON.parse(Woods::AtomicFile.read(File.join(@index_dir, Woods::Watch::Status::FILENAME)))
      expect(status['state']).to eq('degraded')
      expect(status['reason']).to include('SyntaxError')
    end
  end
end

RSpec.describe 'Watch startup after a deleted initializer', :booted_app do
  it 'publishes the same middleware facts as a fresh full extraction' do
    require 'open3'
    require 'timeout'
    require 'woods/generation'

    Dir.mktmpdir('woods_deleted_initializer') do |root|
      repository = File.expand_path('../..', __dir__)
      FileUtils.mkdir_p(File.join(root, 'config/initializers'))
      File.write(File.join(root, 'config/database.yml'), "development:\n  adapter: sqlite3\n  database: ':memory:'\n")
      File.write(File.join(root, 'Rakefile'), <<~RAKE)
        require 'rake'
        require 'logger'
        require 'rails'
        require 'active_record/railtie'
        require 'action_controller/railtie'
        require 'action_mailer/railtie'
        require 'active_job/railtie'
        require 'woods'
        class DeletedInitializerApplication < Rails::Application
          config.root = #{root.inspect}
          config.eager_load = false
          config.secret_key_base = 'woods-watch-fixture'
          config.logger = Logger.new(IO::NULL)
          config.active_record.database_selector = nil
        end
        Rails.application = DeletedInitializerApplication.instance
        task :environment do
          Rails.application.initialize!
          ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: ':memory:')
          Woods.configuration.concurrent_extraction = false
          Woods.configuration.include_framework_sources = false
          present = Rails.application.middleware.any? { |entry| entry.klass.name == 'Rack::Runtime' }
          puts "RUNTIME_PRESENT=\#{present}"
        end
        load #{File.join(repository, 'lib/tasks/woods.rake').inspect}
      RAKE
      initializer = File.join(root, 'config/initializers/remove_runtime.rb')
      File.write(initializer, "Rails.application.config.middleware.delete Rack::Runtime\n")
      output_dir = File.join(root, 'tmp/woods')
      env = {
        'BUNDLE_GEMFILE' => File.expand_path(ENV.fetch('BUNDLE_GEMFILE', 'Gemfile')),
        'RAILS_ENV' => 'development', 'WOODS_OUTPUT' => output_dir,
        'WOODS_WATCH_POLL' => '1', 'WOODS_WATCH_IDLE_TIMEOUT' => '0.15',
        'WOODS_WATCH_DEBOUNCE' => '0'
      }
      run = lambda do |task|
        stdout, stderr, status = Timeout.timeout(120) do
          Open3.capture3(env, RbConfig.ruby, File.join(repository, 'bin/rake'),
                         '--rakefile', File.join(root, 'Rakefile'), task, chdir: root)
        end
        expect(status.success?).to be(true), "#{stdout}\n#{stderr}"
        stdout
      end
      middleware = lambda do
        payload = Woods::Generation.new(output_dir: output_dir).payload_dir
        path = Dir[payload.join('middleware/*.json')].find { |file| !file.end_with?('_index.json') }
        JSON.parse(File.read(path)).fetch('source_code')
      end

      expect(run.call('woods:watch')).to include('RUNTIME_PRESENT=false')
      expect(middleware.call).not_to include('Rack::Runtime')
      File.unlink(initializer)
      expect(run.call('woods:watch')).to include('RUNTIME_PRESENT=true')
      watched = middleware.call
      expect(watched).to include('Rack::Runtime')
      run.call('woods:extract')
      expect(middleware.call).to eq(watched)
    end
  end
end
