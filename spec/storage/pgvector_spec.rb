# frozen_string_literal: true

require 'spec_helper'
require 'woods/storage/vector_store'
require 'woods/storage/pgvector'
require 'timeout'

RSpec.describe Woods::Storage::VectorStore::Pgvector do
  let(:connection) { instance_double('ActiveRecord::ConnectionAdapters::AbstractAdapter') }
  let(:store) { described_class.new(connection: connection, dimensions: 3) }

  describe '#initialize' do
    it 'stores the connection and dimensions' do
      expect(store).to be_a(described_class)
    end
  end

  describe '#ensure_schema!' do
    it 'creates the extension, table, and index' do
      allow(connection).to receive(:execute)

      store.ensure_schema!

      expect(connection).to have_received(:execute).with(/CREATE EXTENSION IF NOT EXISTS vector/)
      expect(connection).to have_received(:execute).with(/CREATE TABLE IF NOT EXISTS woods_vectors/)
      expect(connection).to have_received(:execute).with(/CREATE INDEX IF NOT EXISTS/)
    end

    it 'creates a vector column with the correct dimensions' do
      allow(connection).to receive(:execute)

      store.ensure_schema!

      expect(connection).to have_received(:execute).with(/vector\(3\)/)
    end
  end

  describe '#store' do
    it 'upserts a vector with metadata' do
      allow(connection).to receive(:execute)
      allow(connection).to receive(:quote) { |v| "'#{v}'" }

      store.store('doc1', [0.1, 0.2, 0.3], { type: 'model' })

      expect(connection).to have_received(:execute).with(/INSERT INTO woods_vectors/)
      expect(connection).to have_received(:execute).with(/ON CONFLICT \(id\) DO UPDATE/)
    end

    it 'quotes values to prevent SQL injection' do
      allow(connection).to receive(:execute)
      allow(connection).to receive(:quote) { |v| "'#{v}'" }

      store.store('doc1', [0.1, 0.2, 0.3])

      expect(connection).to have_received(:quote).at_least(:once)
    end
  end

  describe '#store_batch' do
    before do
      allow(connection).to receive(:execute)
      allow(connection).to receive(:quote) { |v| "'#{v}'" }
    end

    it 'inserts multiple rows in a single SQL statement' do
      entries = [
        { id: 'doc1', vector: [0.1, 0.2, 0.3], metadata: { type: 'model' } },
        { id: 'doc2', vector: [0.4, 0.5, 0.6], metadata: { type: 'service' } }
      ]

      store.store_batch(entries)

      expect(connection).to have_received(:execute).once
      expect(connection).to have_received(:execute).with(/INSERT INTO woods_vectors/)
    end

    it 'includes all entries in the VALUES clause' do
      entries = [
        { id: 'a', vector: [1.0, 2.0, 3.0], metadata: {} },
        { id: 'b', vector: [4.0, 5.0, 6.0], metadata: {} },
        { id: 'c', vector: [7.0, 8.0, 9.0], metadata: {} }
      ]

      store.store_batch(entries)

      expect(connection).to have_received(:execute).with(/VALUES.*'a'.*'b'.*'c'/m)
    end

    it 'uses ON CONFLICT upsert' do
      entries = [{ id: 'doc1', vector: [0.1, 0.2, 0.3], metadata: {} }]

      store.store_batch(entries)

      expect(connection).to have_received(:execute).with(/ON CONFLICT \(id\) DO UPDATE/)
    end

    it 'does nothing for empty entries' do
      store.store_batch([])

      expect(connection).not_to have_received(:execute)
    end

    it 'validates vectors in the batch' do
      entries = [{ id: 'doc1', vector: [0.1, 'bad', 0.3], metadata: {} }]

      expect { store.store_batch(entries) }.to raise_error(ArgumentError, /not numeric/)
    end

    it 'defaults metadata to empty hash when not provided' do
      entries = [{ id: 'doc1', vector: [0.1, 0.2, 0.3] }]

      store.store_batch(entries)

      expect(connection).to have_received(:execute).with(/\{\}/)
    end
  end

  describe '#search' do
    let(:result_row) do
      { 'id' => 'doc1', 'distance' => 0.1, 'metadata' => '{"type":"model"}' }
    end

    before do
      allow(connection).to receive(:execute).and_return([result_row])
      allow(connection).to receive(:quote) { |v| "'#{v}'" }
    end

    it 'returns an array of SearchResult objects' do
      results = store.search([0.1, 0.2, 0.3], limit: 5)

      expect(results).to all(be_a(Woods::Storage::VectorStore::SearchResult))
    end

    it 'converts distance to similarity score' do
      results = store.search([0.1, 0.2, 0.3])

      expect(results.first.score).to be_within(0.001).of(0.9)
    end

    it 'parses metadata JSON' do
      results = store.search([0.1, 0.2, 0.3])

      expect(results.first.metadata).to eq({ 'type' => 'model' })
    end

    it 'respects the limit parameter' do
      store.search([0.1, 0.2, 0.3], limit: 5)

      expect(connection).to have_received(:execute).with(/LIMIT 5/)
    end

    it 'applies metadata filters' do
      store.search([0.1, 0.2, 0.3], filters: { type: 'model' })

      expect(connection).to have_received(:execute).with(/metadata->>'type' = 'model'/)
    end

    it 'translates an Array filter value into IN (...) membership (#108)' do
      store.search([0.1, 0.2, 0.3], filters: { type: %w[model service] })

      expect(connection).to have_received(:execute).with(/metadata->>'type' IN \('model', 'service'\)/)
    end

    it 'emits an always-false predicate for an empty Array filter' do
      store.search([0.1, 0.2, 0.3], filters: { type: [] })

      expect(connection).to have_received(:execute).with(/WHERE FALSE/)
    end

    it 'returns empty array when no results' do
      allow(connection).to receive(:execute).and_return([])

      results = store.search([0.1, 0.2, 0.3])

      expect(results).to be_empty
    end
  end

  describe '#delete' do
    it 'deletes by ID' do
      allow(connection).to receive(:execute)
      allow(connection).to receive(:quote) { |v| "'#{v}'" }

      store.delete('doc1')

      expect(connection).to have_received(:execute).with(/DELETE FROM woods_vectors WHERE id = /)
    end
  end

  describe '#delete_by_filter' do
    it 'deletes by metadata filter' do
      allow(connection).to receive(:execute)
      allow(connection).to receive(:quote) { |v| "'#{v}'" }

      store.delete_by_filter({ type: 'model' })

      expect(connection).to have_received(:execute)
        .with(/DELETE FROM woods_vectors WHERE metadata->>'type' = 'model'/)
    end

    it 'handles multiple filters' do
      allow(connection).to receive(:execute)
      allow(connection).to receive(:quote) { |v| "'#{v}'" }

      store.delete_by_filter({ type: 'model', app: 'main' })

      expect(connection).to have_received(:execute).with(/metadata->>'type' = 'model'/)
      expect(connection).to have_received(:execute).with(/metadata->>'app' = 'main'/)
    end
  end

  describe '#count' do
    it 'returns the number of stored vectors' do
      allow(connection).to receive(:execute).and_return([{ 'count' => 42 }])

      expect(store.count).to eq(42)
    end
  end

  describe 'Interface compliance' do
    it 'includes VectorStore::Interface' do
      expect(described_class.ancestors).to include(Woods::Storage::VectorStore::Interface)
    end
  end

  describe '#build_where security' do
    it 'rejects malicious filter keys' do
      allow(connection).to receive(:execute)
      allow(connection).to receive(:quote) { |v| "'#{v}'" }

      expect { store.search([0.1, 0.2, 0.3], filters: { "'; DROP TABLE users; --" => 'x' }) }
        .to raise_error(ArgumentError, /Invalid filter key/)
    end

    it 'accepts valid filter keys' do
      allow(connection).to receive(:execute).and_return([])
      allow(connection).to receive(:quote) { |v| "'#{v}'" }

      expect { store.search([0.1, 0.2, 0.3], filters: { type: 'model' }) }.not_to raise_error
    end

    it 'accepts filter keys with underscores and numbers' do
      allow(connection).to receive(:execute).and_return([])
      allow(connection).to receive(:quote) { |v| "'#{v}'" }

      expect { store.search([0.1, 0.2, 0.3], filters: { unit_type: 'model' }) }.not_to raise_error
    end
  end

  describe 'vector validation' do
    it 'rejects non-numeric vector elements on store' do
      allow(connection).to receive(:execute)
      allow(connection).to receive(:quote) { |v| "'#{v}'" }

      expect { store.store('doc1', [0.1, 'malicious', 0.3]) }
        .to raise_error(ArgumentError, /not numeric/)
    end

    it 'rejects non-numeric vector elements on search' do
      expect { store.search([0.1, nil, 0.3]) }
        .to raise_error(ArgumentError, /not numeric/)
    end

    it 'rejects NaN and Infinity on store' do
      allow(connection).to receive(:execute)
      allow(connection).to receive(:quote) { |v| "'#{v}'" }

      expect { store.store('doc1', [0.1, Float::NAN, 0.3]) }
        .to raise_error(ArgumentError, /not finite/)
      expect { store.store('doc1', [0.1, Float::INFINITY, 0.3]) }
        .to raise_error(ArgumentError, /not finite/)
    end

    it 'coerces vector elements to Float when building the literal so a Numeric subclass cannot smuggle SQL' do
      sneaky = Class.new(Numeric) do
        def to_s
          "', INJECTED, '"
        end

        def to_f
          0.5
        end

        def finite?
          true
        end
      end.new

      captured = nil
      allow(connection).to receive(:execute) do |sql|
        captured = sql
        []
      end
      allow(connection).to receive(:quote) { |v| "'#{v}'" }

      store.search([0.1, sneaky, 0.3])
      expect(captured).not_to include('INJECTED')
      expect(captured).to match(/\[0\.1,0\.5,0\.3\]/)
    end
  end

  describe '#build_where SQL construction (G-3)' do
    it 'passes the metadata key through connection.quote so future regex changes cannot reopen injection' do
      quoted_calls = []
      allow(connection).to receive(:execute).and_return([])
      allow(connection).to receive(:quote) do |v|
        quoted_calls << v
        "'#{v}'"
      end

      store.search([0.1, 0.2, 0.3], filters: { unit_type: 'model' })
      expect(quoted_calls).to include('unit_type')
      expect(quoted_calls).to include('model')
    end
  end

  # A statement and its result on the one shared connection belong to one
  # caller. A real PG connection shared by two threads hangs or hands one
  # caller the other's rows; this connection holds the first statement open
  # and records whether a second one enters while it is.
  describe 'searches from several threads' do
    let(:connection) do
      Class.new do
        attr_reader :entered

        def initialize
          @entered = Queue.new
          @release = Queue.new
        end

        def release! = @release << true
        def quote(value) = "'#{value}'"

        def execute(sql)
          @entered << sql
          @release.pop if sql.include?('[1.0,0.0,0.0]')
          [{ 'id' => sql.include?('[1.0,0.0,0.0]') ? 'Alpha' : 'Beta', 'distance' => 0.0, 'metadata' => '{}' }]
        end
      end.new
    end

    it 'keeps a second statement off the connection until the first has its result' do
      first = Thread.new { store.search([1.0, 0.0, 0.0], limit: 1).first.id }
      connection.entered.pop
      second = Thread.new { store.search([0.0, 1.0, 0.0], limit: 1).first.id }

      expect(second.join(0.3)).to be_nil
      expect(connection.entered).to be_empty

      connection.release!
      expect([first.join(5)&.value, second.join(5)&.value]).to eq(%w[Alpha Beta])
    end
  end

  # The connection is the host's: whatever left a call, Woods re-raises and
  # never reconnects it.
  describe 'a statement that did not return normally' do
    let(:connection) do
      Class.new do
        attr_reader :reconnects, :entered

        def initialize
          @reconnects = 0
          @entered = Queue.new
        end

        def quote(value) = "'#{value}'"
        def reconnect! = @reconnects += 1
        def transaction = yield

        def execute(sql)
          @entered << sql
          sleep if sql.include?('[1.0,0.0,0.0]')
          raise ArgumentError, 'statement failed' if sql.include?('[0.0,0.0,1.0]') || sql.include?('EXTENSION')

          [{ 'id' => 'Beta', 'distance' => 0.0, 'metadata' => '{}' }]
        end
      end.new
    end

    def held_search = store.search([1.0, 0.0, 0.0], limit: 1)

    def killed_search
      store
      caller = Thread.new { held_search }
      connection.entered.pop
      caller.kill
      expect(caller.join(5)).not_to be_nil
    end

    def interrupted_search
      store
      caller = Thread.new do
        held_search
      rescue Interrupt => e
        e
      end
      connection.entered.pop
      caller.raise(Interrupt)
      expect(caller.join(5)&.value).to be_a(Interrupt)
    end

    context 'on a connection the host passed in' do
      it 'never reconnects it, whatever left the call' do
        expect { Timeout.timeout(0.2) { held_search } }.to raise_error(Timeout::Error)
        killed_search
        interrupted_search
        expect { store.search([0.0, 0.0, 1.0], limit: 1) }.to raise_error(ArgumentError, 'statement failed')
        expect { store.ensure_schema! }.to raise_error(ArgumentError, 'statement failed')

        expect(connection.reconnects).to eq(0)
      end
    end
  end
end
