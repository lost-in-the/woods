# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'json'
require 'fileutils'
require 'digest'
require 'open3'

# Booted-app extraction test (#136). Boots the minimal Rails app under
# spec/dummy in-process against the Rails version the active gemfile resolves
# (see gemfiles/ + Appraisals), runs a real end-to-end extraction, and asserts a
# non-zero unit count plus the expected models/associations. This is the
# version-sensitive introspection gate the unit suite (which stubs Rails) can't
# provide.
#
# Tagged :booted_app — excluded from the default `rake spec` run and opted into
# by the CI Rails-version matrix with WOODS_RUN_BOOTED_APP=1 under a gemfile that
# bundles full Rails.
RSpec.describe 'Booted-app extraction', :booted_app do
  before(:all) do
    require 'rails'
    require 'active_record/railtie'
    require 'action_controller/railtie'
    require 'action_mailer/railtie'
    require 'active_job/railtie'
    require 'logger'
    require File.expand_path('../dummy/config/application_config', __dir__)

    dummy_root = File.expand_path('../dummy', __dir__)

    # File-backed sqlite shared across connections (config/database.yml reads
    # WOODS_DUMMY_DB). Kept in a tmp dir and cleaned up after the run.
    @db_dir = Dir.mktmpdir('woods_dummy_db')
    ENV['WOODS_DUMMY_DB'] = File.join(@db_dir, 'dummy.sqlite3')

    # A single minimal application per process. Avoid load_defaults so the boot
    # stays neutral across Rails 6.0–8.0.
    unless defined?(WoodsDummyApplication)
      app_class = Class.new(Rails::Application) do
        config.eager_load = false
        config.logger = Logger.new(IO::NULL)
        config.consider_all_requests_local = true
      end
      Object.const_set(:WoodsDummyApplication, app_class)
      WoodsDummyApplication.config.root = dummy_root
      WoodsDummyApplication.config.secret_key_base = 'woods-dummy-secret'
      WoodsDummyConfig.apply(WoodsDummyApplication.config, dummy_root)
      WoodsDummyApplication.initialize!
    end

    # Rails applications are singletons and every :booted_app spec shares this
    # constant, so a mismatch means another one booted first and this file is
    # running against its root. Fail loudly rather than quietly testing nothing.
    BootedAppRoot.assert!(dummy_root)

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

    # Ensure the app's classes are loaded so descendants-based discovery works.
    Rails.application.eager_load!

    @output_dir = Dir.mktmpdir('woods_booted')
    require 'woods'
    require 'woods/extractor'
    require 'woods/mcp/index_reader'
    @original_woods_config = Woods.configuration
    Woods.configuration = Woods::Configuration.new
    Woods.configuration.concurrent_extraction = false

    Woods::Extractor.new(output_dir: @output_dir).extract_all
  end

  # Restore the global state this file mutates so it can't corrupt other specs.
  # (CI runs this file solo via WOODS_RUN_BOOTED_APP, but the isolation is
  # enforced here rather than assumed. The booted Rails.application singleton
  # can't be torn down, but the config and DB connection are restored.)
  after(:all) do
    Woods.configuration = @original_woods_config if defined?(@original_woods_config)
    ActiveRecord::Base.remove_connection if defined?(ActiveRecord::Base)
    FileUtils.rm_rf(@output_dir) if @output_dir
    FileUtils.rm_rf(@db_dir) if @db_dir
    ENV.delete('WOODS_DUMMY_DB')
  end

  let(:manifest) { JSON.parse(File.read(File.join(payload_dir, 'manifest.json'))) }

  # Extraction publishes into an immutable per-generation payload directory
  # named by generation.json; resolve it the way a reader does rather than
  # reading the index root.
  def payload_dir
    Woods::Generation.new(output_dir: @output_dir).payload_dir.to_s
  end

  # Output directories are keyed by the (plural) result type, e.g. models/,
  # controllers/, jobs/ — each holding per-unit JSON plus an _index.json.
  def index_for(type)
    path = File.join(payload_dir, type.to_s, '_index.json')
    File.exist?(path) ? JSON.parse(File.read(path)) : []
  end

  def units_in(type)
    Dir[File.join(payload_dir, type.to_s, '*.json')]
      .reject { |p| File.basename(p) == '_index.json' }
      .map { |p| JSON.parse(File.read(p)) }
  end

  def find_unit(type, identifier)
    units_in(type).find { |u| u['identifier'] == identifier }
  end

  it 'writes a manifest recording the running Rails and Ruby versions' do
    expect(manifest['rails_version']).to eq(Rails.version)
    expect(manifest['ruby_version']).to eq(RUBY_VERSION)
  end

  it 'extracts a non-zero unit count' do
    expect(manifest['total_units']).to be > 0
  end

  it 'creates type directories only inside the published payload (#320)' do
    expect(payload_dir).not_to eq(@output_dir)
    Woods::Extractor::EXTRACTORS.each_key do |type|
      expect(File).not_to exist(File.join(@output_dir, type.to_s))
    end
    expect(index_for(:models)).not_to be_empty
  end

  it 'names each unit type in the type indexes, shared directories included (#828)' do
    %i[models controllers routes].each do |type|
      expected = units_in(type).to_h { |unit| [unit['identifier'], unit['type']] }
      expect(index_for(type).to_h { |entry| [entry['identifier'], entry['type']] }).to eq(expected)
    end
    expect(index_for(:routes).map { |entry| entry['type'] }).to include('route')
  end

  # The drift guard for Woods::EdgeEvidence: an extractor that starts emitting
  # a (unit type, via) pair the catalog does not list fails here.
  it 'classifies the evidence of every extracted (unit type, via) pair' do
    require 'woods/edge_evidence'
    pairs = Dir[File.join(payload_dir, '*', '*.json')].reject { |path| File.basename(path).start_with?('_') }
                                                      .flat_map do |path|
      unit = JSON.parse(Woods::AtomicFile.read(path))
      Array(unit['dependencies']).map { |dependency| [unit['type'], dependency['via']] }
    end.uniq
    expect(pairs.size).to be > 10
    unknown = pairs.select { |type, via| Woods::EdgeEvidence.for(type, via) == 'unknown' }
    expect(unknown).to eq([]), "Woods::EdgeEvidence::CATALOG lists no class for: #{unknown.sort.inspect}. " \
                               'Read the emitting code and add each pair (docs/MCP_SERVERS.md, Edge evidence).'
  end

  it 'extracts the application models from real source' do
    identifiers = index_for(:models).map { |u| u['identifier'] }
    expect(identifiers).to include('ApplicationRecord', 'Post', 'Comment')
  end

  it 'extracts ApplicationRecord as an abstract model with subclass inheritance edges (WDS-265)' do
    app_record = find_unit(:models, 'ApplicationRecord')
    expect(app_record).not_to be_nil
    expect(app_record['metadata']).to include('abstract_class' => true, 'table_exists' => false, 'table_name' => nil)

    post_unit = find_unit(:models, 'Post')
    expect(post_unit['dependencies']).to include(
      include('type' => 'model', 'target' => 'ApplicationRecord', 'via' => 'inheritance')
    )
  end

  it 'publishes the live model callback chain rather than nonexistent per-kind readers' do
    expect(Post).not_to respond_to(:_before_save_callbacks)
    expect(Post._save_callbacks.map(&:filter)).to include(:normalize_title)

    metadata = find_unit(:models, 'Post').fetch('metadata')
    expect(metadata.fetch('callbacks')).to include(
      a_hash_including('type' => 'before_save', 'filter' => 'normalize_title', 'kind' => 'before', 'origin' => 'app')
    )
    expect(metadata.fetch('callback_count')).to eq(metadata.fetch('callbacks').length)
  end

  it 'attributes side effects to a public model method without touching its callback entry' do
    metadata = find_unit(:models, 'Post').fetch('metadata')

    expect(metadata.fetch('method_effects')).to eq(
      'normalize_title' => {
        'analysis_status' => 'analyzed', 'jobs_enqueued' => [], 'mail_sent' => [], 'services_called' => [],
        'columns_written' => ['title'], 'events_published' => [], 'external_calls' => []
      }
    )
    expect(metadata).not_to have_key('method_effects_truncated')
    callback = metadata.fetch('callbacks').find { |entry| entry['filter'] == 'normalize_title' }
    expect(callback.fetch('side_effects').keys)
      .to eq(%w[columns_written jobs_enqueued services_called mailers_triggered database_reads operations])
  end

  it 'reflects real Rails callback kinds and the separate before_commit event' do
    model = Class.new(ActiveRecord::Base) do
      self.table_name = 'posts'
      before_validation :normalize_input, if: :normalization_enabled?
      before_save :prepare_save, unless: :skip_save?
      around_save :wrap_save
      after_save :finish_save
      before_create :prepare_create
      around_create :wrap_create
      after_create :finish_create
      before_update :prepare_update
      around_update :wrap_update
      after_update :finish_update
      before_destroy :prepare_destroy
      around_destroy :wrap_destroy
      after_destroy :finish_destroy
      after_validation :finish_validation
      before_commit :prepare_commit
      after_commit :finish_commit, on: :create
      after_rollback :undo_changes
      after_initialize :initialize_state
      after_find :load_state
      after_touch :refresh_state
    end
    stub_const('CallbackProbe', model)
    callbacks = Woods::Extractors::ModelExtractor.new.send(:extract_callbacks, model)
    expected = {
      before_validation: :normalize_input, after_validation: :finish_validation, before_save: :prepare_save,
      around_save: :wrap_save, after_save: :finish_save, before_create: :prepare_create,
      around_create: :wrap_create, after_create: :finish_create,
      before_update: :prepare_update, around_update: :wrap_update, after_update: :finish_update,
      before_destroy: :prepare_destroy, around_destroy: :wrap_destroy, after_destroy: :finish_destroy,
      before_commit: :prepare_commit, after_commit: :finish_commit,
      after_rollback: :undo_changes, after_initialize: :initialize_state,
      after_find: :load_state, after_touch: :refresh_state
    }
    expected.each do |type, filter|
      matches = callbacks.select { |entry| entry[:type] == type && entry[:filter] == filter.to_s }
      expect(matches.length).to eq(1), "missing or duplicated #{type}: #{filter}"
      expect(matches.first[:kind].to_s).to eq(type.to_s.split('_').first)
    end
    validation = callbacks.find { |entry| entry[:filter] == 'normalize_input' }
    expect(validation[:conditions]).to include(if: [':normalization_enabled?'])
    save = callbacks.find { |entry| entry[:filter] == 'prepare_save' }
    expect(save[:conditions]).to include(unless: [':skip_save?'])
  end

  it 'publishes the on: actions of commit and validation callbacks from the real Rails lambdas (W-5)' do
    model = Class.new(ActiveRecord::Base) do
      self.table_name = 'posts'
      before_validation :normalize_on_create, on: :create
      before_validation :normalize_on_update, on: :update
      after_commit :notify_created, on: :create
      after_update_commit :notify_updated
      after_commit :reindex, on: %i[create update]
      after_create_commit :welcome
      after_commit :always
    end
    stub_const('CommitScopeProbe', model)
    callbacks = Woods::Extractors::ModelExtractor.new.send(:extract_callbacks, model)
    on = ->(filter) { callbacks.find { |entry| entry[:filter] == filter }[:conditions] }
    expect(on.call('normalize_on_create')).to eq(on: ['create'])
    expect(on.call('normalize_on_update')).to eq(on: ['update'])
    expect(on.call('notify_created')).to eq(on: ['create'])
    expect(on.call('notify_updated')).to eq(on: ['update'])
    expect(on.call('reindex')).to eq(on: %w[create update])
    expect(on.call('welcome')).to eq(on: ['create'])
    expect(on.call('always')).to eq({})
  end

  it 'reflects model methods consistently before and after schema loading (#363)' do
    model = Class.new(ActiveRecord::Base) do
      self.table_name = 'posts'
    end
    stub_const('SchemaOrderModel', model)
    extractor = Woods::Extractors::ModelExtractor.new

    before_loading = extractor.send(:extract_metadata, model, nil, inlined_concerns: [])
    model.columns
    after_loading = extractor.send(:extract_metadata, model, nil, inlined_concerns: [])

    expect(before_loading[:class_methods]).to eq(after_loading[:class_methods])
    expect(before_loading).to eq(after_loading)
    expect(before_loading[:class_methods]).to eq(model.methods(false).sort)

    first_unit = extractor.extract_model(model)
    second_unit = extractor.extract_model(model)
    expect(first_unit).not_to be_nil
    expect(second_unit.metadata).to eq(first_unit.metadata)
    expect(second_unit.source_code).to eq(first_unit.source_code)
    expect(second_unit.to_h[:source_hash]).to eq(first_unit.to_h[:source_hash])
  end

  it 'publishes every attribute writer a model accepts, generated or module-defined (woods#797)' do
    credentials = Module.new do
      def passphrase=(_value); end
    end
    model = Class.new(ActiveRecord::Base) do
      self.table_name = 'posts'
      include credentials

      has_many :comments, class_name: 'Comment', foreign_key: :post_id, inverse_of: false
      accepts_nested_attributes_for :comments
      alias_attribute :headline, :title
      attribute :reviewer_note, :string
      attr_accessor :draft_note
    end
    stub_const('WriterProbeModel', model)

    writers = Woods::Extractors::ModelExtractor.new.send(:extract_metadata, model, nil,
                                                         inlined_concerns: [])[:attribute_writers]

    expect(writers).to include('title', 'headline', 'reviewer_note', 'draft_note', 'passphrase',
                               'comments', 'comment_ids', 'comments_attributes')
    expect(writers).not_to include('attributes')
    expect(writers).to eq(writers.sort.uniq)
  end

  it 'keeps a model whose polymorphic belongs_to declares inverse_of, recording the declared inverse' do
    model = Class.new(ActiveRecord::Base) do
      self.table_name = 'comments'
      belongs_to :subject, polymorphic: true, inverse_of: :comments, optional: true
      belongs_to :post
    end
    stub_const('PolymorphicInverseProbe', model)
    extractor = Woods::Extractors::ModelExtractor.new

    unit = extractor.extract_model(model)

    expect(unit).not_to be_nil
    associations = unit.metadata[:associations]
    expect(associations.find { |assoc| assoc[:name] == :subject }).to include(polymorphic: true, inverse_of: :comments)
    expect(associations.map { |assoc| assoc[:name] }).to include(:post)
    expect(extractor.warnings).to be_empty
  end

  it 'keeps a model that declares delegated_type with inverse_of' do
    skip 'delegated_type needs Rails 6.1' unless ActiveRecord::Base.respond_to?(:delegated_type)

    model = Class.new(ActiveRecord::Base) do
      self.table_name = 'comments'
      delegated_type :profile, types: %w[IndividualProfile AgencyProfile], inverse_of: :payee
    end
    stub_const('DelegatedPayeeProbe', model)
    extractor = Woods::Extractors::ModelExtractor.new

    unit = extractor.extract_model(model)

    expect(unit).not_to be_nil
    expect(unit.metadata[:associations].find { |assoc| assoc[:name] == :profile })
      .to include(type: :belongs_to, polymorphic: true, inverse_of: :payee)
    expect(extractor.warnings).to be_empty
  end

  it 'retains an application-defined model constructor after schema loading (#363)' do
    model = Class.new(ActiveRecord::Base) do
      self.table_name = 'posts'

      def self.new(...)
        super.tap { |record| record.title ||= 'Custom constructor' }
      end
    end
    stub_const('CustomConstructorModel', model)
    original_constructor = model.method(:new)
    extractor = Woods::Extractors::ModelExtractor.new

    metadata = extractor.send(:extract_metadata, model, nil, inlined_concerns: [])

    expect(metadata[:class_methods]).to include(:new)
    expect(model.method(:new)).to eq(original_constructor)
    expect(model.new.title).to eq('Custom constructor')
  end

  it 'extracts the controller and job units' do
    expect(index_for(:controllers).map { |u| u['identifier'] }).to include('PostsController')
    expect(index_for(:jobs).map { |u| u['identifier'] }).to include('PublishPostJob')
  end

  it 'publishes the route helper and action behind each navigation edge (woods#795)' do
    posts = find_unit(:controllers, 'PostsController')

    expect(posts.dig('metadata', 'route_helper_references')).to include(
      include('helper' => 'posts_path', 'route_name' => 'posts', 'controller' => 'PostsController',
              'action' => 'index', 'verb' => 'GET', 'via' => 'redirect_to')
    )
    expect(posts['dependencies']).to include(include('type' => 'controller', 'target' => 'PostsController',
                                                     'via' => 'redirect_to'))
  end

  it 'attributes each unit to its container and copies the kind onto the graph node (W-9)' do
    expect(find_unit(:controllers, 'PostsController').dig('metadata', 'container')).to eq('kind' => 'web')
    expect(find_unit(:jobs, 'PublishPostJob').dig('metadata', 'container')).to include('kind' => 'jobs')
    expect(find_unit(:models, 'Post').dig('metadata', 'container')).to include('kind' => 'database')
    graph = JSON.parse(File.read(File.join(payload_dir, 'dependency_graph.json')))
    expect(graph.dig('nodes', 'PostsController', 'container')).to eq('web')
  end

  it 'publishes domain clusters with typed members in graph_analysis.json (woods#799)' do
    analysis = JSON.parse(File.read(File.join(payload_dir, 'graph_analysis.json')))
    expect(analysis.fetch('domain_clusters')).to all(include('name', 'members', 'typed_members'))
    expect(analysis.dig('stats', 'domain_cluster_count')).to eq(analysis['domain_clusters'].size)
  end

  it 'publishes job resilience facts from the class, inherited declarations included (W-4, #754)' do
    metadata = find_unit(:jobs, 'ResilientJob')['metadata']
    expect(metadata).to include('retry_on' => ['Timeout::Error'], 'discard_on' => ['KeyError'],
                                'resilience_source' => 'runtime')
    expect(metadata['rescue_handlers']).to eq(
      [{ 'kind' => 'retry_on', 'exceptions' => ['Timeout::Error'], 'wait' => 5,
         'attempts' => 2, 'block' => false, 'declared_in' => 'ApplicationJob' },
       { 'kind' => 'discard_on', 'exceptions' => ['KeyError'], 'block' => false, 'declared_in' => 'ResilientJob' },
       { 'kind' => 'rescue_from', 'exceptions' => ['IndexError'], 'with' => 'report',
         'declared_in' => 'ResilientJob' }]
    )
    expect(metadata['around_perform']).to eq([{ 'method' => 'with_lock', 'block' => false,
                                                'declared_in' => 'ResilientJob' }])
  end

  it 'publishes empty resilience facts for a job that declares none' do
    metadata = find_unit(:jobs, 'PublishPostJob')['metadata']
    expect(metadata.values_at('retry_on', 'discard_on', 'rescue_from', 'around_perform')).to all(eq([]))
  end

  it 'marks a whole-file cache profile while retaining its controller in the file map (#417)' do
    graph = JSON.parse(File.read(File.join(payload_dir, 'dependency_graph.json')))
    path = 'app/controllers/profiled_controller.rb'
    expect(graph.fetch('file_map').fetch(path)).to include('ProfiledController', path)
    expect(graph.fetch('nodes').fetch(path)).to include('type' => 'caching', 'kind' => 'file_profile')
    expect(graph.fetch('nodes').fetch('ProfiledController')).not_to have_key('kind')
  end

  it 'extracts runtime recurring configuration with relative ERB, aliases and conditions (#364)' do
    units = units_in(:scheduled_jobs)
    expect(units.map { |unit| unit['identifier'] }).to eq(['scheduled:publish_posts'])
    unit = units.first
    expect(unit['metadata']).to include('job_class' => 'PublishPostJob', 'cron_expression' => 'every 7 hours')
    expect(unit['source_code']).to include('<% require_relative "schedule_settings" %>')
    expect(unit['dependencies']).to include('type' => 'job', 'target' => 'PublishPostJob', 'via' => 'scheduled')
  end

  # Finding G-1: files wrapped in class namespaces used to index as the
  # wrapper (Domain::Container), and both siblings collided on it.
  it 'resolves class-wrapper-nested services to their file-named constants' do
    identifiers = index_for(:services).map { |u| u['identifier'] }
    expect(identifiers).to include('Domain::Container::Parser', 'Domain::Container::Renderer')
  end

  it 'names compact declarations inside their namespace modules as the constants Zeitwerk loads' do
    constants = [Ledger::PostingService, Ledger::Reports::Summary, Ledger::Total]
    published = units_in(:services).select { |unit| unit['file_path'].include?('app/services/ledger/') }

    expect(published.map { |unit| unit['identifier'] }).to match_array(constants.map(&:name))
    published.each do |unit|
      expect(unit.dig('metadata', 'methods').map { |entry| entry['owner'] }).to eq([unit['identifier']])
    end
  end

  it 'resolves the Post -> Comment association as a dependency edge' do
    post_unit = find_unit(:models, 'Post')
    expect(post_unit).not_to be_nil

    targets = (post_unit['dependencies'] || []).map { |d| d['target'] }
    expect(targets).to include('Comment')

    graph = JSON.parse(File.read(File.join(payload_dir, 'dependency_graph.json')))
    expect(graph).not_to be_empty
    expect(graph.fetch('reverse_via').fetch('Comment')).to include(
      include('source' => 'Post', 'source_type' => 'model', 'via' => 'has_many')
    )
  end

  it 'keeps navigation edges to real routes whose names resemble filesystem or asset helpers' do
    routes = ActionDispatch::Routing::RouteSet.new
    routes.draw do
      get '/files/:id', to: 'files#show', as: :file
      get '/images/:id', to: 'images#show', as: :image
      get '/videos/:id', to: 'videos#show', as: :video
      get '/logs', to: 'logs#index', as: :log
      get '/downloads/:id', to: 'downloads#show', as: :download
      root 'posts#index'
    end
    allow(Rails.application).to receive(:routes).and_return(routes)
    extractor = Woods::Extractors::ControllerExtractor.new
    source = 'file_path(1); image_url(1); video_path(1); log_path; download_url(1); root_path; tmp_path; asset_path'

    dependencies = extractor.send(:scan_navigation_dependencies, source, via_type: :redirect_to)

    expect(dependencies).to match_array(%w[Files Images Videos Logs Downloads Posts].map do |name|
      { type: :controller, target: "#{name}Controller", via: :redirect_to }
    end)
  end

  it 'extracts mounts, redirects, and Rack endpoints from a real route table' do
    stub_const('ApiFallback', Class.new { def call(_env) = [410, {}, []] })
    routes = ActionDispatch::Routing::RouteSet.new
    routes.draw do
      mount ->(_env) { [200, {}, []] } => '/cable'
      get '/settings', to: redirect('/account/settings')
      get '/start', to: redirect(path: '/home', status: 302)
      get '/old', to: redirect { |_params, _request| '/new' }
      match '/v1/*unmatched_route', to: ApiFallback.new, via: :all
      constraints(subdomain: 'www') { root to: redirect('https://example.test/') }
      get '/posts', to: 'posts#index'
    end
    allow(Rails.application).to receive(:routes).and_return(routes)

    extracted = Woods::Extractors::RouteExtractor.new.extract_all
    units = extracted.select { |unit| unit.type == :route }.to_h { |unit| [unit.identifier, unit] }

    # The dummy app's own route file is a unit of its own beside the routes.
    expect(extracted.reject { |unit| unit.type == :route }.map { |unit| [unit.type, unit.identifier] })
      .to eq([[:route_file, 'config/routes.rb']])
    expect(units.keys).to contain_exactly(
      'ANY /cable (mount)', 'GET /settings (redirect)', 'GET /start (redirect)', 'GET /old (redirect)',
      'ANY /v1/*unmatched_route (rack_endpoint)', 'GET / [subdomain=www] (redirect)', 'GET /posts'
    )
    expect(units['ANY /cable (mount)'].metadata).to include(kind: 'mount', app: 'Proc')
    expect(units['GET /settings (redirect)'].metadata).to include(redirect_target: '/account/settings',
                                                                  redirect_status: 301)
    expect(units['GET /start (redirect)'].metadata).to include(redirect_target: 'path=/home', redirect_status: 302)
    expect(units['GET /old (redirect)'].metadata).to include(redirect_target: 'dynamic')
    expect(units['ANY /v1/*unmatched_route (rack_endpoint)'].metadata).to include(app: 'ApiFallback')
    expect(units.values.reject { |unit| unit.identifier == 'GET /posts' }.flat_map(&:dependencies)).to be_empty
  end

  it 'reports declared job and service parameters without names from default expressions' do
    job_params = find_unit(:jobs, 'SignatureJob').fetch('metadata').fetch('perform_params')
    service_params = find_unit(:services, 'SignatureService').fetch('metadata').fetch('initialize_params')
    names = %w[user_id values rest required notify options block]
    expect(job_params.map { |param| param.fetch('name') }).to eq(names)
    expect(service_params.map { |param| param.fetch('name') }).to eq(names)
    expect(job_params.map { |param| param.fetch('has_default') }).to eq([false, true, false, false, true, false, false])
    expect(service_params.map do |param|
      param.fetch('has_default')
    end).to eq([false, true, false, false, true, false, false])
    expect(job_params.map { |param| param.fetch('splat') }).to eq([nil, nil, 'single', nil, nil, 'double', nil])
    expect(service_params.map { |param| param.fetch('keyword') }).to eq([false, false, false, true, true, true, false])
    expect(SignatureJob.instance_method(:perform).parameters.map(&:last).map(&:to_s)).to eq(names)
    expect(SignatureService.instance_method(:initialize).parameters.map(&:last).map(&:to_s)).to eq(names)
  end

  it 'records git provenance (resolved or "unknown"), never crashing on a non-repo dummy' do
    expect(manifest).to have_key('git_branch')
    expect(manifest).to have_key('git_sha')
  end

  # End-to-end Obsidian export (B-056) against the *real* extraction output above
  # — not synthetic fixtures. Confirms the exporter consumes genuine artifacts
  # (manifest, dependency_graph.json, per-unit JSON) and produces a coherent vault.
  describe 'Obsidian vault export' do
    before(:all) do
      require 'stringio'
      require 'yaml'
      require 'woods/obsidian/vault_exporter'
      @vault_dir = Dir.mktmpdir('woods_obsidian')
      @export_stats = Woods::Obsidian::VaultExporter.new(
        index_dir: @output_dir, vault_path: @vault_dir, output: StringIO.new
      ).export_all
    end

    after(:all) { FileUtils.rm_rf(@vault_dir) if @vault_dir }

    def vault_read(rel)
      File.read(File.join(@vault_dir, rel), encoding: 'UTF-8')
    end

    it 'writes a note per application model with valid flat frontmatter' do
      expect(@export_stats[:exported]).to be > 0
      expect(File).to exist(File.join(@vault_dir, 'models/Post.md'))
      expect(File).to exist(File.join(@vault_dir, 'models/Comment.md'))
      fm = YAML.safe_load(vault_read('models/Post.md').split("\n---\n").first)
      expect(fm).to include('id' => 'Post', 'type' => 'model', 'woods_managed' => true)
    end

    it 'encodes the real Post -> Comment dependency as a resolvable wikilink' do
      expect(vault_read('models/Post.md')).to include('[[models/Comment|Comment]]')
    end

    it 'emits no dangling wikilinks across the whole vault' do
      Dir.glob(File.join(@vault_dir, '**', '*.md')).each do |file|
        File.read(file, encoding: 'UTF-8').scan(/\[\[([^\]|#^]+)[|\]]/).flatten.uniq.each do |target|
          expect(File).to(exist(File.join(@vault_dir, "#{target}.md")), "dangling link [[#{target}]] in #{file}")
        end
      end
    end

    it 'writes a machine sidecar with a bijective id<->path manifest and a verbatim graph copy' do
      manifest = JSON.parse(vault_read('_woods/manifest.json'))
      expect(manifest['notes']).not_to be_empty
      manifest['notes'].each { |id, info| expect(manifest['paths'][info['path']]).to eq(id) }
      expect(File).to exist(File.join(@vault_dir, '_woods/dependency_graph.json'))
    end

    it 'is idempotent — a second export produces byte-identical notes' do
      before_bytes = File.binread(File.join(@vault_dir, 'models/Post.md'))
      Woods::Obsidian::VaultExporter.new(
        index_dir: @output_dir, vault_path: @vault_dir, output: StringIO.new
      ).export_all
      expect(File.binread(File.join(@vault_dir, 'models/Post.md'))).to eq(before_bytes)
    end
  end

  describe 'public extraction publication failures' do
    around do |example|
      previous_output = Woods.configuration.output_dir
      Dir.mktmpdir('woods_public_publish') do |dir|
        Woods.configuration.output_dir = dir
        Woods.extract!
        example.run
      end
    ensure
      Woods.configuration.output_dir = previous_output
    end

    # An incremental run or refresh that alters no unit publishes nothing, and
    # spec/dummy is never edited here. Making the published unit stale gives
    # the run real work, so it has to publish. The file is replaced, not
    # rewritten in place: payload files are hardlinked across generations.
    def stale_published_unit(dir, type_dir, identifier)
      payload = Woods::Generation.new(output_dir: dir).payload_dir
      path = Dir[payload.join(type_dir, '*.json').to_s].find do |file|
        JSON.parse(File.read(file))['identifier'] == identifier
      end
      data = JSON.parse(File.read(path))
      data['source_code'] = "# stale\n#{data['source_code']}"
      File.write("#{path}.stale", JSON.generate(data))
      File.rename("#{path}.stale", path)
    end

    %i[extract! extract_changed!].each do |operation|
      it "raises from #{operation} and retains the prior published generation" do
        dir = Woods.configuration.output_dir.to_s
        marker = File.join(dir, 'generation.json')
        before_bytes = File.binread(marker)
        stale_published_unit(dir, 'models', 'Post') if operation == :extract_changed!
        allow(Woods::AtomicFile).to receive(:write).and_wrap_original do |method, path, content|
          raise Errno::EACCES, 'publication blocked' if path.to_s == marker

          method.call(path, content)
        end

        expect do
          operation == :extract! ? Woods.extract! : Woods.extract_changed!(['app/models/post.rb'])
        end.to raise_error(Woods::ExtractionError, /Could not publish generation/)
        expect(File.binread(marker)).to eq(before_bytes)
        expect(Woods::MCP::IndexReader.new(dir).find_unit('Post', type: 'model')).not_to be_nil
        expect(File).not_to exist(File.join(dir, 'extraction.lock'))
      end
    end

    %i[full incremental refresh].each do |mode|
      it "refuses a pre-mutation whole-extractor failure during #{mode} and can retry the complete run" do
        dir = Woods.configuration.output_dir.to_s
        generation = Woods::Generation.new(output_dir: dir)
        before_token = generation.current.token
        before_manifest = File.binread(generation.payload_dir.join('manifest.json'))
        stale_published_unit(dir, 'controllers', 'PostsController') unless mode == :full
        failed = Woods::Extractors::RouteExtractor
        allow_any_instance_of(failed).to receive(:extract_all)
          .and_raise(Woods::ExtractionError, 'route table unavailable')
        runner = Woods::Extractor.new(output_dir: dir)
        run = lambda do
          case mode
          when :full then runner.extract_all
          when :incremental then runner.extract_changed(['config/routes.rb'])
          when :refresh then runner.refresh(:middleware, :routes)
          end
        end

        expect { run.call }.to raise_error(Woods::ExtractionError, /routes|route table/)
        expect(generation.current.token).to eq(before_token)
        expect(File.binread(generation.payload_dir.join('manifest.json'))).to eq(before_manifest)
        expect(Woods::MCP::IndexReader.new(dir).find_unit('Post', type: 'model')).not_to be_nil

        allow_any_instance_of(failed).to receive(:extract_all).and_call_original
        run.call
        runner.raise_on_publication_failure!
        expect(generation.current.token).not_to eq(before_token)
      end
    end
  end

  # Full-path flow precomputation is fail closed: a failure anywhere in the
  # flow family must abort the extraction before publish_generation, leaving
  # the previously published generation resolved, readable, and byte-identical.
  # The aborted run's payload directory (gen-N+1) stays on disk but
  # unreachable — nothing points at it, and the next run's PayloadStore#create
  # empties that same unbumped-generation-numbered directory before writing
  # into it again. Kept separate from spec/extractors/flow_incremental_spec
  # per the established assertion separation.
  describe 'flow precomputation (full path, fail closed)' do
    before(:all) do
      @flow_dir = Dir.mktmpdir('woods_flow_full')
      Woods.configuration.precompute_flows = true
      Woods::Extractor.new(output_dir: @flow_dir).extract_all
    end

    after(:all) do
      Woods.configuration.precompute_flows = false
      FileUtils.rm_rf(@flow_dir) if @flow_dir
    end

    def flow_payload_dir
      Woods::Generation.new(output_dir: @flow_dir).payload_dir.to_s
    end

    def generation_bytes
      File.read(File.join(@flow_dir, 'generation.json'))
    end

    def flow_snapshot
      flows = File.join(flow_payload_dir, 'flows')
      Dir[File.join(flows, '*.json')].to_h { |p| [File.basename(p), File.read(p)] }
    end

    def full_extract
      Woods::Extractor.new(output_dir: @flow_dir).extract_all
    end

    it 'aborts publication when one action fails to assemble' do
      before_bytes = generation_bytes

      assembler = instance_double(Woods::FlowAssembler)
      allow(Woods::FlowAssembler).to receive(:new).and_return(assembler)
      allow(assembler).to receive(:assemble).and_raise(StandardError, 'broken route table')

      expect { full_extract }.to raise_error(Woods::ExtractionError, /broken route table/)

      expect(generation_bytes).to eq(before_bytes)
    end

    it 'aborts publication when the flow index write fails' do
      before_bytes = generation_bytes

      failed = false
      allow(Woods::AtomicFile).to receive(:write).and_wrap_original do |original, path, content|
        if !failed && path.to_s.end_with?('flow_index.json')
          failed = true
          raise Woods::ExtractionError, 'disk full'
        end
        original.call(path, content)
      end

      expect { full_extract }.to raise_error(Woods::ExtractionError, /disk full/)

      expect(generation_bytes).to eq(before_bytes)
    end

    it 'aborts publication when the controller annotation write fails' do
      before_bytes = generation_bytes

      # The annotation rewrite is the run's only controller JSON write whose
      # serialized content carries metadata.flow_paths.
      allow(Woods::AtomicFile).to receive(:write).and_wrap_original do |original, path, content|
        if path.to_s.include?('/controllers/') && content.to_s.include?('"flow_paths"')
          raise Woods::ExtractionError, 'disk full'
        end

        original.call(path, content)
      end

      expect { full_extract }.to raise_error(Woods::ExtractionError, /disk full/)

      expect(generation_bytes).to eq(before_bytes)
    end

    it 'leaves the previously published generation readable and unchanged' do
      before_bytes = generation_bytes
      before_flows = flow_snapshot
      before_manifest = File.read(File.join(flow_payload_dir, 'manifest.json'))
      before_graph = File.read(File.join(flow_payload_dir, 'dependency_graph.json'))

      allow(Woods::AtomicFile).to receive(:write).and_wrap_original do |original, path, content|
        raise Woods::ExtractionError, 'disk full' if path.to_s.end_with?('flow_index.json')

        original.call(path, content)
      end

      expect { full_extract }.to raise_error(Woods::ExtractionError, /disk full/)

      # Read through the published generation pointer, mirroring the
      # incremental injections' assertion shape.
      expect(generation_bytes).to eq(before_bytes)
      expect(flow_snapshot).to eq(before_flows)
      expect(File.read(File.join(flow_payload_dir, 'manifest.json'))).to eq(before_manifest)
      expect(File.read(File.join(flow_payload_dir, 'dependency_graph.json'))).to eq(before_graph)
    end
  end

  # B-184: discovery was `component_base.descendants` after `eager_load!`, so
  # a component under an autoloaded but not eager-loaded subtree of app/views
  # was never a descendant, and never indexed. The dummy app keeps
  # `Ui::CardComponent` in exactly that position.
  describe 'components outside the eager-load paths' do
    it 'indexes a component under an autoloaded subtree of app/views' do
      expect(find_unit(:components, 'Ui::CardComponent')).not_to be_nil
    end

    it 'records the file it was read from' do
      unit = find_unit(:components, 'Ui::CardComponent')

      expect(unit['file_path']).to eq('app/views/ui/card_component.rb')
    end

    it 'still indexes a component the eager load did reach' do
      expect(find_unit(:components, 'BadgeComponent')).not_to be_nil
    end

    it 'leaves view_components empty, since ViewComponent::Base is undefined here' do
      expect(defined?(ViewComponent::Base)).to be_nil
      expect(units_in(:view_components)).to be_empty
    end
  end

  describe 'multi-database metadata (#280)' do
    let(:post) { find_unit(:models, 'Post') }
    let(:comment) { find_unit(:models, 'Comment') }
    let(:expected_database) { ActiveRecord::Base.respond_to?(:connection_db_config) ? 'primary' : nil }

    it 'records the database a model resolves to, or nil where Rails cannot say' do
      expect(post['metadata']['database']).to eq(expected_database)
    end

    it 'annotates association entries with both databases and the disable_joins flag' do
      assoc = comment['metadata']['associations'].find { |a| a['name'] == 'post' }

      expect(assoc).to include('from_db' => expected_database, 'to_db' => expected_database, 'disable_joins' => false)
    end

    it 'records foreign keys as an array' do
      expect(comment['metadata']['foreign_keys']).to be_an(Array)
    end

    it 'carries the database and table onto the model graph node' do
      graph = JSON.parse(File.read(File.join(payload_dir, 'dependency_graph.json')))
      node = graph['nodes']['Post']

      expect(node['table']).to eq('posts')
      expect(node['database']).to eq(expected_database)
    end
  end

  describe 'action-specific route dispatch' do
    it 'publishes resolved target_member across graph, reverse_via, PublishedIndex, traversal, and path' do
      require 'woods/published_index'
      require 'woods/mcp/path_tool'

      route_unit = find_unit(:routes, 'GET /posts')
      expect(route_unit['dependencies']).to include(
        'type' => 'controller', 'target' => 'PostsController', 'via' => 'route_dispatch',
        'target_member' => { 'kind' => 'action', 'name' => 'index' }
      )

      graph = JSON.parse(Woods::AtomicFile.read(File.join(payload_dir, 'dependency_graph.json')))
      index_line = PostsController.instance_method(:index).source_location.last
      create_line = PostsController.instance_method(:create).source_location.last

      posts_get = graph['edges']['GET /posts'].find { |edge| edge['via'] == 'route_dispatch' }
      posts_post = graph['edges']['POST /posts'].find { |edge| edge['via'] == 'route_dispatch' }
      expect(posts_get['target_member']).to include(
        'kind' => 'action', 'name' => 'index', 'resolution' => 'resolved',
        'owner' => 'PostsController', 'defined_in' => 'PostsController',
        'file' => 'app/controllers/posts_controller.rb', 'line' => index_line
      )
      expect(posts_post['target_member']).to include(
        'kind' => 'action', 'name' => 'create', 'resolution' => 'resolved',
        'owner' => 'PostsController', 'defined_in' => 'PostsController',
        'file' => 'app/controllers/posts_controller.rb', 'line' => create_line
      )

      reverse_members = graph['reverse_via']['PostsController']
                        .select { |rec| rec['via'] == 'route_dispatch' }
                        .to_h { |rec| [rec['source'], rec['target_member']] }
      expect(reverse_members['GET /posts']).to include('name' => 'index', 'resolution' => 'resolved')
      expect(reverse_members['POST /posts']).to include('name' => 'create', 'resolution' => 'resolved')

      Woods::PublishedIndex.open(@output_dir) do |index|
        edge = index.edges(via: :route_dispatch).find { |e| e[:from] == 'GET /posts' }
        expect(edge[:target_member]).to include('name' => 'index', 'resolution' => 'resolved',
                                                'owner' => 'PostsController')
      end

      reader = Woods::MCP::IndexReader.new(@output_dir)
      explained = reader.traverse_dependents('PostsController', depth: 1, explain: true)
      explained_route = explained[:explanation][:edges].values.find do |edge|
        edge[:source][:identifier] == 'GET /posts' && edge[:via] == 'route_dispatch'
      end
      expect(explained_route[:target_member]).to include('name' => 'index', 'resolution' => 'resolved',
                                                         'owner' => 'PostsController')

      path = Woods::MCP::PathTool.call(reader, from: 'GET /posts', to: 'Post')
      expect(path).to include(found: true, hop_count: 2)
      expect(path[:hops].first[:target_member]).to include(name: 'index', resolution: 'resolved',
                                                           owner: 'PostsController')
    end

    it 'resolves inherited, concern, dynamic, missing, unresolved, and non-controller routes and stays fresh on edit' do
      concern_rel = 'app/controllers/concerns/probe_dispatch_concern.rb'
      base_rel = 'app/controllers/probe_base_controller.rb'
      child_rel = 'app/controllers/probe_items_controller.rb'
      dynamic_rel = 'app/controllers/probe_dynamic_controller.rb'
      dynamic_view_rel = 'app/views/probe_dynamic/anything.html.erb'
      concern_path = Rails.root.join(concern_rel).to_s
      base_path = Rails.root.join(base_rel).to_s
      child_path = Rails.root.join(child_rel).to_s
      dynamic_path = Rails.root.join(dynamic_rel).to_s
      dynamic_view_path = Rails.root.join(dynamic_view_rel).to_s
      inc_dir = Dir.mktmpdir('woods_probe_inc')
      full_dir = Dir.mktmpdir('woods_probe_full')

      FileUtils.mkdir_p(File.dirname(concern_path))
      FileUtils.mkdir_p(File.dirname(dynamic_view_path))
      File.write(concern_path, <<~RUBY)
        # frozen_string_literal: true

        module ProbeDispatchConcern
          extend ActiveSupport::Concern

          def from_concern
            head :ok
          end
        end
      RUBY
      File.write(base_path, <<~RUBY)
        # frozen_string_literal: true

        class ProbeBaseController < ApplicationController
          def from_parent
            head :ok
          end
        end
      RUBY
      File.write(child_path, <<~RUBY)
        # frozen_string_literal: true

        class ProbeItemsController < ProbeBaseController
          include ProbeDispatchConcern

          def own_action
            head :ok
          end
        end
      RUBY
      File.write(dynamic_path, <<~RUBY)
        # frozen_string_literal: true

        class ProbeDynamicController < ApplicationController
          def action_missing(_name)
            head :ok
          end
        end
      RUBY
      File.write(dynamic_view_path, "<p>dynamic template</p>\n")

      load concern_path
      load base_path
      load child_path
      load dynamic_path

      Rails.application.routes.draw do
        get '/probe/own', to: 'probe_items#own_action'
        get '/probe/parent', to: 'probe_items#from_parent'
        get '/probe/concern', to: 'probe_items#from_concern'
        get '/probe/missing', to: 'probe_items#nonexistent'
        get '/probe/dynamic', to: 'probe_dynamic#anything'
        get '/probe/ghost', to: 'probe_ghost#index'
        get '/probe/redirect', to: redirect('/probe/own')
      end

      Woods::Extractor.new(output_dir: inc_dir).extract_all
      inc_payload = Woods::Generation.new(output_dir: inc_dir).payload_dir
      graph = JSON.parse(Woods::AtomicFile.read(File.join(inc_payload, 'dependency_graph.json')))

      expect(graph['edges']['GET /probe/own'].first['target_member']).to include(
        'kind' => 'action', 'name' => 'own_action', 'resolution' => 'resolved',
        'owner' => 'ProbeItemsController', 'defined_in' => 'ProbeItemsController', 'file' => child_rel
      )
      expect(graph['edges']['GET /probe/parent'].first['target_member']).to include(
        'kind' => 'action', 'name' => 'from_parent', 'resolution' => 'resolved',
        'owner' => 'ProbeBaseController', 'defined_in' => 'ProbeBaseController', 'file' => base_rel
      )
      expect(graph['edges']['GET /probe/concern'].first['target_member']).to include(
        'kind' => 'action', 'name' => 'from_concern', 'resolution' => 'resolved',
        'owner' => 'ProbeDispatchConcern', 'defined_in' => 'ProbeDispatchConcern', 'file' => concern_rel
      )
      expect(graph['edges']['GET /probe/missing'].first['target_member']).to eq(
        'kind' => 'action', 'name' => 'nonexistent', 'resolution' => 'missing_action'
      )
      expect(graph['nodes']).to have_key('probe_dynamic/anything.html.erb')
      expect(graph['edges']['GET /probe/dynamic'].first['target_member']).to eq(
        'kind' => 'action', 'name' => 'anything', 'resolution' => 'dynamic_action'
      )
      expect(Woods::DependencyGraph.from_h(graph).edge_records('GET /probe/dynamic').first[:target_member]).to eq(
        kind: 'action', name: 'anything', resolution: 'dynamic_action'
      )
      expect(graph['edges']['GET /probe/ghost'].first['target_member']).to eq(
        'kind' => 'action', 'name' => 'index', 'resolution' => 'unresolved_controller'
      )
      expect(graph['edges']['GET /probe/redirect (redirect)'].map { |edge| edge['via'] })
        .not_to include('route_dispatch')

      # Edit controller without touching config/routes.rb: remove `own_action`
      File.write(child_path, <<~RUBY)
        # frozen_string_literal: true

        class ProbeItemsController < ProbeBaseController
          include ProbeDispatchConcern
        end
      RUBY
      ProbeItemsController.send(:remove_method, :own_action)
      ProbeItemsController.clear_action_methods! if ProbeItemsController.respond_to?(:clear_action_methods!)

      Woods::Extractor.new(output_dir: inc_dir).extract_changed([child_rel])
      Woods::Extractor.new(output_dir: full_dir).extract_all

      inc_after = JSON.parse(Woods::AtomicFile.read(File.join(Woods::Generation.new(output_dir: inc_dir).payload_dir,
                                                              'dependency_graph.json')))
      full_after = JSON.parse(Woods::AtomicFile.read(File.join(Woods::Generation.new(output_dir: full_dir).payload_dir,
                                                               'dependency_graph.json')))

      expect(inc_after['edges']['GET /probe/own'].first['target_member']).to eq(
        'kind' => 'action', 'name' => 'own_action', 'resolution' => 'missing_action'
      )
      expect(inc_after['edges']['GET /probe/own']).to eq(full_after['edges']['GET /probe/own'])
      expect(inc_after['edges']['GET /probe/dynamic']).to eq(full_after['edges']['GET /probe/dynamic'])
      expect(inc_after['edges']['GET /probe/dynamic'].first['target_member']).to eq(
        'kind' => 'action', 'name' => 'anything', 'resolution' => 'dynamic_action'
      )
      expect(Woods::DependencyGraph.from_h(inc_after).edge_records('GET /probe/dynamic').first[:target_member]).to eq(
        kind: 'action', name: 'anything', resolution: 'dynamic_action'
      )
      expect(inc_after['reverse_via']['ProbeItemsController'])
        .to eq(full_after['reverse_via']['ProbeItemsController'])
    ensure
      %i[ProbeItemsController ProbeBaseController ProbeDynamicController ProbeDispatchConcern].each do |const|
        Object.send(:remove_const, const) if Object.const_defined?(const)
      end
      FileUtils.rm_f([concern_path, base_path, child_path, dynamic_path, dynamic_view_path])
      FileUtils.rm_rf(File.dirname(dynamic_view_path)) if dynamic_view_path
      Rails.application.reload_routes!
      FileUtils.rm_rf(inc_dir) if inc_dir
      FileUtils.rm_rf(full_dir) if full_dir
    end
  end
end

RSpec.describe 'Middleware extraction across Rails processes', :booted_app do
  def extract_stack(setting)
    script = File.expand_path('../fixtures/middleware/boot.rb', __dir__)
    output, error, status = Open3.capture3({ 'MIDDLEWARE_SETTING' => setting },
                                           RbConfig.ruby, '-Ilib', script)
    expect(status.success?).to be(true), error
    JSON.parse(output.lines.last.force_encoding('UTF-8'))
  end

  it 'preserves the complete metadata, source and hash across independent boots' do
    first = extract_stack('first')
    expect(extract_stack('first')).to eq(first)
    expect(first.fetch('source')).to include('#<Thing:0x123abc>')
    changed = extract_stack('second')
    expect(changed.fetch('metadata')).not_to eq(first.fetch('metadata'))
    expect(changed.fetch('source')).not_to eq(first.fetch('source'))
    expect(changed.fetch('hash')).not_to eq(first.fetch('hash'))
  end
end

RSpec.describe 'Optional ActionMailer extraction', :booted_app do
  { 'absent' => [], 'gem_only' => [], 'app' => ['LocalMailer'] }.each do |mode, expected|
    it "publishes a valid API-only index with mailer mode #{mode}" do
      script = File.expand_path('../fixtures/optional_mailer/boot.rb', __dir__)
      output, error, status = Open3.capture3({ 'MAILER_MODE' => mode }, RbConfig.ruby, '-Ilib', script)
      expect(status.success?).to be(true), error
      result = JSON.parse(output.lines.last.force_encoding('UTF-8'))

      expect(result).to include('valid' => true, 'errors' => [], 'discoverable' => expected,
                                'extracted' => expected, 'published' => expected)
      expect(result.fetch('framework_loaded')).to eq(mode != 'absent')
    end
  end
end

RSpec.describe 'Optional GraphQL extraction', :booted_app do
  it 'publishes all schemas and resolver families consistently through full, incremental, refresh and packaged MCP' do
    script = File.expand_path('../fixtures/optional_graphql/boot.rb', __dir__)
    output, error, status = Open3.capture3(RbConfig.ruby, '-Ilib', script)
    expect(status.success?).to be(true), "#{error}\n#{output}"
    result = JSON.parse(output.lines.last.force_encoding('UTF-8'))
    expect(result.fetch('checks')).to include('three working schemas', 'schema source and metadata',
                                              'healthy enum metadata comes from runtime reflection',
                                              'packaged MCP typed lookup and source search',
                                              'root promotion full/incremental equivalence',
                                              'root demotion full/incremental equivalence',
                                              'GraphQL refresh full equivalence',
                                              'plain Ruby resolver helper retains historical identity and source',
                                              'helper edit full/incremental equivalence',
                                              'unchanged GraphQL type targets a constant created later',
                                              'later GraphQL reference target full/incremental equivalence',
                                              'unchanged GraphQL type withdraws the edge with its target')
  end
end

RSpec.describe 'Once-loader extraction across Rails processes', :booted_app do
  it 'publishes declared once-owned children with their loader rules through full and incremental extraction' do
    script = File.expand_path('../fixtures/once_loader/boot.rb', __dir__)
    output, error, status = Open3.capture3(RbConfig.ruby, '-Ilib', script)
    expect(status.success?).to be(true), "#{error}\n#{output}"
    result = JSON.parse(output.lines.last.force_encoding('UTF-8'))

    expect(result).to include('valid' => true, 'incremental_equivalent' => true)
    if Gem::Version.new(result.fetch('rails')) >= Gem::Version.new('7.1')
      expect(result.fetch('autoload_lib_once')).to be(true)
    end
    expect(result.fetch('identifiers')).to contain_exactly('OnceKit::Container::API', 'OnceKit::Container::Parser',
                                                           'OnceKit::Container::Renderer', 'OnceNamespace::Tool',
                                                           'OnceCollapsed')
  end
end

RSpec.describe 'Model callbacks across Rails processes', :booted_app do
  it 'preserves framework callbacks, metadata and chunk hashes across independent boots' do
    results = Array.new(2) do
      script = File.expand_path('../fixtures/model_callbacks/boot.rb', __dir__)
      output, error, status = Open3.capture3(RbConfig.ruby, '-Ilib', script)
      expect(status.success?).to be(true), error
      JSON.parse(output.lines.last.force_encoding('UTF-8'))
    end

    expect(results.last).to eq(results.first)
    unit = results.first.fetch('unit')
    filter = results.first.fetch('framework_filter')
    # Gem-relative on every machine, so the index never carries a host path (LOS-127),
    # and written by the framework (LOS-128).
    gem_dir = '(?:activerecord-[^/]+|rails-[^/]+/activerecord)'
    builder = 'lib/active_record/associations/builder/association\.rb'
    expect(filter).to match(%r{\A#<(?:lambda|Proc) #{gem_dir}/#{builder}:\d+>\z})
    expect(unit.fetch('metadata').fetch('callbacks')).to include(
      a_hash_including('type' => 'before_destroy', 'kind' => 'before', 'filter' => filter, 'origin' => 'framework')
    )
    chunk = unit.fetch('chunks').find { |entry| entry.fetch('chunk_type') == 'callbacks' }
    expect(chunk.fetch('content')).to include(filter)
    expect(chunk.fetch('content_hash')).to eq(Digest::SHA256.hexdigest(chunk.fetch('content')))
    results.first.fetch('object_filters').tally.each do |label, count|
      matches = unit.fetch('metadata').fetch('callbacks').count do |entry|
        entry['type'] == 'before_save' && entry['filter'] == label
      end
      expect(matches).to eq(count), "missing or merged callback objects: #{label}"
      expect(chunk.fetch('content')).to include(label)
    end
  end
end

# Model origin (#995): who first defined each model's constant. The fixture's
# table, with the expected origin per model, is in spec/fixtures/model_origin/boot.rb.
RSpec.describe 'Model origin across extraction modes in a real Rails process', :booted_app do
  before(:all) do
    script = File.expand_path('../fixtures/model_origin/boot.rb', __dir__)
    output, error, status = Open3.capture3(RbConfig.ruby, '-Ilib', script)
    raise "model origin fixture failed:\n#{error}" unless status.success?

    @result = JSON.parse(output.lines.last)
  end

  # Before Rails 7.1, SchemaMigration and InternalMetadata are Active Record
  # models the framework defines; from 7.1 they are plain classes, not models.
  def framework_models
    return {} if Gem::Version.new(@result.fetch('rails')) >= Gem::Version.new('7.1')

    %w[ActiveRecord::InternalMetadata ActiveRecord::SchemaMigration].to_h do |name|
      [name, { 'origin' => 'framework', 'file_path' => 'activerecord' }]
    end
  end

  it 'publishes app, gem, framework and unknown origins from each defining file' do
    expected = {
      'Post' => { 'origin' => 'app', 'file_path' => 'app/models/post.rb' },
      'CatalogKit::Listing' => { 'origin' => 'gem', 'file_path' => 'catalog_kit_gem/catalog_kit/listing.rb' },
      'VendoredRecord' => { 'origin' => 'unknown', 'file_path' => 'vendor/models/vendored_record.rb' },
      'StrayRecord' => { 'origin' => 'unknown', 'file_path' => 'elsewhere/stray_record.rb' }
    }

    expect(@result.fetch('full')).to include(expected.merge(framework_models))
    expect(@result.fetch('full').key?('ActiveRecord::SchemaMigration')).to eq(framework_models.any?)
  end

  it 'keeps a reopened gem model at gem while its file_path names the application file' do
    expect(@result.fetch('full').fetch('CatalogKit::Item'))
      .to eq('origin' => 'gem', 'file_path' => 'app/models/catalog_kit/item.rb')
  end

  it 'publishes the same origins after an incremental run and a refresh as after a full extraction' do
    expect(@result.fetch('incremental')).to eq(@result.fetch('full'))
    expect(@result.fetch('refresh')).to eq(@result.fetch('full'))
    expect(@result.fetch('incremental_differences')).to eq([])
    expect(@result.fetch('refresh_differences')).to eq([])
  end
end

RSpec.describe 'Controller callbacks across Rails processes', :booted_app do
  def extract_callbacks(kind)
    script = File.expand_path('../fixtures/controller_callbacks/boot.rb', __dir__)
    output, error, status = Open3.capture3({ 'CALLBACK_KIND' => kind }, RbConfig.ruby, '-Ilib', script)
    expect(status.success?).to be(true), error
    JSON.parse(output.lines.last.force_encoding('UTF-8'))
  end

  it 'keeps filter metadata, source hashes and action chunks stable across independent roots and boots' do
    first = extract_callbacks('proc')
    expect(extract_callbacks('proc')).to eq(first)
    expect(first.fetch('source_code')).to include('#<Proc app/controllers/callbacks_controller.rb:4>',
                                                  'if: #<lambda app/controllers/callbacks_controller.rb:5>',
                                                  'unless: #<Proc app/controllers/callbacks_controller.rb:5>',
                                                  'if: :enabled?; unless: :disabled?')
    expect(first.fetch('chunks')).not_to be_empty
    expect(JSON.generate(first)).not_to match(/#<Proc:0x/)

    changed = extract_callbacks('lambda')
    expect(changed.fetch('metadata')).not_to eq(first.fetch('metadata'))
    expect(changed.fetch('source_hash')).not_to eq(first.fetch('source_hash'))
    expect(changed.fetch('chunks')).not_to eq(first.fetch('chunks'))
  end
end

RSpec.describe 'Resolved filter applicability in a real Rails process (W-8)', :booted_app do
  before(:all) do
    script = File.expand_path('../fixtures/filter_applicability/boot.rb', __dir__)
    output, error, status = Open3.capture3(RbConfig.ruby, '-Ilib', script)
    raise "filter applicability fixture failed:\n#{error}" unless status.success?

    @published = JSON.parse(output.lines.last.force_encoding('UTF-8')).fetch('units')
  end

  attr_reader :published

  # The forgery-protection filters come from a framework macro; their owner
  # depends on whether the Rails version's Base already declares them.
  def app_filters(entries)
    entries.reject { |entry| entry['filter'].start_with?('verify_') }
  end

  def applicability(entries)
    app_filters(entries).to_h do |entry|
      [entry['filter'], entry.slice('owner', 'applies_to', 'applicability', 'only', 'except')]
    end
  end

  it 'publishes each filter’s owner and the admitted actions it applies to, inherited and concern-supplied alike' do
    units = published
    articles = units.fetch('ArticlesController')['metadata']

    expect(articles['actions']).to contain_exactly('edit', 'health', 'index', 'show')
    expect(app_filters(articles['filters']).map { |entry| entry['filter'] })
      .to eq(%w[require_login set_locale track_visit set_article log_render])
    expect(applicability(articles['filters'])).to eq(
      'require_login' => { 'owner' => 'SignedIn', 'applies_to' => %w[edit health index show],
                           'applicability' => 'conditional' },
      'set_locale' => { 'owner' => 'ApplicationController', 'applies_to' => %w[edit health index show],
                        'applicability' => 'resolved' },
      'track_visit' => { 'owner' => 'ApplicationController', 'applies_to' => %w[edit show],
                         'applicability' => 'resolved', 'except' => %w[health index] },
      'set_article' => { 'owner' => 'ArticlesController', 'applies_to' => %w[edit show],
                         'applicability' => 'resolved', 'only' => %w[edit show] },
      'log_render' => { 'owner' => 'ArticlesController', 'applies_to' => %w[edit health index show],
                        'applicability' => 'conditional' }
    )
    expect(articles['filters'].find { |entry| entry['filter'] == 'require_login' })
      .to include('unless' => ':public_page?')
    expect(applicability(units.fetch('DigestMailer')['metadata']['callbacks'])).to eq(
      'load_digest' => { 'owner' => 'DigestMailer', 'applies_to' => %w[daily], 'applicability' => 'resolved',
                         'except' => %w[weekly] }
    )
  end

  it 'attributes action facts only to the filters whose applies_to admits the action (W-7 and W-8 agree)' do
    units = published
    drafts = units.fetch('DraftsController')['metadata']
    set_article = drafts['filters'].find { |entry| entry['filter'] == 'set_article' }

    expect(set_article).to include('owner' => 'ArticlesController', 'applies_to' => %w[show],
                                   'applicability' => 'resolved')
    expect(drafts.dig('action_facts', 'show', 'assigns').map { |fact| fact['method'] }).to include('set_article')
    expect(drafts.dig('action_facts', 'edit', 'assigns').map { |fact| fact['method'] }).not_to include('set_article')
    units.values.select { |unit| unit['type'] == 'controller' }.each do |unit|
      filters = unit.dig('metadata', 'filters')
      unit.dig('metadata', 'action_facts').each do |action, facts|
        admitted = filters.select { |entry| entry['applies_to'].include?(action) }.map { |entry| entry['filter'] }
        attributed = facts['assigns'].map { |fact| fact['method'] } - [action]
        expect(attributed - admitted).to be_empty, "#{unit['identifier']}##{action}: #{attributed - admitted}"
      end
    end
  end
end

RSpec.describe 'Controllers outside ActionController::Base, in a real Rails process', :booted_app do
  before(:all) do
    @first_lines = capture_controller_lines
  end

  def capture_controller_lines
    script = File.expand_path('../fixtures/controller_runtime/boot.rb', __dir__)
    output, error, status = Open3.capture3(RbConfig.ruby, '-Ilib', script)
    raise "controller runtime fixture failed:\n#{error}" unless status.success?

    output.lines.grep(/\A\{/)
  end

  def controller_lines
    capture_controller_lines
  end

  def extract_controllers
    @first_lines.to_h { |line| JSON.parse(line).then { |unit| [unit['identifier'], unit] } }
  end

  it 'emits byte-identical controller units from two independent boots' do
    expect(@first_lines.size).to eq(4)
    expect(controller_lines).to eq(@first_lines)
  end

  it 'indexes ActionController::Metal controllers as metal controller units with their own actions' do
    units = extract_controllers

    expect(units.fetch('HealthController')['metadata']).to include('metal' => true, 'actions' => ['show'],
                                                                   'filters' => [], 'ancestors' => ['HealthController'])
    expect(units.fetch('PingController')['metadata']).to include(
      'metal' => true, 'actions' => ['index'],
      'filters' => [{ 'kind' => 'before', 'filter' => 'stamp', 'origin' => 'app',
                      'line' => 6, 'file' => 'app/controllers/ping_controller.rb',
                      'owner' => 'PingController', 'applies_to' => ['index'], 'applicability' => 'resolved' }]
    )
  end

  it 'records each controller’s runtime parent class' do
    units = extract_controllers

    expect(units.transform_values { |unit| unit['metadata']['parent_class'] }).to eq(
      'GreetingsController' => 'Rails::WelcomeController',
      'HealthController' => 'ActionController::Metal',
      'LedgerReportsController' => 'ActionController::Base',
      'PingController' => 'ActionController::Metal'
    )
  end

  it 'chunks only admitted actions, not the public methods a framework module adds' do
    units = extract_controllers

    expect(units.fetch('PingController')['chunks'].map { |chunk| chunk['identifier'] }).to eq(['PingController#index'])
    expect(units.fetch('GreetingsController')['chunks']).to eq([])
  end

  it 'gives an attr_reader action a chunk holding its declaring line' do
    unit = extract_controllers.fetch('LedgerReportsController')
    chunks = unit['chunks'].to_h { |chunk| [chunk['metadata']['action'], chunk] }

    expect(chunks.keys).to eq(unit['metadata']['actions'])
    expect(chunks.keys).to eq(%w[ledger show])
    expect(chunks['ledger']['content']).to include('attr_reader :ledger')
    expect(chunks['ledger']['metadata']['declaration_line']).to eq(4)
  end

  it 'records a routed action inherited from a gem controller without admitting its body' do
    metadata = extract_controllers.fetch('GreetingsController')['metadata']

    expect(metadata).to include('actions' => [],
                                'inherited_gem_actions' => { 'index' => { 'owner' => 'Rails::WelcomeController' } })
  end
end

RSpec.describe 'Pgvector generator dimension boundaries', :booted_app do
  before do
    require 'active_record'
    require_relative '../../lib/generators/woods/pgvector_generator'
  end

  [0, -1, 1.5, 2001, 3072].each do |dimensions|
    it "rejects #{dimensions} before writing a migration" do
      Dir.mktmpdir('woods_pgvector_generator') do |root|
        generator = Woods::Generators::PgvectorGenerator.new([], { dimensions: dimensions }, destination_root: root)
        expect { generator.create_migration_file }.to raise_error(ArgumentError, /dimensions/)
        expect(Dir.children(root)).to eq([])
      end
    end
  end

  it 'generates an unchanged 2000-dimensional HNSW migration at the supported boundary' do
    Dir.mktmpdir('woods_pgvector_generator') do |root|
      generator = Woods::Generators::PgvectorGenerator.new([], { dimensions: 2000 }, destination_root: root)
      generator.create_migration_file
      migration = Dir[File.join(root, 'db/migrate/*_add_pgvector_to_woods.rb')].fetch(0)
      expect(File.read(migration)).to include('vector(2000)', 'USING hnsw', 'vector_cosine_ops')
    end
  end
end

RSpec.describe 'Autoload-only library references', :booted_app do
  it 'publishes verified library edges without loading their registered source during any extraction mode' do
    script = File.expand_path('../fixtures/autoload_library/boot.rb', __dir__)
    output, error, status = Open3.capture3(RbConfig.ruby, '-Ilib', script)
    expect(status.success?).to be(true), "#{error}\n#{output}"
    result = JSON.parse(output.lines.last.force_encoding('UTF-8'))
    expect(result.fetch('checks')).to include('forward reference to an unexecuted registered library',
                                              'reverse reference agrees with typed forward edge',
                                              'target removal full/incremental equivalence',
                                              'target creation full/incremental equivalence',
                                              'library refresh full equivalence', 'autoload never executed')
  end
end
