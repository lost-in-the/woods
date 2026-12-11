# frozen_string_literal: true

# Fictional data only. The caller must supply a disposable database, or this
# probe creates a temporary SQLite file. No application database is consulted.
require 'json'
require 'logger'
require 'tmpdir'
require 'rails'
require 'active_record/railtie'
require 'woods'
require 'woods/console/server'
require_relative 'response_budget_identity_checks'

class ConsoleBudgetProbeApp < Rails::Application
  config.eager_load = false
  config.logger = Logger.new(IO::NULL)
  config.secret_key_base = 'fictional-console-budget-probe-only'
end

class ConsoleBudgetRecord < ActiveRecord::Base
  self.table_name = 'woods_console_budget_records'
end

# Real adapter results through the packaged Console dispatch/rendering path.
class ConsoleBudgetProbe # rubocop:disable Metrics/ClassLength
  include ResponseBudgetIdentityChecks

  def initialize(directory) # rubocop:disable Metrics/MethodLength,Metrics/AbcSize
    Woods.configuration = Woods::Configuration.new
    ConsoleBudgetProbeApp.config.root = directory
    ENV['DATABASE_URL'] = ENV.fetch('WOODS_CONSOLE_BUDGET_DB_URL') do
      "sqlite3:#{File.join(directory, 'probe.sqlite3')}"
    end
    ConsoleBudgetProbeApp.initialize!
    ActiveRecord::Base.establish_connection(ENV.fetch('DATABASE_URL'))
    @connection = ActiveRecord::Base.connection
    @connection.create_table(:woods_console_budget_records, force: true) do |table|
      table.text :body, limit: 4 * 1024 * 1024
      table.string :private_note
      table.string :setting_key
      table.string :setting_value
      table.timestamps
    end
    @server = Woods::Console::Server.build_embedded(
      model_validator: Woods::Console::ModelValidator.new(
        registry: { 'ConsoleBudgetRecord' => ConsoleBudgetRecord.column_names },
        table_names: { 'ConsoleBudgetRecord' => ConsoleBudgetRecord.table_name }
      ), safe_context: Woods::Console::SafeContext.new(pool: ActiveRecord::Base.connection_pool),
      read_tools_enabled: true,
      sql_enabled: true,
      model_tables: { 'ConsoleBudgetRecord' => ConsoleBudgetRecord.table_name }
    )
    @checks = []
  end

  def dispatch(name, args)
    request = { jsonrpc: '2.0', id: 1, method: 'tools/call', params: {
      name: "console_#{name}", arguments: args,
      _meta: { 'io.modelcontextprotocol/protocolVersion' => '2026-07-28',
               'io.modelcontextprotocol/clientInfo' => { 'name' => 'budget-probe', 'version' => '1' },
               'io.modelcontextprotocol/clientCapabilities' => {} }
    } }
    JSON.parse(@server.handle_json(JSON.generate(request))).fetch('result')
  end

  def assert(condition, message)
    raise message unless condition
  end

  def run
    duplicate_headers
    row_caps
    wide_cells
    aggregate_cell
    large_collection
    { adapter: @connection.adapter_name, checks: @checks, repetitions: @measurements }
  ensure
    @connection.drop_table(:woods_console_budget_records, if_exists: true)
    ActiveRecord::Base.connection_pool.disconnect!
  end

  def row_caps # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
    ConsoleBudgetRecord.insert_all!(Array.new(1100) do
      { body: 'ordinary fixture', created_at: Time.now, updated_at: Time.now }
    end)
    sql = 'SELECT id FROM woods_console_budget_records'
    result = dispatch('sql', sql: sql)
    assert(result['isError'] == false, 'default SQL refused')
    text = result.fetch('content').first.fetch('text')
    assert(text.match?(/\*\*count:\*\* 1000\b/), 'default row cap absent')
    assert(text.include?('**truncated:** true'), 'default cap not disclosed')
    result = dispatch('sql', sql: sql, limit: 3)
    assert(result['isError'] == false, 'explicit SQL cap refused')
    assert(result['content'].first['text'].match?(/\*\*count:\*\* 3\b/), 'explicit row count mismatch')
    result = dispatch('sql', sql: "#{sql} LIMIT 2")
    assert(result['content'].first['text'].match?(/\*\*count:\*\* 2\b/), 'inner limit lost')
    assert(result['content'].first['text'].include?('**truncated:** false'), 'smaller caller limit marked partial')
    result = dispatch('sql', sql: "#{sql} LIMIT 1200")
    assert(result['content'].first['text'].include?('**truncated:** true'), 'larger caller limit silently capped')
    [-1, 0, 20_000].each do |invalid|
      result = dispatch('sql', sql: sql, limit: invalid)
      assert(result['isError'] == true, 'invalid limit executed')
    end
    explain_caps(sql)
    @checks << 'default_and_explicit_sql_caps_explain'
  end

  def explain_caps(sql)
    [nil, 3].each do |limit|
      args = { sql: "EXPLAIN #{sql}" }
      args[:limit] = limit if limit
      result = dispatch('sql', args)
      assert(result['isError'] == false, 'EXPLAIN refused')
      assert(result['content'].first['text'].match?(/\*\*row_limit_applied:\*\* false/), 'EXPLAIN cap status absent')
    end
  end

  def wide_cells # rubocop:disable Metrics/AbcSize,Metrics/MethodLength
    ConsoleBudgetRecord.delete_all
    cell = 'fictional-wide-cell-' * 55_000
    ConsoleBudgetRecord.insert_all!(Array.new(25) { { body: cell, created_at: Time.now, updated_at: Time.now } })
    @measurements = Array.new(10) do
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = dispatch('sample', model: 'ConsoleBudgetRecord', limit: 25)
      text = result.fetch('content').first.fetch('text')
      assert(result['isError'] == false && text.include?('value_omitted'), 'wide sample not omitted')
      assert(!text.include?('fictional-wide-cell'), 'wide sample exposed a prefix')
      { elapsed_ms: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000).round,
        tool_bytes: JSON.generate(result).bytesize, hwm_kib: hwm_kib }
    end
    @checks << 'ten_wide_sample_calls'
    %w[find pluck recent].each do |name|
      args = { model: 'ConsoleBudgetRecord' }
      args[:id] = ConsoleBudgetRecord.first.id if name == 'find'
      args[:columns] = ['body'] if name == 'pluck'
      result = dispatch(name, args)
      assert(result['isError'] == false, "#{name} refused")
      assert(result['content'].first['text'].include?('value_omitted'), "#{name} not bounded")
    end
    @checks << 'default_surface_wide_values'
  end

  def aggregate_cell
    postgres = @connection.adapter_name == 'PostgreSQL'
    @connection.execute('SET SESSION group_concat_max_len = 33554432') if @connection.adapter_name == 'Mysql2'
    expression = postgres ? "string_agg(body, ',')" : 'group_concat(body)'
    result = dispatch('sql', sql: "SELECT #{expression} AS combined FROM woods_console_budget_records")
    text = result.fetch('content').first.fetch('text')
    assert(result['isError'] == false && text.include?('value_omitted'), 'aggregate cell not bounded')
    assert(!text.include?('fictional-wide-cell'), 'aggregate exposed prefix')
    @checks << 'aggregate_wide_cell'
  end

  def large_collection
    ConsoleBudgetRecord.delete_all
    ConsoleBudgetRecord.insert_all!(Array.new(1000) do
      { body: 'ordinary' * 1000, created_at: Time.now, updated_at: Time.now }
    end)
    result = dispatch('sql', sql: 'SELECT body FROM woods_console_budget_records')
    assert(result['isError'] == true, 'large collection not refused')
    assert(result['content'].first['text'].include?('response_budget_exceeded'), 'untyped budget refusal')
    @checks << 'large_collection_refusal'
  end

  def hwm_kib
    return nil unless File.file?('/proc/self/status')

    File.read('/proc/self/status')[/^VmHWM:\s+(\d+)/, 1]&.to_i
  end
end

Dir.mktmpdir('woods-console-budget') { |directory| puts JSON.generate(ConsoleBudgetProbe.new(directory).run) }
