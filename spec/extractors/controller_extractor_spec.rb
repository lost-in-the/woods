# frozen_string_literal: true

require 'spec_helper'
require 'set'
require 'tmpdir'
require 'fileutils'
require 'active_support/concern'
require 'active_support/core_ext/object/blank'
require 'woods'
require 'woods/extractors/controller_extractor'

RSpec.describe Woods::Extractors::ControllerExtractor do
  # ── Test doubles ──────────────────────────────────────────────────────
  #
  # Mock ActionFilter: an object with an @actions ivar (Set of strings),
  # matching how Rails stores :only/:except since 4.2.
  #
  # Mock Callback: an object with @if/@unless arrays, .kind, and .filter,
  # matching ActiveSupport::Callbacks::Callback's interface.

  def build_action_filter(actions)
    obj = Object.new
    obj.instance_variable_set(:@actions, Set.new(actions.map(&:to_s)))
    obj
  end

  def build_callback(kind:, filter:, if_conditions: [], unless_conditions: [])
    obj = Object.new
    obj.instance_variable_set(:@if, if_conditions)
    obj.instance_variable_set(:@unless, unless_conditions)
    obj.define_singleton_method(:kind) { kind }
    obj.define_singleton_method(:filter) { filter }
    obj
  end

  def callback_controller(callback)
    Class.new do
      define_singleton_method(:name) { 'Controller' }
      define_singleton_method(:_process_action_callbacks) { [callback] }
    end
  end

  # We test the private helpers by sending them through a fresh instance.
  # The extractor needs Rails.application.routes to initialize, so we stub that.
  let(:extractor) do
    routes_double = double('Routes', routes: [], named_routes: {})
    app_double = double('Application', routes: routes_double)
    stub_const('Rails', double('Rails', application: app_double, root: Pathname.new('/app')))
    described_class.new
  end

  # ── extract_callback_conditions ──────────────────────────────────────

  describe '#extract_callback_conditions' do
    it 'extracts :only actions from @if ActionFilter' do
      filter = build_action_filter(%w[create update])
      callback = build_callback(kind: :before, filter: :authenticate!, if_conditions: [filter])

      only, except, if_labels, unless_labels = extractor.send(:extract_callback_conditions, callback)

      expect(only).to match_array(%w[create update])
      expect(except).to be_empty
      expect(if_labels).to be_empty
      expect(unless_labels).to be_empty
    end

    it 'extracts :except actions from @unless ActionFilter' do
      filter = build_action_filter(%w[index show])
      callback = build_callback(kind: :before, filter: :require_login, unless_conditions: [filter])

      only, except, if_labels, unless_labels = extractor.send(:extract_callback_conditions, callback)

      expect(only).to be_nil
      expect(except).to match_array(%w[index show])
      expect(if_labels).to be_empty
      expect(unless_labels).to be_empty
    end

    it 'handles mixed ActionFilter and proc conditions' do
      action_filter = build_action_filter(%w[destroy])
      proc_condition = proc { true }
      allow(proc_condition).to receive(:source_location)
        .and_return(['/srv/bundle/ruby/3.3.0/gems/devise-4.9.4/lib/devise/controllers/helpers.rb', 7])
      callback = build_callback(
        kind: :before, filter: :verify_admin,
        if_conditions: [action_filter, proc_condition]
      )

      only, _, if_labels, _unless_labels = extractor.send(:extract_callback_conditions, callback)

      expect(only).to eq(%w[destroy])
      expect(if_labels).to eq(['#<Proc devise-4.9.4/lib/devise/controllers/helpers.rb:7>'])
    end

    it 'handles callbacks with no conditions' do
      callback = build_callback(kind: :before, filter: :set_locale)

      only, except, if_labels, unless_labels = extractor.send(:extract_callback_conditions, callback)

      expect(only).to be_nil
      expect(except).to be_empty
      expect(if_labels).to be_empty
      expect(unless_labels).to be_empty
    end

    it 'handles symbol conditions' do
      callback = build_callback(kind: :before, filter: :check_role, if_conditions: [:admin?])

      _only, _except, if_labels, _unless_labels = extractor.send(:extract_callback_conditions, callback)

      expect(if_labels).to eq([':admin?'])
    end

    # skip_before_action :warm_cache, except: :index over an inherited
    # only: %i[index show] adds a second only scope; Rails runs the filter
    # where every only scope names the action.
    it 'intersects stacked only scopes' do
      scopes = [build_action_filter(%w[index show]), build_action_filter(%w[index])]
      callback = build_callback(kind: :before, filter: :warm_cache, if_conditions: scopes)

      only, = extractor.send(:extract_callback_conditions, callback)

      expect(only).to eq(%w[index])
    end

    it 'keeps an empty only list when stacked only scopes share no action' do
      scopes = [build_action_filter(%w[show]), build_action_filter(%w[index])]
      callback = build_callback(kind: :before, filter: :warm_cache, if_conditions: scopes)

      only, = extractor.send(:extract_callback_conditions, callback)

      expect(only).to eq([])
    end

    # skip_before_action :require_session, only: :show over an inherited
    # except: :edit adds a second except scope; any one excludes the action.
    it 'unions stacked except scopes' do
      scopes = [build_action_filter(%w[edit]), build_action_filter(%w[show])]
      callback = build_callback(kind: :before, filter: :require_session, unless_conditions: scopes)

      _only, except, = extractor.send(:extract_callback_conditions, callback)

      expect(except).to contain_exactly('edit', 'show')
    end
  end

  it 'uses the callable rather than the numeric callback key exposed by Rails 6' do
    callable = proc { true }
    allow(callable).to receive(:source_location).and_return(['/app/app/controllers/concerns/auth.rb', 4])
    callback = build_callback(kind: :before, filter: callable.object_id)
    callback.define_singleton_method(:raw_filter) { callable }
    controller = callback_controller(callback)
    expected = { kind: :before, filter: '#<Proc app/controllers/concerns/auth.rb:4>', origin: 'app' }

    expect(extractor.send(:extract_filter_chain, controller)).to eq([expected])
    analysis = extractor.send(:analyze_filters, controller, ['index'])
    expect(extractor.send(:chunk_filters, analysis.by_action.fetch('index'))).to eq([expected])
  end

  # ── filter origins (LOS-128) ──────────────────────────────────────────
  #
  # Who wrote a filter, beside what the chain says about it: a symbol by
  # the owner of the method it names, a proc by its own source.
  describe 'filter origins' do
    let(:root) { Dir.mktmpdir('filter_origins') }
    let(:gem_home) { Dir.mktmpdir('filter_origin_gems') }
    let(:constants) { %i[WOriginAuth WOriginDevise WOriginForgery WOriginPostsController] }

    let(:extractor) do
      routes_double = double('Routes', routes: [], named_routes: {})
      stub_const('Rails', double('Rails', application: double('Application', routes: routes_double),
                                          root: Pathname.new(root)))
      described_class.new
    end

    after do
      constants.each { |name| Object.send(:remove_const, name) if Object.const_defined?(name) }
      FileUtils.remove_entry(root)
      FileUtils.remove_entry(gem_home)
    end

    def load_file(base, relative, contents)
      path = File.join(base, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, contents)
      load path
      path
    end

    before do
      load_file(root, 'app/controllers/concerns/w_origin_auth.rb', "module WOriginAuth\n  def authenticate; end\nend\n")
      load_file(gem_home, 'gems/devise-4.9.4/lib/devise/controllers/helpers.rb',
                "module WOriginDevise\n  def authenticate_user!; end\nend\n")
      load_file(gem_home, 'gems/actionpack-7.1.6/lib/action_controller/metal/request_forgery_protection.rb',
                "module WOriginForgery\n  def verify_authenticity_token; end\nend\n")
      load_file(root, 'app/controllers/w_origin_posts_controller.rb', <<~RUBY)
        class WOriginPostsController
          include WOriginAuth
          include WOriginDevise
          include WOriginForgery

          private

          def load_post; end
        end
      RUBY
    end

    it 'classifies symbol filters by the method owner and procs by their source, in the chain and per action' do
      gem_proc = proc { true }
      allow(gem_proc).to receive(:source_location)
        .and_return([File.join(gem_home, 'gems/devise-4.9.4/lib/devise/controllers/helpers.rb'), 12])
      filters = [:load_post, :authenticate, :authenticate_user!, :verify_authenticity_token, gem_proc,
                 'user_signed_in?', :never_defined]
      callbacks = filters.map { |filter| build_callback(kind: :before, filter: filter) }
      WOriginPostsController.define_singleton_method(:_process_action_callbacks) { callbacks }
      origins = %w[app app gem framework gem unknown unknown]

      chain = extractor.send(:extract_filter_chain, WOriginPostsController)

      expect(chain.map { |entry| entry[:origin] }).to eq(origins)
      expect(chain.map { |entry| entry.keys.first(3) }).to all(eq(%i[kind filter origin]))
      analysis = extractor.send(:analyze_filters, WOriginPostsController, ['index'])
      chunk_filters = extractor.send(:chunk_filters, analysis.by_action.fetch('index'))
      expect(chunk_filters.map { |entry| entry[:origin] }).to eq(origins)
    end
  end

  describe 'action-specific filter applicability' do
    def callback_applies?(callback, action)
      controller = callback_controller(callback)
      extractor.send(:analyze_filters, controller, [action]).by_action.fetch(action).any?
    end

    it 'returns true when action is in :only list' do
      filter = build_action_filter(%w[create update])
      callback = build_callback(kind: :before, filter: :auth, if_conditions: [filter])

      expect(callback_applies?(callback, 'create')).to be true
    end

    it 'returns false when action is NOT in :only list' do
      filter = build_action_filter(%w[create update])
      callback = build_callback(kind: :before, filter: :auth, if_conditions: [filter])

      expect(callback_applies?(callback, 'index')).to be false
    end

    it 'returns false when action is in :except list' do
      filter = build_action_filter(%w[index show])
      callback = build_callback(kind: :before, filter: :auth, unless_conditions: [filter])

      expect(callback_applies?(callback, 'index')).to be false
    end

    it 'returns true when action is NOT in :except list' do
      filter = build_action_filter(%w[index show])
      callback = build_callback(kind: :before, filter: :auth, unless_conditions: [filter])

      expect(callback_applies?(callback, 'create')).to be true
    end

    it 'returns true when no conditions present (applies to all)' do
      callback = build_callback(kind: :before, filter: :set_locale)

      expect(callback_applies?(callback, 'anything')).to be true
    end

    it 'skips non-ActionFilter conditions (assumes true)' do
      proc_condition = proc { true }
      callback = build_callback(kind: :before, filter: :check, if_conditions: [proc_condition])

      expect(callback_applies?(callback, 'index')).to be true
    end
  end

  # ── extract_action_filter_actions ────────────────────────────────────

  describe '#extract_action_filter_actions' do
    it 'returns action names from an ActionFilter' do
      filter = build_action_filter(%w[show edit])

      result = extractor.send(:extract_action_filter_actions, filter)

      expect(result).to match_array(%w[show edit])
    end

    it 'returns nil for a plain proc' do
      result = extractor.send(:extract_action_filter_actions, proc { true })
      expect(result).to be_nil
    end

    it 'returns nil for a symbol' do
      result = extractor.send(:extract_action_filter_actions, :admin?)
      expect(result).to be_nil
    end

    it 'returns nil if @actions is not a Set' do
      obj = Object.new
      obj.instance_variable_set(:@actions, 'not a set')

      result = extractor.send(:extract_action_filter_actions, obj)
      expect(result).to be_nil
    end
  end

  # ── condition_label ──────────────────────────────────────────────────

  describe '#condition_label' do
    it 'labels symbols with colon prefix' do
      expect(extractor.send(:condition_label, :admin?)).to eq(':admin?')
    end

    it 'labels procs by kind and root-relative source location' do
      callback = proc { true }
      condition = -> { true }
      allow(callback).to receive(:source_location).and_return(['/app/app/controllers/example_controller.rb', 12])
      allow(condition).to receive(:source_location).and_return(['/app/app/controllers/example_controller.rb', 15])

      expect(extractor.send(:condition_label, callback)).to eq('#<Proc app/controllers/example_controller.rb:12>')
      expect(extractor.send(:condition_label, condition)).to eq('#<lambda app/controllers/example_controller.rb:15>')
    end

    it 'labels native procs without runtime identity' do
      callback = proc { true }
      allow(callback).to receive(:source_location).and_return(nil)
      expect(extractor.send(:condition_label, callback)).to eq('#<Proc native>')
    end

    it 'labels an external source by its basename, never by a similar root prefix or an absolute path' do
      condition = proc { true }
      allow(condition).to receive(:source_location).and_return(['/application/callbacks.rb', 3])
      expect(extractor.send(:condition_label, condition)).to eq('#<Proc external/callbacks.rb:3>')
    end

    it 'labels a gem-defined proc by its gem, not by the bundle path (LOS-127)' do
      condition = -> { true }
      allow(condition).to receive(:source_location).and_return(
        ['/home/dev/host/vendor/bundle/ruby/3.3.0/bundler/gems/rails-1a2b3c4d5e6f/actionpack/lib/filters.rb', 9]
      )
      expect(extractor.send(:condition_label, condition))
        .to eq('#<lambda rails-1a2b3c4d5e6f/actionpack/lib/filters.rb:9>')
    end

    it 'labels strings as themselves' do
      expect(extractor.send(:condition_label, 'user_signed_in?')).to eq('user_signed_in?')
    end
  end

  # ── source_file_for ───────────────────────────────────────────────────

  describe '#source_file_for' do
    let(:app_root) { '/app' }

    before do
      extractor.send(:routes_map) # built before Rails.root is stubbed
      allow(Rails).to receive(:root).and_return(Pathname.new(app_root))
    end

    it 'skips gem paths and falls through to the convention path when the file does not exist' do
      gem_path = '/path/to/gems/decent_exposure/lib/decent_exposure.rb'

      controller = double('Controller')
      allow(controller).to receive(:name).and_return('UsersController')
      allow(controller).to receive(:instance_methods).with(false).and_return([:show])
      allow(controller).to receive(:instance_method).with(:show).and_return(
        double('UnboundMethod', source_location: [gem_path, 10])
      )
      allow(controller).to receive(:methods).with(false).and_return([])

      result = extractor.send(:source_file_for, controller)

      expect(result).not_to eq(gem_path)
      expect(result).to eq("#{app_root}/app/controllers/users_controller.rb")
    end

    it 'returns an instance method path when it is within app root' do
      app_path = "#{app_root}/app/controllers/users_controller.rb"

      controller = double('Controller')
      allow(controller).to receive(:name).and_return('UsersController')
      allow(controller).to receive(:instance_methods).with(false).and_return([:index])
      allow(controller).to receive(:instance_method).with(:index).and_return(
        double('UnboundMethod', source_location: [app_path, 5])
      )

      result = extractor.send(:source_file_for, controller)

      expect(result).to eq(app_path)
    end

    it 'falls through to class methods when instance methods only return gem paths' do
      gem_path = '/path/to/gems/some_gem/lib/some_gem.rb'
      app_path = "#{app_root}/app/controllers/admin_controller.rb"

      controller = double('Controller')
      allow(controller).to receive(:name).and_return('AdminController')
      allow(controller).to receive(:instance_methods).with(false).and_return([:index])
      allow(controller).to receive(:instance_method).with(:index).and_return(
        double('UnboundMethod', source_location: [gem_path, 1])
      )
      allow(controller).to receive(:methods).with(false).and_return([:some_class_method])
      allow(controller).to receive(:method).with(:some_class_method).and_return(
        double('Method', source_location: [app_path, 3])
      )

      result = extractor.send(:source_file_for, controller)

      expect(result).to eq(app_path)
    end

    it 'returns convention path when controller has no instance or class methods' do
      controller = double('Controller')
      allow(controller).to receive(:name).and_return('EmptyController')
      allow(controller).to receive(:instance_methods).with(false).and_return([])
      allow(controller).to receive(:methods).with(false).and_return([])

      result = extractor.send(:source_file_for, controller)

      expect(result).to eq("#{app_root}/app/controllers/empty_controller.rb")
    end

    it 'returns convention path on StandardError' do
      controller = double('Controller')
      allow(controller).to receive(:name).and_return('BrokenController')
      allow(controller).to receive(:instance_methods).with(false).and_raise(StandardError, 'introspection failed')

      result = extractor.send(:source_file_for, controller)

      expect(result).to eq("#{app_root}/app/controllers/broken_controller.rb")
    end
  end

  # ── extract_permitted_params ─────────────────────────────────────────

  describe '#extract_permitted_params' do
    it 'does not leak params.require into a preceding method with no permit call' do
      source = <<~RUBY
        def filter_params
          params.fetch(:f, {})
        end

        def post_params
          params.require(:post).permit(:title, :body)
        end
      RUBY

      result = extractor.send(:extract_permitted_params, nil, source)

      expect(result).to have_key('post_params')
      expect(result).not_to have_key('filter_params')
      expect(result['post_params']).to eq(model: 'post', permitted: %w[title body])
    end

    it 'recognizes the Rails 8 params.expect(...) form' do
      source = <<~RUBY
        def post_params
          params.expect(post: [:title, :body])
        end
      RUBY

      result = extractor.send(:extract_permitted_params, nil, source)

      expect(result['post_params']).to eq(model: 'post', permitted: %w[title body])
    end

    it 'captures a multi-line require(...).permit(...) (M2)' do
      source = <<~RUBY
        def post_params
          params.require(:post).permit(
            :title,
            :body,
            :published
          )
        end
      RUBY

      result = extractor.send(:extract_permitted_params, nil, source)

      expect(result['post_params']).to eq(model: 'post', permitted: %w[title body published])
    end

    it 'captures a multi-line params.expect(...) list (M2)' do
      source = <<~RUBY
        def comment_params
          params.expect(comment: [
            :body,
            :author
          ])
        end
      RUBY

      result = extractor.send(:extract_permitted_params, nil, source)

      expect(result['comment_params']).to eq(model: 'comment', permitted: %w[body author])
    end

    it 'captures a fluent-chained require(...)\n.permit(...) (EXTA-5)' do
      # The M2 fix let the argument *list* cross newlines; the call chain
      # itself still had to be on one line, so the RuboCop-endorsed
      # multiline-chain style yielded an empty permitted_params.
      source = <<~RUBY
        def post_params
          params.require(:post)
                .permit(:title, :body)
        end
      RUBY

      result = extractor.send(:extract_permitted_params, nil, source)

      expect(result['post_params']).to eq(model: 'post', permitted: %w[title body])
    end

    it 'captures a fully fluent params\n.require\n.permit chain (EXTA-5)' do
      source = <<~RUBY
        def post_params
          params
            .require(:post)
            .permit(:title, :body)
        end
      RUBY

      result = extractor.send(:extract_permitted_params, nil, source)

      expect(result['post_params']).to eq(model: 'post', permitted: %w[title body])
    end

    it 'captures a fluent-chained params.expect(...) (EXTA-5)' do
      source = <<~RUBY
        def post_params
          params
            .expect(post: [:title, :body])
        end
      RUBY

      result = extractor.send(:extract_permitted_params, nil, source)

      expect(result['post_params']).to eq(model: 'post', permitted: %w[title body])
    end

    it 'captures hash-form keys and drops their nested leaves (EXTA-12)' do
      # The list was neither the top-level contract nor a flattened one:
      # `tags`/`meta` (the actual permitted keys) were dropped while the
      # deeply nested `keyword` leaked in. The contract is now top-level only.
      source = <<~RUBY
        def post_params
          params.require(:post).permit(:title, tags: [], meta: {seo: [:keyword]})
        end
      RUBY

      result = extractor.send(:extract_permitted_params, nil, source)

      expect(result['post_params']).to eq(model: 'post', permitted: %w[title tags meta])
    end

    it 'captures hash-form keys inside params.expect (EXTA-12)' do
      source = <<~RUBY
        def post_params
          params.expect(post: [:title, tags: []])
        end
      RUBY

      result = extractor.send(:extract_permitted_params, nil, source)

      expect(result['post_params']).to eq(model: 'post', permitted: %w[title tags])
    end
  end

  # ── filter declaration sites ─────────────────────────────────────────
  #
  # Rails keeps no source location for a symbol filter, so the declaration
  # is found in the source of the first app-defined ancestor that declares
  # it. A proc filter carries its own source location.
  describe 'filter declaration sites' do
    let(:root) { Dir.mktmpdir('filter_sites') }
    let(:concern) { Module.new }
    let(:controller) { Class.new }

    let(:extractor) do
      routes_double = double('Routes', routes: [], named_routes: {})
      stub_const('Rails', double('Rails', application: double('Application', routes: routes_double),
                                          root: Pathname.new(root)))
      described_class.new
    end

    after { FileUtils.remove_entry(root) }

    def write(relative, contents)
      path = File.join(root, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, contents)
      path
    end

    def stub_controller(callbacks)
      chain = [controller, concern, Object]
      controller.define_singleton_method(:_process_action_callbacks) { callbacks }
      controller.define_singleton_method(:ancestors) { chain }
    end

    def chain_for(callbacks)
      stub_controller(callbacks)
      allow(extractor).to receive(:source_file_for).with(controller).and_return(@controller_path)
      allow(extractor).to receive(:module_source_path).and_return(nil)
      allow(extractor).to receive(:module_source_path).with(concern).and_return(@concern_path)
      extractor.send(:extract_filter_chain, controller)
    end

    before do
      @controller_path = write('app/controllers/ledgers_controller.rb', <<~RUBY)
        class LedgersController < ApplicationController
          include Authenticating

          before_action :load_ledger, :load_entries, only: :show
          around_action :with_audit
        end
      RUBY
      @concern_path = write('app/controllers/concerns/authenticating.rb', <<~RUBY)
        module Authenticating
          extend ActiveSupport::Concern

          included do
            prepend_before_action :authenticate!
          end
        end
      RUBY
    end

    it 'locates a filter declared in the controller' do
      chain = chain_for([build_callback(kind: :before, filter: :load_entries)])

      expect(chain.first).to include(line: 4, file: 'app/controllers/ledgers_controller.rb')
    end

    it 'locates a filter declared in an included concern' do
      chain = chain_for([build_callback(kind: :before, filter: :authenticate!)])

      expect(chain.first).to include(line: 5, file: 'app/controllers/concerns/authenticating.rb')
    end

    it 'matches the declaration of the callback kind' do
      chain = chain_for([build_callback(kind: :around, filter: :with_audit)])

      expect(chain.first).to include(line: 5, file: 'app/controllers/ledgers_controller.rb')
    end

    it 'locates a proc filter at its own source location' do
      path = write('app/controllers/concerns/stamping.rb', "STAMP_FILTER = proc { true }\n")
      load path
      chain = chain_for([build_callback(kind: :before, filter: STAMP_FILTER)])

      expect(chain.first).to include(line: 1, file: 'app/controllers/concerns/stamping.rb')
    ensure
      Object.send(:remove_const, :STAMP_FILTER) if Object.const_defined?(:STAMP_FILTER)
    end

    it 'records no site for a filter no app source declares' do
      chain = chain_for([build_callback(kind: :before, filter: :verify_authenticity_token)])

      expect(chain.first).to eq(kind: :before, filter: :verify_authenticity_token, origin: 'unknown')
    end

    # Declaring a filter again moves it, and the chain keeps the later declaration's scope.
    it 'locates the later of two declarations of one filter, the one Rails keeps' do
      write('app/controllers/ledgers_controller.rb', <<~RUBY)
        class LedgersController < ApplicationController
          before_action :load_ledger
          prepend_before_action :load_ledger, only: :show
        end
      RUBY
      chain = chain_for([build_callback(kind: :before, filter: :load_ledger)])

      expect(chain.first).to include(line: 3, file: 'app/controllers/ledgers_controller.rb')
    end

    it 'omits the site when a redeclaration is conditional so runtime cannot prove which site ran' do
      write('app/controllers/ledgers_controller.rb', <<~RUBY)
        class LedgersController < ApplicationController
          before_action :load_ledger
          prepend_before_action :load_ledger, only: :show if false
        end
      RUBY
      chain = chain_for([build_callback(kind: :before, filter: :load_ledger)])

      expect(chain.first).not_to have_key(:line)
      expect(chain.first).not_to have_key(:file)
    end

    it 'records no site for a filter declared under another kind' do
      chain = chain_for([build_callback(kind: :after, filter: :load_ledger)])

      expect(chain.first).not_to have_key(:line)
    end
  end

  # ── extract_filter_chain (integration) ───────────────────────────────

  describe '#extract_filter_chain' do
    it 'builds filter chain from mocked controller callbacks' do
      only_filter = build_action_filter(%w[create update])
      except_filter = build_action_filter(%w[index])

      callbacks = [
        build_callback(kind: :before, filter: :authenticate_user!, if_conditions: [only_filter]),
        build_callback(kind: :before, filter: :set_locale),
        build_callback(kind: :after, filter: :track_action, unless_conditions: [except_filter])
      ]

      controller = double('Controller', _process_action_callbacks: callbacks)

      chain = extractor.send(:extract_filter_chain, controller)

      expect(chain.size).to eq(3)

      expect(chain[0][:kind]).to eq(:before)
      expect(chain[0][:filter]).to eq(:authenticate_user!)
      expect(chain[0][:only]).to match_array(%w[create update])
      expect(chain[0]).not_to have_key(:except)

      expect(chain[1][:kind]).to eq(:before)
      expect(chain[1][:filter]).to eq(:set_locale)
      expect(chain[1]).not_to have_key(:only)
      expect(chain[1]).not_to have_key(:except)

      expect(chain[2][:kind]).to eq(:after)
      expect(chain[2][:filter]).to eq(:track_action)
      expect(chain[2][:except]).to eq(%w[index])
    end

    it 'publishes an empty only list for a filter whose stacked only scopes share no action' do
      scopes = [build_action_filter(%w[show]), build_action_filter(%w[index])]
      callbacks = [build_callback(kind: :before, filter: :warm_cache, if_conditions: scopes)]
      controller = double('Controller', _process_action_callbacks: callbacks)

      expect(extractor.send(:extract_filter_chain, controller).first[:only]).to eq([])
    end
  end

  # ── redirect scanning (via scan_navigation_dependencies) ──────────

  describe 'redirect scanning via scan_navigation_dependencies' do
    let(:redirect_extractor) do
      posts_route = double('Route',
                           defaults: { controller: 'posts', action: 'index' },
                           path: double(spec: double(to_s: '/posts(.:format)')),
                           verb: 'GET')
      new_post_route = double('Route',
                              defaults: { controller: 'posts', action: 'new' },
                              path: double(spec: double(to_s: '/posts/new(.:format)')),
                              verb: 'GET')
      users_route = double('Route',
                           defaults: { controller: 'users', action: 'index' },
                           path: double(spec: double(to_s: '/users(.:format)')),
                           verb: 'GET')

      named_routes = { posts: posts_route, new_post: new_post_route, users: users_route }
      routes_double = double('Routes', routes: [], named_routes: named_routes)
      app_double = double('Application', routes: routes_double)
      stub_const('Rails', double('Rails', application: app_double, root: Pathname.new('/app')))
      described_class.new
    end

    before do
      Woods.configure unless Woods.configuration
      allow(Woods.configuration).to receive(:extract_navigation_edges).and_return(true)
    end

    it 'extracts redirect_to with _path helper' do
      source = 'redirect_to posts_path'
      result = redirect_extractor.send(:scan_navigation_dependencies, source, via_type: :redirect_to)
      expect(result).to include(a_hash_including(target: 'PostsController', via: :redirect_to))
    end

    it 'extracts redirect_to with _url helper' do
      source = 'redirect_to users_url'
      result = redirect_extractor.send(:scan_navigation_dependencies, source, via_type: :redirect_to)
      expect(result).to include(a_hash_including(target: 'UsersController', via: :redirect_to))
    end

    it 'deduplicates same controller' do
      source = <<~RUBY
        redirect_to posts_path
        redirect_to new_post_path
      RUBY
      result = redirect_extractor.send(:scan_navigation_dependencies, source, via_type: :redirect_to)
      posts_deps = result.select { |d| d[:target] == 'PostsController' }
      expect(posts_deps.size).to eq(1)
    end

    it 'skips unresolvable helpers' do
      source = 'redirect_to nonexistent_path'
      result = redirect_extractor.send(:scan_navigation_dependencies, source, via_type: :redirect_to)
      expect(result).to be_empty
    end

    it 'returns empty when config is disabled' do
      allow(Woods.configuration).to receive(:extract_navigation_edges).and_return(false)
      source = 'redirect_to posts_path'
      result = redirect_extractor.send(:scan_navigation_dependencies, source, via_type: :redirect_to)
      expect(result).to be_empty
    end

    it 'ignores redirect_to @model (polymorphic)' do
      source = 'redirect_to @post'
      result = redirect_extractor.send(:scan_navigation_dependencies, source, via_type: :redirect_to)
      expect(result).to be_empty
    end
  end

  # ── discoverable_classes (#200) ──────────────────────────────────────
  #
  # Discovery must start from the ActionController bases: Class#descendants
  # excludes the receiver, so ApplicationController.descendants never
  # yielded ApplicationController itself, and controllers inheriting
  # straight from ActionController::Base were invisible. Framework-internal
  # controllers (gem source) must stay out, and the set must equal what
  # extract_controller accepts — it is the incremental class-reconciliation
  # input (#164).

  describe '#discoverable_classes' do
    let(:tmp_dir) { Dir.mktmpdir }
    let(:rails_root) { Pathname.new(tmp_dir) }

    let(:extractor) do
      routes_double = double('Routes', routes: [], named_routes: {})
      app_double = double('Application', routes: routes_double)
      stub_const('Rails', double('Rails', application: app_double, root: rails_root,
                                          logger: double('Logger').as_null_object))
      described_class.new
    end

    after { FileUtils.rm_rf(tmp_dir) }

    # A named controller-like class exposing what extraction introspects.
    # With no file under Rails.root, every resolvable source location points
    # at this spec file — outside the app — so the extractor must reject it.
    def named_controller_class(name)
      klass = Class.new
      klass.define_singleton_method(:name) { name }
      klass.define_singleton_method(:action_methods) { Set.new }
      klass.define_singleton_method(:_process_action_callbacks) { [] }
      klass.define_singleton_method(:ancestors) { [] }
      klass.define_singleton_method(:included_modules) { [] }
      klass.define_singleton_method(:instance_methods) { |_inherit = true| [] }
      klass
    end

    # An app-defined controller: named, with a source file at the
    # convention path under Rails.root.
    def app_controller_class(name)
      relative = "app/controllers/#{name.underscore}.rb"
      full_path = File.join(tmp_dir, relative)
      FileUtils.mkdir_p(File.dirname(full_path))
      File.write(full_path, "class #{name} < ActionController::Base\nend\n")
      named_controller_class(name)
    end

    def stub_action_controller_base(*descendant_classes)
      base = Class.new
      base.define_singleton_method(:descendants) { descendant_classes }
      stub_const('ActionController::Base', base)
    end

    def stub_action_controller_api(*descendant_classes)
      api = Class.new
      api.define_singleton_method(:descendants) { descendant_classes }
      stub_const('ActionController::API', api)
    end

    it 'includes ApplicationController itself, which Class#descendants excludes' do
      application_controller = app_controller_class('ApplicationController')
      posts = app_controller_class('PostsController')
      stub_action_controller_base(application_controller, posts)
      # Mirror the real hierarchy: the old discovery read this constant's
      # descendants, which never include the receiver.
      stub_const('ApplicationController', application_controller)
      application_controller.define_singleton_method(:descendants) { [posts] }

      expect(extractor.discoverable_classes).to contain_exactly(application_controller, posts)
    end

    it 'includes controllers inheriting directly from ActionController::Base' do
      application_controller = app_controller_class('ApplicationController')
      legacy = app_controller_class('LegacyController')
      stub_action_controller_base(application_controller, legacy)
      stub_const('ApplicationController', application_controller)
      application_controller.define_singleton_method(:descendants) { [] }

      expect(extractor.discoverable_classes).to include(legacy)
    end

    it 'excludes framework-internal controllers whose source lives outside the app' do
      posts = app_controller_class('PostsController')
      framework = named_controller_class('Rails::InfoController')
      stub_action_controller_base(posts, framework)

      expect(extractor.discoverable_classes).to contain_exactly(posts)
    end

    it 'excludes a reloaded controller\'s superseded class, which descendants still lists under its name' do
      superseded = app_controller_class('PostsController')
      current = named_controller_class('PostsController')
      stub_action_controller_base(superseded, current)
      stub_const('PostsController', current)

      expect(extractor.discoverable_classes).to contain_exactly(current)
      expect(extractor.extract_controller(superseded)).to be_nil
    end

    it 'excludes anonymous controller classes' do
      posts = app_controller_class('PostsController')
      anonymous = Class.new
      stub_action_controller_base(posts, anonymous)

      expect(extractor.discoverable_classes).to contain_exactly(posts)
    end

    it 'finds API controllers without NameError when the host has no ApplicationController' do
      api_controller = app_controller_class('Api::BaseController')
      stub_action_controller_api(api_controller)

      expect(extractor.discoverable_classes).to contain_exactly(api_controller)
    end

    it 'returns an empty array when neither ActionController base is defined' do
      hide_const('ActionController') if defined?(ActionController)

      expect(extractor.discoverable_classes).to eq([])
    end

    it 'deduplicates classes discovered through both bases' do
      shared = app_controller_class('SharedController')
      stub_action_controller_base(shared)
      stub_action_controller_api(shared)

      expect(extractor.discoverable_classes).to contain_exactly(shared)
    end

    it 'discovers exactly the set extract_controller accepts (reconciliation stability)' do
      app_controller = app_controller_class('PagesController')
      framework = named_controller_class('Rails::WelcomeController')
      anonymous = Class.new
      universe = [app_controller, framework, anonymous]
      stub_action_controller_base(*universe)

      accepted = universe.select { |klass| extractor.send(:extract_controller, klass) }

      expect(accepted).to contain_exactly(app_controller)
      expect(extractor.discoverable_classes).to match_array(accepted)
    end
  end

  # ── concern detection, edges & inlining (#175) ───────────────────────
  #
  # Rails does not namespace controller concerns —
  # app/controllers/concerns/requires_author.rb defines top-level
  # RequiresAuthor — so the old name-substring check ('Concern') never
  # matched idiomatic controller concerns: included_concerns came back
  # empty and controllers recorded no :concern dependency edges at all,
  # even while the concern's filters showed up in the filter chain.
  # Detection is now by membership (extend ActiveSupport::Concern) or by
  # the module's resolved source sitting under app/**/concerns/, with
  # gem-sourced framework modules excluded; detected concerns emit the
  # same {type: :concern, via: :include} edge shape as ModelExtractor and
  # are inlined into source_code in the same commented display form.

  describe 'component render edges' do
    let(:tmp_dir) { Dir.mktmpdir }

    let(:extractor) do
      roots = double('Config', autoload_paths: [], eager_load_paths: [], autoload_once_paths: [])
      app_double = double('Application', routes: double('Routes', routes: [], named_routes: {}), config: roots)
      stub_const('Rails', double('Rails', application: app_double, root: Pathname.new(tmp_dir),
                                          logger: double('Logger').as_null_object))
      described_class.new
    end

    let(:controller_source) do
      <<~RUBY
        module Shelf
          class ItemsController
            def show
              render RowComponent.new(item: @item)
              render Ghost.new
              render json: Shelf::RowComponent.new
              render "shelf/items"
              Integer("3")
            end
          end
        end
      RUBY
    end

    let(:controller) do
      Shelf::ItemsController.tap do |klass|
        klass.define_singleton_method(:action_methods) { Set.new }
        klass.define_singleton_method(:_process_action_callbacks) { [] }
        klass.define_singleton_method(:included_modules) { [] }
      end
    end

    def write_and_load(relative, source)
      path = File.join(tmp_dir, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, source)
      load path
    end

    before do
      allow(Object).to receive(:const_source_location).and_call_original
      stub_const('ApplicationComponent', Class.new)
      write_and_load('app/components/shelf/row_component.rb',
                     "module Shelf\n  class RowComponent < ApplicationComponent\n  end\nend\n")
      write_and_load('app/controllers/shelf/items_controller.rb', controller_source)
    end

    after do
      Object.send(:remove_const, :Shelf)
      FileUtils.rm_rf(tmp_dir)
    end

    it 'targets the component unit through the lexical scope of the controller' do
      deps = extractor.send(:extract_dependencies, controller, controller_source, action_sources: {})

      expect(deps.select { |dep| dep[:type] == :component })
        .to eq([{ type: :component, target: 'Shelf::RowComponent', via: :render }])
    end

    # woods#809: no unit type is `view`, and the template a spelling names
    # depends on which files exist; the render stays in action_facts as written.
    it 'publishes no edge for a template render and takes no ordinary method for a render' do
      deps = extractor.send(:extract_dependencies, controller, controller_source, action_sources: {})

      expect(deps.map { |dep| dep[:type] }).not_to include(:view)
      expect(deps.map { |dep| dep[:target] }).not_to include('shelf/items', 'Ghost', 'Integer')
    end

    it 'records a render that names no component in the unit metadata' do
      unit = extractor.extract_controller(controller)

      expect(unit.metadata[:unresolved_renders]).to eq([{ name: 'Ghost', reason: 'constant_missing' }])
      expect(unit.metadata[:external_renders]).to eq([])
      expect(unit.dependencies).to include(type: :component, target: 'Shelf::RowComponent', via: :render)
    end

    it 'records a component no application file defines as external and emits no edge' do
      stub_const('ShelfUi::Banner', Class.new(ApplicationComponent))
      source = "module Shelf\n  class ItemsController\n    def show = render(ShelfUi::Banner.new)\n  end\nend\n"
      File.write(File.join(tmp_dir, 'app/controllers/shelf/items_controller.rb'), source)

      unit = extractor.extract_controller(controller)

      expect(unit.dependencies.select { |dep| dep[:type] == :component }).to eq([])
      expect(unit.metadata[:external_renders].map { |entry| entry[:name] }).to eq(['ShelfUi::Banner'])
    end
  end

  describe 'concern detection and inlining (#175)' do
    let(:tmp_dir) { Dir.mktmpdir }
    let(:rails_root) { Pathname.new(tmp_dir) }

    let(:extractor) do
      routes_double = double('Routes', routes: [], named_routes: {})
      app_double = double('Application', routes: routes_double)
      stub_const('Rails', double('Rails', application: app_double, root: rails_root,
                                          logger: double('Logger').as_null_object))
      described_class.new
    end

    let(:concern_code) do
      <<~RUBY
        module RequiresAuthor
          extend ActiveSupport::Concern

          included do
            before_action :require_author!
          end

          def require_author!
            head :forbidden unless current_user&.author?
          end
        end
      RUBY
    end

    before do
      allow(Object).to receive(:const_source_location).and_call_original
    end

    after { FileUtils.rm_rf(tmp_dir) }

    # Write a concern source file under app/controllers/concerns/ and
    # return its absolute path.
    def write_concern_file(name, code)
      relative = "app/controllers/concerns/#{name.underscore}.rb"
      full_path = File.join(tmp_dir, relative)
      FileUtils.mkdir_p(File.dirname(full_path))
      File.write(full_path, code)
      full_path
    end

    # A real module (doubles cannot answer singleton-class ancestry) whose
    # const_source_location resolves to +path+ (nil = unresolvable).
    # idiomatic: true mirrors `extend ActiveSupport::Concern`.
    def concern_module(name, path, idiomatic: true)
      mod = Module.new
      mod.extend(ActiveSupport::Concern) if idiomatic
      stub_const(name, mod)
      allow(Object).to receive(:const_source_location).with(name).and_return(path && [path, 1])
      mod
    end

    def controller_double(name, *modules)
      controller = double('Controller', name: name, superclass: Object)
      allow(controller).to receive(:included_modules).and_return(modules)
      controller
    end

    describe '#extract_included_concerns' do
      it 'detects an idiomatic top-level controller concern by ActiveSupport::Concern membership' do
        path = write_concern_file('RequiresAuthor', concern_code)
        mod = concern_module('RequiresAuthor', path)
        controller = controller_double('PostsController', mod)

        expect(extractor.send(:extract_included_concerns, controller)).to eq(['RequiresAuthor'])
      end

      it 'detects a plain module mixed in from a concerns/ directory without the extend' do
        path = write_concern_file('Auditable', "module Auditable\nend\n")
        mod = concern_module('Auditable', path, idiomatic: false)
        controller = controller_double('PostsController', mod)

        expect(extractor.send(:extract_included_concerns, controller)).to eq(['Auditable'])
      end

      it 'excludes framework modules resolving into gems even when they extend ActiveSupport::Concern' do
        gem_path = '/gems/actionpack-8.0.0/lib/action_controller/metal/mime_responds.rb'
        mod = concern_module('ActionController::MimeResponds', gem_path)
        controller = controller_double('PostsController', mod)

        expect(extractor.send(:extract_included_concerns, controller)).to eq([])
      end

      it 'excludes an app module that is neither a Concern nor under a concerns/ directory' do
        helper_path = File.join(tmp_dir, 'app/helpers/formatting_helper.rb')
        mod = concern_module('FormattingHelper', helper_path, idiomatic: false)
        controller = controller_double('PostsController', mod)

        expect(extractor.send(:extract_included_concerns, controller)).to eq([])
      end

      it 'keeps an ActiveSupport::Concern module whose source location cannot be resolved' do
        mod = concern_module('DynamicallyDefined', nil)
        controller = controller_double('PostsController', mod)

        expect(extractor.send(:extract_included_concerns, controller)).to eq(['DynamicallyDefined'])
      end

      it 'excludes anonymous modules' do
        controller = controller_double('PostsController', Module.new)

        expect(extractor.send(:extract_included_concerns, controller)).to eq([])
      end

      it 'returns [] when the controller includes no concerns' do
        controller = controller_double('PostsController')

        expect(extractor.send(:extract_included_concerns, controller)).to eq([])
      end
    end

    describe '#extract_dependencies (concern edges)' do
      it 'records a :concern edge with via: :include, mirroring ModelExtractor' do
        path = write_concern_file('RequiresAuthor', concern_code)
        mod = concern_module('RequiresAuthor', path)
        controller = controller_double('PostsController', mod)
        source = "class PostsController < ApplicationController\nend\n"

        deps = extractor.send(:extract_dependencies, controller, source, action_sources: {})

        expect(deps).to include(type: :concern, target: 'RequiresAuthor', via: :include)
      end

      it 'records no phantom :concern edges when no concerns are detected' do
        gem_path = '/gems/actionpack-8.0.0/lib/action_controller/metal/mime_responds.rb'
        mod = concern_module('ActionController::MimeResponds', gem_path)
        controller = controller_double('BareController', mod)

        deps = extractor.send(:extract_dependencies, controller, "class BareController\nend\n", action_sources: {})

        expect(deps.select { |d| d[:type] == :concern }).to be_empty
      end
    end

    describe '#build_controller_source_with_concerns' do
      it 'inlines a multibyte concern file under a US-ASCII default external encoding' do
        path = write_concern_file('RequiresAuthor', "# Author — gate\n#{concern_code}")
        mod = concern_module('RequiresAuthor', path)
        controller = controller_double('PostsController', mod)
        source = "class PostsController < ApplicationController\nend\n"

        inlined, names = with_posix_default_external do
          extractor.send(:build_controller_source_with_concerns, controller, source)
        end

        expect(names).to eq(['RequiresAuthor'])
        expect(inlined).to include('# Author — gate')
      end

      it 'inlines the concern body as a commented display block after the class declaration' do
        path = write_concern_file('RequiresAuthor', concern_code)
        mod = concern_module('RequiresAuthor', path)
        controller = controller_double('PostsController', mod)
        source = <<~RUBY
          class PostsController < ApplicationController
            def index; end
          end
        RUBY

        inlined, names = extractor.send(:build_controller_source_with_concerns, controller, source)

        expect(names).to eq(['RequiresAuthor'])
        expect(inlined).to match(/class PostsController < ApplicationController\n\n# ┌/)
        expect(inlined).to include('# │ Included from: RequiresAuthor')
        expect(inlined).to match(/# +before_action :require_author!/)
        expect(inlined).to include('def index; end')
      end

      it 'inlines after a compact-style namespaced class declaration' do
        path = write_concern_file('RequiresAuthor', concern_code)
        mod = concern_module('RequiresAuthor', path)
        controller = controller_double('Admin::PostsController', mod)
        source = <<~RUBY
          class Admin::PostsController < ApplicationController
            def index; end
          end
        RUBY

        inlined, names = extractor.send(:build_controller_source_with_concerns, controller, source)

        expect(names).to eq(['RequiresAuthor'])
        expect(inlined).to match(/class Admin::PostsController < ApplicationController\n\n# ┌/)
      end

      it 'appends the block and records a warning when no class declaration matches' do
        path = write_concern_file('RequiresAuthor', concern_code)
        mod = concern_module('RequiresAuthor', path)
        controller = controller_double('PostsController', mod)
        source = "# frozen_string_literal: true\nPostsController = Class.new(ApplicationController)\n"

        inlined, names = extractor.send(:build_controller_source_with_concerns, controller, source)

        expect(names).to eq(['RequiresAuthor'])
        expect(inlined.index('Included from')).to be > inlined.index('PostsController =')
        expect(extractor.warnings).to include(a_string_including('PostsController'))
      end

      it 'returns the source untouched when no concern resolves' do
        controller = controller_double('PostsController')
        source = "class PostsController\nend\n"

        expect(extractor.send(:build_controller_source_with_concerns, controller, source)).to eq([source, []])
      end
    end

    describe '#extract_metadata (concerns)' do
      def metadata_controller(name, modules)
        controller = double('Controller', name: name)
        allow(controller).to receive_messages(
          instance_methods: [],
          action_methods: Set.new,
          _process_action_callbacks: [],
          ancestors: [],
          superclass: nil,
          included_modules: modules
        )
        controller
      end

      it 'lists detected concerns in included_concerns and inlined ones in inlined_concerns' do
        path = write_concern_file('RequiresAuthor', concern_code)
        mod = concern_module('RequiresAuthor', path)
        controller = metadata_controller('PostsController', [mod])
        source = "class PostsController < ApplicationController\nend\n"

        metadata = extractor.send(:extract_metadata, controller, source, action_sources: {})

        expect(metadata[:included_concerns]).to eq(['RequiresAuthor'])
        expect(metadata[:inlined_concerns]).to eq(['RequiresAuthor'])
      end

      it 'records a namespaced inlined concern by its full name, keeping same-short-name concerns apart' do
        gate, audit = %w[Gatekeeping::RequiresAuthor Auditing::RequiresAuthor].map do |name|
          concern_module(name, write_concern_file(name, concern_code))
        end
        controller = metadata_controller('PostsController', [gate, audit])
        source = "class PostsController < ApplicationController\nend\n"

        metadata = extractor.send(:extract_metadata, controller, source, action_sources: {})

        expect(metadata[:inlined_concerns])
          .to contain_exactly('Gatekeeping::RequiresAuthor', 'Auditing::RequiresAuthor')
      end

      it 'does not claim inlining for a detected concern whose source file cannot be read' do
        mod = concern_module('DynamicallyDefined', nil)
        controller = metadata_controller('PostsController', [mod])
        source = "class PostsController\nend\n"

        metadata = extractor.send(:extract_metadata, controller, source, action_sources: {})

        expect(metadata[:included_concerns]).to eq(['DynamicallyDefined'])
        expect(metadata[:inlined_concerns]).to eq([])
      end
    end

    describe '#extract_controller (concern end to end)' do
      # An app-defined controller class with a real source file at the
      # convention path, exposing what extraction introspects.
      def app_controller_class(name, source, modules: [])
        relative = "app/controllers/#{name.underscore}.rb"
        full_path = File.join(tmp_dir, relative)
        FileUtils.mkdir_p(File.dirname(full_path))
        File.write(full_path, source)

        klass = Class.new
        klass.define_singleton_method(:name) { name }
        klass.define_singleton_method(:action_methods) { Set.new }
        klass.define_singleton_method(:_process_action_callbacks) { [] }
        klass.define_singleton_method(:ancestors) { [] }
        klass.define_singleton_method(:included_modules) { modules }
        klass.define_singleton_method(:instance_methods) { |_inherit = true| [] }
        klass
      end

      it 'carries the inlined concern, its metadata, and the :concern edge on the unit' do
        concern_path = write_concern_file('RequiresAuthor', concern_code)
        concern_module('RequiresAuthor', concern_path)
        source = <<~RUBY
          class PostsController < ApplicationController
            def index; end
          end
        RUBY
        controller = app_controller_class('PostsController', source, modules: [RequiresAuthor])

        unit = extractor.extract_controller(controller)

        expect(unit).not_to be_nil
        expect(unit.source_code).to include('# │ Included from: RequiresAuthor')
        expect(unit.source_code).to match(/# +before_action :require_author!/)
        expect(unit.metadata[:included_concerns]).to eq(['RequiresAuthor'])
        expect(unit.metadata[:inlined_concerns]).to eq(['RequiresAuthor'])
        expect(unit.dependencies).to include(type: :concern, target: 'RequiresAuthor', via: :include)
      end
    end

    describe 'single-pass action and filter extraction' do
      let(:tmp_dir) { Dir.mktmpdir('woods_controller_single_pass') }
      let(:gem_dir) { Dir.mktmpdir('woods_controller_gem_dir') }

      after do
        FileUtils.rm_rf(tmp_dir)
        FileUtils.rm_rf(gem_dir)
      end

      it 'resolves actions, gem actions, and filters once per controller' do
        routes_double = double('Routes', routes: [], named_routes: {})
        app_double = double('Application', routes: routes_double)
        stub_const('Rails', double('Rails', application: app_double, root: Pathname.new(tmp_dir),
                                            logger: double('Logger').as_null_object))

        app_file = File.join(tmp_dir, 'app/controllers/widgets_controller.rb')
        FileUtils.mkdir_p(File.dirname(app_file))
        File.write(app_file, <<~RUBY)
          class WidgetsController
            def index; end
          end
        RUBY

        gem_file = File.join(gem_dir, 'gem_actions.rb')
        File.write(gem_file, <<~RUBY)
          module GemActions
            def export; end
          end
        RUBY

        gem_mod = Module.new
        gem_mod.define_singleton_method(:name) { 'GemActions' }
        gem_mod.module_eval("def export; end\n", gem_file, 2) # rubocop:disable Style/EvalWithLocation

        klass = Class.new
        klass.include(gem_mod)
        klass.class_eval("def index; end\n", app_file, 2) # rubocop:disable Style/EvalWithLocation
        klass.define_singleton_method(:name) { 'WidgetsController' }
        klass.define_singleton_method(:action_methods) { Set.new(%w[index export]) }
        callback = build_callback(kind: :before, filter: :authenticate!)
        klass.define_singleton_method(:_process_action_callbacks) { [callback] }
        klass.define_singleton_method(:included_modules) { [] }

        extractor = described_class.new
        allow(extractor).to receive(:routed_actions).with(klass).and_return(Set.new(%w[index export]))
        allow(extractor).to receive(:action_method_names).with(klass).and_call_original
        allow(extractor).to receive(:extract_filter_chain).and_call_original

        unit = extractor.extract_controller(klass)

        expect(extractor).to have_received(:action_method_names).with(klass).once
        expect(extractor).to have_received(:routed_actions).with(klass).once
        expect(extractor).to have_received(:extract_filter_chain).once
        expect(unit.metadata[:actions]).to eq(['index'])
        expect(unit.metadata[:inherited_gem_actions]).to eq('export' => { owner: 'GemActions' })
        expect(unit.metadata[:filter_count]).to eq(1)
        expect(unit.metadata[:filters].size).to eq(1)
        expect(unit.source_code).to include('before   :authenticate!')
      end
    end
  end

  describe 'callback reuse during controller extraction' do
    let(:tmp_dir) { Dir.mktmpdir('woods_controller_callbacks') }
    let(:parent) { Class.new }
    let(:controller) { Class.new(parent) }

    before do
      extractor
      allow(Rails).to receive(:root).and_return(Pathname.new(tmp_dir))
      allow(Rails).to receive(:logger).and_return(double('Logger', error: nil, warn: nil, debug: nil, info: nil))
      stub_const('CallbackParentController', parent)
      stub_const('CallbackChildController', controller)

      path = File.join(tmp_dir, 'app/controllers/callback_child_controller.rb')
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, <<~RUBY)
        class CallbackChildController
          def index; end
          def show; end
          def edit; end

          private

          def load_record
            @record = params[:id]
          end
        end
      RUBY
      load path
      controller.define_singleton_method(:action_methods) { Set.new(%w[index show edit]) }
    end

    after { FileUtils.remove_entry(tmp_dir) }

    it 'reads the chain and callback conditions once for metadata, facts and chunks' do
      scope = build_action_filter(%w[index show])
      inherited = build_callback(kind: :before, filter: :load_record, if_conditions: [scope, :signed_in?])
      narrowed = build_callback(kind: :before, filter: :load_record,
                                if_conditions: [scope, :signed_in?, build_action_filter(%w[show edit])])
      after_filter = build_callback(kind: :after, filter: :load_record)
      parent.define_singleton_method(:_process_action_callbacks) { [inherited] }
      controller.define_singleton_method(:_process_action_callbacks) { [narrowed, after_filter] }
      allow(controller).to receive(:_process_action_callbacks).and_call_original
      allow(extractor).to receive(:extract_action_filter_actions).and_call_original

      unit = extractor.extract_controller(controller)

      expected_filters = [
        hash_including(kind: :before, owner: 'CallbackParentController', only: ['show'],
                       applies_to: ['show'], applicability: 'conditional', if: ':signed_in?'),
        hash_including(kind: :after, owner: 'CallbackChildController', applies_to: %w[edit index show])
      ]
      expect(unit.metadata[:filters]).to match(expected_filters)
      expect(unit.chunks.map { |chunk| chunk.dig(:metadata, :filters).map { |filter| filter[:kind] } })
        .to eq([[:after], [:after], %i[before after]])
      facts = unit.metadata[:action_facts]
      expect(facts.fetch('show')[:assigns]).to include(hash_including(ivar: '@record', method: 'load_record'))
      expect(facts.fetch('index')[:assigns]).to be_empty
      expect(extractor).to have_received(:extract_action_filter_actions).with(scope).once
      expect(controller).to have_received(:_process_action_callbacks).once
    end

    it 'keeps mutable Proc labels independent and reevaluates ownership on another extraction' do
      excluded = build_action_filter([])
      callback = build_callback(kind: :around, filter: proc { raise 'inline filter must not run' },
                                unless_conditions: [excluded])
      parent.define_singleton_method(:_process_action_callbacks) { [] }
      controller.define_singleton_method(:_process_action_callbacks) { [callback] }

      first_unit = extractor.extract_controller(controller)
      first_filter = first_unit.metadata[:filters].first
      edit_filter, index_filter = first_unit.chunks.map { |chunk| chunk.dig(:metadata, :filters, 0) }
      expected_label = first_filter[:filter].dup
      edit_filter[:filter].replace('changed')

      expect(first_filter).to include(owner: 'CallbackChildController', filter: expected_label)
      expect(index_filter[:filter]).to eq(expected_label)

      allow(parent).to receive(:_process_action_callbacks).and_return([callback])
      excluded.instance_variable_get(:@actions).add('show')
      second_unit = extractor.extract_controller(controller)

      expect(second_unit.metadata[:filters].first).to include(
        owner: 'CallbackParentController', filter: expected_label, applies_to: %w[edit index]
      )
      expect(second_unit.chunks.last.dig(:metadata, :filters)).to be_empty
    end

    it 'reports a callback chain error and can retry on the same extractor' do
      callback = build_callback(kind: :before, filter: :load_record)
      controller.define_singleton_method(:_process_action_callbacks) { [callback] }
      parent.define_singleton_method(:_process_action_callbacks) { [] }
      allow(parent).to receive(:_process_action_callbacks).and_raise('callback chain unavailable')

      expect(extractor.extract_controller(controller)).to be_nil
      expect(Woods::SourceInputs::ConsumerErrors).to be_failed(extractor)
      expect(Rails.logger).to have_received(:error).with(/callback chain unavailable/)

      allow(parent).to receive(:_process_action_callbacks).and_call_original
      expect(extractor.extract_controller(controller).metadata[:filters]).to match(
        [hash_including(filter: :load_record, owner: 'CallbackChildController')]
      )
    end
  end

  # ── route verbs (LOS-125) ────────────────────────────────────────────

  describe '#extract_verb' do
    let(:extractor) do
      routes_double = double('Routes', routes: [], named_routes: {})
      app_double = double('Application', routes: routes_double)
      stub_const('Rails', double('Rails', application: app_double, root: Pathname.new('/app')))
      described_class.new
    end

    it 'reads a string verb as is' do
      expect(extractor.send(:extract_verb, double('Route', verb: 'POST'))).to eq('POST')
    end

    it 'reads a legacy regexp verb without its anchors' do
      expect(extractor.send(:extract_verb, double('Route', verb: /^GET$/))).to eq('GET')
    end

    it 'records a blank verb (match via: :all) as ANY, the route unit convention' do
      expect(extractor.send(:extract_verb, double('Route', verb: '')))
        .to eq(Woods::Extractors::RouteExtractor::ANY_VERB)
    end
  end
end
