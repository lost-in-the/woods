# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'woods/db/migrator'
require 'sqlite3'

RSpec.describe Woods::Db::Migrator do
  let(:db) { SQLite3::Database.new(':memory:') }

  subject(:migrator) { described_class.new(connection: db) }

  describe '#migrate!' do
    it 'creates woods_units table' do
      migrator.migrate!
      tables = db.execute("SELECT name FROM sqlite_master WHERE type='table'").flatten
      expect(tables).to include('woods_units')
    end

    it 'creates woods_edges table' do
      migrator.migrate!
      tables = db.execute("SELECT name FROM sqlite_master WHERE type='table'").flatten
      expect(tables).to include('woods_edges')
    end

    it 'creates woods_embeddings table' do
      migrator.migrate!
      tables = db.execute("SELECT name FROM sqlite_master WHERE type='table'").flatten
      expect(tables).to include('woods_embeddings')
    end

    it 'records applied versions' do
      migrator.migrate!
      expect(migrator.schema_version.applied_versions).to eq([1, 2, 3, 4, 5, 6, 7])
    end

    it 'is idempotent — skips already-applied migrations' do
      migrator.migrate!
      # Should not raise on second run
      migrator.migrate!
      expect(migrator.schema_version.applied_versions).to eq([1, 2, 3, 4, 5, 6, 7])
    end

    it 'returns list of newly applied version numbers' do
      result = migrator.migrate!
      expect(result).to eq([1, 2, 3, 4, 5, 6, 7])

      # Second run applies nothing
      result2 = migrator.migrate!
      expect(result2).to eq([])
    end

    it 'configures a default busy_timeout before migrating when unset, and preserves caller timeouts' do
      described_class.new(connection: db)
      expect(db.get_first_value('PRAGMA busy_timeout')).to eq(described_class::DEFAULT_BUSY_TIMEOUT_MS)

      custom_db = SQLite3::Database.new(':memory:')
      custom_db.busy_timeout = 250
      described_class.new(connection: custom_db)
      expect(custom_db.get_first_value('PRAGMA busy_timeout')).to eq(250)
    ensure
      custom_db&.close
    end

    it 'rolls back both schema DDL and ledger state when a migration fails mid-way' do
      allow(migrator.schema_version).to receive(:record_version).and_wrap_original do |original, version|
        raise SQLite3::IOException, 'simulated ledger failure' if version == 2

        original.call(version)
      end

      expect { migrator.migrate! }.to raise_error(SQLite3::IOException, 'simulated ledger failure')

      expect(migrator.schema_version.applied_versions).to eq([1])
      tables = db.execute("SELECT name FROM sqlite_master WHERE type='table'").flatten
      expect(tables).to include('woods_units')
      expect(tables).not_to include('woods_edges')

      allow(migrator.schema_version).to receive(:record_version).and_call_original
      expect(migrator.migrate!).to eq([2, 3, 4, 5, 6, 7])
    end

    it 'takes no write transaction when the database is already migrated' do
      migrator.migrate!
      allow(db).to receive(:transaction).and_call_original

      second = described_class.new(connection: db)
      expect(second.migrate!).to eq([])
      expect(db).not_to have_received(:transaction)
    end

    it 'warns about both ledgers without waiting for the writer lock on an already-migrated database' do
      Dir.mktmpdir('woods-migrator-dual-ledger') do |dir|
        path = File.join(dir, 'woods.sqlite3')
        writer = SQLite3::Database.new(path)
        reader = SQLite3::Database.new(path)
        reader.busy_timeout = 1
        described_class.new(connection: writer).migrate!
        writer.execute('CREATE TABLE codebase_index_schema_migrations (version INTEGER PRIMARY KEY)')

        writer.transaction(:immediate) do
          expect { expect(described_class.new(connection: reader).migrate!).to be_empty }
            .to output(/both codebase_index_schema_migrations and woods_schema_migrations exist/).to_stderr
        end
      ensure
        reader&.close
        writer&.close
      end
    end

    it 'does not report migrations another connection committed during a retry' do
      Dir.mktmpdir('woods-migrator-retry') do |dir|
        path = File.join(dir, 'woods.sqlite3')
        first = SQLite3::Database.new(path)
        second = SQLite3::Database.new(path)
        contender = described_class.new(connection: first)
        winner = described_class.new(connection: second)
        fail_commit = true
        allow(first).to receive(:commit).and_wrap_original do |commit|
          if fail_commit
            fail_commit = false
            raise SQLite3::BusyException, 'simulated busy commit'
          end

          commit.call
        end
        allow(first).to receive(:rollback).and_wrap_original do |rollback|
          rollback.call
          expect(winner.migrate!).to eq([1, 2, 3, 4, 5, 6, 7])
        end

        expect(contender.migrate!).to be_empty
        expect(contender.schema_version.applied_versions).to eq([1, 2, 3, 4, 5, 6, 7])
      ensure
        second&.close
        first&.close
      end
    end

    it 'serializes concurrent migrations across separate SQLite connections' do
      Dir.mktmpdir('woods-migrator-concurrency') do |dir|
        db_path = File.join(dir, 'woods.sqlite3')
        connections = 2.times.map do
          SQLite3::Database.new(db_path).tap { |conn| conn.results_as_hash = true }
        end
        ready = Queue.new
        start = Queue.new
        results = Queue.new
        errors = Queue.new

        threads = connections.map do |conn|
          Thread.new do
            ready << true
            start.pop
            results << described_class.new(connection: conn).migrate!
          rescue StandardError => e
            errors << e
          end
        end

        2.times { ready.pop }
        2.times { start << true }
        threads.each(&:join)

        expect(errors).to be_empty
        applied_sets = 2.times.map { results.pop }
        expect(applied_sets.flatten.sort).to eq([1, 2, 3, 4, 5, 6, 7])
        expect(described_class.new(connection: connections.first).schema_version.applied_versions)
          .to eq([1, 2, 3, 4, 5, 6, 7])
      ensure
        connections&.each(&:close)
      end
    end

    it 'serializes concurrent boots starting from a populated legacy migration ledger' do
      Dir.mktmpdir('woods-migrator-legacy-concurrency') do |dir|
        db_path = File.join(dir, 'woods.sqlite3')
        seed = SQLite3::Database.new(db_path)
        begin
          seed.execute(<<~SQL)
            CREATE TABLE codebase_index_schema_migrations (
              version INTEGER PRIMARY KEY NOT NULL,
              applied_at TEXT NOT NULL DEFAULT (datetime('now'))
            )
          SQL
          described_class::MIGRATIONS.first(5).each do |migration|
            migration.up(seed)
            seed.execute('INSERT INTO codebase_index_schema_migrations (version) VALUES (?)', [migration::VERSION])
          end
          %w[units edges embeddings snapshots snapshot_units].each do |suffix|
            seed.execute("ALTER TABLE woods_#{suffix} RENAME TO codebase_#{suffix}")
          end
        ensure
          seed.close
        end

        connections = 2.times.map do
          SQLite3::Database.new(db_path).tap { |conn| conn.results_as_hash = true }
        end
        ready = Queue.new
        start = Queue.new
        results = Queue.new
        errors = Queue.new

        threads = connections.map do |conn|
          Thread.new do
            ready << true
            start.pop
            results << described_class.new(connection: conn).migrate!
          rescue StandardError => e
            errors << e
          end
        end

        2.times { ready.pop }
        2.times { start << true }
        threads.each(&:join)

        expect(errors).to be_empty
        applied_sets = 2.times.map { results.pop }
        expect(applied_sets.flatten.sort).to eq([6, 7])
        expect(described_class.new(connection: connections.first).schema_version.applied_versions)
          .to eq([1, 2, 3, 4, 5, 6, 7])
        legacy = connections.first.execute(
          "SELECT name FROM sqlite_master WHERE type='table' AND name='codebase_index_schema_migrations'"
        )
        expect(legacy).to be_empty
      ensure
        connections&.each(&:close)
      end
    end

    it 'rolls back the owned transaction when COMMIT raises so a subsequent migrate! commits cleanly' do
      migrator
      allow(db).to receive(:commit).and_raise(SQLite3::BusyException, 'database is locked')

      expect { migrator.migrate! }.to raise_error(SQLite3::BusyException, 'database is locked')
      expect(db.transaction_active?).to be(false)
      expect(migrator.schema_version.applied_versions).to eq([])

      allow(db).to receive(:commit).and_call_original
      expect(migrator.migrate!).to eq([1, 2, 3, 4, 5, 6, 7])
      expect(db.transaction_active?).to be(false)
      expect(migrator.schema_version.applied_versions).to eq([1, 2, 3, 4, 5, 6, 7])
    end

    it 'preserves a caller-owned transaction on failure instead of rolling it back prematurely' do
      migrator
      allow(migrator.schema_version).to receive(:record_version).and_raise(SQLite3::IOException, 'caller tx fail')

      db.transaction(:immediate) do
        expect { migrator.migrate! }.to raise_error(SQLite3::IOException, 'caller tx fail')
        expect(db.transaction_active?).to be(true)
      end
    end
  end

  describe 'woods_units schema' do
    before { migrator.migrate! }

    it 'has expected columns' do
      columns = db.execute('PRAGMA table_info(woods_units)').map { |c| c[1] }
      expect(columns).to include(
        'id', 'unit_type', 'identifier', 'namespace',
        'file_path', 'source_code', 'source_hash', 'metadata'
      )
    end

    it 'enforces unique identifier' do
      insert_sql = <<~SQL.chomp
        INSERT INTO woods_units (unit_type, identifier, file_path)
        VALUES ('model', 'User', 'app/models/user.rb')
      SQL
      db.execute(insert_sql)
      expect do
        db.execute(insert_sql)
      end.to raise_error(SQLite3::ConstraintException)
    end
  end

  describe 'woods_edges schema' do
    before { migrator.migrate! }

    it 'has expected columns' do
      columns = db.execute('PRAGMA table_info(woods_edges)').map { |c| c[1] }
      expect(columns).to include('id', 'source_id', 'target_id', 'relationship', 'via')
    end
  end
end
