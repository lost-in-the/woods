# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'

# The pgvector store against a real ActiveRecord connection. SQLite stands in
# for PostgreSQL: the store's own SQL fails on it, which is the failing call
# these examples need. A connection the host passed in keeps its transaction
# through that failure; only a connection Woods opened is reconnected.
RSpec.describe 'pgvector store on a real ActiveRecord connection', :booted_app do
  around do |example|
    require 'active_record'
    require 'woods'
    require 'woods/storage/pgvector'
    require 'woods/mcp/config_resolver'
    Dir.mktmpdir('woods pgvector connection ') do |dir|
      @dir = dir
      ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: File.join(dir, 'host.sqlite3'))
      example.run
    ensure
      ActiveRecord::Base.connection_pool.disconnect!
    end
  end

  let(:connection) do
    pool = ActiveRecord::Base.connection_pool
    pool.respond_to?(:lease_connection) ? pool.lease_connection : pool.connection
  end
  let(:store) { Woods::Storage::VectorStore::Pgvector.new(connection: connection, dimensions: 3) }

  def notes = connection.select_values('SELECT body FROM notes ORDER BY rowid')

  before { connection.execute('CREATE TABLE notes (body TEXT)') }

  it 'leaves a host transaction intact around a failing call, so both of its writes commit' do
    connection.transaction do
      connection.execute("INSERT INTO notes VALUES ('before')")
      expect { store.search([1.0, 0.0, 0.0]) }.to raise_error(ActiveRecord::StatementInvalid)
      connection.execute("INSERT INTO notes VALUES ('after')")
    end

    expect(notes).to eq(%w[before after])
  end

  it 'reports the original error from ensure_schema!' do
    expect { store.ensure_schema! }.to raise_error(ActiveRecord::StatementInvalid, /EXTENSION/)
  end

  context 'with a connection Woods opened itself' do
    let(:store) do
      Woods::Storage::VectorStore::Pgvector.new(connection: connection, dimensions: 3, owns_connection: true)
    end

    it 'reconnects it after a failing call and keeps serving' do
      allow(connection).to receive(:reconnect!).and_call_original

      expect { store.search([1.0, 0.0, 0.0]) }.to raise_error(ActiveRecord::StatementInvalid)

      expect(connection).to have_received(:reconnect!).once
      expect(connection.select_value('SELECT 1')).to eq(1)
    end

    it 'reports the original error from ensure_schema! and reconnects only after its transaction' do
      allow(connection).to receive(:reconnect!).and_call_original

      expect { store.ensure_schema! }.to raise_error(ActiveRecord::StatementInvalid, /EXTENSION/)

      expect(connection).to have_received(:reconnect!).once
    end
  end

  it 'marks the connection the standalone server opens from WOODS_PG_URL as its own' do
    config = Woods::Configuration.new
    config.vector_store = :pgvector
    stored = Struct.new(:store_options).new({})
    artifact = Struct.new(:output_dir).new(Pathname(@dir))

    url = "sqlite3:#{File.join(@dir, 'served.sqlite3')}"
    allow(ActiveRecord::Base).to receive(:establish_connection).with(url).and_return(double(connection: connection))
    Woods::MCP::ConfigResolver.send(:restore_store_options, config, stored, artifact: artifact,
                                                                            env: { 'WOODS_PG_URL' => url })

    expect(config.vector_store_options).to include(connection: connection, owns_connection: true)
  end
end
