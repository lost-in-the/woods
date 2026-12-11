# frozen_string_literal: true

require 'spec_helper'
require 'json'

RSpec.describe 'Console SQLite maintenance boundaries', :booted_app do
  before do
    require 'active_record'
    require 'woods'
    require 'woods/console/server'
    ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: ':memory:')
    @connection = ActiveRecord::Base.connection
    @connection.create_table(:maintenance_records) do |t|
      t.string :name
      t.string :secret
    end
    @connection.execute("INSERT INTO maintenance_records (name, secret) VALUES ('public', 'fictional-private')")
    build_server
    allow(@connection).to receive(:select_all).and_call_original
  end

  after { ActiveRecord::Base.connection_pool.disconnect! }

  def build_server(columns: ['secret'], eav: [])
    @server = Woods::Console::Server.build_embedded(
      model_validator: Woods::Console::ModelValidator.new(registry: {}),
      safe_context: Woods::Console::SafeContext.new(connection: @connection),
      connection: @connection, read_tools_enabled: true, sql_enabled: true,
      redacted_columns: columns, redacted_key_values: eav
    )
  end

  def request(sql, limit: nil)
    arguments = { sql: sql }
    arguments[:limit] = limit if limit
    JSON.parse(@server.handle_json(JSON.generate(
                                     jsonrpc: '2.0', id: 1, method: 'tools/call',
                                     params: { name: 'console_sql', arguments: arguments }
                                   ))).fetch('result')
  end

  [nil, 1].each do |limit|
    %w[: @ $ #].each do |prefix|
      it "refuses #{prefix} parameter comment camouflage before execution with limit #{limit.inspect}" do
        sql = "SELECT #{prefix}count(/*), secret AS visible, #{prefix}count(*/) FROM maintenance_records"
        expect(request(sql, limit: limit).fetch('isError')).to be(true)
        expect(@connection).not_to have_received(:select_all)
      end
    end

    %w[? ?12 :name @name $name].each do |token|
      it "refuses unsupported bind #{token} with limit #{limit.inspect}" do
        expect(request("SELECT #{token} FROM maintenance_records", limit: limit).fetch('isError')).to be(true)
        expect(@connection).not_to have_received(:select_all)
      end
    end

    it "refuses an unterminated comment before fetching with limit #{limit.inspect}" do
      expect(request('SELECT id FROM maintenance_records /*', limit: limit).fetch('isError')).to be(true)
      expect(@connection).not_to have_received(:select_all)
    end
  end

  ['SELECT * FROM maintenance_records ORDER BY 3',
   'SELECT maintenance_records.* FROM maintenance_records ORDER BY 3',
   'SELECT *, name, name FROM maintenance_records ORDER BY 3',
   'SELECT id, secret FROM maintenance_records ORDER BY +2',
   'SELECT id, secret FROM maintenance_records ORDER BY 0x2',
   'SELECT id, secret FROM maintenance_records ORDER BY ((+2))',
   'SELECT * FROM maintenance_records GROUP BY 3'].each do |sql|
    it "refuses unresolved protected positions: #{sql}" do
      expect(request(sql).fetch('isError')).to be(true)
      expect(@connection).not_to have_received(:select_all)
    end
  end

  [nil, 1].each do |limit|
    %w[secret rowid _rowid_ oid].each do |column|
      ["t.'#{column}'", "t . '#{column}'",
       "t/* qualifier */./* field */'#{column}'",
       "t-- qualifier\n.-- field\n'#{column}'"].each do |reference|
        ["SELECT #{reference} AS visible FROM maintenance_records t",
         "SELECT name FROM maintenance_records t WHERE #{reference} IS NOT NULL"].each do |sql|
          it "refuses single-quoted protected identifiers with limit #{limit.inspect}: #{sql}" do
            build_server(columns: [column == 'secret' ? 'secret' : 'id'])
            expect { @connection.raw_connection.execute(sql) }.not_to raise_error
            expect(request(sql, limit: limit).fetch('isError')).to be(true)
            expect(@connection).not_to have_received(:select_all)
          end
        end
      end
    end

    %w[ORDER GROUP].each do |clause|
      ['-(-2)', '- -2', '-(-0x2)', '- ( - ( +2 ) )', '+(-(-2))', '(-(-2))',
       '-/* sign */(-/* position */2)', "- -- sign\n-2"].each do |ordinal|
        sql = "SELECT id, secret FROM maintenance_records #{clause} BY #{ordinal}"
        it "refuses signed protected positions with limit #{limit.inspect}: #{sql}" do
          expect { @connection.raw_connection.execute(sql) }.not_to raise_error
          expect(request(sql, limit: limit).fetch('isError')).to be(true)
          expect(@connection).not_to have_received(:select_all)
        end

        it "retains signed public positions with limit #{limit.inspect}: #{clause} BY #{ordinal}" do
          public_sql = "SELECT id, name FROM maintenance_records #{clause} BY #{ordinal}"
          expect(request(public_sql, limit: limit).fetch('isError')).to be(false)
          expect(@connection).to have_received(:select_all)
        end
      end
    end
  end

  ["'t'.'secret'", "'t' . secret", "t.'name'"].each do |reference|
    it "conservatively refuses single-quoted identifier positions: #{reference}" do
      sql = "SELECT #{reference} AS visible FROM maintenance_records t"
      expect { @connection.raw_connection.execute(sql) }.not_to raise_error
      expect(request(sql).fetch('isError')).to be(true)
      expect(@connection).not_to have_received(:select_all)
    end
  end

  it 'refuses qualified single-quoted EAV values before fetching' do
    build_server(columns: [], eav: [{ key_column: 'name', value_column: 'secret', sensitive_keys: ['public'] }])
    expect(request("SELECT t.'secret' AS visible FROM maintenance_records t").fetch('isError')).to be(true)
    expect(@connection).not_to have_received(:select_all)
  end

  it 'retains standalone single-quoted literals and explicit public columns' do
    ["SELECT 'secret', 'rowid', '_rowid_', 'oid' FROM maintenance_records",
     "SELECT 't.''secret''' AS note FROM maintenance_records",
     "SELECT name FROM maintenance_records WHERE 'secret' = 'secret' ORDER BY name",
     'SELECT name FROM maintenance_records GROUP BY name',
     "SELECT name /* t.'secret' */ FROM maintenance_records -- t.'rowid'"].each do |sql|
      expect(request(sql).fetch('isError')).to be(false)
    end
  end

  it 'refuses star positions with only EAV protection' do
    build_server(columns: [], eav: [{ key_column: 'name', value_column: 'secret', sensitive_keys: ['public'] }])
    expect(request('SELECT *, name, name FROM maintenance_records ORDER BY 3').fetch('isError')).to be(true)
    expect(@connection).not_to have_received(:select_all)
  end

  it 'retains public ordering and genuine comment/literal syntax' do
    ['SELECT id, name FROM maintenance_records ORDER BY +2',
     "SELECT ':count(/*) @x $x #x ?' FROM maintenance_records /* :ignored */",
     'SELECT name FROM maintenance_records -- :ignored'].each do |sql|
      expect(request(sql).fetch('isError')).to be(false)
    end
  end

  it 'permits star ordinals when no protection is configured' do
    build_server(columns: [])
    expect(request('SELECT * FROM maintenance_records ORDER BY 3').fetch('isError')).to be(false)
  end

  it 'keeps the pseudo-column refusal conservative for shadowing and WITHOUT ROWID tables' do
    @connection.execute('CREATE TABLE maintenance_shadow (secret INTEGER PRIMARY KEY, rowid TEXT) WITHOUT ROWID')
    @connection.execute("INSERT INTO maintenance_shadow VALUES (1, 'public')")
    expect(request('SELECT rowid FROM maintenance_shadow').fetch('isError')).to be(true)
    expect(@connection).not_to have_received(:select_all)
    build_server(columns: [])
    expect(request('SELECT rowid FROM maintenance_shadow').fetch('isError')).to be(false)
  end

  it 'preserves public derived duplicate columns' do
    sql = 'SELECT * FROM (SELECT name, name FROM maintenance_records) AS d'
    expect(request(sql).fetch('isError')).to be(false)
  end

  it 'refuses ambiguous physical suffixed EAV keys and values' do
    @connection.add_column(:maintenance_records, 'key:1', :string)
    @connection.add_column(:maintenance_records, 'value:1', :string)
    @connection.execute('UPDATE maintenance_records SET "key:1" = name, "value:1" = secret')
    build_server(columns: [], eav: [{ key_column: 'key:1', value_column: 'value:1', sensitive_keys: ['public'] }])
    joined = 'SELECT * FROM maintenance_records a JOIN maintenance_records b ON a.id = b.id'
    response = request("SELECT * FROM (#{joined}) AS d")
    expect(response.fetch('isError')).to be(true)
    expect(response.to_json).not_to include('fictional-private')
  end

  %w[rowid _rowid_ oid].each do |name|
    [name, "\"#{name}\"", "maintenance_records.#{name}", "#{name} + 0"].each do |expression|
      it "refuses unresolved primary-key aliases: #{expression}" do
        build_server(columns: ['id'])
        expect(request("SELECT #{expression} AS visible FROM maintenance_records").fetch('isError')).to be(true)
        expect(@connection).not_to have_received(:select_all)
      end
    end

    it "refuses #{name} predicates with primary-key protection" do
      build_server(columns: ['id'])
      expect(request("SELECT name FROM maintenance_records WHERE #{name} = 1").fetch('isError')).to be(true)
      expect(@connection).not_to have_received(:select_all)
    end
  end

  it 'refuses ambiguous renamed physical suffixed columns in derived tables and CTEs' do
    @connection.add_column(:maintenance_records, 'token:1', :string)
    @connection.execute('UPDATE maintenance_records SET "token:1" = secret')
    build_server(columns: ['token:1'])
    joined = 'SELECT * FROM maintenance_records a JOIN maintenance_records b ON a.id = b.id'
    ["SELECT * FROM (#{joined}) AS d", "WITH d AS (#{joined}) SELECT * FROM d"].each do |sql|
      response = request(sql)
      expect(response.fetch('isError')).to be(true)
      expect(response.to_json).not_to include('fictional-private')
    end
  end
end
