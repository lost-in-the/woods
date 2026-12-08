# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'woods/extractors/callback_analyzer'

RSpec.describe Woods::Extractors::CallbackAnalyzer do
  let(:column_names) { %w[email name status role] }

  def build_analyzer(source, columns: column_names)
    described_class.new(
      source_code: source,
      column_names: columns
    )
  end

  def make_callback(filter:, type: :before_save, kind: :before, conditions: {})
    { type: type, filter: filter, kind: kind, conditions: conditions }
  end

  # ── Column write detection ─────────────────────────────────────

  describe 'column write detection' do
    it 'detects self.col = assignment' do
      source = <<~RUBY
        class User
          def normalize_email
            self.email = email.downcase.strip
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'normalize_email'))
      expect(result[:side_effects][:columns_written]).to include('email')
    end

    it 'detects update_column calls' do
      source = <<~RUBY
        class User
          def touch_status
            update_column(:status, 'active')
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'touch_status'))
      expect(result[:side_effects][:columns_written]).to include('status')
    end

    it 'detects update_columns calls' do
      source = <<~RUBY
        class User
          def activate
            update_columns(status: 'active', role: 'member')
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'activate'))
      expect(result[:side_effects][:columns_written]).to include('status', 'role')
    end

    it 'detects write_attribute calls' do
      source = <<~RUBY
        class User
          def set_name
            write_attribute(:name, 'default')
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'set_name'))
      expect(result[:side_effects][:columns_written]).to include('name')
    end

    it 'detects assign_attributes calls' do
      source = <<~RUBY
        class User
          def set_defaults
            assign_attributes(email: 'none@example.com', status: 'pending')
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'set_defaults'))
      expect(result[:side_effects][:columns_written]).to include('email', 'status')
    end

    it 'ignores columns not in column_names list' do
      source = <<~RUBY
        class User
          def set_foo
            self.unknown_column = 'value'
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'set_foo'))
      expect(result[:side_effects][:columns_written]).to be_empty
    end

    it 'detects a self.col ||= conditional assignment (EXTA-6)' do
      # `self\.(\w+)\s*=(?!=)` required `=` to be the next character, so the
      # single most common before_create body in Rails reported no write.
      source = <<~RUBY
        class User
          def ensure_status
            self.status ||= 'pending'
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'ensure_status'))
      expect(result[:side_effects][:columns_written]).to eq(['status'])
    end

    it 'detects a self.col += arithmetic assignment (EXTA-6)' do
      source = <<~RUBY
        class User
          def bump
            self.role += 1
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'bump'))
      expect(result[:side_effects][:columns_written]).to eq(['role'])
    end

    it 'does not read self.col =~ /re/ as a write (EXTA-6)' do
      source = <<~RUBY
        class User
          def check
            raise unless self.email =~ /@/
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'check'))
      expect(result[:side_effects][:columns_written]).to be_empty
    end

    it 'does not read an assignment inside a string literal as a write (EXTA-8)' do
      source = <<~RUBY
        class User
          def log_it
            Rails.logger.info "self.status = pending"
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'log_it'))
      expect(result[:side_effects][:columns_written]).to be_empty
    end

    it 'does not read a commented-out assignment as a write (EXTA-8)' do
      source = <<~RUBY
        class User
          def noop
            # self.status = 'x' (legacy, removed)
            nil
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'noop'))
      expect(result[:side_effects][:columns_written]).to be_empty
    end
  end

  # ── Job enqueue detection ──────────────────────────────────────

  describe 'job enqueue detection' do
    it 'detects perform_later calls' do
      source = <<~RUBY
        class User
          def enqueue_welcome
            WelcomeJob.perform_later(id)
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'enqueue_welcome'))
      expect(result[:side_effects][:jobs_enqueued]).to include('WelcomeJob')
    end

    it 'detects perform_async calls' do
      source = <<~RUBY
        class User
          def sync_data
            SyncJob.perform_async(id)
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'sync_data'))
      expect(result[:side_effects][:jobs_enqueued]).to include('SyncJob')
    end

    it 'detects a delayed .set(...).perform_later chain (EXTA-4)' do
      source = <<~RUBY
        class User
          def enqueue_sync
            SyncJob.set(wait: 5.minutes).perform_later(id)
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'enqueue_sync'))
      expect(result[:side_effects][:jobs_enqueued]).to eq(['SyncJob'])
    end

    it 'keeps the namespace of an enqueued job (EXTA-2)' do
      source = <<~RUBY
        class User
          def enqueue_billing
            Billing::SyncJob.perform_later(id)
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'enqueue_billing'))
      expect(result[:side_effects][:jobs_enqueued]).to eq(['Billing::SyncJob'])
    end

    it 'lists no enqueue operation for a lambda the callback only builds' do
      source = "class Order\n  def notify\n    hook = -> { NotifyJob.perform_later(id) }\n    register(hook)\n  end\n" \
               "end\n"

      result = described_class.new(source_code: source).analyze(make_callback(filter: 'notify'))
      ops = result[:side_effects][:operations]

      expect(ops.map { |op| [op[:type], op[:target], op[:method]] }).to eq([[:call, nil, 'register']])
    end

    it 'reports nested operations in the file and line their segment came from' do
      source = "class User\nend\n\n\n" \
               "module Stamped\n  def stamp\n    if ready?\n      Clock.tick!\n    end\n  end\nend\n"
      segments = [{ start: 1, length: 2, file: 'app/models/user.rb' },
                  { start: 5, length: 7, file: 'app/models/concerns/stamped.rb' }]
      analyzer = described_class.new(source_code: source, segments: segments)

      ops = analyzer.analyze(make_callback(filter: 'stamp'))[:side_effects][:operations]
      nested = ops.find { |op| op[:type] == :conditional }[:then_ops].first

      expect(nested).to include(target: 'Clock', line: 4, file: 'app/models/concerns/stamped.rb')
    end

    # The callback body is scanned on its own, but its constants mean what
    # they mean inside the model's class, as the model's enqueue edges do.
    describe 'through the callback method’s class nesting' do
      let(:source) do
        <<~RUBY
          # == Schema Information
          #
          module Fleet
            class Shipment
              def ping_carrier
                PingJob.perform_in(5, id)
              end
            end
          end
        RUBY
      end

      def jobs_for(source)
        build_analyzer(source).analyze(make_callback(filter: 'ping_carrier'))[:side_effects][:jobs_enqueued]
      end

      before do
        stub_const('Fleet', Module.new)
        stub_const('Fleet::Shipment', Class.new)
      end

      it 'names the job nested in the model class' do
        stub_const('Fleet::Shipment::PingJob', Class.new)

        expect(jobs_for(source)).to eq(['Fleet::Shipment::PingJob'])
      end

      it 'looks outward through the enclosing module' do
        stub_const('Fleet::PingJob', Class.new)

        expect(jobs_for(source)).to eq(['Fleet::PingJob'])
      end

      it 'uses the class holding the callback when a file declares several' do
        stub_const('Fleet::Shipment::PingJob', Class.new)
        stub_const('Ledger', Class.new)
        stub_const('Ledger::PingJob', Class.new)
        two = "class Ledger\n  def settle\n  end\nend\n#{source}"

        expect(jobs_for(two)).to eq(['Fleet::Shipment::PingJob'])
      end

      it 'keeps the written name when no candidate is loaded' do
        expect(jobs_for(source)).to eq(['PingJob'])
      end
    end
  end

  describe 'class nesting for services and mailers' do
    let(:source) do
      <<~RUBY
        module Fleet
          class Shipment
            def notify
              BillingService.call(self)
              CarrierMailer.dispatched(self).deliver_later
            end
          end
        end
      RUBY
    end

    def effects_for(source)
      build_analyzer(source).analyze(make_callback(filter: 'notify'))[:side_effects]
    end

    before do
      stub_const('Fleet', Module.new)
      stub_const('Fleet::Shipment', Class.new)
    end

    it 'names the service nested in the model class' do
      stub_const('Fleet::Shipment::BillingService', Class.new)

      expect(effects_for(source)[:services_called]).to eq(['Fleet::Shipment::BillingService'])
    end

    it 'looks outward through the enclosing module for a service' do
      stub_const('Fleet::BillingService', Class.new)

      expect(effects_for(source)[:services_called]).to eq(['Fleet::BillingService'])
    end

    it 'names the mailer nested in the model class' do
      stub_const('Fleet::Shipment::CarrierMailer', Class.new)

      expect(effects_for(source)[:mailers_triggered]).to eq(['Fleet::Shipment::CarrierMailer'])
    end

    it 'looks outward through the enclosing module for a mailer' do
      stub_const('Fleet::CarrierMailer', Class.new)

      expect(effects_for(source)[:mailers_triggered]).to eq(['Fleet::CarrierMailer'])
    end

    it 'keeps the written names when no candidate is loaded' do
      expect(effects_for(source)).to include(services_called: ['BillingService'], mailers_triggered: ['CarrierMailer'])
    end
  end

  describe 'analysis status' do
    it 'marks a callback whose method was read as analyzed, with or without effects' do
      source = "class User\n  def quiet\n    1\n  end\nend\n"
      result = build_analyzer(source).analyze(make_callback(filter: 'quiet'))

      expect(result[:analysis_status]).to eq('analyzed')
    end

    it 'marks a proc callback unsupported' do
      source = "class User\n  before_save -> { 1 }\nend\n"
      result = build_analyzer(source).analyze(make_callback(filter: '#<Proc:0x00007f>'))

      expect(result[:analysis_status]).to eq('unsupported')
    end

    it 'marks a method the source does not define unsupported' do
      result = build_analyzer("class User\nend\n").analyze(make_callback(filter: 'missing'))

      expect(result[:analysis_status]).to eq('unsupported')
    end

    it 'marks a method whose text cannot be read source_unavailable' do
      analyzer = build_analyzer("class User\n  def quiet\n  end\nend\n")
      allow(analyzer).to receive(:method_source_from_node).and_return(nil)

      result = analyzer.analyze(make_callback(filter: 'quiet'))

      expect(result[:analysis_status]).to eq('source_unavailable')
      expect(result[:side_effects][:jobs_enqueued]).to eq([])
    end
  end

  # ── Service call detection ─────────────────────────────────────

  describe 'service call detection' do
    it 'detects Service.call patterns' do
      source = <<~RUBY
        class User
          def process_signup
            SignupService.call(user: self)
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'process_signup'))
      expect(result[:side_effects][:services_called]).to include('SignupService')
    end

    it 'detects Service.new patterns' do
      source = <<~RUBY
        class User
          def validate_data
            ValidationService.new(self).run
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'validate_data'))
      expect(result[:side_effects][:services_called]).to include('ValidationService')
    end

    it 'keeps the namespace of a called service (EXTA-2)' do
      source = <<~RUBY
        class User
          def charge
            Billing::ChargeService.call(self)
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'charge'))
      expect(result[:side_effects][:services_called]).to eq(['Billing::ChargeService'])
    end
  end

  # ── Mailer detection ───────────────────────────────────────────

  describe 'mailer detection' do
    it 'detects Mailer method calls' do
      source = <<~RUBY
        class User
          def send_welcome
            UserMailer.welcome(self).deliver_later
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'send_welcome'))
      expect(result[:side_effects][:mailers_triggered]).to include('UserMailer')
    end

    it 'keeps the namespace of a triggered mailer (EXTA-2)' do
      source = <<~RUBY
        class User
          def alert_admin
            Admin::AlertMailer.alert(self).deliver_later
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'alert_admin'))
      expect(result[:side_effects][:mailers_triggered]).to eq(['Admin::AlertMailer'])
    end
  end

  # ── Database read detection ────────────────────────────────────

  describe 'database read detection' do
    it 'detects find calls' do
      source = <<~RUBY
        class User
          def load_related
            Post.find(post_id)
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'load_related'))
      expect(result[:side_effects][:database_reads]).to include('find')
    end

    it 'detects where calls' do
      source = <<~RUBY
        class User
          def check_siblings
            User.where(email: email)
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'check_siblings'))
      expect(result[:side_effects][:database_reads]).to include('where')
    end

    it 'detects pluck calls' do
      source = <<~RUBY
        class User
          def load_names
            User.pluck(:name)
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'load_names'))
      expect(result[:side_effects][:database_reads]).to include('pluck')
    end

    it 'detects first and last calls' do
      source = <<~RUBY
        class User
          def find_neighbor
            User.where(status: 'active').first
            User.where(status: 'active').last
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'find_neighbor'))
      expect(result[:side_effects][:database_reads]).to include('first', 'last')
    end
  end

  # ── Edge cases ─────────────────────────────────────────────────

  describe 'edge cases' do
    it 'returns empty side_effects for proc/lambda callbacks' do
      source = <<~RUBY
        class User
          before_save -> { self.email = email.downcase }
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: '#<Proc:0x00007f>'))
      expect(result[:side_effects]).to eq(
        columns_written: [], jobs_enqueued: [], services_called: [],
        mailers_triggered: [], database_reads: [], operations: []
      )
    end

    it 'returns empty side_effects when method is not found in source' do
      source = <<~RUBY
        class User
          def other_method
            self.email = 'test'
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'nonexistent_method'))
      expect(result[:side_effects]).to eq(
        columns_written: [], jobs_enqueued: [], services_called: [],
        mailers_triggered: [], database_reads: [], operations: []
      )
    end

    it 'preserves the original callback hash fields' do
      source = <<~RUBY
        class User
          def do_stuff
            self.email = 'test'
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      callback = make_callback(filter: 'do_stuff', type: :before_save, kind: :before, conditions: { if: :active? })
      result = analyzer.analyze(callback)
      expect(result[:type]).to eq(:before_save)
      expect(result[:filter]).to eq('do_stuff')
      expect(result[:kind]).to eq(:before)
      expect(result[:conditions]).to eq({ if: :active? })
      expect(result).to have_key(:side_effects)
    end

    it 'finds callback methods defined inside a raw concern module appended after the class' do
      # ModelExtractor's analysis composite concatenates raw concern module
      # source after the model class (the display composite comments it out).
      # The analyzer's :def search must reach defs inside top-level modules.
      source = <<~RUBY
        class User < ApplicationRecord
        end

        module Sluggable
          extend ActiveSupport::Concern

          included do
            before_save :set_slug
          end

          def set_slug
            self.status = 'slugged'
            SlugJob.perform_later(id)
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'set_slug'))
      expect(result[:side_effects][:columns_written]).to include('status')
      expect(result[:side_effects][:jobs_enqueued]).to include('SlugJob')
    end

    it 'finds callback methods defined in inlined concern source' do
      source = <<~RUBY
        class User < ApplicationRecord
          def regular_method
            # nothing
          end

          # --- inlined from Trackable ---
          def set_tracking_status
            self.status = 'tracked'
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'set_tracking_status'))
      expect(result[:side_effects][:columns_written]).to include('status')
    end
  end

  # ── Multiple side effects ──────────────────────────────────────

  describe 'multiple side effects in one callback' do
    it 'detects all side effect types in a single callback method' do
      source = <<~RUBY
        class User
          def after_create_actions
            self.status = 'active'
            WelcomeJob.perform_later(id)
            AuditService.call(user: self)
            NotificationMailer.welcome(self).deliver_later
            Post.where(user_id: id)
          end
        end
      RUBY

      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'after_create_actions', type: :after_create))

      effects = result[:side_effects]
      expect(effects[:columns_written]).to include('status')
      expect(effects[:jobs_enqueued]).to include('WelcomeJob')
      expect(effects[:services_called]).to include('AuditService')
      expect(effects[:mailers_triggered]).to include('NotificationMailer')
      expect(effects[:database_reads]).to include('where')
    end
  end

  # ── Operations from OperationExtractor ─────────────────────────

  describe 'operations extraction' do
    it 'includes operations from OperationExtractor' do
      source = <<~RUBY
        class User
          def process
            SomeClass.compute
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      result = analyzer.analyze(make_callback(filter: 'process'))
      ops = result[:side_effects][:operations]
      expect(ops).to be_an(Array)
      expect(ops).not_to be_empty
    end
  end

  describe 'column writers written with spacing or left unclosed' do
    def columns_written(body)
      source = "class User\n  def touch_up\n#{body}\n  end\nend\n"
      build_analyzer(source).analyze(make_callback(filter: 'touch_up'))[:side_effects][:columns_written]
    end

    it 'reads a single-column writer with or without parentheses and spaces' do
      expect(columns_written('    update_column :status, 1')).to eq(['status'])
      expect(columns_written('    update_column( :status, 1)')).to eq(['status'])
      expect(columns_written('    write_attribute  :name, value')).to eq(['name'])
    end

    it 'reads a closed multi-column writer and ignores the text after the last closing paren' do
      body = "    update_columns(status: 1, name: 'x')\n    words = %w[assign_attributes( role: ]\n"

      expect(columns_written(body)).to eq(%w[name status])
    end

    it 'reads a multi-column writer whose arguments span lines' do
      expect(columns_written("    update_columns(\n      status: 1,\n      role: 2\n    )")).to eq(%w[role status])
    end

    it 'reads compound self assignments and rejects comparisons' do
      expect(columns_written("    self.status ||= 1\n    self.name += 'x'\n    self.role == 2\n    self.email =~ /x/"))
        .to eq(%w[name status])
    end
  end

  # ── Per-node analysis ──────────────────────────────────────────

  describe '#method_effects' do
    it 'uses byte boundaries when two methods share a line' do
      analyzer = build_analyzer('class Ledger; def quiet; 1; end; def post; PostJob.perform_later; end; end')
      quiet, post = analyzer.parsed_root.find_all(:def)

      expect(analyzer.method_effects(quiet)[:jobs_enqueued]).to eq([])
      expect(analyzer.method_effects(post)[:jobs_enqueued]).to eq(['PostJob'])
    end

    it 'blanks nested definition bytes without damaging surrounding UTF-8 source' do
      source = <<~RUBY
        class Ledger
          def install
            def café
              NestedJob.perform_later
            end
            InstalledJob.perform_later
            def résumé
              OtherNestedJob.perform_later
            end
          end
        end
      RUBY
      analyzer = build_analyzer(source)
      install = analyzer.parsed_root.find_all(:def).first

      expect(analyzer.method_effects(install)[:jobs_enqueued]).to eq(['InstalledJob'])
    end

    let(:source) do
      <<~RUBY
        module Billing
          class Ledger
            def self.post
              RebuildJob.perform_later
            end

            def post
              TallyService.call(self)
              ReceiptMailer.posted(self).deliver_later
              PostJob.perform_later(id)
              self.status = 'posted'
            end
          end
        end
      RUBY
    end

    before do
      stub_const('Billing', Module.new)
      stub_const('Billing::Ledger', Class.new)
      stub_const('Billing::TallyService', Class.new)
      stub_const('Billing::ReceiptMailer', Class.new)
      stub_const('Billing::PostJob', Class.new)
    end

    it 'analyzes the node it is given, not the first method of that name' do
      analyzer = build_analyzer(source)
      instance_method = analyzer.parsed_root.find_all(:def).first

      expect(analyzer.method_effects(instance_method)).to include(
        columns_written: ['status'],
        jobs_enqueued: ['Billing::PostJob'],
        services_called: ['Billing::TallyService'],
        mailers_triggered: ['Billing::ReceiptMailer']
      )
    end

    it 'names services and mailers in the method’s scope in callback analysis too' do
      effects = build_analyzer(source).analyze(make_callback(filter: 'post'))[:side_effects]

      expect(effects[:services_called]).to eq(['Billing::TallyService'])
      expect(effects[:mailers_triggered]).to eq(['Billing::ReceiptMailer'])
    end
  end

  # Classes loaded from real files, so Ruby itself answers which body a
  # callback runs; each form compares the analysis with calling it.
  describe 'given the model, the body Ruby dispatches' do
    let(:dir) { Dir.mktmpdir('callback_dispatch') }
    let(:columns) { %w[a b c d] }

    before do
      stub_const('DispatchForms', Module.new)
      stub_const('DispatchForms::Record', Class.new { attr_accessor :a, :b, :c, :d })
    end

    after { FileUtils.remove_entry(dir) }

    # @param model [String] the class under DispatchForms
    # @param files [Array<Array(String, String)>] name and code, in load order
    # @param composite [Array<String>] the names the analysis source joins, model file first
    def analyzer_for(model, files, composite:)
      paths = files.to_h do |name, code|
        path = File.join(dir, name)
        File.write(path, code)
        load(path)
        [name, path]
      end
      start = 1
      segments = composite.map do |name|
        length = File.read(paths[name]).count("\n")
        segment = { start: start, length: length, file: name, path: paths[name] }
        start += length + 2
        segment
      end
      described_class.new(source_code: composite.map { |name| File.read(paths[name]) }.join("\n\n"),
                          column_names: columns, segments: segments, model: DispatchForms.const_get(model))
    end

    def written_by_ruby(model, filter = :stamp)
      record = DispatchForms.const_get(model).new
      record.send(filter)
      columns.select { |column| record.public_send(column) }
    end

    def analysis(analyzer, filter = 'stamp')
      analyzer.analyze(make_callback(filter: filter))
    end

    def stamping(name, column, body_extra = '')
      "def #{name}\n      self.#{column} = '#{column}'\n#{body_extra}    end\n"
    end

    it 'analyzes the later of two definitions in one class, the one Ruby runs' do
      code = "module DispatchForms\n  class Redefined < Record\n    #{stamping('stamp', 'a')}\n    " \
             "#{stamping('stamp', 'b')}  end\nend\n"
      result = analysis(analyzer_for('Redefined', [['redefined.rb', code]], composite: ['redefined.rb']))

      expect(written_by_ruby('Redefined')).to eq(['b'])
      expect(result).to include(analysis_status: 'analyzed')
      expect(result[:side_effects][:columns_written]).to eq(['b'])
      expect(result[:side_effects][:operations].map { |op| op[:line] }).to all(eq(8))
    end

    it 'analyzes the body of a prepended module that overrides the method' do
      concern = "module DispatchForms\n  module Replacement\n    #{stamping('stamp', 'b')}  end\nend\n"
      model = "module DispatchForms\n  class Prepended < Record\n    prepend Replacement\n\n    " \
              "#{stamping('stamp', 'a')}  end\nend\n"
      result = analysis(analyzer_for('Prepended', [['replacement.rb', concern], ['prepended.rb', model]],
                                     composite: ['prepended.rb', 'replacement.rb']))

      expect(written_by_ruby('Prepended')).to eq(['b'])
      expect(result[:side_effects][:columns_written]).to eq(['b'])
      expect(result[:side_effects][:operations].map { |op| op[:file] }.uniq).to eq(['replacement.rb'])
    end

    it 'analyzes a prepended body and the body its super reaches, in dispatch order' do
      concern = "module DispatchForms\n  module Chained\n    #{stamping('stamp', 'b', "      super\n")}  end\nend\n"
      model = "module DispatchForms\n  class WithSuper < Record\n    prepend Chained\n\n    " \
              "#{stamping('stamp', 'a')}  end\nend\n"
      result = analysis(analyzer_for('WithSuper', [['chained.rb', concern], ['with_super.rb', model]],
                                     composite: ['with_super.rb', 'chained.rb']))

      expect(written_by_ruby('WithSuper')).to eq(%w[a b])
      expect(result[:side_effects][:columns_written]).to eq(%w[a b])
      expect(result[:side_effects][:operations].map { |op| op[:file] }.uniq).to eq(['chained.rb', 'with_super.rb'])
    end

    it 'reports unsupported when super reaches a body the analysis source does not hold' do
      parent = "module DispatchForms\n  class Parent < Record\n    #{stamping('stamp', 'a')}  end\nend\n"
      child = "module DispatchForms\n  class Child < Parent\n    #{stamping('stamp', 'b', "      super\n")}  end\nend\n"
      result = analysis(analyzer_for('Child', [['parent.rb', parent], ['child.rb', child]],
                                     composite: ['child.rb']))

      expect(written_by_ruby('Child')).to eq(%w[a b])
      expect(result[:analysis_status]).to eq('unsupported')
    end

    it 'analyzes the model’s method, not a same-named one in a class earlier in the file' do
      code = "module DispatchForms\n  class Helper\n    #{stamping('stamp', 'c')}  end\n\n  " \
             "class Sibling < Record\n    #{stamping('stamp', 'd')}  end\nend\n"
      result = analysis(analyzer_for('Sibling', [['sibling.rb', code]], composite: ['sibling.rb']))

      expect(written_by_ruby('Sibling')).to eq(['d'])
      expect(result[:side_effects][:columns_written]).to eq(['d'])
    end

    it 'analyzes the method of the concern included last when two define it' do
      first = "module DispatchForms\n  module FirstStamp\n    #{stamping('stamp', 'a')}  end\nend\n"
      second = "module DispatchForms\n  module SecondStamp\n    #{stamping('stamp', 'b')}  end\nend\n"
      model = "module DispatchForms\n  class TwoConcerns < Record\n    " \
              "include FirstStamp\n    include SecondStamp\n  end\nend\n"
      files = [['first.rb', first], ['second.rb', second], ['two.rb', model]]
      result = analysis(analyzer_for('TwoConcerns', files, composite: ['two.rb', 'first.rb', 'second.rb']))

      expect(written_by_ruby('TwoConcerns')).to eq(['b'])
      expect(result[:side_effects][:columns_written]).to eq(['b'])
    end

    it 'analyzes the model’s method, not a same-named one in a nested class' do
      code = "module DispatchForms\n  class Nested < Record\n    class Helper\n      " \
             "def stamp\n        self.c = 1\n      end\n    end\n\n    #{stamping('stamp', 'd')}  end\nend\n"
      result = analysis(analyzer_for('Nested', [['nested.rb', code]], composite: ['nested.rb']))

      expect(written_by_ruby('Nested')).to eq(['d'])
      expect(result[:side_effects][:columns_written]).to eq(['d'])
    end

    it 'analyzes an STI child’s override of its parent’s method' do
      parent = "module DispatchForms\n  class StiParent < Record\n    #{stamping('stamp', 'a')}  end\nend\n"
      child = "module DispatchForms\n  class StiChild < StiParent\n    #{stamping('stamp', 'b')}  end\nend\n"
      result = analysis(analyzer_for('StiChild', [['parent.rb', parent], ['child.rb', child]],
                                     composite: ['child.rb']))

      expect(written_by_ruby('StiChild')).to eq(['b'])
      expect(result[:side_effects][:columns_written]).to eq(['b'])
    end

    it 'reports an STI child that inherits the method unsupported' do
      parent = "module DispatchForms\n  class StiBase < Record\n    #{stamping('stamp', 'a')}  end\nend\n"
      child = "module DispatchForms\n  class StiHeir < StiBase\n  end\nend\n"
      result = analysis(analyzer_for('StiHeir', [['parent.rb', parent], ['heir.rb', child]],
                                     composite: ['heir.rb']))

      expect(written_by_ruby('StiHeir')).to eq(['a'])
      expect(result[:analysis_status]).to eq('unsupported')
    end

    it 'reports unsupported when Ruby runs a definition outside the analysis source, never a name match' do
      model = "module DispatchForms\n  class Reopened < Record\n    #{stamping('stamp', 'a')}  end\nend\n"
      patch = "module DispatchForms\n  class Reopened\n    #{stamping('stamp', 'b')}  end\nend\n"
      result = analysis(analyzer_for('Reopened', [['reopened.rb', model], ['patch.rb', patch]],
                                     composite: ['reopened.rb']))

      expect(written_by_ruby('Reopened')).to eq(['b'])
      expect(result[:analysis_status]).to eq('unsupported')
    end

    it 'analyzes the definition an alias names' do
      code = "module DispatchForms\n  class Aliased < Record\n    #{stamping('stamp', 'c')}\n    " \
             "alias_method :mark, :stamp\n  end\nend\n"
      result = analysis(analyzer_for('Aliased', [['aliased.rb', code]], composite: ['aliased.rb']), 'mark')

      expect(written_by_ruby('Aliased', :mark)).to eq(['c'])
      expect(result[:side_effects][:columns_written]).to eq(['c'])
    end

    # Two class bodies on one physical line: the line alone cannot say
    # which definition Ruby dispatches to; the column Ruby compiled it at can.
    describe 'two owners defining the method on one line' do
      let(:code) do
        "module DispatchForms\n  " \
          "class Left < Record; def stamp; self.a = 'a'; end; end; " \
          "class Right < Record; def stamp; self.b = 'b'; end; end\nend\n"
      end

      it 'analyzes the earlier owner’s definition when Ruby dispatches to it' do
        result = analysis(analyzer_for('Left', [['one_line.rb', code]], composite: ['one_line.rb']))

        expect(written_by_ruby('Left')).to eq(['a'])
        expect(result[:side_effects][:columns_written]).to eq(['a'])
      end

      it 'analyzes the later owner’s definition when Ruby dispatches to it' do
        result = analysis(analyzer_for('Right', [['one_line.rb', code]], composite: ['one_line.rb']))

        expect(written_by_ruby('Right')).to eq(['b'])
        expect(result[:side_effects][:columns_written]).to eq(['b'])
      end

      it 'analyzes the later of two definitions one owner makes on one line' do
        twice = "module DispatchForms\n  class Twice < Record; def stamp; self.a = 'a'; end; " \
                "def stamp; self.b = 'b'; end; end\nend\n"
        result = analysis(analyzer_for('Twice', [['twice.rb', twice]], composite: ['twice.rb']))

        expect(written_by_ruby('Twice')).to eq(['b'])
        expect(result[:side_effects][:columns_written]).to eq(['b'])
      end

      # `class Elsewhere::Up` names a constant the source never declares, so
      # its first segment may come from another file: no owner can be read.
      it 'analyzes the definition Ruby compiled when neither owner can be named from the source' do
        stub_const('DispatchElsewhere', Module.new)
        result = analysis(analyzer_for('DispatchElsewhere::Up', [['elsewhere.rb', unnamed_owners]],
                                       composite: ['elsewhere.rb']))

        expect(written_by_ruby('DispatchElsewhere::Up')).to eq(['c'])
        expect(result[:side_effects][:columns_written]).to eq(['c'])
      end
    end

    def unnamed_owners
      "module DispatchForms\n  " \
        "class DispatchElsewhere::Up < Record; def stamp; self.c = 'c'; end; end; " \
        "class DispatchElsewhere::Down < Record; def stamp; self.d = 'd'; end; end\nend\n"
    end

    # One line of the Branches class body, with A and B standing for a
    # definition of stamp writing a and one writing b.
    def branches(template)
      line = template.sub('A', "def stamp; self.a = 'a'; end").sub('B', "def stamp; self.b = 'b'; end")
      code = "module DispatchForms\n  class Branches < Record; #{line}; end\nend\n"
      analysis(analyzer_for('Branches', [['branches.rb', code]], composite: ['branches.rb']))
    end

    # Each form defines stamp twice on one line, where only one definition
    # runs; the condition picks which. Expected: what Ruby writes when the
    # condition is true, then when it is false.
    exclusive_forms = {
      'if and else' => ['if FLIP then A else B end', %w[a b]],
      'a ternary' => ['FLIP ? (A) : (B)', %w[a b]],
      'case and when' => ['case FLIP when true then A else B end', %w[a b]],
      '&& and ||' => ['FLIP && (A) || (B)', %w[a b]],
      'a modifier if' => ['A; B if FLIP', %w[b a]],
      'begin and rescue' => ["begin; raise 'skip' unless FLIP; A; rescue; B; end", %w[a b]]
    }

    describe 'same-line definitions only one of which runs' do
      exclusive_forms.each do |form, (template, written)|
        [true, false].zip(written).each do |flip, column|
          it "analyzes the body Ruby installs from #{form} when the condition is #{flip}" do
            stub_const('DispatchForms::FLIP', flip)
            result = branches(template)

            expect(written_by_ruby('Branches')).to eq([column])
            expect(result).to include(analysis_status: 'analyzed')
            expect(result[:side_effects][:columns_written]).to eq([column])
          end
        end
      end

      it 'analyzes the later definition when an ensure clause redefines the method' do
        result = branches('begin; A; ensure; B; end')

        expect(written_by_ruby('Branches')).to eq(['b'])
        expect(result[:side_effects][:columns_written]).to eq(['b'])
      end

      # The string's def reports this file and line, so the def beside it
      # is the only candidate there.
      it 'reports unsupported when Ruby installs a body the parsed source lacks, never its neighbour' do
        result = branches("A; class_eval(\"def stamp; self.b = 'b'; end\", __FILE__, __LINE__)")

        expect(written_by_ruby('Branches')).to eq(['b'])
        expect(result[:analysis_status]).to eq('unsupported')
      end

      it 'reports a define_method body unsupported, never a same-named def on its line' do
        result = branches("A; define_method(:stamp) { self.b = 'b' }")

        expect(written_by_ruby('Branches')).to eq(['b'])
        expect(result[:analysis_status]).to eq('unsupported')
      end
    end

    # Without the position Ruby compiled a body at, only a plain sequence
    # of definitions says which one stays: the last.
    describe 'without a compiled position from the runtime' do
      before { allow(RubyVM::InstructionSequence).to receive(:of).and_return(nil) }

      it 'analyzes the later of two definitions one statement list makes on one line' do
        twice = "module DispatchForms\n  class Twice < Record; def stamp; self.a = 'a'; end; " \
                "def stamp; self.b = 'b'; end; end\nend\n"
        result = analysis(analyzer_for('Twice', [['twice.rb', twice]], composite: ['twice.rb']))

        expect(written_by_ruby('Twice')).to eq(['b'])
        expect(result[:side_effects][:columns_written]).to eq(['b'])
      end

      it 'tells two owners on one line apart by their names' do
        code = "module DispatchForms\n  " \
               "class Left < Record; def stamp; self.a = 'a'; end; end; " \
               "class Right < Record; def stamp; self.b = 'b'; end; end\nend\n"
        result = analysis(analyzer_for('Right', [['one_line.rb', code]], composite: ['one_line.rb']))

        expect(written_by_ruby('Right')).to eq(['b'])
        expect(result[:side_effects][:columns_written]).to eq(['b'])
      end

      exclusive_forms.each do |form, (template, written)|
        [true, false].zip(written).each do |flip, column|
          it "reports #{form} unsupported when the condition is #{flip}" do
            stub_const('DispatchForms::FLIP', flip)
            result = branches(template)

            expect(written_by_ruby('Branches')).to eq([column])
            expect(result[:analysis_status]).to eq('unsupported')
          end
        end
      end

      it 'reports unsupported when neither definition’s owner can be named from the source' do
        stub_const('DispatchElsewhere', Module.new)
        result = analysis(analyzer_for('DispatchElsewhere::Up', [['elsewhere.rb', unnamed_owners]],
                                       composite: ['elsewhere.rb']))

        expect(written_by_ruby('DispatchElsewhere::Up')).to eq(['c'])
        expect(result[:analysis_status]).to eq('unsupported')
      end
    end

    it 'places a method defined in a differently named file without resolving real paths' do
      code = "module DispatchForms\n  class Elsewhere < Record\n  end\nend\n"
      patch = "module DispatchForms\n  class Elsewhere\n    #{stamping('stamp', 'a')}  end\nend\n"
      analyzer = analyzer_for('Elsewhere', [['elsewhere.rb', code], ['other_file.rb', patch]],
                              composite: ['elsewhere.rb'])
      allow(File).to receive(:realpath).and_call_original

      expect(analysis(analyzer)[:analysis_status]).to eq('unsupported')
      expect(File).not_to have_received(:realpath)
    end

    it 'reports a method Ruby does not define unsupported' do
      code = "module DispatchForms\n  class Bare < Record\n  end\nend\n"

      expect(analysis(analyzer_for('Bare', [['bare.rb', code]], composite: ['bare.rb']))[:analysis_status])
        .to eq('unsupported')
    end

    describe 'per-segment lazy parsing with Woods::ParseCache' do
      def per_segment_analyzer_for(model, files, composite:)
        paths = files.to_h do |name, code|
          path = File.join(dir, name)
          File.write(path, code)
          load(path)
          [name, path]
        end
        segments = composite.map do |name|
          code = File.read(paths[name])
          length = code.count("\n") + (code.end_with?("\n") ? 0 : 1)
          { source: code, length: length, file: name, path: paths[name] }
        end
        described_class.new(column_names: columns, segments: segments, model: DispatchForms.const_get(model))
      end

      it 'matches composite analysis for prepended super chains and skips parsing unused concerns' do
        used = "module DispatchForms\n  module SegChained\n    #{stamping('stamp', 'b', "      super\n")}  end\nend\n"
        unused = "module DispatchForms\n  module SegUnused\n    def never_called; self.c = 'c'; end\n  end\nend\n"
        model = <<~RUBY
          module DispatchForms
            class SegModel < Record
              prepend SegChained
              include SegUnused

              #{stamping('stamp', 'a')}  end
          end
        RUBY
        files = [['seg_chained.rb', used], ['seg_unused.rb', unused], ['seg_model.rb', model]]
        order = ['seg_model.rb', 'seg_chained.rb', 'seg_unused.rb']

        expected = analysis(analyzer_for('SegModel', files, composite: order))
        parsed_sources = []
        allow(Woods::ParseCache).to receive(:parse).and_wrap_original do |original, src|
          parsed_sources << src
          original.call(src)
        end

        actual = analysis(per_segment_analyzer_for('SegModel', files, composite: order))

        expect(actual).to eq(expected)
        expect(parsed_sources).not_to include(unused)
      end

      it 'reuses a shared concern parse across models via Woods::ParseCache' do
        concern = "module DispatchForms\n  module SharedConcern\n    #{stamping('stamp', 'a')}  end\nend\n"
        first = "module DispatchForms\n  class FirstOwner < Record\n    include SharedConcern\n  end\nend\n"
        second = "module DispatchForms\n  class SecondOwner < Record\n    include SharedConcern\n  end\nend\n"

        Woods::ParseCache.with do
          a1 = per_segment_analyzer_for('FirstOwner', [['shared.rb', concern], ['first_owner.rb', first]],
                                        composite: ['first_owner.rb', 'shared.rb'])
          a2 = per_segment_analyzer_for('SecondOwner', [['second_owner.rb', second]],
                                        composite: ['second_owner.rb'])
          # Include the same shared concern segment on the second analyzer.
          shared_seg = a1.instance_variable_get(:@segments).last
          a2 = described_class.new(column_names: columns,
                                   segments: [a2.instance_variable_get(:@segments).first, shared_seg],
                                   model: DispatchForms::SecondOwner)

          expect(analysis(a1)[:side_effects][:columns_written]).to eq(['a'])
          parses_after_first = Woods::ParseCache.active.parses
          expect(analysis(a2)[:side_effects][:columns_written]).to eq(['a'])
          expect(Woods::ParseCache.active.parses).to eq(parses_after_first)
          expect(Woods::ParseCache.active.hits).to be >= 1
        end
      end

      it 'walks Prism directly during #analyze without converting the whole file via Ast::Parser (WDS-98)' do
        source = <<~RUBY
          class DirectPrismModel
            def unrelated_one; foo; end
            def unrelated_two; bar; end

            def normalize_email
              self.a = 'ok'
              AuditJob.perform_later(id)
            end
          end
        RUBY

        expect_any_instance_of(Woods::Ast::Parser).not_to receive(:parse)
        analyzer = described_class.new(source_code: source, column_names: columns)
        result = analyzer.analyze(type: :before_save, filter: :normalize_email, origin: :model)

        expect(result[:analysis_status]).to eq(described_class::ANALYZED)
        expect(result[:side_effects][:columns_written]).to eq(['a'])
        expect(result[:side_effects][:jobs_enqueued]).to eq(['AuditJob'])
        expect(result[:side_effects][:operations].map { |op| op[:type] }).to include(:async)
      end
    end
  end
end
