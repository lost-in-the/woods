# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'json'
require 'woods/session_tracer/session_flow_assembler'
require 'woods/session_tracer/file_store'
require 'woods/mcp/index_reader'
require 'woods/dependency_graph'

RSpec.describe Woods::SessionTracer::SessionFlowAssembler do
  let(:base_dir) { Dir.mktmpdir('session_assembler_store') }
  let(:index_dir) { Dir.mktmpdir('session_assembler_index') }
  let(:store) { Woods::SessionTracer::FileStore.new(base_dir: base_dir) }
  let(:graph) { Woods::DependencyGraph.new }

  after do
    FileUtils.remove_entry(base_dir)
    FileUtils.remove_entry(index_dir)
  end

  # Helper to write unit JSON into the index directory structure
  def write_index_unit(identifier, type:, source_code:, dependencies: [])
    type_dir = Woods::MCP::IndexReader::TYPE_TO_DIR[type]
    dir = File.join(index_dir, type_dir)
    FileUtils.mkdir_p(dir)

    data = {
      'type' => type,
      'identifier' => identifier,
      'file_path' => "app/#{type_dir}/#{identifier.gsub('::', '/').downcase}.rb",
      'source_code' => source_code,
      'metadata' => {},
      'dependencies' => dependencies.map { |d| { 'target' => d } }
    }

    base = identifier.gsub('::', '__').gsub(/[^a-zA-Z0-9_-]/, '_')
    digest = Digest::SHA256.hexdigest(identifier)[0, 8]
    filename = "#{base}_#{digest}.json"
    File.write(File.join(dir, filename), JSON.generate(data))
    data
  end

  # Helper to write _index.json files
  def write_index_files(units_by_type)
    units_by_type.each do |type, identifiers|
      type_dir = Woods::MCP::IndexReader::TYPE_TO_DIR[type]
      dir = File.join(index_dir, type_dir)
      FileUtils.mkdir_p(dir)

      index_data = identifiers.map { |id| { 'identifier' => id, 'chunk_count' => 1 } }
      File.write(File.join(dir, '_index.json'), JSON.generate(index_data))
    end
  end

  # Helper to write manifest.json
  def write_manifest(counts = {})
    File.write(
      File.join(index_dir, 'manifest.json'),
      JSON.generate({
                      'extracted_at' => '2026-02-13T10:00:00Z',
                      'counts' => counts,
                      'total_units' => counts.values.sum
                    })
    )
  end

  # Helper to write dependency graph
  def write_graph(graph)
    File.write(
      File.join(index_dir, 'dependency_graph.json'),
      JSON.generate(graph.to_h)
    )
  end

  # Helper to record a request to the store
  def record_request(session_id, controller:, action:, method: 'GET', path: '/', status: 200)
    store.record(session_id, {
                   'session_id' => session_id,
                   'timestamp' => Time.now.utc.iso8601,
                   'method' => method,
                   'path' => path,
                   'controller' => controller,
                   'action' => action,
                   'status' => status,
                   'duration_ms' => 42,
                   'format' => 'html'
                 })
  end

  # Set up a basic index with Orders and Posts
  # rubocop:disable-next Metrics/AbcSize, Metrics/MethodLength
  def setup_basic_index
    controller_src = "class OrdersController < ApplicationController\n  def index; end\n  def create; end\nend"
    write_index_unit('OrdersController', type: 'controller',
                                         source_code: controller_src,
                                         dependencies: %w[Order OrderPolicy])
    write_index_unit('Order', type: 'model',
                              source_code: "class Order < ApplicationRecord\n  belongs_to :user\nend",
                              dependencies: %w[User])
    write_index_unit('OrderPolicy', type: 'service',
                                    source_code: "class OrderPolicy\n  def allowed?; end\nend")
    write_index_unit('User', type: 'model',
                             source_code: "class User < ApplicationRecord\nend")
    write_index_unit('SyncOrderJob', type: 'job',
                                     source_code: "class SyncOrderJob < ApplicationJob\n  def perform; end\nend")

    write_index_files(
      'controller' => ['OrdersController'],
      'model' => %w[Order User],
      'service' => ['OrderPolicy'],
      'job' => ['SyncOrderJob']
    )
    write_manifest('controllers' => 1, 'models' => 2, 'services' => 1, 'jobs' => 1)

    # Register units in graph
    unit_struct = Struct.new(:identifier, :type, :file_path, :namespace, :dependencies, keyword_init: true)
    orders_deps = [{ target: 'Order' }, { target: 'OrderPolicy' }, { target: 'SyncOrderJob' }]
    graph.register(unit_struct.new(identifier: 'OrdersController', type: :controller, file_path: 'a', namespace: nil,
                                   dependencies: orders_deps))
    graph.register(unit_struct.new(identifier: 'Order', type: :model, file_path: 'b', namespace: nil,
                                   dependencies: [{ target: 'User' }]))
    graph.register(unit_struct.new(identifier: 'OrderPolicy', type: :service, file_path: 'c', namespace: nil,
                                   dependencies: []))
    graph.register(unit_struct.new(identifier: 'User', type: :model, file_path: 'd', namespace: nil, dependencies: []))
    graph.register(unit_struct.new(identifier: 'SyncOrderJob', type: :job, file_path: 'e', namespace: nil,
                                   dependencies: []))

    write_graph(graph)
  end

  describe '#assemble' do
    before { setup_basic_index }

    let(:reader) { Woods::MCP::IndexReader.new(index_dir) }
    let(:assembler) { described_class.new(store: store, reader: reader) }

    it 'produces a SessionFlowDocument' do
      record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')

      doc = assembler.assemble('sess1')

      expect(doc).to be_a(Woods::SessionTracer::SessionFlowDocument)
      expect(doc.session_id).to eq('sess1')
    end

    it 'builds timeline steps from requests' do
      record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')
      record_request('sess1', controller: 'OrdersController', action: 'create',
                              method: 'POST', path: '/orders', status: 302)

      doc = assembler.assemble('sess1')

      expect(doc.steps.size).to eq(2)
      expect(doc.steps[0][:action]).to eq('index')
      expect(doc.steps[1][:action]).to eq('create')
      expect(doc.steps[1][:status]).to eq(302)
    end

    it 'resolves controller units into context pool' do
      record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')

      doc = assembler.assemble('sess1')

      expect(doc.context_pool).to have_key('OrdersController')
      expect(doc.context_pool['OrdersController'][:type]).to eq('controller')
    end

    it 'deduplicates units across multiple requests' do
      record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')
      record_request('sess1', controller: 'OrdersController', action: 'create',
                              method: 'POST', path: '/orders')

      doc = assembler.assemble('sess1')

      # Controller should appear only once in context pool
      controller_entries = doc.context_pool.select { |_, v| v[:type] == 'controller' }
      expect(controller_entries.size).to eq(1)
    end

    it 'expands direct dependencies at depth 1' do
      record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')

      doc = assembler.assemble('sess1', depth: 1)

      expect(doc.context_pool).to have_key('Order')
      expect(doc.context_pool).to have_key('OrderPolicy')
    end

    it 'separates jobs as async side effects' do
      record_request('sess1', controller: 'OrdersController', action: 'create',
                              method: 'POST', path: '/orders')

      doc = assembler.assemble('sess1', depth: 1)

      job_effects = doc.side_effects.select { |e| e[:type] == :job }
      expect(job_effects.size).to eq(1)
      expect(job_effects[0][:identifier]).to eq('SyncOrderJob')
      expect(job_effects[0][:scope]).to eq(:controller)
      expect(doc.to_markdown).to include('controller-level dependency of OrdersController#create')
      expect(doc.to_context).to include('controller-level dependency of OrdersController#create')

      # Jobs should NOT be in context pool
      expect(doc.context_pool).not_to have_key('SyncOrderJob')
    end

    context 'when precomputed action flows exist on disk' do
      def write_flow(controller, action, steps:)
        flows_dir = File.join(index_dir, 'flows')
        FileUtils.mkdir_p(flows_dir)
        filename = Woods::FilenameUtils.flow_filename(controller, action)
        File.write(
          File.join(flows_dir, filename),
          JSON.generate(entry_point: "#{controller}##{action}", max_depth: 3, steps: steps)
        )
      end

      it 'scopes async side effects to jobs and mailers reached by that action flow' do
        write_flow('OrdersController', 'index', steps: [
                     { unit: 'OrdersController#index', type: 'controller', operations: [] }
                   ])
        write_flow('OrdersController', 'create', steps: [
                     { unit: 'OrdersController#create', type: 'controller',
                       operations: [{ type: 'async', target: 'SyncOrderJob', method: 'perform_later' }] },
                     { unit: 'SyncOrderJob#perform', type: 'job', operations: [] }
                   ])

        record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')
        record_request('sess1', controller: 'OrdersController', action: 'create',
                                method: 'POST', path: '/orders', status: 302)

        doc = assembler.assemble('sess1', depth: 1)

        expect(doc.steps[0][:side_effects]).to eq([])
        expect(doc.steps[1][:side_effects]).to eq(
          [{ type: :job, identifier: 'SyncOrderJob', trigger_step: 'OrdersController#create', scope: :action }]
        )
        expect(doc.side_effects).to eq(doc.steps[1][:side_effects])
        expect(doc.to_markdown).to include('possible side effect of OrdersController#create')
        expect(doc.to_context).to include('possible side effect of OrdersController#create')
        expect(doc.to_markdown).not_to include('triggered by OrdersController#create')
        expect(doc.to_context).not_to include('triggered by OrdersController#create')
        expect(doc.to_markdown).not_to include('OrdersController#index)')
      end

      it 'labels mutually exclusive conditional branches as possible side effects in markdown and context' do
        write_index_unit('OrderMailer', type: 'mailer',
                                        source_code: "class OrderMailer < ApplicationMailer\n  def failed; end\nend")
        write_index_files('mailer' => ['OrderMailer'])
        write_manifest('controllers' => 1, 'models' => 2, 'services' => 1, 'jobs' => 1, 'mailers' => 1)
        unit_struct = Struct.new(:identifier, :type, :file_path, :namespace, :dependencies, keyword_init: true)
        orders_deps = [{ target: 'Order' }, { target: 'OrderPolicy' }, { target: 'SyncOrderJob' },
                       { target: 'OrderMailer' }]
        graph.register(unit_struct.new(identifier: 'OrdersController', type: :controller, file_path: 'a',
                                       namespace: nil, dependencies: orders_deps))
        graph.register(unit_struct.new(identifier: 'OrderMailer', type: :mailer, file_path: 'f', namespace: nil,
                                       dependencies: []))
        write_graph(graph)
        write_flow('OrdersController', 'create', steps: [
                     {
                       unit: 'OrdersController#create',
                       type: 'controller',
                       operations: [
                         {
                           type: 'conditional',
                           kind: 'if',
                           condition: 'order.paid?',
                           then_ops: [{ type: 'async', target: 'SyncOrderJob', method: 'perform_later' }],
                           else_ops: [{ type: 'call', mailer_action: 'OrderMailer#failed' }]
                         }
                       ]
                     }
                   ])

        record_request('sess1', controller: 'OrdersController', action: 'create',
                                method: 'POST', path: '/orders', status: 302)

        doc = assembler.assemble('sess1', depth: 1)

        expect(doc.side_effects).to eq(
          [
            { type: :job, identifier: 'SyncOrderJob', trigger_step: 'OrdersController#create', scope: :action },
            { type: :mailer, identifier: 'OrderMailer', trigger_step: 'OrdersController#create', scope: :action }
          ]
        )
        expect(doc.to_markdown).to include(
          '- job: SyncOrderJob (possible side effect of OrdersController#create)',
          '- mailer: OrderMailer (possible side effect of OrdersController#create)'
        )
        expect(doc.to_context).to include(
          'SyncOrderJob (possible side effect of OrdersController#create, job)',
          'OrderMailer (possible side effect of OrdersController#create, mailer)'
        )
        expect(doc.to_markdown).not_to include('triggered by')
        expect(doc.to_context).not_to include('triggered by')
      end

      it 'degrades cleanly to controller-level attribution when a flow file is corrupt or mismatched' do
        flows_dir = File.join(index_dir, 'flows')
        FileUtils.mkdir_p(flows_dir)
        File.write(File.join(flows_dir, Woods::FilenameUtils.flow_filename('OrdersController', 'create')), '{broken')

        record_request('sess1', controller: 'OrdersController', action: 'create',
                                method: 'POST', path: '/orders')

        doc = assembler.assemble('sess1', depth: 1)

        expect(doc.side_effects).to eq(
          [{ type: :job, identifier: 'SyncOrderJob', trigger_step: 'OrdersController#create', scope: :controller }]
        )
      end

      it 'treats malformed steps or missing step unit as unusable while keeping valid empty flows authoritative' do
        write_flow('OrdersController', 'index', steps: [])
        write_flow('OrdersController', 'create', steps: [nil])
        write_flow('OrdersController', 'update', steps: [{ type: 'job', operations: [] }])
        write_flow('OrdersController', 'destroy', steps: [
                     { unit: 'OrdersController#destroy', type: 'controller', operations: [nil] }
                   ])

        record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')
        record_request('sess1', controller: 'OrdersController', action: 'create', method: 'POST', path: '/orders')
        record_request('sess1', controller: 'OrdersController', action: 'update', method: 'PATCH', path: '/orders/1')
        record_request('sess1', controller: 'OrdersController', action: 'destroy', method: 'DELETE', path: '/orders/1')

        doc = assembler.assemble('sess1', depth: 1)

        expect(doc.steps[0][:side_effects]).to eq([])
        expect(doc.steps[1][:side_effects]).to eq(
          [{ type: :job, identifier: 'SyncOrderJob', trigger_step: 'OrdersController#create', scope: :controller }]
        )
        expect(doc.steps[2][:side_effects]).to eq(
          [{ type: :job, identifier: 'SyncOrderJob', trigger_step: 'OrdersController#update', scope: :controller }]
        )
        expect(doc.steps[3][:side_effects]).to eq(
          [{ type: :job, identifier: 'SyncOrderJob', trigger_step: 'OrdersController#destroy', scope: :controller }]
        )
      end

      it 'falls back to controller dependencies when an async operation has no receiver evidence' do
        write_flow('OrdersController', 'create', steps: [
                     {
                       unit: 'OrdersController#create', type: 'controller',
                       operations: [{ type: 'async', method: 'perform_later' }]
                     }
                   ])
        record_request('sess1', controller: 'OrdersController', action: 'create', method: 'POST', path: '/orders')

        expect(assembler.assemble('sess1', depth: 1).side_effects).to eq(
          [{ type: :job, identifier: 'SyncOrderJob', trigger_step: 'OrdersController#create', scope: :controller }]
        )
      end

      [{ ambiguous_candidates: ['::'] }, { mailer_action: '#deliver_later' }].each do |invalid_evidence|
        it "falls back to controller dependencies when #{invalid_evidence.keys.first} is unusable" do
          operation = { type: 'async', target: 'SyncOrderJob', method: 'perform_later' }.merge(invalid_evidence)
          write_flow('OrdersController', 'create', steps: [
                       { unit: 'OrdersController#create', type: 'controller', operations: [operation] }
                     ])
          record_request('sess1', controller: 'OrdersController', action: 'create', method: 'POST', path: '/orders')

          expect(assembler.assemble('sess1', depth: 1).side_effects).to eq(
            [{ type: :job, identifier: 'SyncOrderJob', trigger_step: 'OrdersController#create', scope: :controller }]
          )
        end
      end

      it 'keeps ambiguous namespaced candidates as controller-level without guessing or admitting unrelated jobs' do
        write_index_unit('Billing::SyncOrderJob', type: 'job',
                                                  source_code: "class Billing::SyncOrderJob < ApplicationJob\nend")
        write_index_unit('Shipping::SyncOrderJob', type: 'job',
                                                   source_code: "class Shipping::SyncOrderJob < ApplicationJob\nend")
        write_index_unit('UnrelatedCleanupJob', type: 'job',
                                                source_code: "class UnrelatedCleanupJob < ApplicationJob\nend")
        write_index_files('job' => %w[SyncOrderJob Billing::SyncOrderJob Shipping::SyncOrderJob UnrelatedCleanupJob])
        write_manifest('controllers' => 1, 'models' => 2, 'services' => 1, 'jobs' => 4)

        unit_struct = Struct.new(:identifier, :type, :file_path, :namespace, :dependencies, keyword_init: true)
        orders_deps = [
          { target: 'Order' }, { target: 'OrderPolicy' },
          { target: 'Billing::SyncOrderJob' }, { target: 'Shipping::SyncOrderJob' },
          { target: 'UnrelatedCleanupJob' }
        ]
        graph.register(unit_struct.new(identifier: 'OrdersController', type: :controller, file_path: 'a',
                                       namespace: nil, dependencies: orders_deps))
        %w[Billing::SyncOrderJob Shipping::SyncOrderJob UnrelatedCleanupJob].each do |job_id|
          graph.register(unit_struct.new(identifier: job_id, type: :job, file_path: job_id,
                                         namespace: nil, dependencies: []))
        end
        write_graph(graph)

        write_flow('OrdersController', 'create', steps: [
                     {
                       unit: 'OrdersController#create',
                       type: 'controller',
                       operations: [
                         {
                           type: 'async',
                           target: 'SyncOrderJob',
                           method: 'perform_later',
                           ambiguous_candidates: %w[Billing::SyncOrderJob Shipping::SyncOrderJob]
                         }
                       ]
                     }
                   ])

        record_request('sess1', controller: 'OrdersController', action: 'create', method: 'POST', path: '/orders')

        doc = assembler.assemble('sess1', depth: 1)

        expect(doc.side_effects).to eq(
          [
            {
              type: :job, identifier: 'Billing::SyncOrderJob',
              trigger_step: 'OrdersController#create', scope: :controller
            },
            {
              type: :job, identifier: 'Shipping::SyncOrderJob',
              trigger_step: 'OrdersController#create', scope: :controller
            }
          ]
        )
        expect(doc.side_effects.map { |e| e[:identifier] }).not_to include('UnrelatedCleanupJob')
      end

      it 'falls back to controller scope for an unexpanded short async receiver matching a namespaced dependency' do
        write_index_unit('Billing::SyncOrderJob', type: 'job',
                                                  source_code: "class Billing::SyncOrderJob < ApplicationJob\nend")
        write_index_unit('UnrelatedCleanupJob', type: 'job',
                                                source_code: "class UnrelatedCleanupJob < ApplicationJob\nend")
        write_index_files('job' => %w[SyncOrderJob Billing::SyncOrderJob UnrelatedCleanupJob])
        write_manifest('controllers' => 1, 'models' => 2, 'services' => 1, 'jobs' => 3)

        unit_struct = Struct.new(:identifier, :type, :file_path, :namespace, :dependencies, keyword_init: true)
        orders_deps = [
          { target: 'Order' }, { target: 'Billing::SyncOrderJob' }, { target: 'UnrelatedCleanupJob' }
        ]
        graph.register(unit_struct.new(identifier: 'OrdersController', type: :controller, file_path: 'a',
                                       namespace: nil, dependencies: orders_deps))
        %w[Billing::SyncOrderJob UnrelatedCleanupJob].each do |job_id|
          graph.register(unit_struct.new(identifier: job_id, type: :job, file_path: job_id,
                                         namespace: nil, dependencies: []))
        end
        write_graph(graph)

        write_flow('OrdersController', 'create', steps: [
                     {
                       unit: 'OrdersController#create',
                       type: 'controller',
                       operations: [{ type: 'async', target: 'SyncOrderJob', method: 'perform_later' }]
                     }
                   ])

        record_request('sess1', controller: 'OrdersController', action: 'create', method: 'POST', path: '/orders')

        doc = assembler.assemble('sess1', depth: 1)

        expect(doc.side_effects).to eq(
          [
            {
              type: :job, identifier: 'Billing::SyncOrderJob',
              trigger_step: 'OrdersController#create', scope: :controller
            }
          ]
        )
      end
    end

    it 'builds a dependency map' do
      record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')

      doc = assembler.assemble('sess1', depth: 1)

      expect(doc.dependency_map).to have_key('OrdersController')
      expect(doc.dependency_map['OrdersController']).to include('Order')
    end

    it 'returns metadata-only at depth 0' do
      record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')

      doc = assembler.assemble('sess1', depth: 0)

      expect(doc.steps.size).to eq(1)
      expect(doc.context_pool).to be_empty
      expect(doc.side_effects).to be_empty
    end

    it 'expands transitive dependencies at depth 2' do
      record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')

      doc = assembler.assemble('sess1', depth: 2)

      # Order depends on User, should be expanded at depth 2
      expect(doc.context_pool).to have_key('User')
    end

    it 'returns empty document for unknown session' do
      doc = assembler.assemble('nonexistent')

      expect(doc.steps).to be_empty
      expect(doc.context_pool).to be_empty
    end

    it 'handles requests for controllers not in the index' do
      record_request('sess1', controller: 'UnknownController', action: 'index', path: '/unknown')

      doc = assembler.assemble('sess1')

      expect(doc.steps.size).to eq(1)
      expect(doc.context_pool).to be_empty
    end

    it 'estimates token count' do
      record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')

      doc = assembler.assemble('sess1', depth: 1)

      expect(doc.token_count).to be > 0
    end

    describe 'token budget' do
      it 'truncates source when over budget' do
        record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')

        # Very small budget
        doc = assembler.assemble('sess1', budget: 50, depth: 1)

        truncated = doc.context_pool.values.select { |u| u[:source_code]&.start_with?('# source truncated') }
        expect(truncated).not_to be_empty
      end

      it 'does not truncate when under budget' do
        record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')

        doc = assembler.assemble('sess1', budget: 100_000, depth: 1)

        truncated = doc.context_pool.values.select { |u| u[:source_code]&.start_with?('# source truncated') }
        expect(truncated).to be_empty
      end

      it 'measures the budget against the rendered document' do
        record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')

        doc = assembler.assemble('sess1', budget: 100_000, depth: 1)

        expect(doc.token_count).to eq(Woods::TokenUtils.estimate_tokens(doc.to_context))
      end

      it 'flags a document whose fully-truncated rendering still exceeds the budget' do
        record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')

        over = assembler.assemble('sess1', budget: 10, depth: 1)
        under = assembler.assemble('sess1', budget: 100_000, depth: 1)

        expect(over.budget_exceeded?).to be(true)
        expect(over.token_count).to be > 10
        expect(under.budget_exceeded?).to be(false)
      end

      it 'round-trips the budget_exceeded flag through to_h and from_h' do
        record_request('sess1', controller: 'OrdersController', action: 'index', path: '/orders')

        doc = assembler.assemble('sess1', budget: 10, depth: 1)
        reloaded = Woods::SessionTracer::SessionFlowDocument.from_h(doc.to_h)

        expect(reloaded.budget_exceeded?).to be(true)
      end
    end

    describe 'output formats' do
      before do
        record_request('sess1', controller: 'OrdersController', action: 'create',
                                method: 'POST', path: '/orders', status: 302)
      end

      it 'produces valid markdown' do
        doc = assembler.assemble('sess1', depth: 1)
        md = doc.to_markdown

        expect(md).to include('## Session: sess1')
        expect(md).to include('POST /orders')
        expect(md).to include('OrdersController')
      end

      it 'produces valid XML context' do
        doc = assembler.assemble('sess1', depth: 1)
        xml = doc.to_context

        expect(xml).to include('<session_context')
        expect(xml).to include('<session_timeline>')
        expect(xml).to include('<unit identifier="OrdersController"')
        expect(xml).to include('</session_context>')
      end

      it 'round-trips through JSON serialization' do
        doc = assembler.assemble('sess1', depth: 1)
        json = JSON.generate(doc.to_h)
        restored = Woods::SessionTracer::SessionFlowDocument.from_h(JSON.parse(json))

        expect(restored.session_id).to eq('sess1')
        expect(restored.steps.size).to eq(1)
      end
    end
  end
end
