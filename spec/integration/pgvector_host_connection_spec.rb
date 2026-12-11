# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'

# The pgvector store against a real ActiveRecord connection. SQLite stands in
# for PostgreSQL: the store's own SQL fails on it, which is the failing call
# these examples need. The connection the host passed in keeps its
# transaction through that failure.
RSpec.describe 'pgvector store on a real ActiveRecord connection', :booted_app do
  around do |example|
    require 'active_record'
    require 'woods'
    require 'woods/storage/pgvector'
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
end
