# frozen_string_literal: true

require_relative '../index_file'
require_relative 'local_corpus_stats'
require_relative 'search_text'

require 'json'
require 'fileutils'
require 'time'

module Woods
  # Same conditional-define pattern used elsewhere in the gem so this
  # file can be required in isolation (e.g. by specs that bypass the
  # full lib/woods.rb load) without tripping NameError on the friendly
  # missing-sqlite3 raise below.
  class Error < StandardError; end unless defined?(Woods::Error)
  class ConfigurationError < Error; end unless defined?(Woods::ConfigurationError)

  module Storage
    # MetadataStore provides an interface for storing and querying unit metadata.
    #
    # All metadata store adapters must include the {Interface} module and implement
    # its methods. The {SQLite} adapter is provided for local persistence.
    #
    # @example Using the SQLite adapter
    #   store = Woods::Storage::MetadataStore::SQLite.new(database: ":memory:")
    #   store.store("User", { type: "model", file_path: "app/models/user.rb" })
    #   store.find("User")
    #
    module MetadataStore
      # Conservative whitelist for caller-supplied search field names —
      # mirrors the filter-key standard in {Woods::Storage::Pgvector#build_where}.
      # The SQLite adapter interpolates field names into a
      # `json_extract(data, '$.<field>')` JSON-path literal, so anything
      # outside this charset must be rejected before any SQL is built: a
      # crafted field name (quotes, parens, `--`) can otherwise break out of
      # the string literal and alter the query shape.
      SEARCH_FIELD_NAME = /\A[a-zA-Z_][a-zA-Z0-9_]*\z/

      # Interface that all metadata store adapters must implement.
      module Interface
        # Store or update metadata for a unit.
        #
        # @param id [String] Unique identifier for the unit
        # @param metadata [Hash] Metadata to store
        # @raise [NotImplementedError] if not implemented by adapter
        def store(id, metadata)
          raise NotImplementedError
        end

        # Find a unit by ID.
        #
        # @param id [String] The identifier to look up
        # @return [Hash, nil] The stored metadata, or nil if not found
        # @raise [NotImplementedError] if not implemented by adapter
        def find(id)
          raise NotImplementedError
        end

        # Find multiple units by IDs in a single query.
        #
        # Default implementation falls back to individual find calls.
        # Adapters should override for batch-optimized behavior.
        #
        # @param ids [Array<String>] The identifiers to look up
        # @return [Hash<String, Hash>] Map of id => metadata for found units
        def find_batch(ids)
          ids.each_with_object({}) do |id, result|
            data = find(id)
            result[id] = data if data
          end
        end

        # Find all units of a given type.
        #
        # @param type [String] The unit type to filter by
        # @return [Array<Hash>] Matching metadata records
        # @raise [NotImplementedError] if not implemented by adapter
        def find_by_type(type)
          raise NotImplementedError
        end

        # Search metadata by text query across specified fields.
        #
        # **Contract every adapter must honour** (pinned by the
        # `'hardened search'` shared examples in
        # spec/storage/metadata_store_spec.rb, which run against every
        # adapter — they were substitutable in name only until the semantics
        # were written down):
        #
        # - **Literal substring match**, including embedded NUL, not word or prefix match.
        # - **Case-insensitive.** InMemory used a case-sensitive
        #   `String#include?` while SQLite used `LIKE`, so the same query
        #   returned different results depending on the configured backend.
        #   Case-insensitive is both the search-like expectation and what the
        #   durable adapter already did. (SQLite's `lower` folds ASCII only, so
        #   non-ASCII case folding remains backend-specific — do not rely on
        #   it either way.)
        # - **`fields: nil` searches the whole record**, including keys, as
        #   serialized JSON. A query can therefore match a field *name*.
        # - **Field-scoped values use JSON spellings.** Strings are unquoted,
        #   objects/arrays use JSON text, Booleans use `true`/`false`, and
        #   numbers remain numeric text. Null and absent fields never match.
        # - **LIKE metacharacters are literal.** `%` and `_` in a query match
        #   themselves rather than acting as wildcards.
        # - Field names are validated against {SEARCH_FIELD_NAME} by every
        #   adapter, so a hostile name raises the same ArgumentError
        #   everywhere.
        # - **An empty `fields` list matches nothing.** Adapters return an
        #   empty result before querying their backing store.
        #
        # @param query [String] Text to search for
        # @param fields [Array<String>, nil] Specific fields to search (nil = all)
        # @return [Array<Hash>] Matching metadata records
        # @raise [NotImplementedError] if not implemented by adapter
        def search(query, fields: nil)
          raise NotImplementedError
        end

        # Every stored identity, including source-empty records without vectors.
        # Return internal typed keys unchanged; do not collapse same-name units
        # to their shared public identifier. Embedding reconciliation uses this
        # inventory independently of the optional snapshot #each_entry seam.
        #
        # Used by the evaluation harness's {Woods::Evaluation::BaselineRunner}
        # to build naive baselines (grep/random/file-level) to score the real
        # retrieval pipeline against. It called this on the configured store
        # while no adapter implemented it, so every baseline strategy raised
        # NoMethodError — invisible because the harness had no working entry
        # point either (#212).
        #
        # @return [Array<String>] All identifiers, order unspecified
        # @raise [NotImplementedError] if not implemented by adapter
        def all_identifiers
          raise NotImplementedError
        end

        # Run the block's writes as one unit where the backend can (N-ip-3).
        # The indexer wraps each embed batch in one, so SQLite pays one
        # journal commit per batch instead of one autocommit per record, and
        # a batch that fails after its records were stored rolls them back.
        # This default is a real implementation, not a raising stub: a
        # backend with nothing durable to protect simply yields.
        #
        # @yield the writes to group
        # @return [Object] the block's value
        def transaction
          yield
        end

        # Delete a unit by ID.
        #
        # @param id [String] The identifier to delete
        # @raise [NotImplementedError] if not implemented by adapter
        def delete(id)
          raise NotImplementedError
        end

        # A version that moves on every content change of this store, or nil
        # when the adapter tracks none (F6 step 2). A caller that derives
        # state from the whole store (the retriever's scope corpus) keeps it
        # while the version it was read at still stands; nil means "rebuild
        # every time", never "unchanged". This default is a real
        # implementation: a durable adapter shared between processes cannot
        # cheaply know whether another writer changed it.
        #
        # @return [Integer, nil]
        def snapshot_version
          nil
        end

        # Return the total number of stored units.
        #
        # @return [Integer] Total count
        # @raise [NotImplementedError] if not implemented by adapter
        def count
          raise NotImplementedError
        end

        private

        # Validate caller-supplied search field names against
        # {SEARCH_FIELD_NAME}, stringifying as it goes (symbol fields were
        # always accepted). Every adapter's {#search} must run its `fields:`
        # through this BEFORE touching its backing store, so a hostile field
        # name raises the same {ArgumentError} everywhere — including
        # adapters (InMemory) where the name is not an injection vector,
        # keeping the adapters substitutable.
        #
        # @param fields [Array<String, Symbol>, nil] Field names, or nil for "all fields"
        # @return [Array<String>, nil] Stringified field names, or nil if fields was nil
        # @raise [ArgumentError] if any field name fails the whitelist
        def validate_search_fields!(fields)
          return nil if fields.nil?

          fields.map do |field|
            field_s = field.to_s
            raise ArgumentError, "Invalid search field: #{field_s.inspect}" unless field_s.match?(SEARCH_FIELD_NAME)

            field_s
          end
        end
      end

      # Pure-Ruby metadata store backed by a hash. No external dependencies,
      # no persistence — vectors and metadata both live in the building
      # process and die with it. Suitable for hosts that don't bundle the
      # `sqlite3` gem (e.g., MySQL- or Postgres-only Rails apps), and for
      # short-lived processes that rebuild the index per run.
      #
      # @example
      #   store = InMemory.new
      #   store.store("User", { type: "model", namespace: "Admin" })
      #   store.find("User")  # => { "type" => "model", "namespace" => "Admin" }
      #
      class InMemory
        include Interface

        def initialize
          @data = {}
          @haystacks = {}
          @snapshot_version = 0
        end

        # @see Interface#snapshot_version
        #
        # Moves on every write that changes content: a changed {#store}, a
        # {#delete}, a {#bulk_load} or a {#clear!}. An unchanged re-store
        # (F18) leaves it alone, so an unchanged incremental embed keeps the
        # retriever's scope corpus as well as the records' timestamps.
        attr_reader :snapshot_version

        # @see Interface#store
        #
        # Same definition as the SQLite adapter (F18): `updated_at` is the
        # last content change, compared on the JSON text, so an unchanged
        # re-store keeps the record and its stamp.
        def store(id, metadata)
          text = JSON.generate(metadata)
          existing = @data[id]
          return existing if existing && JSON.generate(existing.except('updated_at')) == text

          @snapshot_version += 1
          @haystacks.delete(id)
          @data[id] = JSON.parse(text).merge('updated_at' => Time.now.iso8601)
        end

        # @see Interface#find
        def find(id)
          record = @data[id]
          return nil unless record

          record.except('updated_at')
        end

        # @see Interface#find_batch
        def find_batch(ids)
          ids.each_with_object({}) do |id, result|
            data = find(id)
            result[id] = data if data
          end
        end

        # @see Interface#find_by_type
        def find_by_type(type)
          target = type.to_s
          @data.each_with_object([]) do |(id, record), out|
            next unless record['type'].to_s == target

            out << record.except('updated_at').merge('id' => id)
          end
        end

        # @see Interface#search
        #
        # Matching is literal substring inclusion — `%` and `_` in the query
        # have no special meaning here or in the SQLite adapter.
        #
        # @raise [ArgumentError] if a field name fails {SEARCH_FIELD_NAME}
        def search(query, fields: nil)
          fields = validate_search_fields!(fields)
          return [] if fields == []

          # Case-insensitive, matching the SQLite adapter's `lower` (see the
          # contract note on {Interface#search}). This used to be a
          # case-sensitive `String#include?`, so the same query returned
          # different results depending on which backend a host had configured.
          needle = query.to_s.downcase
          @data.each_with_object([]) do |(id, record), out|
            next unless matches?(id, record, fields, needle)

            out << record.except('updated_at').merge('id' => id)
          end
        end

        # @see Interface#all_identifiers
        def all_identifiers
          @data.keys
        end

        # @see Interface#delete
        def delete(id)
          @snapshot_version += 1
          @haystacks.delete(id)
          @data.delete(id)
        end

        # @see Interface#count
        def count
          @data.size
        end

        # Local diagnostic capability; counts records, not embedded units.
        # @return [Hash] metadata entry counts, including source-empty records
        def local_corpus_stats(include_types: true)
          return { count: count, by_type: nil, untyped_count: nil } unless include_types

          LocalCorpusStats.from_types(@data.values.map { |record| record['type'] })
        end

        # Iterate over every stored entry, yielding +(id, metadata)+ pairs.
        #
        # Persistence seam for {Snapshotter::Metadata}. Yields the raw internal
        # hash (including +updated_at+) so the Snapshotter can reconstruct state
        # faithfully on load.
        #
        # @yield [id, metadata] id is a String; metadata is a Hash with string keys
        # @return [Enumerator] when no block given
        def each_entry(&block)
          return enum_for(:each_entry) unless block

          @data.each(&block)
        end

        # Hydrate the store from a pre-serialized dump.
        #
        # Dual of {#each_entry} — Snapshotter feeds the deserialized dump contents
        # through this method to restore the store in a new process.
        #
        # @param entries [Enumerable<Array(String, Hash)>] Pairs of +[id, metadata]+
        # @return [void]
        def bulk_load(entries)
          @snapshot_version += 1
          entries.each do |id, meta|
            @haystacks.delete(id)
            @data[id] = meta
          end
        end

        # Drop every stored entry. Used by the MCP +reload+ tool to pick up a
        # fresh embed run without restarting the process. Safe on an empty store.
        def clear!
          @snapshot_version += 1
          @data = {}
          @haystacks = {}
        end

        private

        # Match the SQLite adapter's contract regardless of how the caller
        # serialises the input hash.
        #
        # The SQLite path stores +JSON.generate(metadata)+ and reads it back
        # with +JSON.parse+, so every key *and value* comes back as JSON
        # types: symbols become strings, nested hashes are stringified all the
        # way down. Stringifying only the top-level keys left the two adapters
        # returning different values for the same input (STO-8), so the round
        # trip is performed here too rather than approximated.
        #
        # @param metadata [Hash]
        # @return [Hash] string-keyed, JSON-typed values
        def normalize(metadata)
          JSON.parse(JSON.generate(metadata))
        end

        # `updated_at` is excluded from the whole-record haystack: SQLite's
        # `data` column never carries it (it's a store-level column there,
        # not part of the JSON blob), so leaving it in here made a query
        # that only matched a timestamp (e.g. "2026-08") return every
        # record on InMemory and none on SQLite.
        def matches?(id, record, fields, needle)
          return record_haystack(id, record).include?(needle) unless fields

          fields.any? { |field| SearchText.field(record[field])&.downcase&.include?(needle) }
        end

        # The whole-record haystack, serialised and downcased once per stored
        # record (N-ip-2) instead of on every all-fields search; +store+,
        # +delete+, +bulk_load+ and +clear!+ drop the entry they replace.
        def record_haystack(id, record)
          @haystacks[id] ||= SearchText.record(record.except('updated_at'))
        end
      end

      # SQLite-backed metadata store using the JSON1 extension.
      #
      # Stores unit metadata as JSON in a single table with type indexing
      # for efficient filtering. Uses upsert semantics for store operations.
      #
      # @example
      #   store = SQLite.new(database: ":memory:")
      #   store.store("User", { type: "model", namespace: "Admin" })
      #   store.find("User")  # => { "type" => "model", "namespace" => "Admin" }
      #
      class SQLite # rubocop:disable Metrics/ClassLength
        include Interface

        # Attempts allowed for a contended write, including the first.
        # Mirrors {Woods::Temporal::SnapshotStore::LOCK_ATTEMPTS}.
        LOCK_ATTEMPTS = 3

        # SQLite extended error code SQLITE_BUSY_SNAPSHOT. Raised immediately in
        # WAL mode when a DEFERRED read transaction tries to upgrade to a write
        # after another connection committed. Retrying the statement in place
        # always fails again without honouring busy_timeout until the
        # transaction rolls back.
        SQLITE_BUSY_SNAPSHOT = 517

        # @param database [String, Pathname] Database file, or ":memory:" for an explicit in-memory store
        # @raise [Woods::IndexFile::Refused] when the database or a journal is a link or not a regular file
        def initialize(database:)
          begin
            require 'sqlite3'
          rescue LoadError
            raise Woods::ConfigurationError,
                  'metadata_store: :sqlite requires the sqlite3 gem in your Gemfile. ' \
                  "Add `gem 'sqlite3'` and re-bundle, or set " \
                  "`config.metadata_store = :in_memory` if you don't need cross-process persistence."
          end
          database = database.to_s
          refuse_unsafe_database!(database) unless database == ':memory:'
          @db = ::SQLite3::Database.new(database)
          @db.results_as_hash = true
          # SQLite's busy handler only helps when it is set. Two processes
          # sharing one metadata database (a long extraction while an MCP
          # server stores a checkpoint) used to raise SQLite3::BusyException
          # immediately on the second writer (O2). Same value as the twin
          # {Woods::Temporal::SnapshotStore}.
          @db.busy_timeout = 5_000
          @db.extended_result_codes = true if @db.respond_to?(:extended_result_codes=)
          create_table
        end

        # SQLite opens the database and its journals by name and writes to
        # them, so each must be a regular file or absent
        # ({Woods::IndexFile.regular_file?}). The directory holding them is
        # the index root (or one an operator chose), which may be a link.
        #
        # @raise [Woods::IndexFile::Refused]
        def refuse_unsafe_database!(database)
          path = File.expand_path(database)
          root, relative = Woods::IndexFile.host_index_path(Woods::IndexFile.configured_index_dir, path)
          if root
            parent_rel = File.dirname(relative)
            Woods::IndexFile.writable_directory(root, parent_rel, create: true) unless parent_rel == '.'
            ['', '-wal', '-shm', '-journal'].each do |suffix|
              Woods::IndexFile.regular_file?(root, "#{relative}#{suffix}", writable: true)
            end
          else
            directory = File.dirname(path)
            FileUtils.mkdir_p(directory)
            ['', '-wal', '-shm', '-journal'].each do |suffix|
              Woods::IndexFile.regular_file?(directory, "#{File.basename(path)}#{suffix}", writable: true)
            end
          end
        end
        private :refuse_unsafe_database!

        # @see Interface#store
        # @raise [ArgumentError] if +metadata+ carries no type key
        #
        # The type column backs {#find_by_type}, so an absent key used to
        # fall through +type.to_s+ and be stored as +""+ — fabricating a
        # type where none existed rather than surfacing the missing field
        # (L22). A present-but-blank type fabricates exactly the same empty
        # column, so it is refused on the same grounds (STO-9).
        def store(id, metadata)
          type = metadata[:type] || metadata['type']
          if type.nil? || type.to_s.strip.empty?
            raise ArgumentError, "metadata for #{id.inspect} has no usable type key (got #{type.inspect})"
          end

          data = JSON.generate(metadata)

          # The WHERE clause is the whole of F18: without it every re-store
          # rewrote the row and paid a journal write plus fsyncs, so an
          # unchanged incremental embed over N units cost N synchronous
          # writes for nothing. Equality is on the JSON text (a key-order-only
          # difference counts as a change), and `updated_at` is therefore the
          # last content change. The column's NUMERIC affinity cannot reach a
          # record: its text always starts with "{".
          with_lock_retry do
            @db.execute(<<~SQL, [id, type.to_s, data, Time.now.iso8601])
              INSERT INTO units (id, type, data, updated_at) VALUES (?, ?, ?, ?)
              ON CONFLICT(id) DO UPDATE SET
                type = excluded.type, data = excluded.data, updated_at = excluded.updated_at
              WHERE units.type IS NOT excluded.type OR units.data IS NOT excluded.data
            SQL
          end
        end

        # @see Interface#find
        def find(id)
          row = @db.get_first_row('SELECT data FROM units WHERE id = ?', [id])
          return nil unless row

          Woods::IndexFile.parse_json(row['data'], 'a metadata store row', expect: Hash)
        end

        # @see Interface#find_batch
        def find_batch(ids)
          return {} if ids.empty?

          placeholders = Array.new(ids.size, '?').join(', ')
          rows = @db.execute("SELECT id, data FROM units WHERE id IN (#{placeholders})", ids)
          rows.to_h do |row|
            [row['id'], Woods::IndexFile.parse_json(row['data'], 'a metadata store row', expect: Hash)]
          end
        end

        # @see Interface#find_by_type
        def find_by_type(type)
          rows = @db.execute('SELECT id, data FROM units WHERE type = ?', [type.to_s])
          rows.map { |row| parse_row(row) }
        end

        # @see Interface#search
        #
        # Field names are interpolated into a `json_extract` JSON-path
        # literal, so they are validated against {SEARCH_FIELD_NAME} first —
        # a crafted name could otherwise break out of the literal and alter
        # the SQL shape. instr and lower perform literal, ASCII-case-insensitive
        # substring matching without LIKE's truncation at embedded NUL bytes.
        # Wildcard characters need no escaping.
        #
        # @raise [ArgumentError] if a field name fails the whitelist
        def search(query, fields: nil)
          fields = validate_search_fields!(fields)
          return [] if fields == []

          needle = query.to_s
          if fields
            conditions = fields.map { "instr(lower(#{field_haystack_sql(_1)}), lower(?)) > 0" }.join(' OR ')
            params = Array.new(fields.size, needle)
            rows = @db.execute("SELECT id, data FROM units WHERE #{conditions}", params)
          else
            rows = @db.execute('SELECT id, data FROM units WHERE instr(lower(data), lower(?)) > 0', [needle])
          end

          rows.map { |row| parse_row(row) }
        end

        # @see Interface#all_identifiers
        def all_identifiers
          @db.execute('SELECT id FROM units').map { |row| row['id'] }
        end

        # @see Interface#delete
        def delete(id)
          with_lock_retry do
            @db.execute('DELETE FROM units WHERE id = ?', [id])
          end
        end

        # @see Interface#count
        def count
          @db.get_first_value('SELECT COUNT(*) FROM units')
        end

        # @see Interface#transaction
        #
        # One BEGIN IMMEDIATE / COMMIT around the block; a block that raises is
        # rolled back and its error re-raised. Acquiring RESERVED up front lets
        # busy_timeout serialize concurrent writers instead of triggering a
        # mid-transaction DEFERRED upgrade deadlock or SQLITE_BUSY_SNAPSHOT
        # (517). An already-open transaction is joined rather than nested
        # (SQLite has no nested BEGIN). Nothing in here is retried, since
        # caller-supplied blocks may carry non-idempotent side effects.
        def transaction(&block)
          return yield if @db.transaction_active?

          run_owned_immediate_transaction(&block)
        end

        # Reads only grouped type counts from the local SQLite database.
        # @return [Hash] metadata entry counts, independent of vector coverage
        def local_corpus_stats(include_types: true)
          return { count: count, by_type: nil, untyped_count: nil } unless include_types

          counts = @db.execute('SELECT type, COUNT(*) AS entry_count FROM units GROUP BY type')
                      .to_h { |row| [row['type'], row['entry_count']] }
          LocalCorpusStats.from_counts(counts)
        end

        private

        def run_owned_immediate_transaction(&block)
          @db.transaction(:immediate, &block)
        rescue StandardError
          rollback_owned_transaction!
          raise
        end

        # Bounded retry around a contended standalone write, mirroring
        # {Woods::Temporal::SnapshotStore#with_lock_retry}: SQLite skips the
        # busy handler when it detects a lock-order deadlock, so a write can
        # raise "database is locked" at once despite the busy timeout. A
        # short bounded retry lets the other writer finish.
        #
        # Retrying in place is never safe inside an active transaction or on
        # SQLITE_BUSY_SNAPSHOT (517): SQLite will keep failing immediately until
        # the enclosing transaction rolls back, so propagate immediately.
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
          return false unless sqlite_busy?(error)
          return false if @db.respond_to?(:transaction_active?) && @db.transaction_active?
          return false if sqlite_busy_snapshot?(error)

          true
        end

        def sqlite_busy?(error)
          defined?(SQLite3::BusyException) && error.is_a?(SQLite3::BusyException)
        end

        def sqlite_busy_snapshot?(error)
          error.respond_to?(:code) && error.code == SQLITE_BUSY_SNAPSHOT
        end

        def rollback_owned_transaction!
          return unless @db.respond_to?(:transaction_active?) && @db.transaction_active? && @db.respond_to?(:rollback)

          @db.rollback
        rescue StandardError
          nil
        end

        # JSON1 extracts Boolean scalars as integers; use their JSON type to
        # preserve true/false without conflating them with numeric 1/0.
        # Field names have already passed validate_search_fields!.
        def field_haystack_sql(field)
          path = "$.#{field}"
          "CASE json_type(data, '#{path}') " \
            "WHEN 'true' THEN 'true' WHEN 'false' THEN 'false' " \
            "ELSE json_extract(data, '#{path}') END"
        end

        # Parse a database row into a metadata hash with the id field injected.
        #
        # @param row [Hash] Database row with 'id' and 'data' keys
        # @return [Hash] Parsed metadata with 'id' key set
        def parse_row(row)
          parsed = Woods::IndexFile.parse_json(row['data'], 'a metadata store row', expect: Hash)
          parsed['id'] = row['id']
          parsed
        end

        # Create the units table if it doesn't exist.
        def create_table
          @db.execute(<<~SQL)
            CREATE TABLE IF NOT EXISTS units (
              id TEXT PRIMARY KEY,
              type TEXT,
              data JSON,
              updated_at TEXT
            )
          SQL
          @db.execute('CREATE INDEX IF NOT EXISTS idx_units_type ON units(type)')
        end
      end
    end
  end
end
