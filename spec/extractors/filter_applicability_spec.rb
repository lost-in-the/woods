# frozen_string_literal: true

require 'spec_helper'
require 'set'
require 'tmpdir'
require 'fileutils'
require 'active_support'
require 'active_support/callbacks'
require 'abstract_controller'
require 'active_support/concern'
require 'woods'
require 'woods/extractors/controller_extractor'
require 'woods/extractors/mailer_extractor'

# Resolved filter applicability (W-8, woods#758): for each filter in a
# controller's chain, the admitted actions it applies to after only/except,
# whether an if/unless condition still decides it at request time, and the
# class or concern that declared it.
#
# The fixtures are real AbstractController classes loaded from files under a
# temporary application root, so the callback chain, its ActionFilter
# conditions, skip_before_action's merged callbacks and const_source_location
# are the framework's and Ruby's own answers.
RSpec.describe Woods::Extractors::ControllerExtractor, 'filter applicability' do
  let(:root) { Dir.mktmpdir('woods_filter_applicability') }
  let(:actions) { %w[index show edit health] }
  let(:constants) do
    %i[W8Auditing W8Authenticating W8BaseController W8PostsController W8DigestMailer
       W8RedeclaredController W8GuardedController W8BranchingController
       W8RescuedController W8PlainBeginController]
  end

  let(:extractor) do
    routes = double('Routes', routes: [], named_routes: {})
    stub_const('Rails', double('Rails', application: double('Application', routes: routes),
                                        root: Pathname.new(root)))
    described_class.new
  end

  def write(relative, contents)
    path = File.join(root, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, contents)
    path
  end

  before do
    load write('app/controllers/concerns/w8_authenticating.rb', <<~RUBY)
      module W8Authenticating
        extend ActiveSupport::Concern

        included do
          before_action :authenticate, unless: :public_page?
          before_action { @stamped = true }
        end
      end
    RUBY
    load write('app/controllers/concerns/w8_auditing.rb', <<~RUBY)
      module W8Auditing
        extend ActiveSupport::Concern

        included do
          after_action :audit, only: %i[show edit]
        end
      end
    RUBY
    load write('app/controllers/w8_base_controller.rb', <<~RUBY)
      class W8BaseController < AbstractController::Base
        include AbstractController::Callbacks
        include W8Authenticating

        before_action :set_locale
        before_action :track, except: :health
      end
    RUBY
    load write('app/controllers/w8_posts_controller.rb', <<~RUBY)
      class W8PostsController < W8BaseController
        include W8Auditing

        before_action :set_post, only: %i[show edit]
        skip_before_action :track, only: :index
        around_action :with_timing, if: -> { true }

        def index; end
        def show; end
        def edit; end
        def health; end
      end
    RUBY
  end

  after do
    constants.each { |name| Object.send(:remove_const, name) if Object.const_defined?(name, false) }
    FileUtils.remove_entry(root)
  end

  def chain
    extractor.send(:extract_filter_chain, W8PostsController, actions: actions)
  end

  def filter(name)
    chain.find { |entry| entry[:filter] == name } || raise("no filter #{name}")
  end

  it 'attributes a filter declared in the controller to the controller' do
    expect(filter(:set_post)).to include(owner: 'W8PostsController', applies_to: %w[show edit],
                                         applicability: 'resolved')
  end

  it 'attributes an inherited filter to the superclass that declared it' do
    expect(filter(:set_locale)).to include(owner: 'W8BaseController', applies_to: actions,
                                           applicability: 'resolved')
  end

  it 'attributes a filter a concern declares to the concern, not the including class' do
    expect(filter(:authenticate)).to include(owner: 'W8Authenticating')
    expect(filter(:audit)).to include(owner: 'W8Auditing', applies_to: %w[show edit], applicability: 'resolved')
  end

  it 'finds a concern whose constant location is the autoload registration site' do
    allow(Object).to receive(:const_source_location).and_call_original
    allow(Object).to receive(:const_source_location).with('W8Authenticating')
                                                    .and_return(['/gems/zeitwerk/lib/zeitwerk/loader.rb', 1])

    expect(filter(:authenticate)).to include(owner: 'W8Authenticating')
  end

  it 'attributes a proc filter to the module whose source holds the block' do
    stamp = chain.find { |entry| entry[:filter].to_s.start_with?('#<Proc') }

    expect(stamp).to include(owner: 'W8Authenticating', applies_to: actions, applicability: 'resolved')
  end

  it 'resolves a skip_before_action scope against the inherited declaration' do
    expect(filter(:track)).to include(owner: 'W8BaseController', applies_to: %w[show edit],
                                      applicability: 'resolved', except: %w[health index])
  end

  it 'never resolves an if/unless condition: the filter stays conditional on the admitted actions' do
    expect(filter(:authenticate)).to include(applies_to: actions, applicability: 'conditional',
                                             unless: ':public_page?')
    expect(filter(:with_timing)).to include(owner: 'W8PostsController', applies_to: actions,
                                            applicability: 'conditional')
  end

  it 'keeps the chain order and the declared only/except/if/unless evidence' do
    names = chain.map { |entry| entry[:filter].to_s.start_with?('#<Proc') ? :proc : entry[:filter] }

    expect(names).to eq(%i[authenticate proc set_locale track audit set_post with_timing])
    expect(filter(:set_post)).to include(kind: :before, only: %w[edit show])
    expect(filter(:audit)).to include(kind: :after, only: %w[edit show])
  end

  it 'leaves the chain without applicability when no action list is given' do
    expect(extractor.send(:extract_filter_chain, W8PostsController).first.keys)
      .not_to include(:owner, :applies_to, :applicability)
  end

  # Mailers share AbstractController::Callbacks, so their callbacks carry the
  # same three fields over the mailer's actions.
  describe 'mailer callbacks' do
    let(:mailer_extractor) do
      routes = double('Routes', routes: [], named_routes: {})
      stub_const('Rails', double('Rails', application: double('Application', routes: routes),
                                          root: Pathname.new(root)))
      Woods::Extractors::MailerExtractor.new
    end

    before do
      load write('app/mailers/w8_digest_mailer.rb', <<~RUBY)
        class W8DigestMailer < W8BaseController
          before_action :load_digest, except: :weekly

          def daily; end
          def weekly; end
        end
      RUBY
    end

    it 'publishes owner, applies_to and applicability on each callback' do
      callbacks = mailer_extractor.send(:extract_callbacks, W8DigestMailer, %w[daily weekly])

      expect(callbacks.find { |cb| cb[:filter] == 'load_digest' })
        .to include(type: :before_action, except: %w[weekly], owner: 'W8DigestMailer', applies_to: %w[daily],
                    applicability: 'resolved')
      expect(callbacks.find { |cb| cb[:filter] == 'authenticate' })
        .to include(owner: 'W8Authenticating', applies_to: %w[daily weekly], applicability: 'conditional')
    end
  end

  # Rails 6.0 normalizes only/except into a proc closing over the action set
  # (AbstractController::Callbacks#_normalize_callback_option) rather than an
  # ActionFilter. The proc is read through its binding, never called.
  describe 'Rails 6.0 only/except procs' do
    def legacy_condition(actions, file: 'abstract_controller/callbacks.rb')
      path = write("gems/actionpack/lib/#{file}", <<~RUBY)
        W8_LEGACY_SCOPE = ->(actions) { _from = actions.to_set; proc { |c| raise 'never called' if c; _from } }
      RUBY
      load path
      W8_LEGACY_SCOPE.call(actions)
    ensure
      Object.send(:remove_const, :W8_LEGACY_SCOPE) if Object.const_defined?(:W8_LEGACY_SCOPE, false)
    end

    it 'reads the action set of the framework proc' do
      expect(extractor.send(:extract_action_filter_actions, legacy_condition(%w[show]))).to eq(%w[show])
    end

    it 'does not read a proc from elsewhere that happens to close over _from' do
      condition = legacy_condition(%w[show], file: 'my_gem/callbacks.rb')

      expect(extractor.send(:extract_action_filter_actions, condition)).to be_nil
    end
  end

  describe 'redeclared and conditional filter declaration sites on real callback chains' do
    it 'records the later declaration site when an unconditional redeclaration runs' do
      load write('app/controllers/w8_redeclared_controller.rb', <<~RUBY)
        class W8RedeclaredController < W8BaseController
          before_action :stamp
          prepend_before_action :stamp, only: :show

          def index; end
          def show; end
        end
      RUBY

      entry = extractor.send(:extract_filter_chain, W8RedeclaredController, actions: %w[index show])
                       .find { |candidate| candidate[:filter] == :stamp }

      expect(entry).to include(owner: 'W8RedeclaredController', applies_to: ['show'],
                               file: 'app/controllers/w8_redeclared_controller.rb', line: 3)
    end

    it 'omits file and line when an unconditional declaration is followed by an inactive if false redeclaration' do
      load write('app/controllers/w8_guarded_controller.rb', <<~RUBY)
        class W8GuardedController < W8BaseController
          before_action :stamp
          prepend_before_action :stamp, only: :show if false
          before_action :set_locale
          if false
            prepend_before_action :set_locale, only: :show
          end

          def index; end
          def show; end
        end
      RUBY

      entries = extractor.send(:extract_filter_chain, W8GuardedController, actions: %w[index show])
      stamp = entries.find { |candidate| candidate[:filter] == :stamp }
      locale = entries.find { |candidate| candidate[:filter] == :set_locale }

      expect(stamp).to include(owner: 'W8GuardedController', applies_to: %w[index show])
      expect(stamp).not_to have_key(:file)
      expect(stamp).not_to have_key(:line)

      # Must not fall through to W8BaseController's earlier :set_locale declaration either.
      expect(locale).to include(owner: 'W8GuardedController', applies_to: %w[index show])
      expect(locale).not_to have_key(:file)
      expect(locale).not_to have_key(:line)
    end

    it 'omits file and line when a filter is declared inside conditional branches' do
      load write('app/controllers/w8_branching_controller.rb', <<~RUBY)
        class W8BranchingController < W8BaseController
          if true
            before_action :verify_branch, only: :show
          else
            before_action :verify_branch
          end

          def index; end
          def show; end
        end
      RUBY

      entry = extractor.send(:extract_filter_chain, W8BranchingController, actions: %w[index show])
                       .find { |candidate| candidate[:filter] == :verify_branch }

      expect(entry).to include(owner: 'W8BranchingController', applies_to: ['show'])
      expect(entry).not_to have_key(:file)
      expect(entry).not_to have_key(:line)
    end

    it 'omits file and line when a redeclaration sits inside a rescued begin body that aborted early' do
      load write('app/controllers/w8_rescued_controller.rb', <<~RUBY)
        class W8RescuedController < W8BaseController
          before_action :stamp
          begin
            raise LoadError
            prepend_before_action :stamp, only: :show
          rescue LoadError
            nil
          end

          def index; end
          def show; end
        end
      RUBY

      entry = extractor.send(:extract_filter_chain, W8RescuedController, actions: %w[index show])
                       .find { |candidate| candidate[:filter] == :stamp }

      expect(entry).to include(owner: 'W8RescuedController', applies_to: %w[index show])
      expect(entry).not_to have_key(:file)
      expect(entry).not_to have_key(:line)
    end

    it 'records the later declaration line when a redeclaration sits inside a plain begin without rescue' do
      load write('app/controllers/w8_plain_begin_controller.rb', <<~RUBY)
        class W8PlainBeginController < W8BaseController
          before_action :stamp
          begin
            prepend_before_action :stamp, only: :show
          end

          def index; end
          def show; end
        end
      RUBY

      entry = extractor.send(:extract_filter_chain, W8PlainBeginController, actions: %w[index show])
                       .find { |candidate| candidate[:filter] == :stamp }

      expect(entry).to include(owner: 'W8PlainBeginController', applies_to: ['show'],
                               file: 'app/controllers/w8_plain_begin_controller.rb', line: 4)
    end
  end
end
