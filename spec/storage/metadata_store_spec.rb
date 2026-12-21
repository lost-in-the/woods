# frozen_string_literal: true

require 'spec_helper'
require 'woods/storage/metadata_store'
require 'woods/storage_identity'

RSpec.describe Woods::Storage::MetadataStore do
  shared_examples 'identity inventory' do
    it 'enumerates exact typed storage keys, including records without source or vectors' do
      factory = Woods::StorageIdentity.key('reports', 'factory')
      view = Woods::StorageIdentity.key('reports', 'database_view')
      store.store(factory, type: 'factory', identifier: 'reports', source_code: '')
      store.store(view, type: 'database_view', identifier: 'reports', source_code: 'SELECT report')

      expect(store.all_identifiers).to contain_exactly(factory, view)
      store.delete(factory)
      expect(store.all_identifiers).to eq([view])
    end
  end

  # The #search contract every adapter must honour — see the doc comment on
  # MetadataStore::Interface#search. Builder swaps these adapters freely, so a
  # behavioural difference means the same query returns different results
  # depending on which backend a host configured.
  #
  # B-097 / #209 covered field-name validation and LIKE metacharacters.
  # #218 / B-105 closed the remaining divergence: InMemory was case-sensitive
  # (String#include?) while SQLite was ASCII case-insensitive (LIKE). Both are
  # case-insensitive now, and the whole contract is pinned here rather than
  # documented as a known difference.
  shared_examples 'hardened search' do
    describe 'search hardening (B-097 / #209)' do
      before do
        store.store('Coupon', { type: 'model', description: '50% off promo' })
        store.store('FiftyOff', { type: 'model', description: '50 dollars off promo' })
        store.store('Snake', { type: 'model', description: 'user_name column' })
        store.store('NotSnake', { type: 'model', description: 'userXname column' })
      end

      it 'raises ArgumentError for a field name that breaks out of a JSON-path literal' do
        expect { store.search('x', fields: ["description') OR 1=1 --"]) }
          .to raise_error(ArgumentError, /Invalid search field/)
      end

      it 'raises ArgumentError for a field name containing a quote' do
        expect { store.search('x', fields: ["desc'ription"]) }
          .to raise_error(ArgumentError, /Invalid search field/)
      end

      it 'raises ArgumentError for a field name starting with a digit' do
        expect { store.search('x', fields: %w[1description]) }
          .to raise_error(ArgumentError, /Invalid search field/)
      end

      it 'still accepts symbol field names' do
        ids = store.search('user_name', fields: [:description]).map { |r| r['id'] }
        expect(ids).to eq(['Snake'])
      end

      it 'treats % in the query as a literal, not a wildcard' do
        ids = store.search('50% off', fields: ['description']).map { |r| r['id'] }
        expect(ids).to eq(['Coupon']) # pre-fix, LIKE '%50% off%' also matched FiftyOff
      end

      it 'treats _ in the query as a literal, not a single-character wildcard' do
        ids = store.search('user_name', fields: ['description']).map { |r| r['id'] }
        expect(ids).to eq(['Snake']) # pre-fix, LIKE '%user_name%' also matched NotSnake
      end

      it 'treats metacharacters literally on the all-fields path too' do
        ids = store.search('user_name').map { |r| r['id'] }
        expect(ids).to eq(['Snake'])
      end
    end

    describe 'literal NUL search (#355)' do
      before do
        store.store('WithNul', { type: 'model', description: "prefix\0SUFFIX" })
        store.store('Plain', { type: 'model', description: 'unrelated' })
      end

      it 'matches a NUL query only when the field contains NUL' do
        expect(store.search("\0", fields: ['description']).map { |r| r['id'] }).to eq(['WithNul'])
      end

      it 'matches case-insensitively after a stored NUL' do
        expect(store.search('suffix', fields: ['description']).map { |r| r['id'] }).to eq(['WithNul'])
      end

      it 'matches a substring spanning a NUL' do
        expect(store.search("fix\0su", fields: ['description']).map { |r| r['id'] }).to eq(['WithNul'])
      end

      it 'does not ignore a query suffix after NUL' do
        expect(store.search("prefix\0missing", fields: ['description'])).to be_empty
      end

      it 'preserves ordinary matches and nonmatches' do
        expect(store.search('related', fields: ['description']).map { |r| r['id'] }).to eq(['Plain'])
        expect(store.search('missing', fields: ['description'])).to be_empty
      end

      it 'searches the escaped JSON representation on the all-fields path' do
        expect(store.search("\0")).to be_empty
        expect(store.search('\\u0000').map { |r| r['id'] }).to eq(['WithNul'])
      end
    end

    describe 'search semantics (#218 / B-105)' do
      before do
        store.store('Invoice', { type: 'model', description: 'Handles Billing And Payments' })
      end

      it 'matches case-insensitively when the query is lowercase' do
        ids = store.search('billing', fields: ['description']).map { |r| r['id'] }
        expect(ids).to eq(['Invoice'])
      end

      it 'matches case-insensitively when the stored value differs in case' do
        ids = store.search('HANDLES', fields: ['description']).map { |r| r['id'] }
        expect(ids).to eq(['Invoice'])
      end

      it 'matches case-insensitively on the all-fields path' do
        ids = store.search('bILLing').map { |r| r['id'] }
        expect(ids).to eq(['Invoice'])
      end

      it 'matches a substring rather than requiring a whole word' do
        ids = store.search('ayment', fields: ['description']).map { |r| r['id'] }
        expect(ids).to eq(['Invoice'])
      end

      # fields: nil serializes the record, so keys are part of the haystack.
      it 'can match a field name on the all-fields path' do
        ids = store.search('description').map { |r| r['id'] }
        expect(ids).to eq(['Invoice'])
      end

      it 'returns nothing when the query matches no record' do
        expect(store.search('nonexistent-token', fields: ['description'])).to be_empty
      end

      it 'returns nothing when the caller supplies no searchable fields' do
        expect(store.search('billing', fields: [])).to be_empty
      end

      # `updated_at` is a store-managed timestamp, not caller-supplied data —
      # SQLite's `data` column never includes it, so a whole-record query that
      # only matched the timestamp used to return every record on InMemory
      # (which serialized it into the JSON haystack) and none on SQLite.
      # `#find`/`#search` both strip `updated_at` from what they return, so
      # there's no public accessor for the stored value — the ISO date
      # `#store` wrote it with (Time.now.iso8601, same instant as the
      # `before` block above) is reconstructed here instead.
      it 'does not match on the store-managed updated_at timestamp (all-fields path)' do
        today_fragment = Time.now.strftime('%Y-%m-%d')
        expect(store.search(today_fragment)).to be_empty
      end
    end

    # STO-8. The adapters are sold as substitutable, but neither field-scoped
    # search over non-string values nor value-type round-trips was pinned.
    # InMemory used a Ruby `Hash#to_s` haystack and returned symbols verbatim;
    # SQLite serialises everything through JSON. Both are JSON now.
    describe 'non-string values (STO-8)' do
      before do
        store.store('Config', { type: 'model', settings: { 'mode' => 'strict', 'retries' => 3 } })
        store.store('Tags', { type: 'model', settings: %w[alpha beta] })
      end

      it 'does not leak Ruby hash-inspect syntax into a field-scoped haystack' do
        expect(store.search('=>', fields: ['settings'])).to be_empty
      end

      it 'matches the JSON text of a hash-valued field' do
        ids = store.search('"mode":"strict"', fields: ['settings']).map { |r| r['id'] }
        expect(ids).to eq(['Config'])
      end

      it 'matches the JSON text of an array-valued field' do
        ids = store.search('["alpha","beta"]', fields: ['settings']).map { |r| r['id'] }
        expect(ids).to eq(['Tags'])
      end

      it 'matches a numeric value inside a hash-valued field' do
        ids = store.search('"retries":3', fields: ['settings']).map { |r| r['id'] }
        expect(ids).to eq(['Config'])
      end

      it 'searches a string-valued field without JSON quoting around it' do
        store.store('Plain', { type: 'model', settings: 'strict' })

        ids = store.search('"strict"', fields: ['settings']).map { |r| r['id'] }
        expect(ids).to eq(['Config'])
      end
    end

    describe 'Boolean field search (#356)' do
      before do
        store.store('Enabled', { type: 'model', flag: true })
        store.store('Disabled', { type: 'model', flag: false })
        store.store('One', { type: 'model', flag: 1 })
        store.store('Zero', { type: 'model', flag: 0 })
        store.store('Null', { type: 'model', flag: nil })
        store.store('Missing', { type: 'model' })
      end

      { 'true' => 'Enabled', 'FALSE' => 'Disabled', 'ru' => 'Enabled',
        'als' => 'Disabled', '1' => 'One', '0' => 'Zero' }.each do |query, expected|
        it "matches #{query.inspect} without conflating Booleans and numbers" do
          expect(store.search(query, fields: [:flag]).map { |row| row['id'] }).to eq([expected])
        end
      end

      it 'never matches null or absent fields, even with an empty query' do
        expect(store.search('', fields: ['flag']).map { |row| row['id'] })
          .to contain_exactly('Enabled', 'Disabled', 'One', 'Zero')
        expect(store.search('null', fields: ['flag'])).to be_empty
      end

      it 'matches string values literally alongside Boolean values' do
        store.store('Text', { type: 'model', flag: 'true' })

        expect(store.search('true', fields: ['flag']).map { |row| row['id'] })
          .to contain_exactly('Enabled', 'Text')
        expect(store.search('"true"', fields: ['flag'])).to be_empty
      end

      it 'preserves JSON Boolean spellings inside structured fields' do
        store.store('Object', { type: 'model', flag: { enabled: true, disabled: false } })
        store.store('Array', { type: 'model', flag: [true, false] })

        expect(store.search('"enabled":true', fields: ['flag']).map { |row| row['id'] }).to eq(['Object'])
        expect(store.search('[true,false]', fields: ['flag']).map { |row| row['id'] }).to eq(['Array'])
      end

      it 'keeps whole-record JSON matching unchanged' do
        { '"flag":true' => 'Enabled', '"flag":false' => 'Disabled',
          '"flag":1' => 'One', '"flag":0' => 'Zero', '"flag":null' => 'Null' }.each do |query, expected|
          expect(store.search(query).map { |row| row['id'] }).to eq([expected])
        end
      end
    end

    describe 'value round-trips (STO-8)' do
      it 'returns symbol values as strings' do
        store.store('User', { type: :model, namespace: :Admin })

        result = store.find('User')
        expect(result['type']).to eq('model')
        expect(result['namespace']).to eq('Admin')
      end

      it 'stringifies nested symbol keys and values' do
        store.store('User', { type: 'model', options: { cache: :always } })

        expect(store.find('User')['options']).to eq({ 'cache' => 'always' })
      end

      it 'stringifies symbols inside arrays' do
        store.store('User', { type: 'model', hooks: %i[before after] })

        expect(store.find('User')['hooks']).to eq(%w[before after])
      end

      it 'preserves numeric and boolean values' do
        store.store('User', { type: 'model', count: 3, ratio: 1.5, enabled: true })

        result = store.find('User')
        expect(result['count']).to eq(3)
        expect(result['ratio']).to eq(1.5)
        expect(result['enabled']).to be(true)
      end

      it 'returns the same shape from find_by_type as from find' do
        store.store('User', { type: 'model', options: { cache: :always } })

        row = store.find_by_type('model').find { |r| r['id'] == 'User' }
        expect(row['options']).to eq(store.find('User')['options'])
      end
    end
  end

  describe 'Interface contract' do
    let(:dummy_class) do
      Class.new do
        include Woods::Storage::MetadataStore::Interface
      end
    end

    let(:dummy) { dummy_class.new }

    it 'raises NotImplementedError for #store' do
      expect { dummy.store('id', {}) }.to raise_error(NotImplementedError)
    end

    it 'raises NotImplementedError for #find' do
      expect { dummy.find('id') }.to raise_error(NotImplementedError)
    end

    it 'raises NotImplementedError for #find_by_type' do
      expect { dummy.find_by_type('model') }.to raise_error(NotImplementedError)
    end

    it 'raises NotImplementedError for #search' do
      expect { dummy.search('query') }.to raise_error(NotImplementedError)
    end

    it 'raises NotImplementedError for #delete' do
      expect { dummy.delete('id') }.to raise_error(NotImplementedError)
    end

    it 'raises NotImplementedError for #all_identifiers' do
      expect { dummy.all_identifiers }.to raise_error(NotImplementedError)
    end

    it 'raises NotImplementedError for #count' do
      expect { dummy.count }.to raise_error(NotImplementedError)
    end

    # F6 step 2. A store that tracks no changes answers nil, so a caller
    # caching derived state against the version rebuilds it every time
    # instead of trusting a version that never moves.
    it 'answers nil for #snapshot_version by default' do
      expect(dummy.snapshot_version).to be_nil
    end
  end

  describe Woods::Storage::MetadataStore::SQLite do
    let(:store) { described_class.new(database: ':memory:') }

    include_examples 'identity inventory'

    describe 'database path configuration' do
      it 'accepts only the database keyword' do
        Dir.mktmpdir('woods-metadata-contract') do |dir|
          database = File.join(dir, 'metadata.sqlite3')

          expect { described_class.new(database: database) }.not_to raise_error
          expect { described_class.new(database) }.to raise_error(ArgumentError)
        end
      end
    end

    describe '#snapshot_version' do
      it 'reports no change tracking' do
        store.store('User', { type: 'model' })
        expect(store.snapshot_version).to be_nil
      end
    end

    describe '#store and #count' do
      it 'stores metadata and tracks count' do
        expect(store.count).to eq(0)

        store.store('User', { type: 'model', file_path: 'app/models/user.rb' })
        expect(store.count).to eq(1)

        store.store('Order', { type: 'model', file_path: 'app/models/order.rb' })
        expect(store.count).to eq(2)
      end

      it 'upserts on duplicate IDs' do
        store.store('User', { type: 'model', version: 1 })
        store.store('User', { type: 'model', version: 2 })

        expect(store.count).to eq(1)

        result = store.find('User')
        expect(result['version']).to eq(2)
      end

      # F18. Every re-store used to rewrite the row, so an unchanged
      # `woods:embed_incremental` over N units paid N journal writes and
      # fsyncs for nothing (8.3 s of a 10.6 s run on 5,000 units). The upsert
      # now updates only when type or data differ; `updated_at` therefore
      # records the last content change.
      describe 'updated_at records the last content change' do
        let(:db) { store.instance_variable_get(:@db) }
        let(:first) { Time.utc(2026, 1, 1, 0, 0, 0) }
        let(:later) { Time.utc(2026, 1, 1, 0, 0, 5) }

        before { allow(Time).to receive(:now).and_return(first, later, later, later) }

        def updated_at(id)
          db.get_first_value('SELECT updated_at FROM units WHERE id = ?', [id])
        end

        it 'leaves an unchanged record, and its timestamp, untouched' do
          store.store('User', { type: 'model', version: 1 })
          store.store('User', { type: 'model', version: 1 })

          expect(db.changes).to eq(0)
          expect(updated_at('User')).to eq(first.iso8601)
          expect(store.find('User')).to eq('type' => 'model', 'version' => 1)
        end

        it 'rewrites the row when the data changes' do
          store.store('User', { type: 'model', version: 1 })
          store.store('User', { type: 'model', version: 2 })

          expect(db.changes).to eq(1)
          expect(updated_at('User')).to eq(later.iso8601)
          expect(store.find('User')['version']).to eq(2)
        end

        it 'rewrites the row when only the type changes' do
          store.store('User', { type: 'model' })
          store.store('User', { type: 'service' })

          expect(updated_at('User')).to eq(later.iso8601)
          expect(store.find_by_type('service').map { |r| r['id'] }).to eq(['User'])
          expect(store.find_by_type('model')).to be_empty
        end

        # Equality is on the JSON text, not the parsed document: a record whose
        # keys merely moved is rewritten. Documented, and cheaper than
        # canonicalising every write.
        it 'treats a key-order-only difference as a change' do
          store.store('User', { type: 'model', a: 1, b: 2 })
          store.store('User', { b: 2, a: 1, type: 'model' })

          expect(updated_at('User')).to eq(later.iso8601)
        end

        # The `data JSON` column has NUMERIC affinity, under which the texts
        # '1' and '1.0' compare equal. A stored record is always a JSON object
        # (its text starts with "{"), so affinity never applies to it; pinned
        # so a schema change cannot silently widen the "unchanged" test.
        it 'is not fooled by numeric affinity: a 1 to 1.0 change inside the JSON text is a change' do
          store.store('N', { type: 'model', n: 1 })
          store.store('N', { type: 'model', n: 1.0 })

          expect(db.changes).to eq(1)
          expect(store.find('N')['n']).to be_a(Float)
        end
      end

      # N-ip-3. The indexer groups each embed batch's writes in one
      # transaction: one journal commit per batch instead of one autocommit
      # per record, and a batch that fails mid-way leaves no partial rows.
      describe '#transaction' do
        let(:db) { store.instance_variable_get(:@db) }

        it 'uses an immediate transaction so busy_timeout serializes writers up front' do
          allow(db).to receive(:transaction).and_call_original

          store.transaction { store.store('User', { type: 'model' }) }

          expect(db).to have_received(:transaction).with(:immediate).once
        end

        it 'commits the block as one unit' do
          store.transaction do
            store.store('User', { type: 'model' })
            store.store('Order', { type: 'model' })
          end

          expect(store.count).to eq(2)
          expect(db.transaction_active?).to be(false)
        end

        it 'rolls back every write in the block when it raises, and re-raises' do
          expect do
            store.transaction do
              store.store('User', { type: 'model' })
              raise IOError, 'provider down'
            end
          end.to raise_error(IOError, 'provider down')

          expect(store.count).to eq(0)
          expect(db.transaction_active?).to be(false)
        end

        it 'joins an open transaction instead of nesting one' do
          store.transaction do
            store.transaction { store.store('User', { type: 'model' }) }
            expect(db.transaction_active?).to be(true)
          end

          expect(store.count).to eq(1)
        end

        it 'leaves a caller-owned transaction open after a rescued nested error' do
          db.transaction(:immediate) do
            store.store('User', { type: 'model' })
            expect { store.transaction { raise IOError, 'inner failure' } }.to raise_error(IOError, 'inner failure')
            expect(db.transaction_active?).to be(true)
          end

          expect(store.all_identifiers).to eq(['User'])
        end
      end

      # L22 — the type column backs find_by_type, but an absent key fell
      # through `type.to_s` and was stored as "", fabricating a type where
      # none existed instead of surfacing the missing field.
      it 'rejects metadata stored without a type key instead of writing an empty type' do
        expect { store.store('Ghost', { file_path: 'app/models/ghost.rb' }) }
          .to raise_error(ArgumentError, /type/)
      end

      # STO-9, the L22 neighbour: `unless type` is satisfied by `''`, which is
      # exactly the fabricated empty type column L22 was fixed to reject.
      it 'rejects a blank string type' do
        expect { store.store('Ghost', { type: '' }) }
          .to raise_error(ArgumentError, /type/)
      end

      it 'rejects a whitespace-only type' do
        expect { store.store('Ghost', { type: "  \t" }) }
          .to raise_error(ArgumentError, /type/)
      end

      it 'rejects a blank string type under a string key' do
        expect { store.store('Ghost', { 'type' => '' }) }
          .to raise_error(ArgumentError, /type/)
      end
    end

    describe '#find' do
      it 'returns metadata for existing ID' do
        store.store('User', { type: 'model', namespace: 'Admin', associations: %w[Post Comment] })

        result = store.find('User')

        expect(result['type']).to eq('model')
        expect(result['namespace']).to eq('Admin')
        expect(result['associations']).to eq(%w[Post Comment])
      end

      it 'returns nil for missing ID' do
        expect(store.find('Nonexistent')).to be_nil
      end

      it 'round-trips complex JSON metadata' do
        metadata = {
          type: 'model',
          callbacks: [{ name: 'before_save', method: 'validate_name' }],
          associations: { has_many: ['posts'], belongs_to: ['organization'] },
          nested: { deep: { value: 42 } }
        }

        store.store('User', metadata)
        result = store.find('User')

        expect(result['callbacks']).to eq([{ 'name' => 'before_save', 'method' => 'validate_name' }])
        expect(result['associations']['has_many']).to eq(['posts'])
        expect(result['nested']['deep']['value']).to eq(42)
      end
    end

    describe '#find_by_type' do
      before do
        store.store('User', { type: 'model', file_path: 'app/models/user.rb' })
        store.store('Order', { type: 'model', file_path: 'app/models/order.rb' })
        store.store('AuthService', { type: 'service', file_path: 'app/services/auth_service.rb' })
      end

      it 'returns all units of the given type' do
        results = store.find_by_type('model')

        expect(results.size).to eq(2)
        ids = results.map { |r| r['id'] }
        expect(ids).to contain_exactly('User', 'Order')
      end

      it 'returns empty array for unknown type' do
        results = store.find_by_type('nonexistent')

        expect(results).to be_empty
      end

      it 'accepts symbol types' do
        results = store.find_by_type(:model)

        expect(results.size).to eq(2)
      end
    end

    describe '#search' do
      before do
        store.store('User', { type: 'model', file_path: 'app/models/user.rb', description: 'User account model' })
        store.store('AuthService', { type: 'service', file_path: 'app/services/auth_service.rb',
                                     description: 'Authentication service' })
        store.store('UsersController', { type: 'controller', file_path: 'app/controllers/users_controller.rb',
                                         description: 'Manages user resources' })
      end

      it 'searches across all metadata fields' do
        results = store.search('user')

        ids = results.map { |r| r['id'] }
        expect(ids).to include('User', 'UsersController')
      end

      it 'searches specific fields' do
        results = store.search('user', fields: ['description'])

        ids = results.map { |r| r['id'] }
        expect(ids).to include('User', 'UsersController')
        expect(ids).not_to include('AuthService')
      end

      it 'returns empty array when no matches' do
        results = store.search('nonexistent_term')

        expect(results).to be_empty
      end
    end

    include_examples 'hardened search'

    describe 'hostile field names (SQLite-specific)' do
      it 'executes no SQL when a field name fails validation' do
        db = store.instance_variable_get(:@db)
        expect(db).not_to receive(:execute)

        expect { store.search('x', fields: ["a') OR 1=1 --"]) }
          .to raise_error(ArgumentError, /Invalid search field/)
      end

      it 'executes no SQL when the searchable field list is empty' do
        db = store.instance_variable_get(:@db)
        expect(db).not_to receive(:execute)

        expect(store.search('x', fields: [])).to be_empty
      end
    end

    describe '#delete' do
      it 'removes a unit by ID' do
        store.store('User', { type: 'model' })
        store.store('Order', { type: 'model' })

        store.delete('User')

        expect(store.count).to eq(1)
        expect(store.find('User')).to be_nil
        expect(store.find('Order')).not_to be_nil
      end

      it 'does nothing for nonexistent IDs' do
        store.store('User', { type: 'model' })

        store.delete('Nonexistent')

        expect(store.count).to eq(1)
      end
    end

    describe 'missing sqlite3 gem' do
      it 'raises a friendly Woods::ConfigurationError instead of LoadError' do
        # Simulate the gem not being present in the host bundle.
        original_method = Kernel.instance_method(:require)
        allow_any_instance_of(Woods::Storage::MetadataStore::SQLite)
          .to receive(:require).with('sqlite3').and_raise(LoadError)

        expect { described_class.new(database: ':memory:') }
          .to raise_error(Woods::ConfigurationError, /sqlite3 gem.+Gemfile.+:in_memory/m)
      ensure
        Kernel.send(:define_method, :require, original_method) if original_method
      end
    end

    # SQLite's busy handler only helps when it is set. The twin temporal
    # store (Woods::Temporal::SnapshotStore) sets a busy timeout at open and
    # pairs it with a bounded BEGIN IMMEDIATE retry; this adapter used to do
    # neither, so a second writer sharing the metadata database raised
    # SQLite3::BusyException straight through (O2).
    describe 'write contention' do
      it 'sets a busy timeout on the connection at open' do
        db = store.instance_variable_get(:@db)

        expect(db.get_first_value('PRAGMA busy_timeout')).to eq(5_000)
      end

      it 'retries a contended write instead of raising SQLite3::BusyException' do
        attempts = 0
        db = store.instance_variable_get(:@db)
        allow(db).to receive(:execute).and_wrap_original do |original, sql, *args|
          attempts += 1
          raise SQLite3::BusyException, 'database is locked' if attempts == 1

          original.call(sql, *args)
        end
        allow(store).to receive(:sleep)

        store.store('User', { type: 'model', file_path: 'app/models/user.rb' })

        expect(attempts).to eq(2)
        expect(store.find('User')['type']).to eq('model')
      end

      it 'gives up after the retry budget and raises the lock error' do
        db = store.instance_variable_get(:@db)
        allow(db).to receive(:execute).and_raise(SQLite3::BusyException, 'database is locked')
        allow(store).to receive(:sleep)

        expect { store.store('User', { type: 'model' }) }.to raise_error(SQLite3::BusyException)
      end

      it 'does not retry in place on SQLITE_BUSY_SNAPSHOT (517) inside an active transaction' do
        Dir.mktmpdir('woods-metadata-wal-snapshot') do |dir|
          db_path = File.join(dir, 'metadata.sqlite3')
          wal_store = described_class.new(database: db_path)
          db1 = wal_store.instance_variable_get(:@db)
          db1.execute('PRAGMA journal_mode = WAL')
          wal_store.store('Seed', { type: 'model' })

          db2 = SQLite3::Database.new(db_path)
          db2.busy_timeout = 100
          db1.busy_timeout = 100
          expect(wal_store).not_to receive(:sleep)

          db1.execute('BEGIN DEFERRED')
          db1.execute('SELECT count(*) FROM units')

          db2.transaction(:immediate) do
            db2.execute(
              'INSERT INTO units (id, type, data, updated_at) VALUES (?, ?, ?, ?)',
              ['Other', 'model', '{"type":"model"}', '2026-01-01T00:00:00Z']
            )
          end

          expect { wal_store.store('Conflict', { type: 'model' }) }
            .to raise_error(SQLite3::BusyException) { |err| expect(err.code).to eq(517) }
        ensure
          db1.rollback if db1&.transaction_active?
          db2&.close
          db1&.close
        end
      end

      it 'never retries an error with extended code SQLITE_BUSY_SNAPSHOT (517)' do
        db = store.instance_variable_get(:@db)
        snapshot_error = SQLite3::BusyException.new('database is locked')
        allow(snapshot_error).to receive(:code).and_return(517)
        attempts = 0
        allow(db).to receive(:execute) do
          attempts += 1
          raise snapshot_error
        end
        expect(store).not_to receive(:sleep)

        expect { store.store('User', { type: 'model' }) }.to raise_error(SQLite3::BusyException)
        expect(attempts).to eq(1)
      end
    end
  end

  describe Woods::Storage::MetadataStore::InMemory do
    let(:store) { described_class.new }

    include_examples 'identity inventory'

    # The in-memory adapter and the SQLite adapter must be substitutable
    # — Builder picks one based on config without the rest of the pipeline
    # caring. These specs lock the contract: same shape in, same shape out.

    describe '#store / #count / #find' do
      it 'tracks count and round-trips a record' do
        expect(store.count).to eq(0)

        store.store('User', { type: 'model', file_path: 'app/models/user.rb' })
        expect(store.count).to eq(1)

        result = store.find('User')
        expect(result['type']).to eq('model')
        expect(result['file_path']).to eq('app/models/user.rb')
      end

      it 'upserts on duplicate IDs' do
        store.store('User', { type: 'model', version: 1 })
        store.store('User', { type: 'model', version: 2 })

        expect(store.count).to eq(1)
        expect(store.find('User')['version']).to eq(2)
      end

      # F18. Same definition as the SQLite adapter: `updated_at` (visible
      # through the Snapshotter seam, #each_entry) is the last content
      # change, so an unchanged re-store keeps the earlier stamp.
      it 'keeps updated_at across an unchanged re-store and advances it on a change' do
        first = Time.utc(2026, 1, 1, 0, 0, 0)
        later = Time.utc(2026, 1, 1, 0, 0, 5)
        allow(Time).to receive(:now).and_return(first, later, later)

        store.store('User', { type: 'model', version: 1 })
        store.store('User', { type: 'model', version: 1 })
        expect(store.each_entry.to_h.dig('User', 'updated_at')).to eq(first.iso8601)

        store.store('User', { type: 'model', version: 2 })
        expect(store.each_entry.to_h.dig('User', 'updated_at')).to eq(later.iso8601)
        expect(store.find('User')).to eq('type' => 'model', 'version' => 2)
      end

      # N-ip-2. The whole-record haystack used to be re-serialised with
      # JSON.generate for every record on every all-fields search (per
      # keyword, per request). It is computed once per stored record and
      # dropped when that record changes or goes away.
      it 'serialises each record once across all-fields searches, and again after it changes' do
        store.store('Invoice', { type: 'model', description: 'Handles Billing And Payments' })
        store.store('Shipment', { type: 'model', description: 'Tracks parcels' })
        allow(JSON).to receive(:generate).and_call_original

        store.search('billing')
        store.search('parcels')
        expect(JSON).to have_received(:generate).exactly(2).times

        store.store('Invoice', { type: 'model', description: 'renamed record' })
        expect(store.search('renamed').map { |r| r['id'] }).to eq(['Invoice'])
        expect(store.search('billing')).to be_empty
        store.delete('Invoice')
        expect(store.search('renamed')).to be_empty
        store.clear!
        expect(store.search('parcels')).to be_empty
      end

      # The in-memory store has nothing durable to protect: #transaction is
      # the Interface default and simply yields.
      it 'runs a transaction block without rolling anything back' do
        expect do
          store.transaction do
            store.store('User', { type: 'model' })
            raise IOError, 'provider down'
          end
        end.to raise_error(IOError)

        expect(store.count).to eq(1)
      end

      it 'returns nil for missing IDs' do
        expect(store.find('Nonexistent')).to be_nil
      end

      # Was pinned the other way (`eq(:model)`) under this same title — the
      # value SQLite returns as `'model'` (STO-8).
      it 'stringifies symbol keys and values to match the SQLite contract' do
        store.store('User', { type: :model, namespace: :Admin })

        result = store.find('User')
        expect(result['type']).to eq('model')
        expect(result['namespace']).to eq('Admin')
      end
    end

    describe '#find_by_type' do
      before do
        store.store('User', { type: 'model' })
        store.store('Order', { type: 'model' })
        store.store('AuthService', { type: 'service' })
      end

      it 'returns all units of the given type' do
        results = store.find_by_type('model')

        expect(results.map { |r| r['id'] }).to contain_exactly('User', 'Order')
      end

      it 'accepts symbol types' do
        expect(store.find_by_type(:service).map { |r| r['id'] }).to eq(['AuthService'])
      end
    end

    # F6 step 2. The retriever keeps one scope corpus per pipeline for as
    # long as the store's version stands, so every in-place write must move
    # the version and an unchanged re-store (F18) must not.
    describe '#snapshot_version' do
      it 'advances on every content change and stays put on an unchanged re-store' do
        initial = store.snapshot_version
        expect(initial).to be_an(Integer)
        store.store('User', { type: 'model', version: 1 })
        stored = store.snapshot_version
        expect(stored).to be > initial
        store.store('User', { type: 'model', version: 1 })
        expect(store.snapshot_version).to eq(stored)
        store.store('User', { type: 'model', version: 2 })
        expect(store.snapshot_version).to be > stored
      end

      it 'advances on delete, bulk_load and clear!' do
        store.store('User', { type: 'model' })
        versions = [store.snapshot_version]
        store.delete('User')
        versions << store.snapshot_version
        store.bulk_load([['Order', { 'type' => 'model' }]])
        versions << store.snapshot_version
        store.clear!
        versions << store.snapshot_version
        expect(versions).to eq(versions.uniq.sort)
      end
    end

    describe '#search' do
      before do
        store.store('User', { type: 'model', description: 'User account model' })
        store.store('AuthService', { type: 'service', description: 'Authentication service' })
      end

      it 'searches across all metadata fields by default' do
        ids = store.search('account').map { |r| r['id'] }
        expect(ids).to eq(['User'])
      end

      it 'restricts to specified fields when given' do
        ids = store.search('account', fields: ['description']).map { |r| r['id'] }
        expect(ids).to eq(['User'])
      end

      it 'returns empty when nothing matches' do
        expect(store.search('nope')).to be_empty
      end
    end

    include_examples 'hardened search'

    describe '#delete' do
      it 'removes a unit by ID' do
        store.store('User', { type: 'model' })
        store.delete('User')

        expect(store.find('User')).to be_nil
        expect(store.count).to eq(0)
      end
    end

    describe '#find_batch' do
      it 'returns a hash of id => record for found ids' do
        store.store('User', { type: 'model' })
        store.store('Order', { type: 'model' })

        result = store.find_batch(%w[User Order Missing])

        expect(result.keys).to contain_exactly('User', 'Order')
        expect(result['User']['type']).to eq('model')
      end
    end
  end
end
