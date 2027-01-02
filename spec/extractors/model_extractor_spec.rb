# frozen_string_literal: true

require 'spec_helper'
require 'active_support/core_ext/object/blank' # count_loc uses present?
require 'woods/extractors/model_extractor'
require 'tmpdir'
require 'fileutils'

RSpec.describe Woods::Extractors::ModelExtractor do
  let(:extractor) { described_class.new }

  # Only real Rails event readers: stubbing per-kind readers masks API errors.
  def stub_callback_chains(model)
    %i[validation save create update destroy commit rollback before_commit initialize find touch].each do |type|
      allow(model).to receive(:"_#{type}_callbacks").and_return([])
    end
  end

  # A minimally viable model double for extract_metadata / extract_model:
  # no table, no associations, no validators, empty callback chains.
  def stub_bare_model(name)
    model = double('Model', name: name)
    allow(model).to receive_messages(
      table_name: name.underscore.tr('/', '_'),
      primary_key: 'id',
      module_parent: Object,
      reflect_on_all_associations: [],
      _validators: {},
      inheritance_column: 'type',
      descends_from_active_record?: true,
      superclass: double('Superclass', name: 'ApplicationRecord'),
      singleton_class: double('SingletonClass', included_modules: []),
      table_exists?: false,
      instance_methods: [],
      public_instance_methods: []
    )
    stub_callback_chains(model)
    model
  end

  # The model's own pool hands out +connection+ for one block at a time.
  # +model.connection+ raises: it would lease the connection to the thread.
  def stub_pool_connection(model, connection)
    pool = double('ConnectionPool')
    allow(pool).to receive(:with_connection) { |&block| block.call(connection) }
    allow(model).to receive(:connection_pool).and_return(pool)
    allow(model).to receive(:connection).and_raise('a permanent checkout')
    pool
  end

  # Stub the extractor to see exactly one included concern with the given
  # name and source code (bypasses concern file discovery).
  # Where Ruby says each named method is defined, as `name => [path, line]`.
  def stub_method_sites(model, sites)
    allow(model).to receive(:instance_method) do |name|
      instance_double(UnboundMethod, source_location: sites.fetch(name.to_sym), original_name: name.to_sym,
                                     super_method: nil)
    end
  end

  def stub_inlined_concern(name, code, path: nil)
    mod = Module.new
    allow(mod).to receive(:name).and_return(name)
    allow(extractor).to receive(:extract_included_modules).and_return([mod])
    allow(extractor).to receive(:concern_source).with(mod).and_return([name, code, path])
    mod
  end

  # ── discoverable_classes ──────────────────────────────────────────

  describe '#discoverable_classes' do
    # The suite stubs Rails rather than booting it; discoverable_classes
    # reads ActiveRecord::Base.descendants, so provide the constant.
    before do
      stub_const('ActiveRecord', Module.new)
      stub_const('ActiveRecord::Base', Class.new do
        def self.descendants
          []
        end
      end)
    end

    it 'skips a half-loaded class that raises on abstract_class? instead of failing the scan (L1)' do
      # The NameError fallback can leave a descendant whose abstract_class?
      # still raises (ModelNameCache guards the same call for exactly this
      # reason, see model_name_cache.rb). discoverable_classes used to let
      # the raise escape, aborting the whole models phase.
      half_loaded = Class.new do
        def self.abstract_class?
          raise StandardError, 'half-loaded'
        end
      end
      allow(half_loaded).to receive(:name).and_return('HalfLoaded')

      allow(ActiveRecord::Base).to receive(:descendants).and_return([half_loaded, stub_bare_model('User')])

      expect { extractor.discoverable_classes }.not_to raise_error
      expect(extractor.discoverable_classes).to include(half_loaded)
    end

    it 'keeps a class that answers false to abstract_class?' do
      model = stub_bare_model('User')
      allow(model).to receive(:abstract_class?).and_return(false)
      allow(ActiveRecord::Base).to receive(:descendants).and_return([model])

      expect(extractor.discoverable_classes).to eq([model])
    end

    it 'drops an abstract base class' do
      model = stub_bare_model('ApplicationRecord')
      allow(model).to receive(:abstract_class?).and_return(true)
      allow(ActiveRecord::Base).to receive(:descendants).and_return([model])

      expect(extractor.discoverable_classes).to eq([])
    end

    it 'drops stale pre-reload classes replaced or removed from Object and keeps live classes' do
      ns = Module.new
      stub_const('ReloadProbeNs', ns)

      stale_replaced = Class.new
      ns.const_set(:Order, stale_replaced)
      ns.send(:remove_const, :Order)
      live_replaced = Class.new
      ns.const_set(:Order, live_replaced)

      stale_removed = Class.new
      ns.const_set(:RemovedOrder, stale_removed)
      ns.send(:remove_const, :RemovedOrder)

      private_live = Class.new
      ns.const_set(:InternalOrder, private_live)
      ns.send(:private_constant, :InternalOrder)

      allow(ActiveRecord::Base).to receive(:descendants)
        .and_return([stale_replaced, live_replaced, stale_removed, private_live])

      expect(extractor.discoverable_classes).to eq([live_replaced, private_live])
    end

    it 'drops a stale class behind a pending autoload without triggering the autoload' do
      ns = Module.new
      stub_const('AutoloadProbeNs', ns)

      stale = Class.new
      ns.const_set(:DeferredModel, stale)
      ns.send(:remove_const, :DeferredModel)
      ns.autoload(:DeferredModel, File.join(Dir.tmpdir, 'definitely_missing_autoload_probe.rb'))

      allow(ActiveRecord::Base).to receive(:descendants).and_return([stale])

      expect { expect(extractor.discoverable_classes).to eq([]) }.not_to raise_error
      expect(ns.autoload?(:DeferredModel)).not_to be_nil
    end
  end

  # ── habtm_join_model? ─────────────────────────────────────────────

  describe '#habtm_join_model?' do
    it 'detects top-level HABTM join models' do
      model = double('Model', name: 'HABTM_Products')

      expect(extractor.send(:habtm_join_model?, model)).to be true
    end

    it 'detects namespaced HABTM join models' do
      model = double('Model', name: 'Product::HABTM_Categories')

      expect(extractor.send(:habtm_join_model?, model)).to be true
    end

    it 'returns false for normal model names' do
      model = double('Model', name: 'Post')

      expect(extractor.send(:habtm_join_model?, model)).to be false
    end
  end

  # ── extract_callbacks ─────────────────────────────────────────────

  describe '#extract_callbacks' do
    # Mirrors ActiveSupport::Callbacks::CallbackChain: it includes
    # Enumerable (so #count works) but defines NO #size. Stubbing with a
    # plain Array here would mask a regression to #size — Arrays have both.
    let(:chain_class) do
      Class.new do
        include Enumerable

        def initialize(callbacks)
          @callbacks = callbacks
        end

        def each(&block)
          @callbacks.each(&block)
        end
      end
    end

    it 'reads event chains once and preserves callback kinds and chain order without requiring size' do
      model = double('Model')
      stub_callback_chains(model)
      entries = %i[before around after].map do |kind|
        double('Callback', filter: :"#{kind}_hook", kind: kind)
      end
      expect(model).to receive(:_save_callbacks).once.and_return(chain_class.new(entries))
      commit = double('Callback', filter: :commit_hook, kind: :after)
      before_commit = double('Callback', filter: :prepare_commit, kind: :before)
      allow(model).to receive(:_commit_callbacks).and_return([commit])
      allow(model).to receive(:_before_commit_callbacks).and_return([before_commit])

      result = extractor.send(:extract_callbacks, model)
      expected = [
        [:before_save, 'before_hook', :before], [:around_save, 'around_hook', :around],
        [:after_save, 'after_hook', :after], [:after_commit, 'commit_hook', :after],
        [:before_commit, 'prepare_commit', :before]
      ]
      expect(result.map { |entry| [entry[:type], entry[:filter], entry[:kind]] }).to eq(expected)
    end

    it 'labels Proc and lambda filters without running them, including Rails 6 raw_filter' do
      stub_const('Rails', double('Rails', root: '/app'))
      model = double('Model')
      stub_callback_chains(model)
      callable = proc { raise 'must not execute a callback' }
      lambda_filter = -> { raise 'must not execute a callback' }
      native = proc { raise 'must not execute a callback' }
      external = proc { raise 'must not execute a callback' }
      allow(callable).to receive(:source_location).and_return(['/app/app/models/post.rb', 12])
      allow(lambda_filter).to receive(:source_location).and_return(['/app/app/models/post.rb', 13])
      allow(native).to receive(:source_location).and_return(nil)
      # The lambda `dependent: :destroy` registers (LOS-127): its bundle path
      # names the host checkout, so the label names the gem instead.
      bundle = '/home/dev/host/vendor/bundle/ruby/3.3.0/gems/activerecord-7.1.6'
      allow(external).to receive(:source_location)
        .and_return(["#{bundle}/lib/active_record/associations/builder/association.rb", 20])
      callbacks = [callable, lambda_filter, native, external, :named_hook, 'string_hook'].map do |filter|
        double('Callback', filter: filter, kind: :before)
      end
      callbacks << double('Rails6Callback', filter: callable.object_id, raw_filter: callable, kind: :before)
      allow(model).to receive(:_save_callbacks).and_return(callbacks)

      expected = [
        '#<Proc app/models/post.rb:12>', '#<lambda app/models/post.rb:13>', '#<Proc native>',
        '#<Proc activerecord-7.1.6/lib/active_record/associations/builder/association.rb:20>',
        'named_hook', 'string_hook', '#<Proc app/models/post.rb:12>'
      ]
      labels = extractor.send(:extract_callbacks, model).map { |entry| entry[:filter] }
      expect(labels).to eq(expected)
      expect(labels.join).not_to include('/home/dev')
    end

    it 'publishes who wrote each callback as origin: app, framework, gem or unknown (LOS-128)' do
      root = Dir.mktmpdir('woods_origin_app')
      gem_home = Dir.mktmpdir('woods_origin_gems')
      stub_const('Rails', double('Rails', root: root))
      load_file = lambda do |base, relative, contents|
        path = File.join(base, relative)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, contents)
        load path
        path
      end
      load_file.call(root, 'app/models/concerns/origin_sluggable.rb',
                     "module OriginSluggable\n  def set_slug; end\nend\n")
      load_file.call(gem_home, 'gems/activerecord-7.1.6/lib/active_record/autosave_association.rb',
                     "module OriginAutosave\n  define_method(:autosave_associated_records_for_comments) {}\nend\n")
      load_file.call(gem_home, 'gems/paper_trail-15.1.0/lib/paper_trail/model.rb',
                     "module OriginPaperTrail\n  def record_update; end\nend\n")
      model_path = load_file.call(root, 'app/models/origin_post.rb', <<~RUBY)
        class OriginPost
          include OriginSluggable
          include OriginAutosave
          include OriginPaperTrail

          %i[validation save create update destroy commit rollback before_commit initialize find touch].each do |event|
            define_singleton_method(:"_\#{event}_callbacks") { [] }
          end

          def normalize_email; end
        end
      RUBY
      gem_lambda = -> { raise 'must not execute a callback' }
      allow(gem_lambda).to receive(:source_location).and_return(
        [File.join(gem_home, 'gems/activerecord-7.1.6/lib/active_record/associations/builder/association.rb'), 93]
      )
      app_proc = proc { raise 'must not execute a callback' }
      allow(app_proc).to receive(:source_location).and_return([model_path, 9])
      native = proc { raise 'must not execute a callback' }
      allow(native).to receive(:source_location).and_return(nil)
      filters = [:normalize_email, :set_slug, :autosave_associated_records_for_comments, :record_update,
                 gem_lambda, app_proc, native, 'string_hook', :undefined_hook]
      callbacks = filters.map { |filter| double('Callback', filter: filter, kind: :before) }
      callbacks << double('Rails6Callback', filter: gem_lambda.object_id, raw_filter: gem_lambda, kind: :before)
      model = OriginPost
      allow(model).to receive(:_save_callbacks).and_return(callbacks)

      entries = extractor.send(:extract_callbacks, model)

      expect(entries.map { |entry| entry[:origin] })
        .to eq(%w[app app framework gem framework app unknown unknown unknown framework])
      expect(entries.map(&:keys)).to all(eq(%i[type filter origin kind conditions]))
    ensure
      %i[OriginPost OriginSluggable OriginAutosave OriginPaperTrail].each do |name|
        Object.send(:remove_const, name) if Object.const_defined?(name)
      end
      FileUtils.remove_entry(root) if root
      FileUtils.remove_entry(gem_home) if gem_home
    end

    it 'removes default object identities while preserving custom and named filter labels' do
      stub_const('NamedCallback', Class.new)
      object = NamedCallback.new
      anonymous = Class.new
      custom = NamedCallback.new
      allow(custom).to receive(:to_s).once.and_return('#<NamedCallback:0x1234>')
      filters = [object, NamedCallback, anonymous, anonymous.new, custom, :named_hook, 'string_hook']
      callbacks = filters.map { |filter| double('Callback', filter: filter, kind: :before) }
      callbacks << double('Rails6Callback', filter: object.object_id, raw_filter: object, kind: :before)
      model = double('Model')
      stub_callback_chains(model)
      allow(model).to receive(:_save_callbacks).and_return(callbacks)

      expect(extractor.send(:extract_callbacks, model).map { |entry| entry[:filter] }).to eq(
        ['#<NamedCallback>', 'NamedCallback', '#<Class>', '#<#<Class>>', '#<NamedCallback:0x1234>',
         'named_hook', 'string_hook', '#<NamedCallback>']
      )
    end

    it 'normalizes default labels for callbacks in anonymous namespaces' do
      namespace = Module.new
      nested = namespace.const_set(:Nested, Class.new)
      custom = Class.new
      allow(custom).to receive(:to_s).once.and_return('#<Class:0x1234>')
      callbacks = [namespace, nested, nested.new, custom].map do |filter|
        double('Callback', filter: filter, kind: :before)
      end
      model = double('Model')
      stub_callback_chains(model)
      allow(model).to receive(:_save_callbacks).and_return(callbacks)

      expect(extractor.send(:extract_callbacks, model).map { |entry| entry[:filter] }).to eq(
        ['#<Module>', '#<Module>::Nested', '#<#<Module>::Nested>', '#<Class:0x1234>']
      )
    end

    it 'retains other events when reading one chain raises' do
      model = double('Model')
      stub_callback_chains(model)
      callback = double('Callback', filter: :save_hook, kind: :before)
      allow(model).to receive(:_save_callbacks).and_return([callback])
      allow(model).to receive(:_commit_callbacks).and_raise(NoMethodError)

      expect(extractor.send(:extract_callbacks, model)).to contain_exactly(
        a_hash_including(type: :before_save, filter: 'save_hook', kind: :before)
      )
    end

    it 'counts exactly the callbacks emitted by metadata, including late lifecycle events' do
      model = stub_bare_model('Post')
      callback = double('Callback', filter: :refresh_state, kind: :after)
      allow(model).to receive(:_touch_callbacks).and_return([callback])
      expect(extractor).to receive(:extract_callbacks).with(model).once.and_call_original

      metadata = extractor.send(:extract_metadata, model, '', inlined_concerns: [])
      expect(metadata[:callbacks]).to contain_exactly(a_hash_including(type: :after_touch))
      expect(metadata[:callback_count]).to eq(metadata[:callbacks].length)
    end
  end

  describe '#format_callback_conditions (on: scopes, W-5)' do
    # Rails turns `after_commit ..., on: :create` and `before_validation ...,
    # on: :create` into generated lambdas over a local (`fire_on`, `options`).
    # The scope is read from those locals, never by calling the lambda.
    def generated(file, line, **locals)
      fire_on = locals[:fire_on]
      options = locals[:options]
      callable = fire_on ? -> { raise "must not run #{fire_on}" } : ->(_record) { raise "must not run #{options}" }
      allow(callable).to receive(:source_location).and_return([file, line])
      callable
    end

    let(:transactions) { '/gems/activerecord-8.0.0/lib/active_record/transactions.rb' }
    let(:validation_callbacks) { '/gems/activemodel-8.0.0/lib/active_model/validations/callbacks.rb' }

    def callback_with(if_conditions, unless_conditions = [])
      callback = Object.new
      callback.instance_variable_set(:@if, if_conditions)
      callback.instance_variable_set(:@unless, unless_conditions)
      callback
    end

    it 'publishes the transaction actions of a commit callback as on, and drops the generated lambdas' do
      stub_const('Rails', double(root: Pathname.new('/app')))
      user_condition = :published?
      callback = callback_with([generated(transactions, 313, fire_on: [:create]),
                                generated(transactions, 339, fire_on: [:create]), user_condition])

      expect(extractor.send(:format_callback_conditions, callback)).to eq(if: [':published?'], on: ['create'])
    end

    it 'publishes a validation callback on: scope' do
      callback = callback_with([generated(validation_callbacks, 104, options: { on: %i[create update] })])

      expect(extractor.send(:format_callback_conditions, callback)).to eq(on: %w[create update])
    end

    it 'keeps an application lambda as a Proc label even when it closes over a local named fire_on' do
      fire_on = [:destroy]
      own = -> { fire_on }
      allow(own).to receive(:source_location).and_return(['/app/app/models/post.rb', 9])

      expect(extractor.send(:format_callback_conditions, callback_with([own]))).to eq(if: ['Proc'])
    end
  end

  describe '#extract_validations' do
    let(:validator_class) { stub_const('OptionValidator', Struct.new(:options)) }

    before { stub_const('Rails', double(root: Pathname.new('/app'))) }

    def validations_for(*options)
      validators = options.map { |value| validator_class.new(value) }
      extractor.send(:extract_validations, double(_validators: { status: validators }))
    end

    it 'labels direct Procs without executing them and preserves condition formats and options' do
      callable = proc { raise 'validation option must not execute' }
      lambda_option = -> { raise 'validation option must not execute' }
      allow(callable).to receive(:source_location).and_return(['/app/app/models/item.rb', 3])
      allow(lambda_option).to receive(:source_location).and_return(['/app/app/models/item.rb', 7])
      options = { in: callable, message: lambda_option, if: [:ready?, callable], unless: lambda_option,
                  on: %i[create custom] }.freeze

      result = validations_for(options).first

      expect(result[:options]).to eq(in: '#<Proc app/models/item.rb:3>', message: '#<lambda app/models/item.rb:7>')
      expect(result[:conditions]).to eq(if: [':ready?', 'Proc'], unless: ['Proc'], on: %i[create custom])
      expect(options[:in]).to equal(callable)
      expect(options[:message]).to equal(lambda_option)
      expect(options.keys).to eq(%i[in message if unless on])
    end

    it 'preserves literal types and nested containers without recursively normalizing callables' do
      callable = proc { raise 'nested option must not execute' }
      values = { in: [callable, '0xdeadbeef'], message: '#<Proc:0x1234>', nested: { value: callable },
                 allow_nil: false, count: 3, symbolic: :custom, format: /0xabc/, range: 1..3 }
      result = validations_for(values.freeze).first[:options]

      expect(result).to eq(values)
      values.each { |key, value| expect(result[key]).to equal(value) }
    end

    it 'retains validator order and duplicate registrations and distinguishes sites and callable kinds' do
      factory = -> { proc { raise 'option must not execute' } }
      callables = [factory.call, factory.call, -> { raise 'option must not execute' }, proc { raise 'not executed' }]
      result = validations_for(*callables.map { |callable| { in: callable } })
      labels = result.map { |entry| entry[:options][:in] }

      expect(result.map { |entry| [entry[:attribute], entry[:type]] }).to eq([[:status, 'option']] * 4)
      expect(labels[0]).to eq(labels[1])
      expect(labels[0]).to start_with('#<Proc ')
      expect(labels[2]).to start_with('#<lambda ')
      expect(labels[3]).to start_with('#<Proc ')
      expect(labels.uniq.size).to eq(3)
    end

    it 'labels native and external sources without publishing an absolute path' do
      native = proc { raise 'not executed' }
      external = -> { raise 'not executed' }
      allow(native).to receive(:source_location).and_return(nil)
      allow(external).to receive(:source_location).and_return(['/vendor/options.rb', 19])

      expect(validations_for(in: native, message: external).first[:options]).to eq(
        in: '#<Proc native>', message: '#<lambda external/options.rb:19>'
      )
    end
  end

  # ── implicit_belongs_to_validator? ────────────────────────────────

  describe '#implicit_belongs_to_validator?' do
    # A stand-in for ActiveRecord::Validations::PresenceValidator; is_a?
    # checks need a real class, not a double.
    let(:presence_validator_class) do
      Class.new do
        attr_reader :attributes

        def initialize(attributes)
          @attributes = attributes
        end
      end
    end

    before do
      stub_const('ActiveRecord::Validations::PresenceValidator', presence_validator_class)
    end

    def model_with_belongs_to(*names)
      reflections = names.map { |n| double('Reflection', name: n) }
      model = double('Model')
      allow(model).to receive(:reflect_on_all_associations).with(:belongs_to).and_return(reflections)
      model
    end

    it 'flags a presence validator on a belongs_to association attribute' do
      model = model_with_belongs_to(:author)
      validator = presence_validator_class.new([:author])

      expect(extractor.send(:implicit_belongs_to_validator?, model, validator)).to be true
    end

    it 'does not flag a presence validator on a plain attribute' do
      # The previous source_location heuristic flagged EVERY AR presence
      # validator — PresenceValidator#validate always lives in the gem.
      model = model_with_belongs_to(:author)
      validator = presence_validator_class.new([:title])

      expect(extractor.send(:implicit_belongs_to_validator?, model, validator)).to be false
    end

    it 'does not flag when the model has no belongs_to associations' do
      model = model_with_belongs_to
      validator = presence_validator_class.new([:title])

      expect(extractor.send(:implicit_belongs_to_validator?, model, validator)).to be false
    end

    it 'does not flag non-presence validators' do
      model = model_with_belongs_to(:author)
      other = double('FormatValidator')

      expect(extractor.send(:implicit_belongs_to_validator?, model, other)).to be false
    end
  end

  # ── extract_scopes ────────────────────────────────────────────────

  describe '#extract_scopes' do
    it 'extracts single-line brace scope' do
      source = <<~RUBY
        class Post < ApplicationRecord
          scope :active, -> { where(active: true) }
        end
      RUBY
      scopes = extractor.send(:extract_scopes, nil, source)
      expect(scopes.size).to eq(1)
      expect(scopes[0][:name]).to eq('active')
      expect(scopes[0][:source]).to include('where(active: true)')
    end

    it 'extracts multi-line brace scope' do
      source = <<~RUBY
        class Post < ApplicationRecord
          scope :complex, -> {
            joins(:comments)
              .where(comments: { approved: true })
              .group(:id)
          }
        end
      RUBY
      scopes = extractor.send(:extract_scopes, nil, source)
      expect(scopes.size).to eq(1)
      expect(scopes[0][:name]).to eq('complex')
      expect(scopes[0][:source]).to include('joins(:comments)')
      expect(scopes[0][:source]).to include('}')
    end

    it 'extracts scope with do/end style' do
      source = <<~RUBY
        class Post < ApplicationRecord
          scope :block_style, -> do
            where(active: true)
          end
        end
      RUBY
      scopes = extractor.send(:extract_scopes, nil, source)
      expect(scopes.size).to eq(1)
      expect(scopes[0][:name]).to eq('block_style')
      expect(scopes[0][:source]).to include('where(active: true)')
      expect(scopes[0][:source]).to include('end')
    end

    it 'extracts scope with nested blocks inside do/end' do
      source = <<~RUBY
        class Post < ApplicationRecord
          scope :conditional, -> do
            if Rails.env.production?
              where(active: true)
            end
          end
        end
      RUBY
      scopes = extractor.send(:extract_scopes, nil, source)
      expect(scopes.size).to eq(1)
      expect(scopes[0][:name]).to eq('conditional')
      expect(scopes[0][:source]).to include('if Rails.env.production?')
      expect(scopes[0][:source].scan('end').size).to eq(2) # inner if + outer do
    end

    it 'extracts scope with parameterized lambda' do
      source = <<~RUBY
        class Post < ApplicationRecord
          scope :by_status, ->(status) { where(status: status) }
        end
      RUBY
      scopes = extractor.send(:extract_scopes, nil, source)
      expect(scopes.size).to eq(1)
      expect(scopes[0][:name]).to eq('by_status')
    end

    it 'extracts multiple scopes' do
      source = <<~RUBY
        class Post < ApplicationRecord
          scope :active, -> { where(active: true) }
          scope :recent, -> { where("created_at > ?", 1.week.ago) }
          scope :featured, -> { where(featured: true) }
        end
      RUBY
      scopes = extractor.send(:extract_scopes, nil, source)
      expect(scopes.size).to eq(3)
      expect(scopes.map { |s| s[:name] }).to eq(%w[active recent featured])
    end

    it 'handles scopes with strings containing braces' do
      source = <<~RUBY
        class Post < ApplicationRecord
          scope :with_json, -> { where("data::jsonb @> '{}'::jsonb") }
        end
      RUBY
      scopes = extractor.send(:extract_scopes, nil, source)
      expect(scopes.size).to eq(1)
      expect(scopes[0][:name]).to eq('with_json')
    end

    it 'handles scope with inline comment' do
      source = <<~RUBY
        class Post < ApplicationRecord
          scope :active, -> { where(active: true) } # only active posts
        end
      RUBY
      scopes = extractor.send(:extract_scopes, nil, source)
      expect(scopes.size).to eq(1)
      expect(scopes[0][:name]).to eq('active')
    end

    # The live class is the evidence a scope is the model's; without one, or
    # from source alone, every declaration stays a static candidate.
    describe 'given the model' do
      let(:source) do
        <<~RUBY
          module Shop
            class Order < ApplicationRecord
              scope :placed, -> { where(placed: true) }

              class Line < ApplicationRecord
                scope :priced, -> { where.not(price: nil) }
              end

              if false
                scope :dormant, -> { none }
              end

              def install
                self.class.scope(:late, -> { all })
              end
            end
          end
        RUBY
      end

      def scopes_of(name, text = source)
        scopes = extractor.send(:extract_scopes, double('Model', name: name), text)
        scopes.to_h { |scope| [scope[:name], scope[:confidence]] }
      end

      it 'lists the scopes declared in the model’s own body, not a nested model’s' do
        expect(scopes_of('Shop::Order').keys).to contain_exactly('placed', 'dormant', 'late')
      end

      it 'lists a nested model’s own scopes on that model' do
        expect(scopes_of('Shop::Order::Line').keys).to eq(['priced'])
      end

      it 'marks a scope the live class does not answer as static' do
        expect(scopes_of('Shop::Order').values).to all(eq('static'))
      end

      # `class Ledger::Order` inside `module Shop` names Ledger from another
      # file, so no declaration here is known to be the model, and no scope
      # can be ruled another class's either.
      it 'keeps every scope, static, when no declaration in the file spells the model’s name' do
        qualified = "module Shop\n  class Ledger::Order < ApplicationRecord\n    scope :placed, -> { all }\n\n    " \
                    "class Line < ApplicationRecord\n      scope :priced, -> { all }\n    end\n  end\nend\n"

        expect(scopes_of('Ledger::Order', qualified)).to eq('placed' => 'static', 'priced' => 'static')
      end

      it 'marks every scope the regex fallback finds static, since it cannot see an owner' do
        broken = "class Order < ApplicationRecord\n  scope :placed, -> { where(placed: true) }\n  def broken(\nend\n"

        expect(scopes_of('Order', broken)).to eq('placed' => 'static')
      end

      it 'marks scopes read without a model static' do
        expect(extractor.send(:extract_scopes, nil, source).map { |scope| scope[:confidence] }.uniq).to eq(['static'])
      end
    end
  end

  # ── source_file_for ────────────────────────────────────────────────

  describe '#source_file_for' do
    let(:app_root) { '/app' }
    let(:rails_root) { Pathname.new(app_root) }

    before do
      stub_const('Rails', double('Rails', root: rails_root))
    end

    it 'returns convention path when file exists' do
      model = double('Model', name: 'Order')
      allow(File).to receive(:exist?).with('/app/app/models/order.rb').and_return(true)

      result = extractor.send(:source_file_for, model)
      expect(result).to eq('/app/app/models/order.rb')
    end

    it 'falls back to resolve_source_location when convention path does not exist' do
      method_double = double('Method', source_location: ['/app/app/models/invoice.rb', 10])
      model = double('Model', name: 'Invoice', instance_methods: [:foo], methods: [])
      allow(model).to receive(:instance_method).with(:foo).and_return(method_double)
      allow(File).to receive(:exist?).and_call_original
      allow(File).to receive(:exist?).with('/app/app/models/invoice.rb').and_return(false)
      allow(Object).to receive(:respond_to?).and_call_original
      allow(Object).to receive(:respond_to?).with(:const_source_location).and_return(false)

      result = extractor.send(:source_file_for, model)
      expect(result).to eq('/app/app/models/invoice.rb')
    end

    it 'returns convention path as final fallback — never a gem path' do
      model = double('Model', name: 'Legacy', instance_methods: [], methods: [])
      allow(File).to receive(:exist?).with('/app/app/models/legacy.rb').and_return(false)
      allow(Object).to receive(:respond_to?).and_call_original
      allow(Object).to receive(:respond_to?).with(:const_source_location).and_return(false)

      result = extractor.send(:source_file_for, model)
      expect(result).to eq('/app/app/models/legacy.rb')
    end

    it 'rejects vendor bundle paths that start with app_root' do
      vendor_path = '/app/vendor/bundle/ruby/3.3.0/gems/' \
                    'activerecord-7.0.8.7/lib/active_record/autosave_association.rb'
      vendor_method = double('Method', source_location: [vendor_path, 1])
      model = double('Model', name: 'VendorLeaky', instance_methods: [:save_associated], methods: [])
      allow(model).to receive(:instance_method).with(:save_associated).and_return(vendor_method)
      allow(File).to receive(:exist?).with('/app/app/models/vendor_leaky.rb').and_return(false)
      allow(Object).to receive(:respond_to?).and_call_original
      allow(Object).to receive(:respond_to?).with(:const_source_location).and_return(false)

      result = extractor.send(:source_file_for, model)
      expect(result).to eq('/app/app/models/vendor_leaky.rb')
    end
  end

  # ── build_model_source_with_concerns ──────────────────────────────

  describe '#build_model_source_with_concerns' do
    let(:concern_code) do
      <<~RUBY
        module Trackable
          extend ActiveSupport::Concern

          included do
            before_save :set_slug
          end

          def set_slug
            self.slug = name.parameterize
          end
        end
      RUBY
    end

    it 'inlines the concern block after a compact-style namespaced class declaration' do
      stub_inlined_concern('Trackable', concern_code)
      model = double('Model', name: 'Admin::AuditLog')
      source = <<~RUBY
        class Admin::AuditLog < ApplicationRecord
          validates :action, presence: true
        end
      RUBY

      inlined, names = extractor.send(:build_model_source_with_concerns, model, source)

      expect(inlined).to include('Included from: Trackable')
      expect(inlined).to include('before_save :set_slug')
      expect(inlined.index('class Admin::AuditLog')).to be < inlined.index('Included from: Trackable')
      expect(names).to eq(['Trackable'])
      expect(extractor.warnings).to be_empty
    end

    it 'inserts after the model class line, not an earlier class sharing the name prefix' do
      stub_inlined_concern('Trackable', concern_code)
      model = double('Model', name: 'Book')
      source = <<~RUBY
        class BookmarkError < StandardError
        end

        class Book < ApplicationRecord
        end
      RUBY

      inlined, = extractor.send(:build_model_source_with_concerns, model, source)

      expect(inlined.index('Included from: Trackable')).to be > inlined.index('class Book < ApplicationRecord')
      # BookmarkError's declaration must be left untouched
      expect(inlined).to include("class BookmarkError < StandardError\nend")
    end

    it 'appends the concern block with a warning when no class declaration matches' do
      stub_inlined_concern('Trackable', concern_code)
      model = double('Model', name: 'Ledger')
      source = <<~RUBY
        Ledger = Class.new(ApplicationRecord) do
          validates :entry, presence: true
        end
      RUBY

      inlined, names = extractor.send(:build_model_source_with_concerns, model, source)

      expect(inlined).to include('Included from: Trackable')
      expect(inlined.index('Included from: Trackable')).to be > inlined.index('Ledger = Class.new')
      expect(names).to eq(['Trackable'])
      expect(extractor.warnings.size).to eq(1)
      expect(extractor.warnings.first).to include('Ledger')
    end

    # The recorded name is the concern unit's identifier, so includer lookups
    # by identifier reach a namespaced concern.
    it 'records a namespaced concern by its full name' do
      stub_inlined_concern('Canopy::MoneyColumns', "module Canopy\n  module MoneyColumns\n  end\nend\n")
      model = double('Model', name: 'Payouts::Earning')
      source = "class Payouts::Earning < ApplicationRecord\nend\n"

      inlined, names = extractor.send(:build_model_source_with_concerns, model, source)

      expect(names).to eq(['Canopy::MoneyColumns'])
      expect(inlined).to include('Included from: Canopy::MoneyColumns')
    end

    it 'keeps two concerns with the same short name in different namespaces distinguishable' do
      mods = %w[Canopy::MoneyColumns Ledger::MoneyColumns].map do |name|
        Module.new.tap do |mod|
          allow(mod).to receive(:name).and_return(name)
          allow(extractor).to receive(:concern_source).with(mod).and_return([name, "module #{name}\nend\n", nil])
        end
      end
      allow(extractor).to receive(:extract_included_modules).and_return(mods)
      model = double('Model', name: 'Payouts::Earning')
      source = "class Payouts::Earning < ApplicationRecord\nend\n"

      _, names = extractor.send(:build_model_source_with_concerns, model, source)

      expect(names).to eq(%w[Canopy::MoneyColumns Ledger::MoneyColumns])
    end

    it 'returns the source untouched with no inlined names when no concern resolves' do
      allow(extractor).to receive(:extract_included_modules).and_return([])
      model = double('Model', name: 'Plain')
      source = "class Plain < ApplicationRecord\nend\n"

      expect(extractor.send(:build_model_source_with_concerns, model, source)).to eq([source, []])
    end
  end

  # ── extract_metadata — inlined_concerns truthfulness ──────────────

  describe '#extract_metadata (inlined_concerns)' do
    it 'does not claim concerns were inlined when the model source cannot be read' do
      model = stub_bare_model('Admin::AuditLog')
      stub_inlined_concern('Trackable', "module Trackable\nend\n")
      allow(extractor).to receive(:source_file_for).and_return(nil)

      metadata = extractor.send(:extract_metadata, model, nil)

      expect(metadata[:inlined_concerns]).to eq([])
    end

    it 'lists the concerns actually inlined when source is present' do
      model = stub_bare_model('Admin::AuditLog')
      stub_inlined_concern('Trackable', "module Trackable\nend\n")
      source = <<~RUBY
        class Admin::AuditLog < ApplicationRecord
        end
      RUBY

      metadata = extractor.send(:extract_metadata, model, source)

      expect(metadata[:inlined_concerns]).to eq(['Trackable'])
    end
  end

  # ── extract_model — concern inlining end to end ───────────────────

  describe '#extract_model (concern-defined callbacks)' do
    let(:model_path) { '/app/app/models/audit_log.rb' }

    let(:model_source) do
      <<~RUBY
        class AuditLog < ApplicationRecord
        end
      RUBY
    end

    let(:concern_code) do
      <<~RUBY
        module Trackable
          extend ActiveSupport::Concern

          included do
            before_save :set_slug
          end

          def set_slug
            self.slug = name.parameterize
            SlugJob.perform_later(id)
          end
        end
      RUBY
    end

    before do
      stub_const('Rails', double('Rails', root: Pathname.new('/app'), logger: double('Logger').as_null_object))
    end

    it 'enriches a concern-defined callback with side effects while keeping the commented display block' do
      model = stub_bare_model('AuditLog')
      column = double('Column', name: 'slug', type: :string, sql_type: 'varchar(255)',
                                limit: nil, null: true, default: nil)
      allow(model).to receive_messages(table_exists?: true, columns: [column], column_names: %w[slug],
                                       attribute_names: %w[slug], attribute_aliases: {})
      stub_pool_connection(model, double('Connection', indexes: [], foreign_keys: []))
      callback = double('Callback', filter: :set_slug, kind: :before)
      allow(model).to receive(:_save_callbacks).and_return([callback])
      concern_path = '/app/app/models/concerns/trackable.rb'
      stub_inlined_concern('Trackable', concern_code, path: concern_path)
      definition_line = concern_code.lines.index { |line| line.include?('def set_slug') } + 1
      stub_method_sites(model, set_slug: [concern_path, definition_line])
      allow(extractor).to receive(:source_file_for).and_return(model_path)
      allow(File).to receive(:exist?).and_call_original
      allow(File).to receive(:exist?).with(model_path).and_return(true)
      allow(File).to receive(:read).and_call_original
      allow(File).to receive(:read).with(model_path, encoding: Encoding::UTF_8).and_return(model_source)

      unit = extractor.send(:extract_model, model)

      expect(extractor.warnings).to be_empty
      expect(unit).not_to be_nil

      # Display composite keeps the deliberate commented presentation
      expect(unit.source_code).to include('Included from: Trackable')
      expect(unit.source_code).to include('  # module Trackable')

      # Metadata reflects what was actually inlined
      expect(unit.metadata[:inlined_concerns]).to eq(['Trackable'])

      # The concern-defined callback method is visible to the analyzer
      enriched = unit.metadata[:callbacks].find { |cb| cb[:filter] == 'set_slug' }
      expect(enriched[:side_effects][:columns_written]).to include('slug')
      expect(enriched[:side_effects][:jobs_enqueued]).to include('SlugJob')
    end

    # The analyzer parses the model file followed by each concern's code, so
    # a line it counts is a line of that joined text, not of any one file.
    describe 'callback operation locations' do
      let(:model_source) do
        <<~RUBY
          class AuditLog < ApplicationRecord
            before_save :stamp

            def stamp
              Clock.tick!
            end
          end
        RUBY
      end

      def stub_audit_log_model
        model = stub_bare_model('AuditLog')
        column = double('Column', name: 'slug', type: :string, sql_type: 'varchar(255)',
                                  limit: nil, null: true, default: nil)
        allow(model).to receive_messages(table_exists?: true, columns: [column], column_names: %w[slug],
                                         attribute_names: %w[slug], attribute_aliases: {})
        stub_pool_connection(model, double('Connection', indexes: [], foreign_keys: []))
        callbacks = %i[set_slug stamp].map { |filter| double('Callback', filter: filter, kind: :before) }
        allow(model).to receive(:_save_callbacks).and_return(callbacks)
        model
      end

      def stub_model_file
        allow(File).to receive(:exist?).and_call_original
        allow(File).to receive(:exist?).with(model_path).and_return(true)
        allow(File).to receive(:read).and_call_original
        allow(File).to receive(:read).with(model_path, encoding: Encoding::UTF_8).and_return(model_source)
      end

      def extract_with_concern(concern_path)
        model = stub_audit_log_model
        stub_inlined_concern('Trackable', concern_code, path: concern_path)
        stub_method_sites(model, set_slug: [concern_path, line_in(concern_code, 'def set_slug')],
                                 stamp: [model_path, line_in(model_source, 'def stamp')])
        allow(extractor).to receive(:source_file_for).and_return(model_path)
        stub_model_file

        extractor.send(:extract_model, model).metadata[:callbacks].to_h do |cb|
          [cb[:filter], cb[:side_effects][:operations]]
        end
      end

      def line_in(source, needle)
        source.lines.index { |line| line.include?(needle) } + 1
      end

      it 'reports a concern-defined callback at the concern file and line' do
        ops = extract_with_concern('/app/app/models/concerns/trackable.rb').fetch('set_slug')

        expect(ops.find { |op| op[:target] == 'SlugJob' })
          .to include(line: line_in(concern_code, 'SlugJob'), file: 'app/models/concerns/trackable.rb')
      end

      it 'reports a model-defined callback at the model file and line' do
        ops = extract_with_concern('/app/app/models/concerns/trackable.rb').fetch('stamp')

        expect(ops).to eq([{ type: :call, target: 'Clock', method: 'tick!', line: line_in(model_source, 'Clock'),
                             file: 'app/models/audit_log.rb' }])
      end

      it 'reports no line or file for a body read from outside the application root' do
        ops = extract_with_concern('/gems/trackable/lib/trackable.rb').fetch('set_slug')

        expect(ops.map { |op| op.values_at(:line, :file) }.uniq).to eq([[nil, nil]])
      end
    end
  end

  # ── enrich_callbacks_with_side_effects ─────────────────────────────

  describe '#enrich_callbacks_with_side_effects' do
    it 'adds side_effects to callback metadata' do
      source = <<~RUBY
        class User < ApplicationRecord
          def normalize_email
            self.email = email.downcase
          end
        end
      RUBY

      unit = Woods::ExtractedUnit.new(
        type: :model,
        identifier: 'User',
        file_path: 'app/models/user.rb'
      )
      unit.source_code = source
      unit.metadata = {
        callbacks: [{ type: :before_save, filter: 'normalize_email', origin: 'app', kind: :before, conditions: {} }],
        column_names: %w[email name]
      }

      extractor.send(:enrich_callbacks_with_side_effects, unit, source)

      callback = unit.metadata[:callbacks].first
      expect(callback).to have_key(:side_effects)
      expect(callback[:side_effects][:columns_written]).to include('email')
      expect(callback).to include(origin: 'app', analysis_status: 'analyzed')
    end

    it 'analyzes concern-defined callback methods via the parse-friendly analysis source' do
      model_source = <<~RUBY
        class User < ApplicationRecord
        end
      RUBY
      concern_source = <<~RUBY
        module Sluggable
          included do
            before_save :set_slug
          end

          def set_slug
            self.slug = name.parameterize
            SlugJob.perform_later(id)
          end
        end
      RUBY

      unit = Woods::ExtractedUnit.new(type: :model, identifier: 'User', file_path: 'app/models/user.rb')
      # The display composite carries the concern only as comment lines —
      # deliberately — so it must NOT be what the analyzer parses.
      unit.source_code = model_source + concern_source.lines.map { |l| "  # #{l.rstrip}" }.join("\n")
      unit.metadata = {
        callbacks: [{ type: :before_save, filter: 'set_slug', kind: :before, conditions: {} }],
        column_names: %w[slug name]
      }

      extractor.send(:enrich_callbacks_with_side_effects, unit, model_source,
                     analysis_source: "#{model_source}\n#{concern_source}")

      callback = unit.metadata[:callbacks].first
      expect(callback[:side_effects][:columns_written]).to include('slug')
      expect(callback[:side_effects][:jobs_enqueued]).to include('SlugJob')
    end

    it 'skips enrichment when source is nil' do
      unit = Woods::ExtractedUnit.new(type: :model, identifier: 'User', file_path: 'app/models/user.rb')
      unit.metadata = {
        callbacks: [{ type: :before_save, filter: 'foo', kind: :before, conditions: {} }]
      }

      extractor.send(:enrich_callbacks_with_side_effects, unit, nil)

      callback = unit.metadata[:callbacks].first
      expect(callback).not_to have_key(:side_effects)
    end

    it 'skips enrichment when callbacks are empty' do
      unit = Woods::ExtractedUnit.new(type: :model, identifier: 'User', file_path: 'app/models/user.rb')
      unit.source_code = 'class User; end'
      unit.metadata = { callbacks: [], column_names: %w[email] }

      extractor.send(:enrich_callbacks_with_side_effects, unit, 'class User; end')

      expect(unit.metadata[:callbacks]).to eq([])
    end
  end

  # ── build_callbacks_chunk ──────────────────────────────────────────

  describe '#build_callbacks_chunk' do
    it 'includes side-effect annotations in chunk text' do
      unit = Woods::ExtractedUnit.new(type: :model, identifier: 'User', file_path: 'app/models/user.rb')
      unit.metadata = {
        callbacks: [
          {
            type: :before_save, filter: 'normalize_email', kind: :before, conditions: {},
            side_effects: {
              columns_written: ['email'], jobs_enqueued: [], services_called: [],
              mailers_triggered: [], database_reads: [], operations: []
            }
          }
        ]
      }

      chunk = extractor.send(:build_callbacks_chunk, unit)
      expect(chunk).to include('normalize_email')
      expect(chunk).to include('writes: email')
    end

    it 'omits annotations when no side effects detected' do
      unit = Woods::ExtractedUnit.new(type: :model, identifier: 'User', file_path: 'app/models/user.rb')
      unit.metadata = {
        callbacks: [
          {
            type: :before_save, filter: 'do_nothing', kind: :before, conditions: {},
            side_effects: {
              columns_written: [], jobs_enqueued: [], services_called: [],
              mailers_triggered: [], database_reads: [], operations: []
            }
          }
        ]
      }

      chunk = extractor.send(:build_callbacks_chunk, unit)
      expect(chunk).to include('do_nothing')
      expect(chunk).not_to include('[')
    end

    it 'handles callbacks without side_effects key gracefully' do
      unit = Woods::ExtractedUnit.new(type: :model, identifier: 'User', file_path: 'app/models/user.rb')
      unit.metadata = {
        callbacks: [
          { type: :before_save, filter: 'legacy_callback', kind: :before, conditions: {} }
        ]
      }

      chunk = extractor.send(:build_callbacks_chunk, unit)
      expect(chunk).to include('legacy_callback')
    end
  end

  # ── format_callback_line ───────────────────────────────────────────

  describe '#format_callback_line' do
    it 'shows multiple side effect types' do
      callback = {
        filter: 'after_create_actions',
        side_effects: {
          columns_written: ['status'],
          jobs_enqueued: ['WelcomeJob'],
          services_called: ['AuditService'],
          mailers_triggered: ['UserMailer'],
          database_reads: ['where'],
          operations: []
        }
      }

      line = extractor.send(:format_callback_line, callback)
      expect(line).to include('writes: status')
      expect(line).to include('enqueues: WelcomeJob')
      expect(line).to include('calls: AuditService')
      expect(line).to include('mails: UserMailer')
      expect(line).to include('reads: where')
    end
  end

  # ── extract_attribute_writers (woods#797) ─────────────────────────

  describe '#extract_attribute_writers' do
    let(:framework_base) do
      Class.new do
        def attributes=(_value); end
        def id=(_value); end
      end
    end

    def writer_model(base, table: true, &body)
      model = Class.new(base, &body)
      model.define_singleton_method(:table_exists?) { table }
      model.define_singleton_method(:attribute_names) { %w[id title] }
      model.define_singleton_method(:attribute_aliases) { { 'headline' => 'title' } }
      model
    end

    before { stub_const('ActiveRecord::Base', framework_base) }

    it 'lists the writers from modules, the class body, attributes and aliases, not the framework base' do
      secure = Module.new do
        def password=(_value); end
        def password_confirmation=(_value); end
      end
      model = writer_model(framework_base) do
        include secure

        attr_accessor :remember_token

        def comments_attributes=(_value); end
      end

      expect(extractor.send(:extract_attribute_writers, model))
        .to eq(%w[comments_attributes headline id password password_confirmation remember_token title])
    end

    it 'leaves out private, internal and operator writers' do
      model = writer_model(framework_base) do
        def _internal=(_value); end
        def []=(_key, _value); end

        private

        def secret=(_value); end
      end

      expect(extractor.send(:extract_attribute_writers, model)).to eq(%w[headline id title])
    end

    it 'reads no attribute names without a table' do
      model = writer_model(framework_base, table: false) { attr_writer :draft }
      expect(extractor.send(:extract_attribute_writers, model)).to eq(['draft'])
    end
  end

  # ── extract_active_storage_attachments ────────────────────────────

  describe '#extract_active_storage_attachments' do
    it 'extracts has_one_attached declarations' do
      source = <<~RUBY
        class User < ApplicationRecord
          has_one_attached :avatar
        end
      RUBY

      attachments = extractor.send(:extract_active_storage_attachments, source)
      expect(attachments).to include(hash_including(name: 'avatar', type: :has_one_attached))
    end

    it 'extracts has_many_attached declarations' do
      source = <<~RUBY
        class Post < ApplicationRecord
          has_many_attached :images
        end
      RUBY

      attachments = extractor.send(:extract_active_storage_attachments, source)
      expect(attachments).to include(hash_including(name: 'images', type: :has_many_attached))
    end

    it 'extracts multiple attachments of mixed types' do
      source = <<~RUBY
        class Document < ApplicationRecord
          has_one_attached :cover
          has_many_attached :pages
        end
      RUBY

      attachments = extractor.send(:extract_active_storage_attachments, source)
      names = attachments.map { |a| a[:name] }
      expect(names).to include('cover', 'pages')
    end

    it 'returns empty array when no attachments are present' do
      source = <<~RUBY
        class Plain < ApplicationRecord
          validates :name, presence: true
        end
      RUBY

      attachments = extractor.send(:extract_active_storage_attachments, source)
      expect(attachments).to eq([])
    end

    it 'returns empty array when source is nil' do
      expect(extractor.send(:extract_active_storage_attachments, nil)).to eq([])
    end
  end

  # ── extract_action_text_fields ────────────────────────────────────

  describe '#extract_action_text_fields' do
    it 'extracts has_rich_text declarations' do
      source = <<~RUBY
        class Post < ApplicationRecord
          has_rich_text :content
        end
      RUBY

      fields = extractor.send(:extract_action_text_fields, source)
      expect(fields).to include('content')
    end

    it 'extracts multiple has_rich_text declarations' do
      source = <<~RUBY
        class Article < ApplicationRecord
          has_rich_text :body
          has_rich_text :summary
        end
      RUBY

      fields = extractor.send(:extract_action_text_fields, source)
      expect(fields).to include('body', 'summary')
    end

    it 'returns empty array when no rich text fields are present' do
      source = <<~RUBY
        class Plain < ApplicationRecord
          validates :name, presence: true
        end
      RUBY

      fields = extractor.send(:extract_action_text_fields, source)
      expect(fields).to eq([])
    end

    it 'returns empty array when source is nil' do
      expect(extractor.send(:extract_action_text_fields, nil)).to eq([])
    end
  end

  # ── extract_variant_definitions ───────────────────────────────────

  describe '#extract_variant_definitions' do
    it 'extracts variant definitions' do
      source = <<~RUBY
        class User < ApplicationRecord
          has_one_attached :avatar do |attachable|
            attachable.variant :thumb, resize_to_limit: [100, 100]
          end
        end
      RUBY

      variants = extractor.send(:extract_variant_definitions, source)
      expect(variants).to include(hash_including(name: 'thumb'))
    end

    it 'returns empty array when no variants are defined' do
      source = <<~RUBY
        class Plain < ApplicationRecord
          has_one_attached :avatar
        end
      RUBY

      variants = extractor.send(:extract_variant_definitions, source)
      expect(variants).to eq([])
    end

    it 'returns empty array when source is nil' do
      expect(extractor.send(:extract_variant_definitions, nil)).to eq([])
    end
  end

  # ── extract_database_roles ────────────────────────────────────────

  describe '#extract_database_roles' do
    it 'extracts connects_to database roles' do
      source = <<~RUBY
        class AnimalsBase < ApplicationRecord
          self.abstract_class = true
          connects_to database: { writing: :primary, reading: :replica }
        end
      RUBY

      roles = extractor.send(:extract_database_roles, source)
      expect(roles).to eq({ writing: :primary, reading: :replica })
    end

    it 'returns nil when connects_to is not present' do
      source = <<~RUBY
        class User < ApplicationRecord
          validates :name, presence: true
        end
      RUBY

      roles = extractor.send(:extract_database_roles, source)
      expect(roles).to be_nil
    end

    it 'returns nil when source is nil' do
      expect(extractor.send(:extract_database_roles, nil)).to be_nil
    end
  end

  # ── extract_shard_config ──────────────────────────────────────────

  describe '#extract_shard_config' do
    it 'extracts connects_to shard configuration' do
      source = <<~RUBY
        class ShardedBase < ApplicationRecord
          self.abstract_class = true
          connects_to shards: { shard_one: { writing: :shard_one }, shard_two: { writing: :shard_two } }
        end
      RUBY

      shards = extractor.send(:extract_shard_config, source)
      expect(shards).to have_key(:shard_one)
      expect(shards[:shard_one]).to eq({ writing: :shard_one })
    end

    it 'returns nil when no shard config is present' do
      source = <<~RUBY
        class User < ApplicationRecord
          validates :name, presence: true
        end
      RUBY

      shards = extractor.send(:extract_shard_config, source)
      expect(shards).to be_nil
    end

    it 'returns nil when source is nil' do
      expect(extractor.send(:extract_shard_config, nil)).to be_nil
    end
  end

  # ── extract_dependencies (concern tracking) ───────────────────────

  describe '#extract_dependencies (concern via labels)' do
    let(:app_root) { '/app' }
    let(:rails_root) { Pathname.new(app_root) }

    before do
      stub_const('Rails', double('Rails', root: rails_root, logger: double(error: nil)))
    end

    it 'gives included concerns via: :include' do
      included_mod = Module.new
      allow(included_mod).to receive(:name).and_return('Concerns::Searchable')

      model = double('Model',
                     name: 'Post',
                     module_parent: Object,
                     reflect_on_all_associations: [],
                     included_modules: [included_mod],
                     singleton_class: double('SC', included_modules: []))

      allow(extractor).to receive(:app_source?).and_return(true)
      allow(Object).to receive(:respond_to?).with(:const_source_location).and_return(false)
      allow(Object).to receive(:respond_to?).and_call_original
      allow(extractor).to receive(:defined_in_app?).and_return(true)
      allow(extractor).to receive(:source_file_for).and_return(nil)

      deps = extractor.send(:extract_dependencies, model, nil)
      include_dep = deps.find { |d| d[:target] == 'Concerns::Searchable' }
      expect(include_dep).not_to be_nil
      expect(include_dep[:via]).to eq(:include)
      expect(include_dep[:type]).to eq(:concern)
    end

    it 'gives extended concerns via: :extend, naming the owner of a ClassMethods module' do
      extended_mod = stub_const('Depot::Countable', Module.new)
      class_methods = stub_const('Mixin::Persistence::ClassMethods', Module.new)

      builtin_sc = double('Object SC', included_modules: [])
      singleton_class_double = double('SC', included_modules: [extended_mod, class_methods])

      model = double('Model',
                     name: 'Post',
                     module_parent: Object,
                     reflect_on_all_associations: [],
                     included_modules: [],
                     singleton_class: singleton_class_double)

      allow(Object).to receive(:singleton_class).and_return(builtin_sc)
      allow(extractor).to receive(:app_source?).and_return(true)
      allow(Object).to receive(:respond_to?).with(:const_source_location).and_return(false)
      allow(Object).to receive(:respond_to?).and_call_original
      allow(extractor).to receive(:defined_in_app?).and_return(true)
      allow(extractor).to receive(:source_file_for).and_return(nil)

      deps = extractor.send(:extract_dependencies, model, nil)

      expect(deps).to eq(
        [{ type: :concern, target: 'Depot::Countable', via: :extend },
         { type: :concern, target: 'Mixin::Persistence', via: :extend }]
      )
    end

    it 'does not leak Ruby builtin modules (e.g., Kernel, PP) as extend deps' do
      kernel_mod = Kernel
      singleton_class_double = double('SC', included_modules: [kernel_mod])

      model = double('Model',
                     name: 'Post',
                     module_parent: Object,
                     reflect_on_all_associations: [],
                     included_modules: [],
                     singleton_class: singleton_class_double)

      allow(extractor).to receive(:source_file_for).and_return(nil)

      deps = extractor.send(:extract_dependencies, model, nil)
      kernel_dep = deps.find { |d| d[:target] == 'Kernel' }
      expect(kernel_dep).to be_nil
    end
  end

  # ── extract_dependencies (association edges) ──────────────────────

  describe '#extract_dependencies (association edges)' do
    before do
      stub_const('Rails', double('Rails', root: Pathname.new('/app'), logger: double(error: nil)))
    end

    # A model double with exactly the surface extract_dependencies touches
    # when no source is resolvable: associations plus empty module lists.
    def model_with_associations(*assocs)
      model = double('Model',
                     name: 'Comment',
                     module_parent: Object,
                     reflect_on_all_associations: assocs,
                     included_modules: [],
                     singleton_class: double('SC', included_modules: []))
      allow(extractor).to receive(:source_file_for).and_return(nil)
      model
    end

    it 'emits no edge for a polymorphic belongs_to whose interface name is not a constant' do
      # AssociationReflection#class_name camelizes without constantizing, so
      # a polymorphic belongs_to yields an interface name ("Commentable"),
      # not a model — the NameError rescue never fires (#199).
      poly = double('Assoc(commentable)', name: :commentable, macro: :belongs_to,
                                          class_name: 'Commentable', polymorphic?: true, options: {})

      deps = extractor.send(:extract_dependencies, model_with_associations(poly), nil)

      expect(deps).to eq([])
    end

    it 'labels a polymorphic belongs_to as :polymorphic_interface when the application defines the interface name' do
      stub_const('Commentable', Module.new)
      allow(extractor).to receive(:app_source?).and_return(true)
      poly = double('Assoc(commentable)', name: :commentable, macro: :belongs_to,
                                          class_name: 'Commentable', polymorphic?: true, options: {})

      deps = extractor.send(:extract_dependencies, model_with_associations(poly), nil)

      expect(deps).to eq([{ type: :model, target: 'Commentable', via: :polymorphic_interface }])
    end

    it 'emits no edge when only a gem defines the interface name' do
      stub_const('Addressable', Module.new)
      poly = double('Assoc(addressable)', name: :addressable, macro: :belongs_to,
                                          class_name: 'Addressable', polymorphic?: true, options: {})

      deps = extractor.send(:extract_dependencies, model_with_associations(poly), nil)

      expect(deps).to eq([])
    end

    it 'records the interface names of polymorphic belongs_to and as: associations' do
      model = model_with_associations(
        double('Assoc(trackable)', name: :trackable, macro: :belongs_to, polymorphic?: true, options: {}),
        double('Assoc(events)', name: :events, macro: :has_many, polymorphic?: false, options: { as: :subject }),
        double('Assoc(notes)', name: :notes, macro: :has_many, polymorphic?: false, options: { as: :subject }),
        double('Assoc(author)', name: :author, macro: :belongs_to, polymorphic?: false, options: {})
      )

      expect(extractor.send(:extract_polymorphic_interfaces, model)).to eq(%w[subject trackable])
    end

    it 'keeps the macro via label for a normal belongs_to' do
      normal = double('Assoc(author)', name: :author, macro: :belongs_to,
                                       class_name: 'User', polymorphic?: false, options: {})

      deps = extractor.send(:extract_dependencies, model_with_associations(normal), nil)

      expect(deps).to include({ type: :model, target: 'User', via: :belongs_to })
      expect(deps.map { |d| d[:via] }).not_to include(:polymorphic_interface)
    end

    context 'with a class_name written relative to the owner' do
      def namespaced_model(assoc)
        model = model_with_associations(assoc)
        allow(model).to receive(:name).and_return('Pricing::Model')
        model
      end

      it 'targets the class the reflection resolves to, not the written name' do
        klass = double('Klass', name: 'Pricing::PlanLink')
        assoc = double('Assoc(links)', name: :links, macro: :has_many, class_name: 'PlanLink',
                                       polymorphic?: false, options: {}, klass: klass)

        deps = extractor.send(:extract_dependencies, namespaced_model(assoc), nil)

        expect(deps).to eq([{ type: :model, target: 'Pricing::PlanLink', via: :has_many }])
      end

      it 'resolves the written name from the owner namespace when the reflection cannot compute its class' do
        stub_const('Pricing::Model', Class.new)
        stub_const('Pricing::PlanLink', Class.new)
        assoc = double('Assoc(links)', name: :links, macro: :has_many, class_name: 'PlanLink',
                                       polymorphic?: false, options: {})
        allow(assoc).to receive(:klass).and_raise(NameError, 'uninitialized constant PlanLink')

        deps = extractor.send(:extract_dependencies, namespaced_model(assoc), nil)

        expect(deps).to eq([{ type: :model, target: 'Pricing::PlanLink', via: :has_many }])
      end

      it 'keeps the written name when nothing resolves' do
        assoc = double('Assoc(links)', name: :links, macro: :has_many, class_name: 'PlanLink',
                                       polymorphic?: false, options: {})
        allow(assoc).to receive(:klass).and_raise(NameError, 'uninitialized constant PlanLink')

        deps = extractor.send(:extract_dependencies, namespaced_model(assoc), nil)

        expect(deps).to eq([{ type: :model, target: 'PlanLink', via: :has_many }])
      end

      it 'records the same target in association metadata' do
        klass = double('Klass', name: 'Pricing::PlanLink')
        assoc = double('Assoc(links)', name: :links, macro: :has_many, class_name: 'PlanLink',
                                       polymorphic?: false, options: {}, klass: klass,
                                       foreign_key: 'model_id', inverse_of: nil)
        model = namespaced_model(assoc)
        allow(model).to receive(:connection_db_config).and_return(double('DbConfig', name: 'primary'))

        expect(extractor.send(:extract_associations, model).first[:target]).to eq('Pricing::PlanLink')
      end
    end

    it 'treats a through association whose source is polymorphic as an interface' do
      source = double('Assoc(referrer source)', name: :referrer, macro: :belongs_to, polymorphic?: true, options: {})
      through = double('Assoc(referrer)', name: :referrer, macro: :has_one, class_name: 'Referrer',
                                          polymorphic?: false, source_reflection: source,
                                          options: { through: :account_referral, source: :referrer })
      model = model_with_associations(through)

      expect(extractor.send(:extract_dependencies, model, nil)).to eq([])
      expect(extractor.send(:extract_polymorphic_interfaces, model)).to eq(['referrer'])
    end

    it 'keeps a through association over a polymorphic source concrete when source_type names the class' do
      source = double('Assoc(taggable source)', name: :taggable, macro: :belongs_to, polymorphic?: true, options: {})
      through = double('Assoc(tagged_posts)', name: :tagged_posts, macro: :has_many, class_name: 'Post',
                                              polymorphic?: false, source_reflection: source, through_reflection: nil,
                                              options: { through: :taggings, source: :taggable, source_type: 'Post' })
      model = model_with_associations(through)

      deps = extractor.send(:extract_dependencies, model, nil)

      expect(deps.map { |dep| dep.slice(:type, :target, :via, :through) })
        .to eq([{ type: :model, target: 'Post', via: :has_many, through: 'taggings' }])
      expect(extractor.send(:extract_polymorphic_interfaces, model)).to eq([])
    end

    # A through association's published metadata (foreign key, target) comes
    # from the reflections along its chain, so the owner depends on every
    # model the chain passes through, not only on the ones it names (#961).
    context 'with a nested through chain' do
      def chain_reflection(owner, target)
        double("Reflection(#{owner}->#{target})", active_record: double(owner, name: owner),
                                                  klass: double(target, name: target))
      end

      let(:through) do
        double('Assoc(parts)', name: :parts, macro: :has_many, class_name: 'Part', polymorphic?: false,
                               source_reflection: nil, through_reflection: nil, options: { through: :bridges },
                               chain: [chain_reflection('Link', 'Part'), chain_reflection('Bridge', 'Link'),
                                       chain_reflection('Comment', 'Bridge')])
      end
      let(:bridges) do
        double('Assoc(bridges)', name: :bridges, macro: :has_many, class_name: 'Bridge', polymorphic?: false,
                                 options: {})
      end

      it 'adds an edge to each chain model the owner does not already reach' do
        deps = extractor.send(:extract_dependencies, model_with_associations(bridges, through), nil)

        expect(deps.map { |dep| dep.slice(:type, :target, :via) }).to eq(
          [{ type: :model, target: 'Bridge', via: :has_many }, { type: :model, target: 'Part', via: :has_many },
           { type: :model, target: 'Link', via: :through_chain }]
        )
      end

      it 'skips a chain it cannot reflect on' do
        allow(through).to receive(:chain).and_raise(NameError, 'uninitialized constant Part')

        deps = extractor.send(:extract_dependencies, model_with_associations(bridges, through), nil)

        expect(deps.map { |dep| dep[:via] }).not_to include(:through_chain)
      end
    end

    it 'strips a leading :: from an association edge target' do
      rooted = double('Assoc(versions)', name: :versions, macro: :has_many,
                                         class_name: '::Depot::CrateVersion', polymorphic?: false, options: {})

      deps = extractor.send(:extract_dependencies, model_with_associations(rooted), nil)

      expect(deps).to eq([{ type: :model, target: 'Depot::CrateVersion', via: :has_many }])
    end

    it 'distinguishes polymorphic and normal associations on the same model' do
      poly = double('Assoc(commentable)', name: :commentable, macro: :belongs_to,
                                          class_name: 'Commentable', polymorphic?: true, options: {})
      normal = double('Assoc(author)', name: :author, macro: :belongs_to,
                                       class_name: 'User', polymorphic?: false, options: {})

      deps = extractor.send(:extract_dependencies, model_with_associations(poly, normal), nil)

      expect(deps).to eq([{ type: :model, target: 'User', via: :belongs_to }])
    end

    it 'treats a reflection that lacks #polymorphic? as a plain association' do
      # Plain RSpec doubles answer respond_to?(:polymorphic?) with false
      # when the method is not stubbed — exercising the respond_to? guard.
      habtm = double('Assoc(tags)', name: :tags, macro: :has_and_belongs_to_many, class_name: 'Tag',
                                    options: {})

      deps = extractor.send(:extract_dependencies, model_with_associations(habtm), nil)

      expect(deps).to include({ type: :model, target: 'Tag', via: :has_and_belongs_to_many })
    end
  end

  # ── build_callback_effects_chunk ──────────────────────────────────

  describe '#build_callback_effects_chunk' do
    it 'groups callbacks by lifecycle phase with side-effect narrative' do
      unit = Woods::ExtractedUnit.new(type: :model, identifier: 'Order', file_path: 'app/models/order.rb')
      unit.metadata = {
        callbacks: [
          {
            type: :before_save, filter: 'calculate_total', kind: :before, conditions: {},
            side_effects: {
              columns_written: ['total_cents'], jobs_enqueued: [], services_called: [],
              mailers_triggered: [], database_reads: [], operations: []
            }
          },
          {
            type: :after_commit, filter: 'send_confirmation', kind: :after, conditions: {},
            side_effects: {
              columns_written: [], jobs_enqueued: ['ConfirmationJob'], services_called: [],
              mailers_triggered: [], database_reads: [], operations: []
            }
          }
        ]
      }

      chunk = extractor.send(:build_callback_effects_chunk, unit)
      expect(chunk).to include('Order - Callback Side Effects')
      expect(chunk).to include('Save Lifecycle')
      expect(chunk).to include('calculate_total')
      expect(chunk).to include('writes total_cents')
      expect(chunk).to include('After Commit')
      expect(chunk).to include('send_confirmation')
      expect(chunk).to include('enqueues ConfirmationJob')
    end

    it 'excludes callbacks with no side effects' do
      unit = Woods::ExtractedUnit.new(type: :model, identifier: 'User', file_path: 'app/models/user.rb')
      unit.metadata = {
        callbacks: [
          {
            type: :before_save, filter: 'normalize_email', kind: :before, conditions: {},
            side_effects: {
              columns_written: ['email'], jobs_enqueued: [], services_called: [],
              mailers_triggered: [], database_reads: [], operations: []
            }
          },
          {
            type: :before_save, filter: 'no_effects', kind: :before, conditions: {},
            side_effects: {
              columns_written: [], jobs_enqueued: [], services_called: [],
              mailers_triggered: [], database_reads: [], operations: []
            }
          }
        ]
      }

      chunk = extractor.send(:build_callback_effects_chunk, unit)
      expect(chunk).to include('normalize_email')
      expect(chunk).not_to include('no_effects')
    end

    it 'returns empty string when no callbacks have side effects' do
      unit = Woods::ExtractedUnit.new(type: :model, identifier: 'User', file_path: 'app/models/user.rb')
      unit.metadata = {
        callbacks: [
          {
            type: :before_save, filter: 'no_effects', kind: :before, conditions: {},
            side_effects: {
              columns_written: [], jobs_enqueued: [], services_called: [],
              mailers_triggered: [], database_reads: [], operations: []
            }
          }
        ]
      }

      chunk = extractor.send(:build_callback_effects_chunk, unit)
      expect(chunk).to eq('')
    end
  end

  # ── extract_associations — error resilience ───────────────────────

  describe '#extract_associations' do
    let(:model) { double('Model', name: 'Post') }

    # rubocop:disable-next Metrics/AbcSize
    def make_assoc(name, class_name: name.to_s.classify)
      a = double("Assoc(#{name})")
      allow(a).to receive(:name).and_return(name)
      allow(a).to receive(:macro).and_return(:has_many)
      allow(a).to receive(:class_name).and_return(class_name)
      allow(a).to receive(:options).and_return({})
      allow(a).to receive(:polymorphic?).and_return(false)
      allow(a).to receive(:foreign_key).and_return("#{name}_id")
      allow(a).to receive(:inverse_of).and_return(nil)
      allow(a).to receive(:klass).and_return(double("Klass(#{class_name})"))
      a
    end

    it 'skips a broken association and returns the rest' do
      good1 = make_assoc(:comments)
      broken = make_assoc(:tags)
      good2 = make_assoc(:likes)

      allow(broken).to receive(:class_name).and_raise(NameError, 'uninitialized constant Tags')
      allow(model).to receive(:reflect_on_all_associations).and_return([good1, broken, good2])

      results = extractor.send(:extract_associations, model)

      expect(results.size).to eq(2)
      expect(results.map { |a| a[:name] }).to eq(%i[comments likes])
    end

    it 'records a polymorphic association\'s declared inverse without asking Active Record to resolve it' do
      polymorphic = make_assoc(:subject)
      allow(polymorphic).to receive_messages(macro: :belongs_to, polymorphic?: true,
                                             options: { polymorphic: true, inverse_of: :comments })
      allow(polymorphic).to receive(:inverse_of)
        .and_raise(ArgumentError, 'Polymorphic associations do not support computing the class.')
      allow(model).to receive(:reflect_on_all_associations).and_return([polymorphic])

      results = extractor.send(:extract_associations, model)

      expect(results.first).to include(name: :subject, polymorphic: true, inverse_of: :comments)
      expect(extractor.warnings).to be_empty
    end

    it 'reports no inverse for a polymorphic association that opts out with inverse_of: false' do
      polymorphic = make_assoc(:subject)
      allow(polymorphic).to receive_messages(polymorphic?: true, options: { polymorphic: true, inverse_of: false })
      allow(polymorphic).to receive(:inverse_of).and_raise(ArgumentError)
      allow(model).to receive(:reflect_on_all_associations).and_return([polymorphic])

      expect(extractor.send(:extract_associations, model).first[:inverse_of]).to be_nil
    end

    it 'skips an association that raises any error, keeping the rest of the model' do
      good = make_assoc(:comments)
      broken = make_assoc(:attachments)
      allow(broken).to receive(:foreign_key).and_raise(ArgumentError, 'unsupported option')
      allow(model).to receive(:reflect_on_all_associations).and_return([broken, good])

      results = extractor.send(:extract_associations, model)

      expect(results.map { |assoc| assoc[:name] }).to eq(%i[comments])
      expect(extractor.warnings.first).to include('Post', 'attachments', 'unsupported option')
    end

    it 'records a warning for each skipped association' do
      broken = make_assoc(:gadgets)
      allow(broken).to receive(:class_name).and_raise(NameError, 'uninitialized constant Gadgets')
      allow(model).to receive(:reflect_on_all_associations).and_return([broken])

      extractor.send(:extract_associations, model)

      expect(extractor.warnings.size).to eq(1)
      expect(extractor.warnings.first).to include('Post')
      expect(extractor.warnings.first).to include('gadgets')
    end
  end

  describe '#extract_model association reflection' do
    let(:extractor) { described_class.new(table_catalog: double('TableCatalog', for_model: nil)) }
    let(:model) { stub_bare_model('Comment') }
    let(:presence_validator_class) { Struct.new(:attributes, :options) }

    before do
      stub_const('Rails', double('Rails', root: Pathname.new('/app'), logger: double(error: nil)))
      stub_const('ActiveRecord::Validations::PresenceValidator', presence_validator_class)
      allow(extractor).to receive(:source_file_for).and_return(nil)
      allow(model).to receive_messages(included_modules: [], connection_pool: nil)
    end

    def association(name, macro:, target:, options: {})
      double("Reflection(#{name})", name: name, macro: macro, class_name: target, options: options,
                                    foreign_key: "#{name}_id", inverse_of: nil, polymorphic?: false, klass: nil)
    end

    it 'indexes association names once per validation pass and refreshes them on the next pass' do
      author = association(:author, macro: :belongs_to, target: 'User')
      allow(model).to receive(:_validators).and_return(
        author: [presence_validator_class.new([:author], {})],
        tags: [presence_validator_class.new(%i[author tags], {})]
      )
      expect(author).to receive(:macro).once.and_return(:belongs_to)
      first = extractor.send(:extract_validations, model, reflections: [author])
      second = extractor.send(:extract_validations, model, reflections: [])

      expect(first.map { |entry| entry[:implicit_belongs_to] }).to eq([true, nil])
      expect(second.map { |entry| entry[:implicit_belongs_to] }).to eq([nil, nil])
    end

    it 'reads once for association metadata, interfaces, validators and edges' do
      author = association(:author, macro: :belongs_to, target: 'User')
      tags = association(:tags, macro: :has_many, target: 'Tag', options: { through: :taggings, as: :subject })
      link = double('Reflection', active_record: double(name: 'Tagging'), klass: double(name: 'Tag'))
      allow(tags).to receive_messages(chain: [link], through_reflection: link)
      allow(model).to receive(:reflect_on_all_associations).with(no_args).and_return([author, tags].freeze)
      allow(model).to receive(:reflect_on_all_associations).with(:belongs_to).and_return([author])
      allow(model).to receive(:_validators).and_return(
        author: [presence_validator_class.new([:author], {})], tags: [presence_validator_class.new([:tags], {})]
      )

      unit = extractor.extract_model(model)

      expect(unit.metadata).to include(association_count: 2, polymorphic_interfaces: ['subject'])
      expect(unit.metadata[:associations].map { |entry| entry[:name] }).to eq(%i[author tags])
      expect(unit.metadata[:validations].map { |entry| entry[:implicit_belongs_to] }).to eq([true, nil])
      expect(unit.dependencies).to include(
        { type: :model, target: 'User', via: :belongs_to },
        { type: :model, target: 'Tag', via: :has_many, through: 'taggings' },
        { type: :model, target: 'Tagging', via: :through_chain }
      )
      expect(model).to have_received(:reflect_on_all_associations).once
    end

    it 'keeps reflection reads separate for overlapping and subsequent calls on the same model' do
      author = association(:author, macro: :belongs_to, target: 'User')
      allow(model).to receive(:reflect_on_all_associations).and_return([author], [])
      nested_unit = nil
      allow(author).to receive(:foreign_key) do
        nested_unit = extractor.extract_model(model)
        'author_id'
      end

      outer_unit = extractor.extract_model(model)
      later_unit = extractor.extract_model(model)

      expect(outer_unit.metadata[:association_count]).to eq(1)
      expect(outer_unit.dependencies).to include(type: :model, target: 'User', via: :belongs_to)
      expect(nested_unit.metadata[:association_count]).to eq(0)
      expect(later_unit.metadata[:association_count]).to eq(0)
      expect(model).to have_received(:reflect_on_all_associations).exactly(3).times
    end

    it 'warns and retries on the next extraction when reading the association list raises' do
      calls = 0
      allow(model).to receive(:reflect_on_all_associations) do
        calls += 1
        raise 'invalid association registry' if calls == 1

        []
      end

      expect(extractor.extract_model(model)).to be_nil
      expect(extractor.warnings).to eq(['Failed to extract model Comment: invalid association registry'])
      expect(extractor.extract_model(model).metadata[:association_count]).to eq(0)
    end
  end

  # ── warnings ─────────────────────────────────────────────────────

  describe '#warnings' do
    it 'is empty by default' do
      expect(extractor.warnings).to eq([])
    end

    it 'records a warning when extract_model fails' do
      stub_const('Rails', double('Rails'))
      allow(Rails).to receive(:logger).and_return(double('Logger').as_null_object)

      model = double('Model', name: 'BrokenModel', connection_pool: nil)
      allow(extractor).to receive(:source_file_for).and_raise(StandardError, 'bad path')

      extractor.send(:extract_model, model)

      expect(extractor.warnings.size).to eq(1)
      expect(extractor.warnings.first).to include('BrokenModel')
    end
  end

  # ── multi-database metadata (#280) ────────────────────────────────

  describe '#database_name_for' do
    it 'returns nil when the class does not expose connection_db_config (Rails 6.0)' do
      model = stub_bare_model('Post')

      expect(extractor.send(:database_name_for, model)).to be_nil
    end

    it 'returns the resolved database name from connection_db_config (Rails 6.1+)' do
      model = stub_bare_model('Event')
      allow(model).to receive(:connection_db_config).and_return(double('DbConfig', name: 'analytics'))

      expect(extractor.send(:database_name_for, model)).to eq('analytics')
    end

    it 'degrades to nil when connection_db_config raises' do
      model = stub_bare_model('Broken')
      allow(model).to receive(:connection_db_config).and_raise(StandardError, 'no connection')

      expect(extractor.send(:database_name_for, model)).to be_nil
    end
  end

  describe '#build_schema_comment' do
    let(:column) do
      double('Column', name: 'id', type: :integer, sql_type: 'integer', limit: nil, null: false, default: nil)
    end
    let(:index) { double('Index', name: 'index_invoices_on_account_id', columns: %w[account_id], unique: false) }
    let(:foreign_key) { double('ForeignKey', from_table: 'invoices', column: 'account_id', to_table: 'accounts') }

    # A failed read is logged.
    before { stub_const('Rails', double('Rails', logger: double('Logger').as_null_object)) }

    def invoice_model
      model = stub_bare_model('Invoice')
      allow(model).to receive_messages(table_name: 'invoices', table_exists?: true, columns: [column])
      model
    end

    def comment_lines(model)
      extractor.send(:build_schema_comment, model).lines.map(&:chomp)
    end

    it "reads indexes and foreign keys through the model's own pool, not the default connection" do
      stub_const('ActiveRecord::Base', double('Base', connection: double('DefaultConnection')))
      model = invoice_model
      stub_pool_connection(model, double('Connection', indexes: [index], foreign_keys: [foreign_key]))

      expect(comment_lines(model)).to include('# Indexes:', '#   index_invoices_on_account_id: [account_id]',
                                              '# Foreign Keys:', '#   invoices.account_id → accounts')
    end

    it 'gives the connection back to the pool after each read' do
      model = invoice_model
      pool = stub_pool_connection(model, double('Connection', indexes: [index], foreign_keys: []))

      expect(comment_lines(model)).to include('#   index_invoices_on_account_id: [account_id]')
      expect(pool).to have_received(:with_connection).twice
    end

    it 'reports a section whose read fails as unknown, not as absent' do
      model = invoice_model
      connection = double('Connection')
      allow(connection).to receive(:indexes).and_raise(StandardError, 'database unreachable')
      allow(connection).to receive(:foreign_keys).and_raise(StandardError, 'database unreachable')
      stub_pool_connection(model, connection)

      expect(comment_lines(model).last(3)).to eq(['# Indexes: unknown (could not be read)', '#',
                                                  '# Foreign Keys: unknown (could not be read)'])
      expect(Woods::SourceInputs::ConsumerErrors.failed?(extractor)).to be(true)
    end

    describe 'a failed index or foreign key read, for the full-run check' do
      let(:not_established) { stub_const('ActiveRecord::ConnectionNotEstablished', Class.new(StandardError)) }
      let(:checkout_timeout) { stub_const('ActiveRecord::ConnectionTimeoutError', Class.new(not_established)) }
      let(:statement_invalid) { stub_const('ActiveRecord::StatementInvalid', Class.new(StandardError)) }
      let(:model) { invoice_model }
      let(:unserved) { ->(_pool) { false } }

      def failing(reader, error)
        connection = double('Connection', indexes: [index], foreign_keys: [foreign_key])
        allow(connection).to receive(reader).and_raise(error)
        stub_pool_connection(model, connection)
      end

      def schema_failed?(readable)
        Woods::SourceInputs::ConsumerErrors.schema_failed?(extractor, readable)
      end

      it 'refuses an index read the database refused, keeping the section unknown' do
        failing(:indexes, statement_invalid.new('permission denied'))

        expect(comment_lines(model)).to include('# Indexes: unknown (could not be read)')
        expect(schema_failed?(unserved)).to be(true)
      end

      it 'refuses a foreign key read that timed out on the model pool, when that pool answered another read' do
        pool = failing(:foreign_keys, checkout_timeout.new('could not obtain a connection'))

        expect(extractor.send(:table_foreign_keys, model)).to be_nil
        expect(schema_failed?(->(candidate) { candidate.equal?(pool) })).to be(true)
        expect(schema_failed?(unserved)).to be(false)
      end

      it 'refuses an index read that timed out on the model pool, when that pool answered another read' do
        pool = failing(:indexes, checkout_timeout.new('could not obtain a connection'))

        expect(comment_lines(model)).to include('# Indexes: unknown (could not be read)')
        expect(schema_failed?(->(candidate) { candidate.equal?(pool) })).to be(true)
      end

      it 'refuses a table presence check the database refused before the foreign key read' do
        stub_pool_connection(model, double('Connection', foreign_keys: [foreign_key]))
        allow(model).to receive(:table_exists?).and_raise(statement_invalid.new('permission denied'))

        expect(extractor.send(:table_foreign_keys, model)).to be_nil
        expect(schema_failed?(unserved)).to be(true)
      end

      def extract_with_failing_columns(error)
        allow(model).to receive(:columns).and_raise(error)
        allow(extractor).to receive_messages(extract_included_modules: [], extract_extended_modules: [],
                                             source_file_for: nil)
        stub_pool_connection(model, double('Connection', indexes: [index], foreign_keys: [foreign_key]))
      end

      it "refuses a column read that timed out outside the schema readers, on the model's own pool" do
        pool = extract_with_failing_columns(checkout_timeout.new('could not obtain a connection'))

        expect(extractor.extract_model(model)).to be_nil
        expect(schema_failed?(->(candidate) { candidate.equal?(pool) })).to be(true)
      end

      it 'records, without refusing, a column read that timed out on a pool that never answered' do
        extract_with_failing_columns(checkout_timeout.new('could not obtain a connection'))

        expect(extractor.extract_model(model)).to be_nil
        expect(Woods::SourceInputs::ConsumerErrors.failed?(extractor)).to be(true)
        expect(schema_failed?(unserved)).to be(false)
      end

      def timeout_carrying(pool)
        checkout_timeout.new('could not obtain a connection').tap do |error|
          error.define_singleton_method(:connection_pool) { pool }
        end
      end

      it "refuses on the pool a failed read carries, not the model's, when only that pool answered" do
        other = Object.new
        extract_with_failing_columns(timeout_carrying(other))

        expect(extractor.extract_model(model)).to be_nil
        expect(schema_failed?(->(candidate) { candidate.equal?(other) })).to be(true)
      end

      it "lets a failed read carrying an unanswered pool publish, though the model's own pool answered" do
        pool = extract_with_failing_columns(timeout_carrying(Object.new))

        expect(extractor.extract_model(model)).to be_nil
        expect(schema_failed?(->(candidate) { candidate.equal?(pool) })).to be(false)
      end

      it 'records nothing for an index that answered but could not be formatted' do
        expression = double('Index', name: 'index_invoices_on_lower_number', columns: 'lower(number)', unique: false)
        stub_pool_connection(model, double('Connection', indexes: [expression], foreign_keys: [foreign_key]))

        lines = comment_lines(model)

        expect(lines).to include('#   index_invoices_on_lower_number: [lower(number)]')
        expect(Woods::SourceInputs::ConsumerErrors.failed?(extractor)).to be_falsey
      end

      it 'includes partial index WHERE and USING clauses in the schema header' do
        partial = double('Index', name: 'index_invoices_on_number', columns: ['number'], unique: true,
                                  using: :btree, where: 'archived_at IS NULL')
        stub_pool_connection(model, double('Connection', indexes: [partial], foreign_keys: []))

        expect(comment_lines(model))
          .to include('#   index_invoices_on_number: [number] (unique) USING btree WHERE archived_at IS NULL')
      end

      it 'records nothing when both reads answer' do
        stub_pool_connection(model, double('Connection', indexes: [index], foreign_keys: [foreign_key]))

        comment_lines(model)

        expect(Woods::SourceInputs::ConsumerErrors.failed?(extractor)).to be_falsey
        expect(schema_failed?(unserved)).to be(false)
      end

      def prepare_extract_model
        allow(model).to receive_messages(column_names: %w[id], attribute_names: %w[id], attribute_aliases: {})
        allow(extractor).to receive_messages(extract_included_modules: [], extract_extended_modules: [],
                                             source_file_for: nil)
      end

      it 'refuses a batched index read the database refused during extract_model' do
        prepare_extract_model
        failing(:indexes, statement_invalid.new('permission denied'))

        unit = extractor.extract_model(model)

        expect(unit.source_code).to include('# Indexes: unknown (could not be read)')
        expect(unit.source_code).to include('#   invoices.account_id → accounts')
        expect(schema_failed?(unserved)).to be(true)
      end

      it 'refuses a batched foreign key read that timed out on the model pool during extract_model' do
        prepare_extract_model
        pool = failing(:foreign_keys, checkout_timeout.new('could not obtain a connection'))

        unit = extractor.extract_model(model)

        expect(unit.source_code).to include('# Foreign Keys: unknown (could not be read)')
        expect(unit.source_code).to include('#   index_invoices_on_account_id: [account_id]')
        expect(schema_failed?(->(candidate) { candidate.equal?(pool) })).to be(true)
        expect(schema_failed?(unserved)).to be(false)
      end

      it 'refuses a batched pool checkout timeout during extract_model without caching the failure' do
        prepare_extract_model
        pool = double('ConnectionPool')
        calls = 0
        allow(pool).to receive(:with_connection) do |&block|
          calls += 1
          raise checkout_timeout, 'could not obtain a connection' if calls == 1

          block.call(double('Connection', indexes: [index], foreign_keys: [foreign_key]))
        end
        allow(model).to receive(:connection_pool).and_return(pool)

        first = extractor.extract_model(model)
        second = extractor.extract_model(model)

        expect(first.source_code).to include('# Indexes: unknown (could not be read)')
        expect(first.source_code).to include('# Foreign Keys: unknown (could not be read)')
        expect(schema_failed?(->(candidate) { candidate.equal?(pool) })).to be(true)
        expect(schema_failed?(unserved)).to be(false)
        expect(second.source_code).to include('#   index_invoices_on_account_id: [account_id]')
      end
    end

    it 'prints neither section for a table that has no indexes or foreign keys' do
      model = invoice_model
      stub_pool_connection(model, double('Connection', indexes: [], foreign_keys: []))

      lines = comment_lines(model)

      expect(lines.last(2)).to eq(['#   id                        integer         NOT NULL PRIMARY KEY', '#'])
      expect(lines.grep(/Indexes|Foreign Keys/)).to eq([])
    end

    it 'builds the header and metadata[:foreign_keys] from one foreign key read' do
      model = invoice_model
      allow(model).to receive_messages(column_names: %w[id], attribute_names: %w[id], attribute_aliases: {})
      connection = double('Connection', indexes: [])
      allow(connection).to receive(:foreign_keys).with('invoices').and_return([foreign_key], [])
      stub_pool_connection(model, connection)
      allow(extractor).to receive_messages(extract_included_modules: [], extract_extended_modules: [],
                                           source_file_for: nil)

      unit = extractor.extract_model(model)

      expect(unit.source_code).to include("# Foreign Keys:\n#   invoices.account_id → accounts")
      expect(unit.metadata[:foreign_keys]).to eq([{ from_table: 'invoices', to_table: 'accounts',
                                                    column: 'account_id' }])
      expect(connection).to have_received(:foreign_keys).once
    end

    it 'batches indexes and foreign keys into one checkout and caches per pool and table across models' do
      parent = invoice_model
      child = stub_bare_model('CreditInvoice')
      allow(parent).to receive_messages(column_names: %w[id], attribute_names: %w[id], attribute_aliases: {})
      allow(child).to receive_messages(table_name: 'invoices', table_exists?: true, columns: [column],
                                       column_names: %w[id], attribute_names: %w[id], attribute_aliases: {})
      connection = double('Connection')
      allow(connection).to receive(:indexes).with('invoices').and_return([index])
      allow(connection).to receive(:foreign_keys).with('invoices').and_return([foreign_key])
      pool = stub_pool_connection(parent, connection)
      allow(child).to receive(:connection_pool).and_return(pool)
      allow(extractor).to receive_messages(extract_included_modules: [], extract_extended_modules: [],
                                           source_file_for: nil)

      parent_unit = extractor.extract_model(parent)
      child_unit = extractor.extract_model(child)

      expect(pool).to have_received(:with_connection).once
      expect(connection).to have_received(:indexes).once
      expect(connection).to have_received(:foreign_keys).once
      expect(parent).to have_received(:table_exists?).once
      expect(parent_unit.source_code).to include('#   index_invoices_on_account_id: [account_id]')
      expect(child_unit.source_code).to include('#   index_invoices_on_account_id: [account_id]')
      expect(child_unit.metadata[:foreign_keys]).to eq([{ from_table: 'invoices', to_table: 'accounts',
                                                          column: 'account_id' }])
    end

    it 'does not cache a failed schema read and preserves the sibling section' do
      model = invoice_model
      allow(model).to receive_messages(column_names: %w[id], attribute_names: %w[id], attribute_aliases: {})
      connection = double('Connection')
      index_calls = 0
      allow(connection).to receive(:indexes).with('invoices') do
        index_calls += 1
        raise StandardError, 'transient' if index_calls == 1

        [index]
      end
      allow(connection).to receive(:foreign_keys).with('invoices').and_return([foreign_key])
      stub_pool_connection(model, connection)
      allow(extractor).to receive_messages(extract_included_modules: [], extract_extended_modules: [],
                                           source_file_for: nil)

      first = extractor.extract_model(model)
      second = extractor.extract_model(model)

      expect(first.source_code).to include('# Indexes: unknown (could not be read)')
      expect(first.source_code).to include('#   invoices.account_id → accounts')
      expect(second.source_code).to include('#   index_invoices_on_account_id: [account_id]')
    end

    it 'skips parsing in extract_scopes when source contains no scope keyword' do
      source = "class PlainModel < ApplicationRecord\n  has_many :items\nend\n"
      expect(Woods::ParseCache).not_to receive(:parse)

      expect(extractor.send(:extract_scopes, nil, source)).to eq([])
    end

    it 'skips lexical scope collection when scope appears only in a comment' do
      source = "class PlainModel < ApplicationRecord\n  # scope comment only\nend\n"
      expect(Woods::Extractors::SourceNesting).not_to receive(:lexical_scopes)

      expect(extractor.send(:extract_scopes, nil, source)).to eq([])
    end
  end

  describe '#extract_metadata database fields' do
    it "reads foreign keys through the model's own pool" do
      model = stub_bare_model('Invoice')
      allow(model).to receive_messages(table_name: 'invoices', table_exists?: true)
      connection = double('Connection')
      allow(connection).to receive(:foreign_keys).with('invoices').and_return(
        [double('FK', from_table: 'invoices', column: 'account_id', to_table: 'accounts')]
      )
      pool = stub_pool_connection(model, connection)

      expect(extractor.send(:extract_foreign_keys, model))
        .to eq([{ from_table: 'invoices', to_table: 'accounts', column: 'account_id' }])
      expect(pool).to have_received(:with_connection).once
    end

    it 'records database and foreign keys with the target table resolved' do
      model = stub_bare_model('Invoice')
      allow(model).to receive_messages(
        connection_db_config: double('DbConfig', name: 'billing'),
        table_name: 'invoices',
        table_exists?: true,
        columns: [],
        column_names: [],
        attribute_names: [],
        attribute_aliases: {}
      )
      connection = double('Connection')
      stub_pool_connection(model, connection)
      allow(connection).to receive(:foreign_keys).with('invoices').and_return(
        [double('FK', from_table: 'invoices', column: 'account_id', to_table: 'accounts')]
      )
      allow(extractor).to receive_messages(extract_included_modules: [], extract_extended_modules: [])

      metadata = extractor.send(:extract_metadata, model, "class Invoice < ApplicationRecord\nend\n")

      expect(metadata[:database]).to eq('billing')
      expect(metadata[:foreign_keys]).to eq([{ from_table: 'invoices', to_table: 'accounts', column: 'account_id' }])
    end

    it 'captures virtual_attributes, stored_attributes, runtime attachment reflections, and FK actions' do
      model = stub_bare_model('Invoice')
      allow(model).to receive_messages(
        table_name: 'invoices',
        table_exists?: true,
        columns: [],
        column_names: %w[id settings],
        attribute_names: %w[id settings transient_flag display_label],
        attribute_aliases: {},
        stored_attributes: { settings: %i[locale theme] },
        attachment_reflections: {
          'receipt' => double('Reflection', macro: :has_one_attached),
          'documents' => double('Reflection', macro: :has_many_attached)
        }
      )
      connection = double('Connection')
      stub_pool_connection(model, connection)
      allow(connection).to receive(:foreign_keys).with('invoices').and_return(
        [
          double('FK', from_table: 'invoices', column: 'account_id', to_table: 'accounts',
                       primary_key: 'uuid', on_delete: :cascade, on_update: nil, deferrable: :deferred),
          double('FK', from_table: 'invoices', column: 'region_id', to_table: 'regions',
                       primary_key: 'id', on_delete: nil, on_update: nil, deferrable: false)
        ]
      )
      allow(extractor).to receive_messages(extract_included_modules: [], extract_extended_modules: [])

      source = "class Invoice < ApplicationRecord\n  has_one_attached :receipt\n  has_one_attached :cover\nend\n"
      metadata = extractor.send(:extract_metadata, model, source)

      expect(metadata[:virtual_attributes]).to eq(%w[display_label transient_flag])
      expect(metadata[:stored_attributes]).to eq('settings' => %w[locale theme])
      expect(metadata[:active_storage_attachments]).to eq(
        [
          { name: 'documents', type: :has_many_attached },
          { name: 'receipt', type: :has_one_attached },
          { name: 'cover', type: :has_one_attached }
        ]
      )
      expect(metadata[:foreign_keys]).to eq(
        [
          { from_table: 'invoices', to_table: 'accounts', column: 'account_id',
            primary_key: 'uuid', on_delete: 'cascade', deferrable: 'deferred' },
          { from_table: 'invoices', to_table: 'regions', column: 'region_id' }
        ]
      )
    end

    # A framework model whose table the application never installed (an
    # optional engine's subclass of another of its models): Rails decides
    # descends_from_active_record? from the inheritance column, so the call
    # raises. The class tree still says what the model is; extraction must not
    # fail over it, warn about it, or mark the models extractor's consumption
    # unverified.
    it 'extracts an STI child whose table is absent without failing' do
      stub_const('ActiveRecord', Module.new)
      stub_const('ActiveRecord::Base', Class.new { def self.abstract_class? = false })
      parent = Class.new(ActiveRecord::Base) { def self.name = 'Gadget' }
      model = stub_bare_model('Gadget::Sealed')
      allow(model).to receive(:superclass).and_return(parent)
      allow(model).to receive(:descends_from_active_record?)
        .and_raise(StandardError, "Could not find table 'gadgets'")
      allow(extractor).to receive_messages(extract_included_modules: [], extract_extended_modules: [],
                                           source_file_for: nil)

      metadata = extractor.send(:extract_metadata, model, nil)

      expect(metadata).to include(is_sti_base: false, is_sti_child: true, table_exists: false)
      expect(extractor.warnings).to eq([])
    end

    it 'records an empty foreign key list when the table does not exist' do
      model = stub_bare_model('Ghost')
      allow(extractor).to receive_messages(extract_included_modules: [], extract_extended_modules: [],
                                           source_file_for: nil)

      metadata = extractor.send(:extract_metadata, model, nil)

      expect(metadata[:database]).to be_nil
      expect(metadata[:foreign_keys]).to eq([])
    end
  end

  describe '#extract_associations database annotation' do
    let(:target_klass) do
      klass = stub_bare_model('Account')
      allow(klass).to receive(:connection_db_config).and_return(double('DbConfig', name: 'primary'))
      klass
    end

    def reflection(name:, macro:, class_name:, options: {}, klass: target_klass, polymorphic: false,
                   through_reflection: nil)
      double('Reflection', name: name, macro: macro, class_name: class_name, options: options,
                           polymorphic?: polymorphic, foreign_key: "#{name}_id", inverse_of: nil, klass: klass,
                           through_reflection: through_reflection || double('ThroughReflection', klass: target_klass))
    end

    it 'records from_db, to_db, and disable_joins on each association' do
      model = stub_bare_model('Invoice')
      allow(model).to receive(:connection_db_config).and_return(double('DbConfig', name: 'billing'))
      reflections = [
        reflection(name: :account, macro: :belongs_to, class_name: 'Account'),
        reflection(name: :plans, macro: :has_many, class_name: 'Plan',
                   options: { through: :account, disable_joins: true })
      ]
      allow(model).to receive(:reflect_on_all_associations).and_return(reflections)

      associations = extractor.send(:extract_associations, model)

      expect(associations[0]).to include(name: :account, from_db: 'billing', to_db: 'primary', disable_joins: false)
      expect(associations[1]).to include(name: :plans, from_db: 'billing', to_db: 'primary', disable_joins: true)
      expect(associations[1][:options]).to include(through: :account, disable_joins: true)
    end

    it 'strips a leading :: from an association class_name' do
      model = stub_bare_model('Invoice')
      allow(model).to receive(:reflect_on_all_associations).and_return(
        [reflection(name: :versions, macro: :has_many, class_name: '::Depot::CrateVersion', klass: double('Klass'))]
      )

      expect(extractor.send(:extract_associations, model).first[:target]).to eq('Depot::CrateVersion')
    end

    it 'leaves to_db nil for a polymorphic association' do
      model = stub_bare_model('Comment')
      poly = reflection(name: :commentable, macro: :belongs_to, class_name: 'Commentable', polymorphic: true)
      allow(model).to receive(:reflect_on_all_associations).and_return([poly])

      associations = extractor.send(:extract_associations, model)

      expect(associations.first).to include(to_db: nil)
    end

    it 'leaves to_db nil when the target class cannot be resolved' do
      model = stub_bare_model('Comment')
      broken = reflection(name: :author, macro: :belongs_to, class_name: 'Author')
      allow(broken).to receive(:klass).and_raise(NameError, 'uninitialized constant Author')
      allow(model).to receive(:reflect_on_all_associations).and_return([broken])

      associations = extractor.send(:extract_associations, model)

      expect(associations.first).to include(name: :author, to_db: nil)
    end

    it 'leaves through_db nil for an association with no through' do
      model = stub_bare_model('Comment')
      plain = reflection(name: :account, macro: :belongs_to, class_name: 'Account')
      allow(model).to receive(:reflect_on_all_associations).and_return([plain])

      associations = extractor.send(:extract_associations, model)

      expect(associations.first).to include(through_db: nil)
    end

    it "records through_db from the through reflection's class" do
      model = stub_bare_model('Invoice')
      through_klass = stub_bare_model('Subscription')
      allow(through_klass).to receive(:connection_db_config).and_return(double('DbConfig', name: 'analytics'))
      plans = reflection(name: :plans, macro: :has_many, class_name: 'Plan', options: { through: :subscriptions },
                         through_reflection: double('ThroughReflection', klass: through_klass))
      allow(model).to receive(:reflect_on_all_associations).and_return([plans])

      associations = extractor.send(:extract_associations, model)

      expect(associations.first).to include(through_db: 'analytics')
    end

    it 'degrades through_db to nil when the through reflection cannot resolve its class' do
      model = stub_bare_model('Invoice')
      plans = reflection(name: :plans, macro: :has_many, class_name: 'Plan', options: { through: :subscriptions })
      allow(plans).to receive(:through_reflection).and_raise(NameError, 'uninitialized constant Subscription')
      allow(model).to receive(:reflect_on_all_associations).and_return([plans])

      associations = extractor.send(:extract_associations, model)

      expect(associations.first).to include(through_db: nil)
    end

    it 'leaves through_db nil when the through model has no connection_db_config (Rails 6.0)' do
      model = stub_bare_model('Invoice')
      through_klass = stub_bare_model('Subscription')
      plans = reflection(name: :plans, macro: :has_many, class_name: 'Plan', options: { through: :subscriptions },
                         through_reflection: double('ThroughReflection', klass: through_klass))
      allow(model).to receive(:reflect_on_all_associations).and_return([plans])

      associations = extractor.send(:extract_associations, model)

      expect(associations.first).to include(through_db: nil)
    end
  end

  describe '#extract_dependencies edge attributes' do
    it 'carries through and disable_joins on the association edge only when present' do
      model = stub_bare_model('Invoice')
      plain = double('Reflection', name: :account, macro: :belongs_to, class_name: 'Account',
                                   options: {}, polymorphic?: false)
      through = double('Reflection', name: :plans, macro: :has_many, class_name: 'Plan',
                                     options: { through: :account, disable_joins: true }, polymorphic?: false,
                                     through_reflection: double('ThroughReflection', klass: stub_bare_model('Account')))
      allow(model).to receive(:reflect_on_all_associations).and_return([plain, through])
      allow(extractor).to receive_messages(extract_included_modules: [], extract_extended_modules: [],
                                           source_file_for: nil)

      deps = extractor.send(:extract_dependencies, model, nil)

      expected = [
        { type: :model, target: 'Account', via: :belongs_to },
        { type: :model, target: 'Plan', via: :has_many, through: 'account', disable_joins: true }
      ]
      expect(deps).to eq(expected)
    end

    it 'carries through_db on the edge when the through model resolves a database' do
      model = stub_bare_model('Invoice')
      through_klass = stub_bare_model('Account')
      allow(through_klass).to receive(:connection_db_config).and_return(double('DbConfig', name: 'analytics'))
      through = double('Reflection', name: :plans, macro: :has_many, class_name: 'Plan',
                                     options: { through: :account }, polymorphic?: false,
                                     through_reflection: double('ThroughReflection', klass: through_klass))
      allow(model).to receive(:reflect_on_all_associations).and_return([through])
      allow(extractor).to receive_messages(extract_included_modules: [], extract_extended_modules: [],
                                           source_file_for: nil)

      deps = extractor.send(:extract_dependencies, model, nil)

      expect(deps).to eq([
                           { type: :model, target: 'Plan', via: :has_many, through: 'account',
                             through_db: 'analytics' }
                         ])
    end
  end

  # ── multibyte source under a POSIX locale ─────────────────────────

  describe 'reading multibyte model source under a US-ASCII default external encoding' do
    let(:tmp_dir) { Dir.mktmpdir }
    let(:model_path) { File.join(tmp_dir, 'app/models/ledger.rb') }
    let(:concern_path) { File.join(tmp_dir, 'app/models/concerns/postable.rb') }
    let(:model) { stub_bare_model('Ledger') }

    before do
      stub_const('Rails', double('Rails', root: Pathname.new(tmp_dir), logger: double('Logger').as_null_object))
      FileUtils.mkdir_p(File.dirname(concern_path))
      File.write(model_path, <<~RUBY)
        # Ledger — the book of entries
        class Ledger < ApplicationRecord
          scope :unreconciled, -> { where(note: "open — pending") }
        end
      RUBY
      File.write(concern_path, "# Postable — posting rules\nmodule Postable\nend\n")
      postable = Module.new
      allow(postable).to receive(:name).and_return('Postable')
      allow(extractor).to receive_messages(source_file_for: model_path, extract_included_modules: [postable],
                                           extract_extended_modules: [])
      allow(extractor).to receive(:concern_path_for).with(postable).and_return(concern_path)
    end

    after { FileUtils.rm_rf(tmp_dir) }

    it 'extracts the model with its concern inlined' do
      unit = with_posix_default_external { extractor.send(:extract_model, model) }

      expect(unit.source_code).to be_valid_encoding
      expect(unit.source_code).to include('Ledger — the book', 'Postable — posting rules')
      expect(unit.metadata[:inlined_concerns]).to eq(['Postable'])
    end

    it 'inlines the concern when it reads the model source itself' do
      source, = with_posix_default_external { extractor.send(:build_model_source_with_concerns, model) }

      expect(source).to include('Ledger — the book', 'Postable — posting rules')
    end

    it 'extracts scopes when it reads the model source itself' do
      scopes = with_posix_default_external { extractor.send(:extract_scopes, model) }

      expect(scopes.map { |scope| scope[:name] }).to eq(['unreconciled'])
    end

    it 'scans dependencies when it reads the model source itself' do
      deps = with_posix_default_external { extractor.send(:extract_dependencies, model) }

      expect(deps).to include({ type: :concern, target: 'Postable', via: :include })
    end

    it 'counts lines of code when it reads the model source itself' do
      expect(with_posix_default_external { extractor.send(:count_loc, model) }).to eq(3)
    end
  end
  # ── extract_dependencies (inheritance edge) ───────────────────────

  describe '#extract_dependencies (inheritance edge)' do
    include_context 'extractor setup'

    let(:extractor) { described_class.new(table_catalog: double('TableCatalog', for_model: nil)) }

    before do
      stub_const('InheritanceFixture', Module.new)
      stub_const('ActiveRecord::Base', Class.new do
        class << self
          attr_writer :abstract_class

          def abstract_class?
            @abstract_class == true
          end

          def reflect_on_all_associations
            []
          end

          def module_parent
            InheritanceFixture
          end
        end
      end)
    end

    def declare(relative, source)
      path = create_file(relative, source)
      load path
      path
    end

    it 'links an STI subclass to the parent model its extractor publishes' do
      declare('app/models/inheritance_fixture/user.rb', "class InheritanceFixture::User < ActiveRecord::Base\nend\n")
      declare('app/models/inheritance_fixture/admin.rb', "class InheritanceFixture::Admin < InheritanceFixture::User\nend\n")

      deps = extractor.send(:extract_dependencies, InheritanceFixture::Admin, '')

      expect(deps).to include(type: :model, target: 'InheritanceFixture::User', via: :inheritance)
    end

    it 'links a subclass to its application-owned abstract ActiveRecord base' do
      declare('app/models/inheritance_fixture/application_record.rb', <<~SOURCE)
        class InheritanceFixture::ApplicationRecord < ActiveRecord::Base
          self.abstract_class = true
        end
      SOURCE
      declare('app/models/inheritance_fixture/post.rb',
              "class InheritanceFixture::Post < InheritanceFixture::ApplicationRecord\nend\n")

      deps = extractor.send(:extract_dependencies, InheritanceFixture::Post, '')

      expect(deps).to include(type: :model, target: 'InheritanceFixture::ApplicationRecord', via: :inheritance)
    end
  end
end
