# frozen_string_literal: true

require_relative 'schema_version'
require_relative 'migrations/001_create_units'
require_relative 'migrations/002_create_edges'
require_relative 'migrations/003_create_embeddings'
require_relative 'migrations/004_create_snapshots'
require_relative 'migrations/005_create_snapshot_units'
require_relative 'migrations/006_rename_tables'
require_relative 'migrations/007_typed_snapshot_units'

module Woods
  module Db
    # Runs schema migrations against a database connection.
    #
    # Tracks applied migrations via {SchemaVersion} and only runs pending ones.
    # Migrations are defined as modules in `db/migrations/` with a VERSION
    # constant and a `.up(connection)` class method.
    #
    # @example
    #   db = SQLite3::Database.new('woods.db')
    #   migrator = Migrator.new(connection: db)
    #   migrator.migrate!  # => [1, 2, 3]
    #
    class Migrator
      # Default busy timeout (ms) applied before running schema DDL when the
      # caller has not already configured one on the SQLite connection.
      DEFAULT_BUSY_TIMEOUT_MS = 5_000

      # Attempts allowed for a contended migration lock, including the first.
      LOCK_ATTEMPTS = 3

      MIGRATIONS = [
        Migrations::CreateUnits,
        Migrations::CreateEdges,
        Migrations::CreateEmbeddings,
        Migrations::CreateSnapshots,
        Migrations::CreateSnapshotUnits,
        Migrations::RenameTables,
        Migrations::TypedSnapshotUnits
      ].freeze

      attr_reader :schema_version

      # @param connection [Object] Database connection supporting #execute
      def initialize(connection:)
        @connection = connection
        configure_connection!
        @schema_version = SchemaVersion.new(connection: connection)
        ensure_schema_version_table!
      end

      # Run all pending migrations.
      #
      # Each pending migration and its ledger entry commit atomically inside
      # one `BEGIN IMMEDIATE` transaction (re-checking applied versions under
      # the write lock so concurrent boots never replay a migration). When no
      # migrations are pending, no write transaction is opened.
      #
      # @return [Array<Integer>] Version numbers of newly applied migrations
      def migrate!
        return [] if pending_migrations.empty?

        applied = []
        MIGRATIONS.each do |migration|
          applied << migration::VERSION if apply_migration(migration)
        end
        applied
      end

      private

      # @return [Array<Module>] Pending migration modules
      def pending_migrations
        applied = @schema_version.applied_versions
        MIGRATIONS.reject { |m| applied.include?(m::VERSION) }
      end

      def apply_migration(migration)
        applied = false
        with_immediate_transaction do
          unless @schema_version.applied?(migration::VERSION)
            migration.up(@connection)
            @schema_version.record_version(migration::VERSION)
            applied = true
          end
        end
        applied
      end

      # Keep the read-only fast path for already-migrated databases, but take
      # an immediate write lock before creating or adopting a legacy ledger and
      # recheck under that lock so concurrent boots never race on renaming the
      # legacy table.
      def ensure_schema_version_table!
        return if with_lock_retry { @schema_version.ready? }

        with_immediate_transaction do
          @schema_version.ensure_table! unless @schema_version.ready?
        end
      end

      def with_immediate_transaction(&block)
        if !@connection.respond_to?(:transaction) || transaction_active?
          yield
        else
          with_lock_retry { run_owned_immediate_transaction(&block) }
        end
      end

      def run_owned_immediate_transaction(&block)
        @connection.transaction(:immediate, &block)
      rescue StandardError
        rollback_owned_transaction!
        raise
      end

      def rollback_owned_transaction!
        return unless transaction_active? && @connection.respond_to?(:rollback)

        @connection.rollback
      rescue StandardError
        nil
      end

      def configure_connection!
        if @connection.respond_to?(:busy_timeout=) && default_busy_timeout?
          @connection.busy_timeout = DEFAULT_BUSY_TIMEOUT_MS
        end
        @connection.extended_result_codes = true if @connection.respond_to?(:extended_result_codes=)
      end

      def default_busy_timeout?
        return true unless @connection.respond_to?(:get_first_value)

        @connection.get_first_value('PRAGMA busy_timeout').to_i <= 0
      rescue StandardError
        true
      end

      def transaction_active?
        @connection.respond_to?(:transaction_active?) && @connection.transaction_active?
      end

      def with_lock_retry
        attempt = 0
        begin
          attempt += 1
          yield
        rescue StandardError => e
          raise unless retryable_sqlite_busy?(e) && attempt < LOCK_ATTEMPTS

          sleep(0.05 * attempt)
          retry
        end
      end

      def retryable_sqlite_busy?(error)
        return false unless defined?(SQLite3::BusyException) && error.is_a?(SQLite3::BusyException)
        return false if transaction_active?

        true
      end
    end
  end
end
