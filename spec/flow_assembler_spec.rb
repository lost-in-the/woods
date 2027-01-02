# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'json'
require 'woods/dependency_graph'
require 'woods/flow_assembler'
require 'woods/flow_document'
require 'woods/source_line_map'

RSpec.describe Woods::FlowAssembler do
  let(:graph) { instance_double(Woods::DependencyGraph) }
  let(:extracted_dir) { Dir.mktmpdir('flow_assembler_test') }

  after { FileUtils.remove_entry(extracted_dir) }

  def write_unit(identifier, source_code:, type: 'controller', metadata: {}, dependencies: [])
    data = {
      'type' => type,
      'identifier' => identifier,
      'file_path' => "app/#{type}s/#{identifier.downcase}.rb",
      'source_code' => source_code,
      'metadata' => metadata,
      'dependencies' => dependencies
    }
    # Mirror the extractor's output layout: <type>s/<collision_safe_filename>.json
    type_dir = File.join(extracted_dir, "#{type}s")
    FileUtils.mkdir_p(type_dir)
    base = identifier.gsub('::', '__').gsub(/[^a-zA-Z0-9_-]/, '_')
    digest = Digest::SHA256.hexdigest(identifier)[0, 8]
    filename = "#{base}_#{digest}.json"
    File.write(File.join(type_dir, filename), JSON.generate(data))
  end

  # Shared helpers to stub graph methods with safe defaults.
  # Tests that need specific behavior override these stubs individually.
  def stub_graph_defaults
    allow(graph).to receive(:node_exists?).and_return(false)
    allow(graph).to receive(:find_node_by_suffix).and_return(nil)
    allow(graph).to receive(:find_all_by_suffix).and_return([])
  end

  describe '#assemble' do
    it 'reads a literal index root containing glob metacharacters' do
      nested = File.join(extracted_dir, 'literal[abc]*')
      FileUtils.mkdir_p(nested)
      write_unit('PostsController', source_code: 'class PostsController; def index; render :index; end; end')
      FileUtils.mv(File.join(extracted_dir, 'controllers'), nested)
      stub_graph_defaults
      flow = described_class.new(graph: graph, extracted_dir: nested).assemble('PostsController#index')
      expect(flow.steps).not_to be_empty
    end

    it 'produces a FlowDocument' do
      write_unit('PostsController', source_code: <<~RUBY)
        class PostsController < ApplicationController
          def create
            PostService.call(params)
            render_created(result)
          end
        end
      RUBY

      stub_graph_defaults

      assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
      flow = assembler.assemble('PostsController#create')

      expect(flow).to be_a(Woods::FlowDocument)
      expect(flow.entry_point).to eq('PostsController#create')
      expect(flow.steps.size).to eq(1)
      expect(flow.steps[0][:unit]).to eq('PostsController#create')
    end

    it 'lists no enqueue for a lambda the method only builds' do
      write_unit('PostsController', source_code: <<~RUBY)
        class PostsController < ApplicationController
          def create
            hook = -> { NotifyJob.perform_later(1) }
            Audit.record(hook)
          end
        end
      RUBY
      stub_graph_defaults

      operations = described_class.new(graph: graph, extracted_dir: extracted_dir)
                                  .assemble('PostsController#create').steps.first[:operations]

      expect(operations.map { |op| [op[:type], op[:target], op[:method]] }).to eq([[:call, 'Audit', 'record']])
    end

    it 'extracts operations from the specified method' do
      write_unit('PostsController', source_code: <<~RUBY)
        class PostsController < ApplicationController
          def create
            PostService.call(params)
            render_created(result)
          end
        end
      RUBY

      stub_graph_defaults

      assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
      flow = assembler.assemble('PostsController#create')

      ops = flow.steps[0][:operations]
      expect(ops.any? { |o| o[:type] == :call && o[:method] == 'call' }).to be true
      expect(ops.any? { |o| o[:type] == :response }).to be true
    end

    it 'recursively expands targets that resolve to known units' do
      write_unit('PostsController', source_code: <<~RUBY)
        class PostsController < ApplicationController
          def create
            PostService.call(params)
          end
        end
      RUBY

      write_unit('PostService', type: 'service', source_code: <<~RUBY)
        class PostService
          def call
            Post.create!(params)
          end
        end
      RUBY

      stub_graph_defaults
      allow(graph).to receive(:node_exists?).with('PostService').and_return(true)

      assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
      flow = assembler.assemble('PostsController#create')

      expect(flow.steps.size).to eq(2)
      expect(flow.steps[1][:unit]).to eq('PostService')
    end

    it 'detects cycles and emits cycle markers' do
      write_unit('ServiceA', type: 'service', source_code: <<~RUBY)
        class ServiceA
          def call
            ServiceB.call
          end
        end
      RUBY

      write_unit('ServiceB', type: 'service', source_code: <<~RUBY)
        class ServiceB
          def call
            ServiceA.call
          end
        end
      RUBY

      stub_graph_defaults
      allow(graph).to receive(:node_exists?).with('ServiceA').and_return(true)
      allow(graph).to receive(:node_exists?).with('ServiceB').and_return(true)

      assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
      flow = assembler.assemble('ServiceA')

      # Should have ServiceA, ServiceB, and a cycle marker
      types = flow.steps.map { |s| s[:type] }
      expect(types).to include('cycle')

      cycle_step = flow.steps.find { |s| s[:type] == 'cycle' }
      expect(cycle_step[:unit]).to eq('ServiceA')
    end

    it 'does not emit a cycle marker for a shared (diamond) dependency' do
      # Controller calls two services that both call AuditLog — a DAG, not
      # a cycle. The second encounter is dedup, not circular execution.
      write_unit('OrdersController', source_code: <<~RUBY)
        class OrdersController < ApplicationController
          def create
            BillingService.call
            ShippingService.call
          end
        end
      RUBY

      write_unit('BillingService', type: 'service', source_code: <<~RUBY)
        class BillingService
          def call
            AuditLog.record!
          end
        end
      RUBY

      write_unit('ShippingService', type: 'service', source_code: <<~RUBY)
        class ShippingService
          def call
            AuditLog.record!
          end
        end
      RUBY

      write_unit('AuditLog', type: 'service', source_code: <<~RUBY)
        class AuditLog
          def record!
            true
          end
        end
      RUBY

      stub_graph_defaults
      %w[BillingService ShippingService AuditLog].each do |id|
        allow(graph).to receive(:node_exists?).with(id).and_return(true)
      end

      assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
      flow = assembler.assemble('OrdersController#create')

      expect(flow.steps.map { |s| s[:type] }).not_to include('cycle')
      expect(flow.steps.count { |s| s[:unit] == 'AuditLog' }).to eq(1)
    end

    it 'respects max_depth limit' do
      write_unit('A', type: 'service', source_code: <<~RUBY)
        class A
          def call
            B.call
          end
        end
      RUBY

      write_unit('B', type: 'service', source_code: <<~RUBY)
        class B
          def call
            C.call
          end
        end
      RUBY

      write_unit('C', type: 'service', source_code: <<~RUBY)
        class C
          def call
            D.call
          end
        end
      RUBY

      stub_graph_defaults
      allow(graph).to receive(:node_exists?).with('B').and_return(true)
      allow(graph).to receive(:node_exists?).with('C').and_return(true)

      assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
      flow = assembler.assemble('A', max_depth: 1)

      # Should expand A (depth 0) and B (depth 1), but not C (depth 2)
      unit_names = flow.steps.map { |s| s[:unit] }
      expect(unit_names).to include('A')
      expect(unit_names).to include('B')
      expect(unit_names).not_to include('C')
    end

    it 'prepends before_action callbacks for controllers' do
      write_unit('PostsController',
                 type: 'controller',
                 source_code: <<~RUBY,
                   class PostsController < ApplicationController
                     def create
                       Post.create!(params)
                     end
                   end
                 RUBY
                 metadata: {
                   'callbacks' => [
                     { 'kind' => 'before', 'name' => 'authenticate_user!' },
                     { 'kind' => 'before', 'name' => 'set_post', 'only' => %w[show update] },
                     { 'kind' => 'after', 'name' => 'log_action' }
                   ]
                 })

      stub_graph_defaults

      assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
      flow = assembler.assemble('PostsController#create')

      ops = flow.steps[0][:operations]
      # authenticate_user! should be prepended (no :only filter)
      callback_ops = ops.select { |o| o[:method] == 'authenticate_user!' }
      expect(callback_ops.size).to eq(1)

      # set_post should NOT be prepended (only: [show, update], not create)
      set_post_ops = ops.select { |o| o[:method] == 'set_post' }
      expect(set_post_ops).to be_empty

      # after callbacks should NOT be prepended
      after_ops = ops.select { |o| o[:method] == 'log_action' }
      expect(after_ops).to be_empty
    end

    it 'prepends filters using :filter key from controller metadata' do
      write_unit('OrdersController',
                 type: 'controller',
                 source_code: <<~RUBY,
                   class OrdersController < ApplicationController
                     def create
                       Order.create!(params)
                     end
                   end
                 RUBY
                 metadata: {
                   'filters' => [
                     { 'kind' => 'before', 'filter' => 'authenticate_user!' },
                     { 'kind' => 'before', 'filter' => 'set_order', 'only' => %w[show update] },
                     { 'kind' => 'after', 'filter' => 'track_event' }
                   ]
                 })

      stub_graph_defaults

      assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
      flow = assembler.assemble('OrdersController#create')

      ops = flow.steps[0][:operations]
      # authenticate_user! should be prepended (no :only filter)
      callback_ops = ops.select { |o| o[:method] == 'authenticate_user!' }
      expect(callback_ops.size).to eq(1)

      # set_order should NOT be prepended (only: [show, update], not create)
      set_order_ops = ops.select { |o| o[:method] == 'set_order' }
      expect(set_order_ops).to be_empty

      # after callbacks should NOT be prepended
      after_ops = ops.select { |o| o[:method] == 'track_event' }
      expect(after_ops).to be_empty
    end

    describe 'an action defined outside the controller' do
      def write_receiver(defined_in)
        source = <<~RUBY
          class LedgersController < ApplicationController
            include LedgerBehavior

            private

            def audit
              AuditLog.write!
            end
          end
        RUBY
        write_unit('LedgersController', source_code: source, metadata: {
                     'actions' => ['create'],
                     'action_sources' => { 'create' => { 'owner' => 'LedgerBehavior', 'defined_in' => defined_in } },
                     'filters' => [
                       { 'kind' => 'before', 'filter' => 'verify_ledger_state!' },
                       { 'kind' => 'before', 'filter' => 'load_entry', 'only' => %w[show] }
                     ]
                   })
      end

      before do
        source = <<~RUBY
          module LedgerBehavior
            extend ActiveSupport::Concern

            def create
              Ledger.post!(params)
            end

            def reverse
              Ledger.reverse!(params)
            end
          end
        RUBY
        concern_filters = [{ 'kind' => 'before', 'filter' => 'concern_only_filter' }]
        write_unit('LedgerBehavior', type: 'concern', source_code: source, metadata: { 'filters' => concern_filters })
        stub_graph_defaults
      end

      def operations_for(entry_point)
        described_class.new(graph: graph, extracted_dir: extracted_dir).assemble(entry_point).steps[0][:operations]
      end

      it 'takes the body from the unit that defines it' do
        write_receiver('LedgerBehavior')

        targets = operations_for('LedgersController#create').filter_map { |op| op[:target] }

        expect(targets).to eq(['Ledger'])
      end

      it 'applies the entry controller’s own before filters first' do
        write_receiver('LedgerBehavior')

        methods = operations_for('LedgersController#create').map { |op| op[:method] }

        expect(methods).to eq(%w[verify_ledger_state! post!])
      end

      it 'reports a filter at the site the extractor recorded for it' do
        write_receiver('LedgerBehavior')
        unit = JSON.parse(File.read(Dir[File.join(extracted_dir, 'controllers', '*.json')].first))
        unit['metadata']['filters'][0].merge!('line' => 12, 'file' => 'app/controllers/concerns/verifying.rb')
        File.write(Dir[File.join(extracted_dir, 'controllers', '*.json')].first, JSON.generate(unit))

        filter = operations_for('LedgersController#create').first

        expect(filter).to include(method: 'verify_ledger_state!', line: 12,
                                  file: 'app/controllers/concerns/verifying.rb')
      end

      it 'reports no site for a filter recorded without one' do
        write_receiver('LedgerBehavior')

        expect(operations_for('LedgersController#create').first).to include(line: nil, file: nil)
      end

      it 'yields only the filters when no indexed unit holds the body' do
        write_receiver(nil)

        expect(operations_for('LedgersController#create').map { |op| op[:method] }).to eq(['verify_ledger_state!'])
      end
    end

    # Ruby dispatches the body `action_sources` records, which is not always
    # the first local definition of that name.
    describe 'an action whose recorded body is not the first local definition' do
      let(:receiver_source) do
        <<~RUBY
          class ReportsController < ApplicationController
            include IncludedReport
            prepend ReplacedReport

            def show
              LocalShow.run!
            end

            def create
              ShadowedCreate.run!
            end

            def update
              LocalUpdate.run!
            end

            def destroy
              FirstDestroy.run!
            end

            def destroy
              SecondDestroy.run!
            end
            def summary; FirstSummary.run!; end; def summary; SecondSummary.run!; end
            def preview; LocalPreview.run!; end; module Extra; def preview; ExtraPreview.run!; end; end
            def twice; LocalTwice.run!; end
            def compact; LocalCompact.run!; end
            def gated; LocalGated.run!; end
            def locked; LocalLocked.run!; end
            if on? then def flip; FirstFlip.run!; end else def flip; SecondFlip.run!; end end
          end
        RUBY
      end

      def write_receiver(sources)
        write_unit('ReportsController', source_code: receiver_source, metadata: {
                     'actions' => %w[create destroy show update],
                     'action_sources' => sources,
                     'filters' => [{ 'kind' => 'before', 'filter' => 'load_report' }]
                   })
      end

      # +next_hop+ is the `super_source` the extractor records: omitted for an
      # index written before it was recorded.
      def source(owner, line, defined_in = owner, **next_hop)
        entry = { 'owner' => owner, 'defined_in' => defined_in, 'line' => line }
        next_hop.key?(:super_source) ? entry.merge('super_source' => next_hop[:super_source]) : entry
      end

      before do
        write_unit('ReplacedReport', type: 'concern', source_code: <<~RUBY)
          module ReplacedReport
            def create
              ReplacedCreate.run!
            end

            def update
              PrependedUpdate.run!
              super
              AfterSuper.run!
            end

            def archive
              ReplacedArchive.run!
              super
            end

            def index
              OuterIndex.run!
              super
            end
            def export; FirstExport.run!; end; def export; SecondExport.run!; end
            def twice
              super
              Between.run!
              super
            end
            def compact; super; AfterCompact.run!; end
            def gated
              if Gate.open?
                super
                AfterGated.run!
              end
            end
            def locked
              Report.transaction do
                super
                AfterLocked.run!
              end
            end
          end
        RUBY
        write_unit('InnerReport', type: 'concern', source_code: <<~RUBY)
          module InnerReport
            def update
              InnerUpdate.run!
            end

            def index
              InnerIndex.run!
              super
            end
          end
        RUBY
        write_unit('BaseReportsController', source_code: <<~RUBY)
          class BaseReportsController < ApplicationController
            def archive
              BaseArchive.run!
            end
          end
        RUBY
        write_unit('IncludedReport', type: 'concern', source_code: <<~RUBY)
          module IncludedReport
            def show
              IncludedShow.run!
            end
          end
        RUBY
        stub_graph_defaults
      end

      def targets_for(entry_point)
        described_class.new(graph: graph, extracted_dir: extracted_dir).assemble(entry_point)
                       .steps[0][:operations].map { |op| op[:target] || op[:method] }
      end

      it 'reads a prepended override, not the local definition it shadows' do
        write_receiver('create' => source('ReplacedReport', 2))

        expect(targets_for('ReportsController#create')).to eq(%w[load_report ReplacedCreate])
      end

      it 'continues a prepended override that calls super into the local definition, at the super call' do
        local = source('ReportsController', 13)
        write_receiver('update' => source('ReplacedReport', 6, super_source: local))

        expect(targets_for('ReportsController#update')).to eq(%w[load_report PrependedUpdate LocalUpdate AfterSuper])
      end

      it 'continues into the other prepended module that super reaches, not the local definition' do
        inner = source('InnerReport', 2)
        write_receiver('update' => source('ReplacedReport', 6, super_source: inner))

        expect(targets_for('ReportsController#update')).to eq(%w[load_report PrependedUpdate InnerUpdate AfterSuper])
      end

      it 'follows the one recorded hop, and marks the super call of the body it reaches' do
        inner = source('InnerReport', 6)
        write_receiver('index' => source('ReplacedReport', 17, super_source: inner))

        expect(targets_for('ReportsController#index')).to eq(%w[load_report OuterIndex InnerIndex super])
      end

      it 'continues into a base controller when the controller does not define the action' do
        base = source('BaseReportsController', 2)
        write_receiver('archive' => source('ReplacedReport', 12, super_source: base))

        expect(targets_for('ReportsController#archive')).to eq(%w[load_report ReplacedArchive BaseArchive])
      end

      # Each operation as its target, and each container as its type with
      # the shape of the operations it holds.
      def shape_for(entry_point)
        shape = lambda do |operations|
          operations.map do |op|
            held = Woods::FlowAnalysis::OperationExtractor::NESTED_KEYS.filter_map { |key| op[key] }
            held.empty? ? op[:target] || op[:method] : [op[:type].to_s, *held.map(&shape)]
          end
        end
        shape.call(described_class.new(graph: graph, extracted_dir: extracted_dir)
                                  .assemble(entry_point).steps[0][:operations])
      end

      # Ruby runs the next definition at every `super` call, in statement
      # order, inside whatever branch or block holds the call.
      it 'continues at each of two super calls, in order around the operation between them' do
        write_receiver('twice' => source('ReplacedReport', 22, super_source: source('ReportsController', 26)))

        expect(targets_for('ReportsController#twice')).to eq(%w[load_report LocalTwice Between LocalTwice])
      end

      it 'marks each of two super calls when the index records no next definition' do
        write_receiver('twice' => source('ReplacedReport', 22))

        expect(targets_for('ReportsController#twice')).to eq(%w[load_report super Between super])
      end

      it 'continues before an operation that follows super on the same line' do
        write_receiver('compact' => source('ReplacedReport', 27, super_source: source('ReportsController', 27)))

        expect(targets_for('ReportsController#compact')).to eq(%w[load_report LocalCompact AfterCompact])
      end

      it 'continues inside the branch that calls super' do
        write_receiver('gated' => source('ReplacedReport', 28, super_source: source('ReportsController', 28)))

        expect(shape_for('ReportsController#gated'))
          .to eq(['load_report', 'Gate', ['conditional', %w[LocalGated AfterGated], []]])
      end

      it 'marks an unfollowed super inside the branch that calls it' do
        write_receiver('gated' => source('ReplacedReport', 28))

        expect(shape_for('ReportsController#gated'))
          .to eq(['load_report', 'Gate', ['conditional', %w[super AfterGated], []]])
      end

      it 'continues inside the transaction block that calls super' do
        write_receiver('locked' => source('ReplacedReport', 34, super_source: source('ReportsController', 29)))

        expect(shape_for('ReportsController#locked'))
          .to eq(['load_report', ['transaction', %w[LocalLocked AfterLocked]]])
      end

      it 'stops at super and marks it when the index records no next definition' do
        write_receiver('update' => source('ReplacedReport', 6))

        expect(targets_for('ReportsController#update')).to eq(%w[load_report PrependedUpdate super AfterSuper])
      end

      it 'stops at super and marks it when no indexed unit holds the next definition' do
        write_receiver('update' => source('ReplacedReport', 6, super_source: source('GemReports', 4, nil)))

        expect(targets_for('ReportsController#update')).to eq(%w[load_report PrependedUpdate super AfterSuper])
      end

      it 'marks the unfollowed super as a call the flow does not resolve' do
        write_receiver('update' => source('ReplacedReport', 6, super_source: nil))
        operations = described_class.new(graph: graph, extracted_dir: extracted_dir)
                                    .assemble('ReportsController#update').steps[0][:operations]

        expect(operations).to include(a_hash_including(type: :dynamic_dispatch, target: nil, method: 'super', line: 8,
                                                       file: 'app/concerns/replacedreport.rb'))
      end

      # The byte column the compiled definition starts at tells apart
      # definitions in exclusive branches of one line.
      describe 'with the recorded column of the compiled definition' do
        let(:flip_line) { receiver_source.lines[29] }

        def flip(column)
          write_receiver('flip' => source('ReportsController', 30).merge('column' => column))
          targets_for('ReportsController#flip')
        end

        it 'reads the definition that starts at the column, first branch or second' do
          expect(flip(flip_line.index('def flip'))).to eq(%w[load_report FirstFlip])
          expect(flip(flip_line.rindex('def flip'))).to eq(%w[load_report SecondFlip])
        end

        it 'reads no body when no definition starts at the column, even a lone one' do
          expect(flip(0)).to eq(%w[load_report])
          write_receiver('show' => source('ReportsController', 5).merge('column' => 0))

          expect(targets_for('ReportsController#show')).to eq(%w[load_report])
        end

        it 'reads no body when no def compiled it' do
          expect(flip(nil)).to eq(%w[load_report])
        end

        it 'continues a super call into the definition at the recorded column' do
          local = source('ReportsController', 26).merge('column' => 2)
          write_receiver('twice' => source('ReplacedReport', 22, super_source: local).merge('column' => 2))

          expect(targets_for('ReportsController#twice')).to eq(%w[load_report LocalTwice Between LocalTwice])
        end
      end

      it 'reads no body for definitions in exclusive branches of the line when no column was recorded' do
        write_receiver('flip' => source('ReportsController', 30))

        expect(targets_for('ReportsController#flip')).to eq(%w[load_report])
      end

      it 'reads the later of two local definitions, on the line Ruby recorded' do
        write_receiver('destroy' => source('ReportsController', 21))

        expect(targets_for('ReportsController#destroy')).to eq(%w[load_report SecondDestroy])
      end

      # Ruby keeps the last definition of a name in one owner, even on one line,
      # where source_location cannot tell the two apart.
      it 'reads the later of two definitions on the recorded line in the controller' do
        write_receiver('summary' => source('ReportsController', 24))

        expect(targets_for('ReportsController#summary')).to eq(%w[load_report SecondSummary])
      end

      it 'reads the later of two definitions on the recorded line in a prepended concern' do
        write_receiver('export' => source('ReplacedReport', 21))

        expect(targets_for('ReportsController#export')).to eq(%w[load_report SecondExport])
      end

      it 'reads the recorded owner’s definition when another owner defines the name later on that line' do
        write_receiver('preview' => source('ReportsController', 25))

        expect(targets_for('ReportsController#preview')).to eq(%w[load_report LocalPreview])
      end

      it 'keeps the local definition when it wins over an included concern' do
        write_receiver('show' => source('ReportsController', 5))

        expect(targets_for('ReportsController#show')).to eq(%w[load_report LocalShow])
      end

      it 'reads no body, not the shadowed local one, when no indexed unit holds the recorded body' do
        write_receiver('create' => source('ReplacedReport', 2, nil))

        expect(targets_for('ReportsController#create')).to eq(%w[load_report])
      end

      it 'reports the recorded body at its own file and line' do
        write_receiver('create' => source('ReplacedReport', 2))
        operations = described_class.new(graph: graph, extracted_dir: extracted_dir)
                                    .assemble('ReportsController#create').steps[0][:operations]

        expect(operations.last).to include(target: 'ReplacedCreate', line: 3, file: 'app/concerns/replacedreport.rb')
      end
    end

    it 'extracts route information from metadata' do
      write_unit('PostsController',
                 type: 'controller',
                 source_code: <<~RUBY,
                   class PostsController < ApplicationController
                     def create
                       render_created(post)
                     end
                   end
                 RUBY
                 metadata: {
                   'routes' => [
                     { 'action' => 'index', 'verb' => 'GET', 'path' => '/posts' },
                     { 'action' => 'create', 'verb' => 'POST', 'path' => '/posts' }
                   ]
                 })

      stub_graph_defaults

      assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
      flow = assembler.assemble('PostsController#create')

      expect(flow.route).to eq({ verb: 'POST', path: '/posts' })
    end

    describe 'realistic host-app controller shape (#103 follow-up)' do
      # ControllerExtractor writes metadata[:routes] as a Hash keyed by
      # action (one entry per action, values are Array<Hash>), not as
      # Array<Hash> with an :action key — see extractors/controller_extractor.rb.
      # The on-disk source_code is also prepended with a routes and
      # filters comment block. FlowAssembler needs to handle both shapes.

      let(:real_controller_source) do
        <<~RUBY
          # ╔═══════════════════════════════════════════════════════════════════════╗
          # ║ Routes                                                                 ║
          # ╚═══════════════════════════════════════════════════════════════════════╝
          #
          #   POST    /posts                                        → #create
          #
          class PostsController < ApplicationController
            def create
              Post.create!(post_params)
              NotifyJob.perform_later(post.id)
              render status: :created
            end

            private

            def post_params
              params.require(:post).permit(:title)
            end
          end
        RUBY
      end

      it 'extracts routes from the Hash-keyed-by-action shape the real extractor emits' do
        write_unit(
          'PostsController',
          type: 'controller',
          source_code: real_controller_source,
          metadata: {
            'routes' => {
              'create' => [{ 'verb' => 'POST', 'path' => '/posts', 'name' => 'posts' }]
            },
            'actions' => ['create']
          }
        )
        stub_graph_defaults

        flow = described_class.new(graph: graph, extracted_dir: extracted_dir)
                              .assemble('PostsController#create')

        expect(flow.route).to eq(verb: 'POST', path: '/posts')
      end

      it 'extracts operations from controller source with prepended route/filter comments' do
        write_unit(
          'PostsController',
          type: 'controller',
          source_code: real_controller_source,
          metadata: {
            'routes' => { 'create' => [{ 'verb' => 'POST', 'path' => '/posts' }] },
            'actions' => ['create']
          }
        )
        stub_graph_defaults

        flow = described_class.new(graph: graph, extracted_dir: extracted_dir)
                              .assemble('PostsController#create')

        operations = flow.steps.first[:operations]
        targets = operations.map { |op| [op[:type], op[:target], op[:method]] }
        expect(targets).to include([:call, 'Post', 'create!'])
        expect(targets).to include([:async, 'NotifyJob', 'perform_later'])
      end

      it 'returns nil route when the Hash has no entry for the method' do
        write_unit(
          'PostsController',
          type: 'controller',
          source_code: real_controller_source,
          metadata: { 'routes' => { 'create' => [{ 'verb' => 'POST', 'path' => '/posts' }] } }
        )
        stub_graph_defaults

        flow = described_class.new(graph: graph, extracted_dir: extracted_dir)
                              .assemble('PostsController#destroy')
        expect(flow.route).to be_nil
      end
    end

    it 'returns nil route when no route data exists' do
      write_unit('SomeService', type: 'service', source_code: <<~RUBY)
        class SomeService
          def call
            do_work
          end
        end
      RUBY

      stub_graph_defaults

      assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
      flow = assembler.assemble('SomeService')

      expect(flow.route).to be_nil
    end

    it 'handles missing unit files gracefully' do
      stub_graph_defaults

      assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
      flow = assembler.assemble('NonExistent#method')

      expect(flow.steps).to be_empty
    end

    it 'handles units with no source code' do
      write_unit('EmptyController', source_code: '')

      stub_graph_defaults

      assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
      flow = assembler.assemble('EmptyController#create')

      expect(flow.steps).to be_empty
    end

    describe 'target resolution' do
      it 'resolves targets via graph-wide node existence (tier 1)' do
        write_unit('PostsController', source_code: <<~RUBY)
          class PostsController < ApplicationController
            def create
              PostService.call(params)
            end
          end
        RUBY

        write_unit('PostService', type: 'service', source_code: <<~RUBY)
          class PostService
            def call
              do_work
            end
          end
        RUBY

        stub_graph_defaults
        # PostService is a known node in the graph (tier 1 succeeds)
        allow(graph).to receive(:node_exists?).with('PostService').and_return(true)

        assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
        flow = assembler.assemble('PostsController#create')

        expect(flow.steps.size).to eq(2)
        expect(flow.steps[1][:unit]).to eq('PostService')
      end

      it 'resolves targets via suffix match in the graph (tier 1 suffix)' do
        write_unit('PostsController', source_code: <<~RUBY)
          class PostsController < ApplicationController
            def create
              Update.call(params)
            end
          end
        RUBY

        write_unit('Order::Update', type: 'service', source_code: <<~RUBY)
          class Order::Update
            def call
              do_work
            end
          end
        RUBY

        stub_graph_defaults
        # Exact match misses, but suffix match finds a single Order::Update
        allow(graph).to receive(:find_all_by_suffix).with('Update').and_return(['Order::Update'])

        assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
        flow = assembler.assemble('PostsController#create')

        expect(flow.steps.size).to eq(2)
        expect(flow.steps[1][:unit]).to eq('Order::Update')
      end

      it 'resolves targets via disk fallback when not in graph (tier 2)' do
        write_unit('PostsController', source_code: <<~RUBY)
          class PostsController < ApplicationController
            def create
              PostService.call(params)
            end
          end
        RUBY

        write_unit('PostService', type: 'service', source_code: <<~RUBY)
          class PostService
            def call
              do_work
            end
          end
        RUBY

        # Tier 1 (graph) doesn't have PostService — falls through to disk
        stub_graph_defaults

        assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
        flow = assembler.assemble('PostsController#create')

        # Tier 3 finds the JSON on disk and expands
        expect(flow.steps.size).to eq(2)
        expect(flow.steps[1][:unit]).to eq('PostService')
      end

      it 'stops expansion when target is not found in any tier' do
        write_unit('PostsController', source_code: <<~RUBY)
          class PostsController < ApplicationController
            def create
              NonExistentService.call(params)
            end
          end
        RUBY

        stub_graph_defaults

        assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
        flow = assembler.assemble('PostsController#create')

        # Only the controller step — NonExistentService is nowhere
        expect(flow.steps.size).to eq(1)
        expect(flow.steps[0][:unit]).to eq('PostsController#create')
      end

      describe 'spec-only units are never callees' do
        before do
          write_unit('ShipmentsController', source_code: <<~RUBY)
            class ShipmentsController < ApplicationController
              def create
                shipment.dispatch!
                Ledger.post!(shipment)
              end
            end
          RUBY
          write_unit('shipment', type: 'factory', source_code: "factory :shipment do\n  carrier { 'post' }\nend\n")
          stub_graph_defaults
        end

        def callee_units
          described_class.new(graph: graph, extracted_dir: extracted_dir)
                         .assemble('ShipmentsController#create').steps.drop(1).map { |s| s[:unit] }
        end

        it 'does not resolve a lowercase receiver to the graph node of the same name' do
          allow(graph).to receive(:node_exists?).with('shipment').and_return(true)

          expect(callee_units).to be_empty
        end

        it 'does not resolve a lowercase receiver to a unit file on disk' do
          expect(callee_units).to be_empty
        end

        it 'does not resolve a constant receiver to a factory unit' do
          write_unit('Ledger', type: 'factory', source_code: "factory :Ledger do\n  total { 1 }\nend\n")
          allow(graph).to receive(:node_exists?).with('Ledger').and_return(true)

          expect(callee_units).to be_empty
        end

        it 'does not resolve a constant receiver to a test mapping unit' do
          write_unit('Ledger', type: 'test_mapping', source_code: "RSpec.describe Ledger do\nend\n")
          allow(graph).to receive(:node_exists?).with('Ledger').and_return(true)

          expect(callee_units).to be_empty
        end

        it 'still resolves a constant receiver to an application unit' do
          write_unit('Ledger', type: 'model', source_code: "class Ledger\n  def post!(x)\n    save!\n  end\nend\n")
          allow(graph).to receive(:node_exists?).with('Ledger').and_return(true)

          expect(callee_units).to eq(['Ledger'])
        end
      end
    end

    # verified P1: expand_operation discarded op[:method], so the callee
    # expanded with method_name nil and parsed its ENTIRE source — a call to
    # one method pulled in every other method's operations too.
    describe 'method-scoped expansion (verified P1)' do
      it 'traces only the called method, not the whole callee unit' do
        write_unit('PostsController', source_code: <<~RUBY)
          class PostsController < ApplicationController
            def create
              PostService.perform(params)
            end
          end
        RUBY

        write_unit('PostService', type: 'service', source_code: <<~RUBY)
          class PostService
            def perform
              Post.create!
            end

            def cleanup
              Cache.clear!
            end
          end
        RUBY

        stub_graph_defaults
        allow(graph).to receive(:node_exists?).with('PostService').and_return(true)

        assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
        flow = assembler.assemble('PostsController#create')

        callee_targets = flow.steps[1][:operations].map { |op| op[:target] }
        expect(callee_targets).to include('Post')
        expect(callee_targets).not_to include('Cache')
      end

      it 'yields no operations when the callee does not define the called method (F5)' do
        write_unit('PostsController', source_code: <<~RUBY)
          class PostsController < ApplicationController
            def create
              PostService.perform(params)
            end
          end
        RUBY

        # perform is not defined in source (inherited/dynamic). The whole-unit
        # fallback used to report cleanup's operations as perform's.
        write_unit('PostService', type: 'service', source_code: <<~RUBY)
          class PostService
            def cleanup
              Cache.clear!
            end
          end
        RUBY

        stub_graph_defaults
        allow(graph).to receive(:node_exists?).with('PostService').and_return(true)

        assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
        flow = assembler.assemble('PostsController#create')

        expect(flow.steps[1][:unit]).to eq('PostService')
        expect(flow.steps[1][:operations]).to eq([])
      end

      it 'extracts a class method\'s operations instead of the whole unit (F5)' do
        write_unit('PostsController', source_code: <<~RUBY)
          class PostsController < ApplicationController
            def create
              PostService.build(params)
            end
          end
        RUBY

        write_unit('PostService', type: 'service', source_code: <<~RUBY)
          class PostService
            def self.build(params)
              Audit.record(params)
            end

            def cleanup
              Cache.clear!
            end
          end
        RUBY

        stub_graph_defaults
        allow(graph).to receive(:node_exists?).with('PostService').and_return(true)

        assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
        flow = assembler.assemble('PostsController#create')

        callee_targets = flow.steps[1][:operations].map { |op| op[:target] }
        expect(callee_targets).to eq(['Audit'])
      end

      it 'prefers the instance method when a unit defines both def call and def self.call' do
        write_unit('PostsController', source_code: <<~RUBY)
          class PostsController < ApplicationController
            def create
              PostService.call(params)
            end
          end
        RUBY

        write_unit('PostService', type: 'service', source_code: <<~RUBY)
          class PostService
            def self.call(params)
              new(params).call
            end

            def call
              Post.create!
            end
          end
        RUBY

        stub_graph_defaults
        allow(graph).to receive(:node_exists?).with('PostService').and_return(true)

        assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
        flow = assembler.assemble('PostsController#create')

        expect(flow.steps[1][:operations].map { |op| op[:target] }).to eq(['Post'])
      end

      %w[perform_later perform_async perform_in perform_at].each do |enqueue|
        it "expands a job enqueued with #{enqueue} by the perform it runs" do
          write_unit('PostsController', source_code: <<~RUBY)
            class PostsController < ApplicationController
              def create
                NotifyJob.#{enqueue}(params)
              end
            end
          RUBY

          write_unit('NotifyJob', type: 'job', source_code: <<~RUBY)
            class NotifyJob
              def perform(params)
                Mailer.deliver(params)
              end

              def cleanup
                Cache.clear!
              end
            end
          RUBY

          stub_graph_defaults
          allow(graph).to receive(:node_exists?).with('NotifyJob').and_return(true)

          flow = described_class.new(graph: graph, extracted_dir: extracted_dir).assemble('PostsController#create')

          expect(flow.steps[0][:operations].first).to include(type: :async, method: enqueue)
          expect(flow.steps[1][:operations].map { |op| op[:target] }).to eq(['Mailer'])
        end
      end
    end

    # verified P1: find_node_by_suffix picks the first match in sorted order
    # when several namespaces share a short name — deterministic, but
    # arbitrary. The assembler must surface the ambiguity rather than
    # silently expanding whichever one won.
    describe 'ambiguous suffix resolution (verified P1)' do
      it 'marks the operation ambiguous instead of silently picking one candidate' do
        write_unit('PostsController', source_code: <<~RUBY)
          class PostsController < ApplicationController
            def create
              Update.call(params)
            end
          end
        RUBY

        stub_graph_defaults
        allow(graph).to receive(:find_all_by_suffix).with('Update').and_return(%w[Order::Update User::Update])

        assembler = described_class.new(graph: graph, extracted_dir: extracted_dir)
        flow = assembler.assemble('PostsController#create')

        # No expansion step was appended for either candidate — an ambiguous
        # target is not silently resolved.
        expect(flow.steps.size).to eq(1)
        expect(flow.steps.map { |s| s[:unit] }).not_to include('Order::Update', 'User::Update')

        op = flow.steps[0][:operations].find { |o| o[:target] == 'Update' }
        expect(op[:ambiguous_candidates]).to contain_exactly('Order::Update', 'User::Update')
      end
    end
  end

  # One FlowAssembler serves every controller and action of a precompute run.
  # Without memoization a unit reached from N controllers was globbed off
  # disk, JSON-parsed and AST-parsed N times over.
  describe 'operation lines' do
    let(:header) do
      <<~RUBY
        # ╔══════════════════════╗
        # ║ Routes               ║
        # ╚══════════════════════╝
        #   POST /shipments → #create
        #

      RUBY
    end

    def annotate(original, concern: nil)
      body = original
      if concern
        block = concern.lines.map { |l| "  # #{l.rstrip}" }.join("\n")
        banner = "\n# ┌── Included from: Concern\n#{block}\n# ── End\n"
        body = original.sub(/^(class .*\n)/) { "#{Regexp.last_match(1)}#{banner}" }
      end
      header + body
    end

    def write_annotated(identifier, original, type: 'controller', concern: nil, metadata: {})
      composite = annotate(original, concern: concern)
      map = Woods::SourceLineMap.build(original, composite)
      write_unit(identifier, type: type, source_code: composite,
                             metadata: metadata.merge('source_line_map' => map))
    end

    def all_ops(ops)
      ops.flat_map { |op| [op] + all_ops((op[:then_ops] || []) + (op[:else_ops] || []) + (op[:nested] || [])) }
    end

    def line_in(source, needle)
      source.lines.index { |l| l.include?(needle) } + 1
    end

    let(:controller) do
      <<~RUBY
        class ShipmentsController < ApplicationController
          include Trackable

          def create
            if params[:express]
              Courier.book!(params)
            else
              Ledger.post!(params)
            end
            redirect_to shipments_path
          end
        end
      RUBY
    end

    let(:concern) { "module Trackable\n  def track\n    Tracker.ping\n  end\nend\n" }

    before { stub_graph_defaults }

    it 'reports the original file line of every operation, nested ones included' do
      write_annotated('ShipmentsController', controller, concern: concern)

      ops = all_ops(described_class.new(graph: graph, extracted_dir: extracted_dir)
                                   .assemble('ShipmentsController#create').steps[0][:operations])

      expect(ops.to_h { |op| [op[:method] || op[:type], op[:line]] }).to include(
        conditional: line_in(controller, 'if params'),
        'book!' => line_in(controller, 'Courier.book!'),
        'post!' => line_in(controller, 'Ledger.post!'),
        response: line_in(controller, 'redirect_to')
      )
    end

    it 'names the file each operation was read from' do
      write_annotated('ShipmentsController', controller, concern: concern)

      ops = all_ops(described_class.new(graph: graph, extracted_dir: extracted_dir)
                                   .assemble('ShipmentsController#create').steps[0][:operations])

      expect(ops.map { |op| op[:file] }.uniq).to eq(['app/controllers/shipmentscontroller.rb'])
    end

    it 'reads lines and file from the unit that defines an action held elsewhere' do
      holder = <<~RUBY
        module Dispatching
          extend ActiveSupport::Concern

          def create
            Courier.book!(params)
          end
        end
      RUBY
      write_annotated('Dispatching', holder, type: 'concern')
      write_annotated('ShipmentsController', "class ShipmentsController < ApplicationController\nend\n",
                      metadata: { 'action_sources' => { 'create' => { 'defined_in' => 'Dispatching' } } })

      op = described_class.new(graph: graph, extracted_dir: extracted_dir)
                          .assemble('ShipmentsController#create').steps[0][:operations].first

      expect(op).to include(method: 'book!', line: line_in(holder, 'Courier.book!'),
                            file: 'app/concerns/dispatching.rb')
    end

    it 'translates the statement line of a call laid out over several lines' do
      original = <<~RUBY
        class ShipmentsController < ApplicationController
          def create
            Courier
              .book!(params)
          end
        end
      RUBY
      write_annotated('ShipmentsController', original)

      op = described_class.new(graph: graph, extracted_dir: extracted_dir)
                          .assemble('ShipmentsController#create').steps[0][:operations].first

      expect(op).to include(method: 'book!', line: 4, statement_line: 3)
    end

    it 'keeps the annotated line for a unit indexed without a map' do
      write_unit('ShipmentsController', source_code: controller)

      op = described_class.new(graph: graph, extracted_dir: extracted_dir)
                          .assemble('ShipmentsController#create').steps[0][:operations].last

      expect(op[:line]).to eq(line_in(controller, 'redirect_to'))
    end
  end

  describe 'per-instance memoization' do
    let(:assembler) { described_class.new(graph: graph, extracted_dir: extracted_dir) }

    def write_two_controllers_sharing_a_service
      %w[AController BController].each do |controller|
        write_unit(controller, metadata: { 'actions' => %w[index show] }, source_code: <<~RUBY)
          class #{controller} < ApplicationController
            def index
              SharedService.call(params)
            end

            def show
              SharedService.call(params)
            end
          end
        RUBY
      end

      write_unit('SharedService', type: 'service', source_code: <<~RUBY)
        class SharedService
          def call
            Post.where(id: id).first
          end
        end
      RUBY
    end

    it 'reads a unit from disk once however many flows reach it' do
      write_two_controllers_sharing_a_service
      stub_graph_defaults
      allow(graph).to receive(:node_exists?).with('SharedService').and_return(true)

      reads = Hash.new(0)
      allow(File).to receive(:open).and_wrap_original do |original, path, *args, **kwargs, &block|
        reads[File.basename(path.to_s)] += 1 if path.to_s.start_with?(extracted_dir)
        original.call(path, *args, **kwargs, &block)
      end

      %w[AController#index AController#show BController#index BController#show].each do |entry|
        assembler.assemble(entry)
      end

      shared = reads.find { |filename, _| filename.start_with?('SharedService') }
      expect(shared).not_to be_nil
      expect(shared.last).to eq(1)
    end

    it 'parses a unit\'s source once however many flows reach it' do
      write_two_controllers_sharing_a_service
      stub_graph_defaults
      allow(graph).to receive(:node_exists?).with('SharedService').and_return(true)

      parser = assembler.instance_variable_get(:@parser)
      parses = 0
      allow(parser).to receive(:parse).and_wrap_original do |original, source|
        parses += 1
        original.call(source)
      end

      %w[AController#index AController#show BController#index BController#show].each do |entry|
        assembler.assemble(entry)
      end

      # One whole-source parse per distinct unit: two controllers and the
      # service, whatever the number of actions traced through them.
      expect(parses).to eq(3)
    end

    it 'reuses the entry unit for the route rather than re-reading it' do
      write_unit('PostsController',
                 metadata: { 'routes' => { 'create' => [{ 'verb' => 'POST', 'path' => '/posts' }] } },
                 source_code: <<~RUBY)
                   class PostsController < ApplicationController
                     def create
                       head :created
                     end
                   end
                 RUBY
      stub_graph_defaults

      reads = Hash.new(0)
      allow(File).to receive(:open).and_wrap_original do |original, path, *args, **kwargs, &block|
        reads[File.basename(path.to_s)] += 1 if path.to_s.start_with?(extracted_dir)
        original.call(path, *args, **kwargs, &block)
      end

      flow = assembler.assemble('PostsController#create')

      expect(flow.route).to eq(verb: 'POST', path: '/posts')
      expect(reads.values.sum).to eq(1)
    end

    it 'bounds the unit cache so a long run cannot grow it without limit' do
      stub_graph_defaults
      cap = Woods::FlowAssembler::MEMO_LIMIT

      (cap + 5).times { |i| assembler.send(:load_unit, "Absent#{i}") }

      expect(assembler.instance_variable_get(:@unit_cache).size).to eq(cap)
    end
  end

  describe 'instance-call receivers (Const.new.method)' do
    def flow_for(controller_source, graph_nodes)
      write_unit('JobsController', source_code: controller_source)
      graph_nodes.each do |id, source|
        write_unit(id, source_code: source, type: 'service')
      end
      allow(graph).to receive(:node_exists?) { |name| graph_nodes.key?(name) }
      allow(graph).to receive(:find_all_by_suffix).and_return([])
      described_class.new(graph: graph, extracted_dir: extracted_dir).assemble('JobsController#create')
    end

    it 'expands a service reached through Const.new' do
      flow = flow_for(
        "class JobsController\n  def create\n    Runner.new.run(job)\n  end\nend\n",
        'Runner' => "class Runner\n  def run(job)\n    Gateway.charge(job)\n  end\nend\n"
      )

      expect(flow.steps.map { |s| s[:unit] }).to eq(['JobsController#create', 'Runner'])
      expect(flow.steps[1][:operations].map { |op| op[:method] }).to include('charge')
    end

    it 'expands a namespaced service reached through Ns::Const.new' do
      flow = flow_for(
        "class JobsController\n  def create\n    Billing::Runner.new.run(job)\n  end\nend\n",
        'Billing::Runner' => "class Billing::Runner\n  def run(job)\n    Gateway.charge(job)\n  end\nend\n"
      )

      expect(flow.steps.map { |s| s[:unit] }).to eq(['JobsController#create', 'Billing::Runner'])
    end

    it 'does not resolve a lowercase receiver ending in .new' do
      flow = flow_for(
        "class JobsController\n  def create\n    runner.new.run(job)\n  end\nend\n",
        'Runner' => "class Runner\n  def run(job)\n  end\nend\n"
      )

      expect(flow.steps.map { |s| s[:unit] }).to eq(['JobsController#create'])
    end
  end

  describe 'method-port visited and cycle tracking' do
    it 'expands distinct methods invoked on the same unit without dropping the second call' do
      write_unit('OrdersController', source_code: <<~RUBY)
        class OrdersController < ApplicationController
          def create
            OrderService.validate(params)
            OrderService.charge(params)
          end
        end
      RUBY

      write_unit('OrderService', type: 'service', source_code: <<~RUBY)
        class OrderService
          def self.validate(params)
            Validator.check(params)
          end

          def self.charge(params)
            Gateway.capture(params)
          end
        end
      RUBY

      stub_graph_defaults
      allow(graph).to receive(:node_exists?).with('OrderService').and_return(true)

      flow = described_class.new(graph: graph, extracted_dir: extracted_dir).assemble('OrdersController#create')
      service_steps = flow.steps.select { |step| step[:unit] == 'OrderService' }

      expect(service_steps.size).to eq(2)
      expect(service_steps.flat_map { |step| step[:operations].map { |op| op[:target] } }).to eq(%w[Validator Gateway])
    end

    it 'does not emit a false cycle when re-entering a unit through a different method' do
      write_unit('Order', type: 'model', source_code: <<~RUBY)
        class Order
          def publish
            AuditService.record(self)
          end

          def self.touch_audit
            Metrics.increment
          end
        end
      RUBY

      write_unit('AuditService', type: 'service', source_code: <<~RUBY)
        class AuditService
          def self.record(order)
            Order.touch_audit
          end
        end
      RUBY

      stub_graph_defaults
      allow(graph).to receive(:node_exists?).with('Order').and_return(true)
      allow(graph).to receive(:node_exists?).with('AuditService').and_return(true)

      flow = described_class.new(graph: graph, extracted_dir: extracted_dir).assemble('Order#publish')

      expect(flow.steps.map { |step| step[:type] }).not_to include('cycle')
      expect(flow.steps.last[:operations].map { |op| op[:target] }).to eq(['Metrics'])
    end

    it 'still detects a genuine cycle when re-entering the same unit and method' do
      write_unit('Order', type: 'model', source_code: <<~RUBY)
        class Order
          def publish
            AuditService.record(self)
          end
        end
      RUBY

      write_unit('AuditService', type: 'service', source_code: <<~RUBY)
        class AuditService
          def self.record(order)
            Order.publish
          end
        end
      RUBY

      stub_graph_defaults
      allow(graph).to receive(:node_exists?).with('Order').and_return(true)
      allow(graph).to receive(:node_exists?).with('AuditService').and_return(true)

      flow = described_class.new(graph: graph, extracted_dir: extracted_dir).assemble('Order#publish')

      expect(flow.steps.map { |step| step[:type] }).to include('cycle')
      expect(flow.steps.find { |step| step[:type] == 'cycle' }[:unit]).to eq('Order')
    end

    it 'keeps one step per callback registration when the same method runs on multiple hooks' do
      write_unit(
        'Post',
        type: 'model',
        metadata: {
          callbacks: [
            { type: 'before_create', filter: 'audit', conditions: {} },
            { type: 'after_create', filter: 'audit', conditions: {} }
          ]
        },
        source_code: <<~RUBY
          class Post < ApplicationRecord
            def audit
              AuditService.record(self)
            end
          end
        RUBY
      )

      write_unit('AuditService', type: 'service', source_code: <<~RUBY)
        class AuditService
          def self.record(post)
            Metrics.track(post)
          end
        end
      RUBY

      stub_graph_defaults
      allow(graph).to receive(:node_exists?).with('AuditService').and_return(true)

      flow = described_class.new(graph: graph, extracted_dir: extracted_dir).assemble('Post@create')

      expect(flow.steps.map { |step| step[:unit] }).to eq([
                                                            'Post@create',
                                                            'Post#audit',
                                                            'AuditService',
                                                            'Post#audit'
                                                          ])
    end

    it 'expands all registered callbacks on a model event even beyond MAX_METHODS_PER_UNIT' do
      callback_names = (1..35).map { |idx| "cb_#{idx}" }
      methods_source = callback_names.map { |name| "  def #{name}\n    Metrics.track(:#{name})\n  end" }.join("\n")

      write_unit(
        'Post',
        type: 'model',
        metadata: {
          callbacks: callback_names.map { |name| { type: 'before_create', filter: name, conditions: {} } }
        },
        source_code: "class Post < ApplicationRecord\n#{methods_source}\nend\n"
      )

      stub_graph_defaults

      flow = described_class.new(graph: graph, extracted_dir: extracted_dir).assemble('Post@create')

      expect(flow.steps.map { |step| step[:unit] }).to eq(
        ['Post@create'] + callback_names.map { |name| "Post##{name}" }
      )
    end
  end
end
