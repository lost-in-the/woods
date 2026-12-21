# frozen_string_literal: true

require 'spec_helper'
require 'woods/flow_document'

RSpec.describe Woods::FlowDocument do
  let(:steps) do
    [
      {
        unit: 'PostsController#create',
        type: 'controller',
        file_path: 'app/controllers/posts_controller.rb',
        operations: [
          { type: :call, target: 'PostService', method: 'call', line: 10 },
          { type: :async, target: 'NotifyWorker', method: 'perform_async', args_hint: ['post.id'], line: 12 },
          { type: :response, status_code: 201, render_method: 'render_created', line: 14 }
        ]
      },
      {
        unit: 'PostService',
        type: 'service',
        file_path: 'app/services/post_service.rb',
        operations: [
          { type: :transaction, receiver: 'Post', line: 5, nested: [
            { type: :call, target: 'Post', method: 'create!', line: 6 }
          ] }
        ]
      }
    ]
  end

  let(:route) { { verb: 'POST', path: '/posts' } }
  let(:generated_at) { '2026-02-13T10:00:00+00:00' }

  let(:doc) do
    described_class.new(
      entry_point: 'PostsController#create',
      route: route,
      max_depth: 5,
      steps: steps,
      generated_at: generated_at
    )
  end

  describe '#initialize' do
    it 'stores all attributes' do
      expect(doc.entry_point).to eq('PostsController#create')
      expect(doc.route).to eq(route)
      expect(doc.max_depth).to eq(5)
      expect(doc.steps).to eq(steps)
      expect(doc.generated_at).to eq(generated_at)
    end

    it 'defaults generated_at to current time' do
      doc = described_class.new(entry_point: 'Foo#bar')
      expect(doc.generated_at).to be_a(String)
    end

    it 'defaults max_depth to 5' do
      doc = described_class.new(entry_point: 'Foo#bar')
      expect(doc.max_depth).to eq(5)
    end
  end

  describe '#to_h' do
    it 'returns a JSON-serializable hash' do
      hash = doc.to_h

      expect(hash[:entry_point]).to eq('PostsController#create')
      expect(hash[:route]).to eq(route)
      expect(hash[:max_depth]).to eq(5)
      expect(hash[:generated_at]).to eq(generated_at)
      expect(hash[:steps]).to eq(steps)
    end

    it 'round-trips through JSON' do
      json = JSON.generate(doc.to_h)
      parsed = JSON.parse(json)

      expect(parsed['entry_point']).to eq('PostsController#create')
      expect(parsed['max_depth']).to eq(5)
      expect(parsed['steps'].size).to eq(2)
    end
  end

  describe '.from_h' do
    it 'reconstructs from symbol-keyed hash' do
      restored = described_class.from_h(doc.to_h)

      expect(restored.entry_point).to eq('PostsController#create')
      expect(restored.route).to eq(route)
      expect(restored.max_depth).to eq(5)
      expect(restored.generated_at).to eq(generated_at)
      expect(restored.steps).to eq(steps)
    end

    it 'reconstructs from string-keyed hash (JSON round-trip)' do
      json = JSON.generate(doc.to_h)
      parsed = JSON.parse(json)
      restored = described_class.from_h(parsed)

      expect(restored.entry_point).to eq('PostsController#create')
      expect(restored.max_depth).to eq(5)
      expect(restored.steps.size).to eq(2)
    end

    it 'handles missing optional fields' do
      restored = described_class.from_h({ entry_point: 'Foo' })

      expect(restored.entry_point).to eq('Foo')
      expect(restored.route).to be_nil
      expect(restored.max_depth).to eq(5)
      expect(restored.steps).to eq([])
    end
  end

  describe '#to_markdown' do
    it 'renders a model event callback row, naming one it could not expand (W-5)' do
      event = described_class.new(
        entry_point: 'Post@create', route: nil, max_depth: 3,
        steps: [{ unit: 'Post@create', type: 'model_event', file_path: 'app/models/post.rb', operations: [
          { type: :callback, callback: 'before_save', target: 'Post', method: 'set_slug', line: nil },
          { type: :callback, callback: 'after_commit', target: 'Post', method: 'Proc', line: nil,
            unexpanded: 'not defined in the unit' }
        ] }]
      )

      md = event.to_markdown
      expect(md).to include('| 1 | before_save | Post#set_slug |')
      expect(md).to include('| 2 | after_commit | Post#Proc (unexpanded: not defined in the unit) |')
    end

    it 'includes the route header' do
      md = doc.to_markdown
      expect(md).to include('## POST /posts')
      expect(md).to include('PostsController#create')
    end

    it 'includes step sections with unit names' do
      md = doc.to_markdown
      expect(md).to include('### 1. PostsController#create')
      expect(md).to include('### 2. PostService')
    end

    it 'includes file paths' do
      md = doc.to_markdown
      expect(md).to include('_app/controllers/posts_controller.rb_')
    end

    it 'includes the operations table' do
      md = doc.to_markdown
      expect(md).to include('| # | Operation | Target | Line |')
      expect(md).to include('PostService.call')
    end

    it 'names the file of an operation read from a file other than its step' do
      steps[0][:operations] << { type: :call, target: 'Courier', method: 'book!', line: 7,
                                 file: 'app/controllers/concerns/dispatching.rb' }

      expect(doc.to_markdown).to include('| Courier.book! | app/controllers/concerns/dispatching.rb:7 |')
    end

    it 'shows the bare line for an operation from the step file' do
      steps[0][:operations][0][:file] = 'app/controllers/posts_controller.rb'

      expect(doc.to_markdown).to include('| PostService.call | 10 |')
    end

    it 'renders async operations with args' do
      md = doc.to_markdown
      expect(md).to include('async')
      expect(md).to include('NotifyWorker.perform_async(post.id)')
    end

    it 'renders response operations with status code' do
      md = doc.to_markdown
      expect(md).to include('response')
      expect(md).to include('201')
      expect(md).to include('render_created')
    end

    it 'renders transaction operations with nested rows' do
      md = doc.to_markdown
      expect(md).to include('transaction')
      expect(md).to include('Post.transaction')
      expect(md).to include('Post.create!')
    end

    it 'renders with_lock transaction operations without relabeling them as transaction' do
      lock_doc = described_class.new(
        entry_point: 'FulfillmentService#call',
        steps: [{
          unit: 'FulfillmentService#call',
          type: 'service',
          file_path: 'app/services/fulfillment_service.rb',
          operations: [{
            type: :transaction,
            receiver: '@request',
            method: 'with_lock',
            line: 5,
            nested: [{ type: :call, target: 'Distribution', method: 'create!', line: 6 }]
          }]
        }]
      )

      md = lock_doc.to_markdown
      expect(md).to include('| 1 | transaction | @request.with_lock | 5 |')
      expect(md).not_to include('@request.transaction')
    end

    it 'renders without route when route is nil' do
      doc = described_class.new(entry_point: 'SomeService#call', steps: [])
      md = doc.to_markdown
      expect(md).to include('## SomeService#call')
      expect(md).not_to include('→')
    end

    it 'renders conditional operations' do
      steps_with_cond = [{
        unit: 'Foo',
        type: 'service',
        operations: [{
          type: :conditional,
          kind: 'if',
          condition: 'user.active?',
          line: 5,
          then_ops: [{ type: :call, target: 'User', method: 'activate', line: 6 }],
          else_ops: [{ type: :call, target: 'User', method: 'deactivate', line: 8 }]
        }]
      }]
      doc = described_class.new(entry_point: 'Foo', steps: steps_with_cond)
      md = doc.to_markdown
      expect(md).to include('if user.active?')
      expect(md).to include('User.activate')
      expect(md).to include('User.deactivate')
    end

    it 'keeps a multiline return expression with a pipe in one table cell' do
      steps = [{ unit: 'Builder#build', type: 'service', operations: [
        { type: :return, value: "flags |\r\n  MASK", line: 4 }
      ] }]
      doc = described_class.new(entry_point: 'Builder#build', steps: steps)

      expect(doc.to_markdown.lines.grep(/\| return \|/)).to eq(["| 1 | return | flags \\| MASK | 4 |\n"])
    end

    it 'retains backslashes before a pipe and leaves a bare return cell empty' do
      steps = [{ unit: 'Builder#build', type: 'service', operations: [
        { type: :return, value: 'flags \| MASK', line: 4 },
        { type: :return, line: 5 }
      ] }]
      rows = described_class.new(entry_point: 'Builder#build', steps: steps).to_markdown.lines.grep(/\| return \|/)

      expect(rows).to eq(["| 1 | return | flags #{'\\' * 3}| MASK | 4 |\n", "| 2 | return |  | 5 |\n"])
    end

    it 'renders unless conditionals with primary false-branch and explicit return rows' do
      steps_with_unless = [{
        unit: 'Cart::Builder#build',
        type: 'service',
        operations: [
          {
            type: :conditional,
            kind: 'if',
            condition: '@shipping.create_shipments',
            line: 3,
            then_ops: [{ type: :return, value: 'true', line: 3 }],
            else_ops: []
          },
          {
            type: :conditional,
            kind: 'unless',
            condition: 'cart.using_shipping_methods?',
            line: 4,
            then_ops: [{ type: :call, target: 'Pricer', method: 'call', line: 6 }],
            else_ops: [
              { type: :call, target: 'cart.shipments', method: 'destroy_all', line: 4 },
              { type: :return, value: 'cart.shipments.destroy_all', line: 4 }
            ]
          }
        ]
      }]
      doc = described_class.new(entry_point: 'Cart::Builder#build', steps: steps_with_unless)
      md = doc.to_markdown
      expect(md).to include('| 1 | if @shipping.create_shipments | | 3 |')
      expect(md).to include('| 1a.1 | return | true | 3 |')
      expect(md).to include('| 2 | unless cart.using_shipping_methods? | | 4 |')
      expect(md).to include('| 2a.1 | call | cart.shipments.destroy_all | 4 |')
      expect(md).to include('| 2a.2 | return | cart.shipments.destroy_all | 4 |')
      expect(md).to include('| 2b.1 | call | Pricer.call | 6 |')
    end
  end
end
