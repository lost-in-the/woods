# frozen_string_literal: true

require 'spec_helper'
require 'woods/extracted_unit'
require 'woods/extractors/database_table_extractor'

RSpec.describe Woods::Extractors::DatabaseTableExtractor do
  include_context 'extractor setup'

  let(:catalog_class) { Woods::Extractors::TableCatalog }

  def column(name, type, sql_type, null: true, default: nil, default_function: nil)
    double("Column(#{name})", name: name, type: type, sql_type: sql_type, null: null, default: default,
                              default_function: default_function)
  end

  def index(name, columns, unique: false)
    double("Index(#{name})", name: name, columns: columns, unique: unique)
  end

  def foreign_key(from, to, column, name: nil, primary_key: 'id', **actions)
    double("ForeignKey(#{from}->#{to})", from_table: from, to_table: to, column: column, name: name,
                                         primary_key: primary_key, **actions)
  end

  # A pool whose connection answers schema questions from plain hashes.
  def pool_for(schema)
    connection = double('Connection', supports_foreign_keys?: true)
    { columns: nil, indexes: [], foreign_keys: [], primary_keys: ['id'] }.each do |reader, default|
      allow(connection).to receive(reader) { |table| schema.fetch(table).fetch(reader, default) }
    end
    pool = double('Pool')
    allow(pool).to receive(:with_connection).and_yield(connection)
    pool
  end

  def catalog_for(schema, models: {}, database: 'primary', qualified: false)
    pool = pool_for(schema)
    catalog_class.new(schema.keys.map do |name|
      catalog_class::Table.new(name: name, database: database, models: models.fetch(name, []),
                               qualified: qualified, pool: pool)
    end)
  end

  let(:schema) do
    {
      'widgets' => {
        columns: [column('id', :integer, 'bigint', null: false),
                  column('name', :string, 'varchar(255)', default: 'unnamed'),
                  column('created_at', :datetime, 'datetime', null: false, default_function: 'CURRENT_TIMESTAMP')],
        indexes: [index('index_widgets_on_name', ['name'], unique: true),
                  index('index_widgets_on_created_at', ['created_at'])]
      },
      'ledger_entries' => {
        columns: [column('id', :integer, 'bigint', null: false), column('widget_id', :integer, 'bigint')],
        foreign_keys: [foreign_key('ledger_entries', 'widgets', 'widget_id', name: 'fk_rails_1'),
                       foreign_key('ledger_entries', 'ledger_entries', 'parent_id'),
                       foreign_key('ledger_entries', 'elsewhere', 'other_id')]
      }
    }
  end

  let(:units) do
    described_class.new(table_catalog: catalog_for(schema, models: { 'widgets' => ['Widget'] })).extract_all
  end

  def unit(identifier)
    units.find { |candidate| candidate.identifier == identifier }
  end

  # A model edit moves ownership, never the live schema: schema changes reach
  # an incremental run only with a db/ path, which reads it live.
  describe 'schema cache' do
    let(:catalog) { catalog_for(schema, models: { 'widgets' => ['Gadget'] }) }

    def published(unit)
      JSON.parse(JSON.generate(unit.to_h))
    end

    it 'builds the same units from published schema facts without asking the connection' do
      live = described_class.new(table_catalog: catalog).extract_all
      cache = described_class.schema_cache_from(live.map { |unit| published(unit) })
      allow(catalog.tables.first.pool).to receive(:with_connection).and_raise('connection used')
      cached = described_class.new(table_catalog: catalog, schema_cache: cache).extract_all

      expect(cached.map { |unit| published(unit) }).to eq(live.map { |unit| published(unit) })
    end

    it 'reads a table the cache does not hold from the connection' do
      cache = described_class.schema_cache_from([])

      expect(described_class.new(table_catalog: catalog, schema_cache: cache).extract_all.size).to eq(2)
    end

    it 'takes ownership from the live catalog, not from the cache' do
      stale = described_class.new(table_catalog: catalog_for(schema, models: { 'widgets' => ['Widget'] })).extract_all
      cache = described_class.schema_cache_from(stale.map { |unit| published(unit) })
      widgets = described_class.new(table_catalog: catalog, schema_cache: cache).extract_all
                               .find { |unit| unit.identifier == 'table:widgets' }

      expect(widgets.metadata).to include(model: 'Gadget', models: ['Gadget'])
    end
  end

  describe '.schema_trigger_path?' do
    it 'is true for schema dumps and migrations and false for model files' do
      expect(described_class.schema_trigger_path?('db/migrate/20260101000000_create_widgets.rb')).to be(true)
      expect(described_class.schema_trigger_path?('db/schema.rb')).to be(true)
      expect(described_class.schema_trigger_path?('app/models/widget.rb')).to be(false)
      expect(described_class.schema_trigger_path?('packs/billing/app/models/invoice.rb')).to be(false)
    end
  end

  describe '#extract_all' do
    it 'emits one database_table unit per live table' do
      expect(units.map(&:type).uniq).to eq([:database_table])
      expect(units.map(&:identifier)).to eq(%w[table:ledger_entries table:widgets])
    end

    it 'records columns in schema order with type, nullability and default presence, never the value' do
      digest = ->(default, function) { Digest::SHA256.hexdigest(JSON.generate([default, function]))[0, 16] }
      expect(unit('table:widgets').metadata[:columns]).to eq(
        [{ name: 'id', type: 'integer', sql_type: 'bigint', null: false, has_default: false, default_digest: nil },
         { name: 'name', type: 'string', sql_type: 'varchar(255)', null: true, has_default: true,
           default_digest: digest.call('unnamed', nil) },
         { name: 'created_at', type: 'datetime', sql_type: 'datetime', null: false, has_default: true,
           default_digest: digest.call(nil, 'CURRENT_TIMESTAMP') }]
      )
      expect(JSON.generate(unit('table:widgets').metadata[:columns])).not_to include('unnamed')
    end

    it 'records the primary key and sorted indexes' do
      metadata = unit('table:widgets').metadata

      expect(metadata[:primary_key]).to eq('id')
      expect(metadata[:indexes]).to eq(
        [{ name: 'index_widgets_on_created_at', columns: ['created_at'], unique: false },
         { name: 'index_widgets_on_name', columns: ['name'], unique: true }]
      )
    end

    it 'keeps a composite primary key as a list and an absent one as nil' do
      schema['widgets'][:primary_keys] = %w[region_id id]
      schema['ledger_entries'][:primary_keys] = []

      expect(unit('table:widgets').metadata[:primary_key]).to eq(%w[region_id id])
      expect(unit('table:ledger_entries').metadata[:primary_key]).to be_nil
    end

    it 'names the owning model and flags a table without one' do
      expect(unit('table:widgets').metadata).to include(model: 'Widget', models: ['Widget'], model_less: false)
      expect(unit('table:ledger_entries').metadata).to include(model: nil, models: [], model_less: true)
    end

    it 'records the table and database names' do
      expect(unit('table:widgets').metadata).to include(table_name: 'widgets', database: 'primary')
    end

    it 'records foreign keys sorted by column' do
      expect(unit('table:ledger_entries').metadata[:foreign_keys]).to eq(
        [{ from_table: 'ledger_entries', to_table: 'elsewhere', column: 'other_id', primary_key: 'id', name: nil },
         { from_table: 'ledger_entries', to_table: 'ledger_entries', column: 'parent_id', primary_key: 'id',
           name: nil },
         { from_table: 'ledger_entries', to_table: 'widgets', column: 'widget_id', primary_key: 'id',
           name: 'fk_rails_1' }]
      )
    end

    context 'when the adapter reports referential actions' do
      let(:schema) do
        {
          'widgets' => { columns: [] },
          'ledger_entries' => {
            columns: [],
            foreign_keys: [foreign_key('ledger_entries', 'widgets', 'widget_id', on_delete: :cascade, on_update: nil),
                           foreign_key('ledger_entries', 'widgets', 'other_id', on_delete: :nullify,
                                                                                on_update: :restrict)]
          }
        }
      end

      it 'publishes them as strings, nil when none was declared' do
        keys = unit('table:ledger_entries').metadata[:foreign_keys]

        expect(keys.map { |key| key.slice(:column, :on_delete, :on_update) }).to eq(
          [{ column: 'other_id', on_delete: 'nullify', on_update: 'restrict' },
           { column: 'widget_id', on_delete: 'cascade', on_update: nil }]
        )
      end

      it 'keeps them when the schema is replayed from a published unit' do
        live = units
        cache = described_class.schema_cache_from(live.map { |u| JSON.parse(JSON.generate(u.to_h)) })
        cached = described_class.new(table_catalog: catalog_for(schema, models: { 'widgets' => ['Widget'] }),
                                     schema_cache: cache).extract_all

        expect(cached.map(&:metadata)).to eq(live.map(&:metadata))
      end
    end

    it 'omits the actions when the adapter does not report them, never guessing a default' do
      keys = unit('table:ledger_entries').metadata[:foreign_keys]

      expect(keys.flat_map(&:keys).uniq).not_to include(:on_delete, :on_update)
    end

    context 'when the adapter reports rich index, column, check constraint, and deferrable FK metadata' do
      let(:rich_pool) do
        cols = [
          double('Col(id)', name: 'id', type: :integer, sql_type: 'bigint', null: false, default: nil,
                            default_function: nil, auto_increment?: true, virtual?: false),
          double('Col(full_name)', name: 'full_name', type: :string, sql_type: 'text', null: true, default: nil,
                                   default_function: "first || ' ' || last", auto_increment?: false, virtual?: true)
        ]
        idxs = [
          double('Idx(partial)', name: 'index_users_on_active_email', columns: ['email'], unique: true,
                                 where: 'active = true', using: :btree, type: nil, comment: 'active emails',
                                 include: ['id'], orders: { email: :desc },
                                 opclasses: { email: 'varchar_pattern_ops' }),
          double('Idx(expr)', name: 'index_users_on_lower_email', columns: 'lower(email)', unique: false,
                              where: nil, using: :gin, type: nil, comment: nil, include: [], orders: {}, opclasses: {})
        ]
        fks = [
          double('FK(deferrable)', from_table: 'users', to_table: 'orgs', column: 'org_id', primary_key: 'id',
                                   name: 'fk_users_org', on_delete: :cascade, on_update: nil, deferrable: :deferred)
        ]
        checks = [
          double('Check(email)', name: 'users_email_nonempty', expression: "email <> ''", validated?: true),
          double('Check(age)', name: 'users_age_positive', expression: 'age >= 0', validated?: false)
        ]
        connection = double('RichConnection',
                            supports_foreign_keys?: true, supports_check_constraints?: true,
                            columns: cols, indexes: idxs, foreign_keys: fks,
                            check_constraints: checks, primary_keys: ['id'])
        pool = double('RichPool')
        allow(pool).to receive(:with_connection).and_yield(connection)
        pool
      end

      let(:rich_catalog) do
        catalog_class.new([catalog_class::Table.new(name: 'users', database: 'primary', models: ['User'],
                                                    qualified: false, pool: rich_pool)])
      end

      it 'captures rich schema details and round-trips them identically through schema_cache_from' do
        live = described_class.new(table_catalog: rich_catalog).extract_all
        meta = live.first.metadata

        expect(meta[:columns].first).to include(name: 'id', auto_increment: true)
        expect(meta[:columns].first).not_to have_key(:virtual)
        expect(meta[:columns].last).to include(name: 'full_name', virtual: true)
        expect(meta[:indexes]).to eq(
          [
            { name: 'index_users_on_active_email', columns: ['email'], unique: true,
              where: 'active = true', using: 'btree', comment: 'active emails',
              include: ['id'], orders: { 'email' => 'desc' }, opclasses: { 'email' => 'varchar_pattern_ops' } },
            { name: 'index_users_on_lower_email', columns: ['lower(email)'], unique: false,
              expression: true, using: 'gin' }
          ]
        )
        expect(meta[:foreign_keys].first).to include(deferrable: 'deferred', on_delete: 'cascade', on_update: nil)
        expect(meta[:check_constraints]).to eq(
          [
            { name: 'users_age_positive', expression: 'age >= 0', validated: false },
            { name: 'users_email_nonempty', expression: "email <> ''", validated: true }
          ]
        )
        expect(live.first.source_code).to include('AUTO_INCREMENT', 'VIRTUAL', 'USING btree WHERE active = true',
                                                  'Check constraints:', 'users_age_positive: age >= 0')

        cache = described_class.schema_cache_from(live.map { |u| JSON.parse(JSON.generate(u.to_h)) })
        cached = described_class.new(table_catalog: rich_catalog, schema_cache: cache).extract_all
        expect(cached.map(&:metadata)).to eq(live.map(&:metadata))
        expect(cached.map(&:source_code)).to eq(live.map(&:source_code))
      end
    end

    it 'tolerates an adapter whose check_constraints raises NotImplementedError' do
      pool = double('Pool')
      connection = double('Connection', supports_foreign_keys?: false, supports_check_constraints?: true,
                                        columns: [], indexes: [], primary_keys: [])
      allow(connection).to receive(:check_constraints).and_raise(NotImplementedError)
      allow(pool).to receive(:with_connection).and_yield(connection)
      catalog = catalog_class.new([catalog_class::Table.new(name: 'widgets', models: [], pool: pool)])

      expect(described_class.new(table_catalog: catalog).extract_all.first.metadata[:check_constraints]).to eq([])
    end

    it 'links foreign keys to live table units only, never to itself' do
      expect(unit('table:ledger_entries').dependencies).to eq(
        [{ type: :database_table, target: 'table:widgets', via: :foreign_key }]
      )
      expect(unit('table:widgets').dependencies).to eq([])
    end

    it 'targets the foreign table in the same database when identifiers are qualified' do
      catalog = catalog_for(schema, qualified: true)
      entry = described_class.new(table_catalog: catalog).extract_all
                             .find { |candidate| candidate.identifier == 'table:primary.ledger_entries' }

      expect(entry.dependencies).to eq(
        [{ type: :database_table, target: 'table:primary.widgets', via: :foreign_key }]
      )
    end

    it 'renders a readable schema summary as the unit source' do
      source = unit('table:ledger_entries').source_code

      expect(source).to include('Table: ledger_entries')
      expect(source).to include('Model: none')
      expect(source).to include('widget_id')
      expect(source).to include('widget_id -> widgets.id')
    end

    it 'has no file path, because the live schema is the source' do
      expect(units.map(&:file_path)).to eq([nil, nil])
    end

    it 'tolerates an adapter without foreign key support' do
      pool = double('Pool')
      connection = double('Connection', supports_foreign_keys?: false, columns: [], indexes: [], primary_keys: [])
      allow(pool).to receive(:with_connection).and_yield(connection)
      catalog = catalog_class.new([catalog_class::Table.new(name: 'widgets', models: [], pool: pool)])

      expect(described_class.new(table_catalog: catalog).extract_all.first.metadata[:foreign_keys]).to eq([])
    end

    it 'skips a table whose schema cannot be read and reports the failure' do
      schema['widgets'][:columns] = nil
      extractor = described_class.new(table_catalog: catalog_for(schema))

      expect(extractor.extract_all.map(&:identifier)).to eq(['table:ledger_entries'])
      expect(Woods::SourceInputs::ConsumerErrors.failed?(extractor)).to be(true)
    end

    # Before Rails 7.1 a checkout timeout carries no pool; the table's own is the one it waited for.
    it 'refuses a schema read that timed out on the table pool, when that pool answered another read' do
      stub_const('ActiveRecord::ConnectionNotEstablished', Class.new(StandardError))
      stub_const('ActiveRecord::StatementInvalid', Class.new(StandardError))
      timeout = stub_const('ActiveRecord::ConnectionTimeoutError', Class.new(ActiveRecord::ConnectionNotEstablished))
      pool = double('Pool')
      allow(pool).to receive(:with_connection).and_raise(timeout, 'could not obtain a connection')
      table = catalog_class::Table.new(name: 'widgets', models: [], pool: pool)
      extractor = described_class.new(table_catalog: catalog_class.new([table]))

      expect(extractor.extract_all).to eq([])
      expect(Woods::SourceInputs::ConsumerErrors.schema_failed?(extractor, ->(candidate) { candidate.equal?(pool) }))
        .to be(true)
      expect(Woods::SourceInputs::ConsumerErrors.schema_failed?(extractor, ->(_candidate) { false })).to be(false)
    end

    it 'returns nothing when no database is connected' do
      expect(described_class.new(table_catalog: catalog_class.new([])).extract_all).to eq([])
    end
  end

  describe '.trigger_path?' do
    it 'fires on schema dumps, migrations and model files' do
      %w[db/schema.rb db/structure.sql db/billing_schema.rb db/billing_structure.sql
         db/migrate/20240101000000_create_widgets.rb db/migrate/archive/20200101000000_create_parts.rb
         db/billing_migrate/20240101000000_create_invoices.rb
         db/queue_migrate/archive/20240101000000_old_jobs.rb
         app/models/widget.rb app/models/ledger/entry.rb].each do |path|
        expect(described_class.trigger_path?(path)).to be(true), path
      end
    end

    it 'fires on a model file under a pack or engine, which owns tables like any other model' do
      %w[packs/ledger/app/models/ledger/entry.rb engines/billing/app/models/invoice.rb].each do |path|
        expect(described_class.trigger_path?(path)).to be(true), path
      end
    end

    it 'stays quiet for everything else' do
      %w[db/seeds.rb db/migrate/notes.txt packs/ledger/lib/models.rb
         db/_migrate/20240101000000_empty_prefix.rb db/billing_migrate/notes.txt
         db/views/report_v01.sql app/services/widget_service.rb app/models/widget.yml
         lib/db/schema.rb config/schema.rb].each do |path|
        expect(described_class.trigger_path?(path)).to be(false), path
      end
    end
  end
end
