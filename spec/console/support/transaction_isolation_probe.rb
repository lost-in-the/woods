# frozen_string_literal: true

# Run only against a disposable database. By default use a fresh SQLite file;
# WOODS_CONSOLE_TRANSACTION_DB_URL selects a disposable PostgreSQL/MySQL database.
require 'json'
require 'stringio'
require 'logger'
require 'tmpdir'
require 'rails'
require 'active_record/railtie'
require 'rack/mock'
require 'woods'
require 'woods/console/server'
require 'woods/console/rack_middleware'

class ConsoleTransactionProbeApp < Rails::Application
  config.eager_load = false
  config.logger = Logger.new(IO::NULL)
  config.secret_key_base = 'console-transaction-probe-fictional-secret'
end

class ConsoleTransactionEvent < ActiveRecord::Base
  self.table_name = 'woods_console_transaction_events'
end

class ConsoleTransactionRecord < ActiveRecord::Base
  self.table_name = 'woods_console_transaction_records'
  class_attribute :observed_callbacks, default: 0
  after_find do
    self.class.observed_callbacks += 1
    ConsoleTransactionEvent.create!(label: 'callback')
  end
end

# Backend-specific isolation checks share the same fixture and dispatch helpers.
module ConsoleTransactionBackendChecks
  def outer_work
    @connection.transaction do
      ConsoleTransactionEvent.create!(label: 'outer')
      read_and_check('find', expected: ['outer'])
    end
    assert(ConsoleTransactionEvent.pluck(:label) == ['outer'], 'outer work was changed')
  end

  def error_recovery
    @connection.transaction do
      result = dispatch('sql', { sql: 'SELECT missing_fixture_column FROM woods_console_transaction_records' })
      assert(result.dig('result', 'isError') == true, 'invalid read did not fail')
      assert(@connection.select_value('SELECT 1').to_i == 1, 'outer transaction is unusable')
    end
  end

  def timeout_restoration
    family = Woods::Console::AdapterFamily.for(@connection)
    return if family == :sqlite

    query = family == :postgres ? 'SHOW statement_timeout' : 'SELECT @@SESSION.max_execution_time'
    original = @connection.select_value(query)
    begin
      @connection.transaction do
        sql = family == :postgres ? "SET LOCAL statement_timeout = '1700ms'" : 'SET max_execution_time = 1700'
        @connection.execute(sql)
        before = @connection.select_value(query)
        @context.execute { |conn| assert(conn.select_value('SELECT 1').to_i == 1, 'read failed') }
        assert(@connection.select_value(query) == before, 'Console timeout escaped rollback')
      end
    ensure
      @connection.execute("SET max_execution_time = #{Integer(original)}") if family == :mysql
    end
    assert(@connection.select_value(query) == original, 'connection timeout not restored')
  end

  def concurrent_leases
    # Warm the lazy Rack server before concurrent reads; callback tests above
    # establish rollback separately, avoiding SQLite writer contention here.
    dispatch('count', { model: 'ConsoleTransactionRecord' }, rack: true)
    busy = @pool.stat.fetch(:busy)
    failures = Queue.new
    threads = Array.new(12) do
      Thread.new do
        5.times do
          result = dispatch('count', { model: 'ConsoleTransactionRecord' }, rack: true)
          assert(result.dig('result', 'isError') == false, 'concurrent read failed')
        end
      rescue StandardError => e
        failures << e.message
      end
    end
    threads.each(&:join)
    assert(failures.empty?, 'concurrent Rack request failed')
    assert(@pool.stat.fetch(:busy) == busy, 'connection lease leaked')
  end
end

# Exercise the same packaged dispatch through direct and guarded HTTP entry points.
module ConsoleTransactionTransport
  TOKEN = 'fictional-console-transaction-token-00000000'
  PROTOCOL = '2025-06-18'

  def request(tool, args)
    { jsonrpc: '2.0', id: 1, method: 'tools/call', params: {
      name: "console_#{tool}", arguments: args,
      _meta: { 'io.modelcontextprotocol/protocolVersion' => PROTOCOL,
               'io.modelcontextprotocol/clientInfo' => { 'name' => 'transaction-probe', 'version' => '1' },
               'io.modelcontextprotocol/clientCapabilities' => {} }
    } }
  end

  def dispatch(tool, args, rack: false)
    payload = JSON.generate(request(tool, args))
    return JSON.parse(@server.handle_json(payload)) unless rack

    env = Rack::MockRequest.env_for('/mcp/console', method: 'POST', input: payload,
                                                    'CONTENT_TYPE' => 'application/json',
                                                    'HTTP_ACCEPT' => 'application/json, text/event-stream',
                                                    'HTTP_MCP_PROTOCOL_VERSION' => PROTOCOL,
                                                    'HTTP_MCP_METHOD' => 'tools/call',
                                                    'HTTP_MCP_NAME' => "console_#{tool}",
                                                    'HTTP_AUTHORIZATION' => "Bearer #{TOKEN}",
                                                    'HTTP_MCP_SESSION_ID' => @session_id)
    status, _headers, body = @rack.call(env)
    assert(status == 200, "HTTP #{status}")
    text = read_rack_body(body)
    event = text.lines.find { |line| line.start_with?('data: ') }
    JSON.parse(event ? event.delete_prefix('data: ') : text)
  end

  def read_rack_body(body)
    if body.respond_to?(:call)
      stream = StringIO.new
      body.call(stream)
      stream.string
    else
      body.each_with_object(+'') { |chunk, text| text << chunk }
    end
  ensure
    body.close if body.respond_to?(:close)
  end

  def initialize_rack_session
    payload = JSON.generate(jsonrpc: '2.0', id: 0, method: 'initialize', params: {
                              protocolVersion: PROTOCOL, capabilities: {}, clientInfo: { name: 'transaction-probe',
                                                                                         version: '1' }
                            })
    env = Rack::MockRequest.env_for('/mcp/console', method: 'POST', input: payload,
                                                    'CONTENT_TYPE' => 'application/json',
                                                    'HTTP_ACCEPT' => 'application/json, text/event-stream',
                                                    'HTTP_AUTHORIZATION' => "Bearer #{TOKEN}")
    status, headers, body = @rack.call(env)
    body.close if body.respond_to?(:close)
    assert(status == 200, "initialize HTTP #{status}")
    @session_id = headers['mcp-session-id'] || headers['Mcp-Session-Id']
    assert(@session_id, 'session ID missing')
  end
end

# Keep the probe in its own process: Rails boot, adapter leases and callbacks
# must not inherit a unit spec's doubles or another fixture application's state.
class ConsoleTransactionProbe
  include ConsoleTransactionBackendChecks
  include ConsoleTransactionTransport

  def initialize(directory)
    boot_application(directory)
    prepare_database
    build_server
    @rack = Woods::Console::RackMiddleware.new(->(_env) { [404, {}, []] })
    initialize_rack_session
    @checks = []
    @failures = []
  end

  def boot_application(directory)
    Woods.configuration = Woods::Configuration.new
    Woods.configure do |config|
      config.console_mcp_enabled = true
      config.console_mcp_http_enabled = true if config.respond_to?(:console_mcp_http_enabled=)
      config.console_mcp_token = TOKEN
      config.console_embedded_read_tools = true
    end
    ConsoleTransactionProbeApp.config.root = directory
    ENV['DATABASE_URL'] = ENV.fetch('WOODS_CONSOLE_TRANSACTION_DB_URL') do
      "sqlite3:#{File.join(directory, 'probe.sqlite3')}?pool=5&timeout=5000"
    end
    ConsoleTransactionProbeApp.initialize!
  end

  def prepare_database
    ActiveRecord::Base.establish_connection(ENV.fetch('DATABASE_URL'))
    @pool = ActiveRecord::Base.connection_pool
    @connection = ActiveRecord::Base.connection
    @connection.create_table(:woods_console_transaction_records, force: true) { |t| t.string :label }
    @connection.create_table(:woods_console_transaction_events, force: true) { |t| t.string :label }
    @record_id = ConsoleTransactionRecord.create!(label: 'fixture').id
    @context = Woods::Console::SafeContext.new(pool: @pool)
  end

  def build_server
    @server = Woods::Console::Server.build_embedded(
      model_validator: Woods::Console::ModelValidator.new(
        registry: { 'ConsoleTransactionRecord' => ConsoleTransactionRecord.column_names },
        table_names: { 'ConsoleTransactionRecord' => ConsoleTransactionRecord.table_name }
      ), safe_context: @context, read_tools_enabled: true,
      model_tables: { 'ConsoleTransactionRecord' => ConsoleTransactionRecord.table_name }
    )
  end

  def run
    ordinary_reads
    check('rack_standalone') { read_and_check('find', rack: true) }
    check('rack_ambient') { @connection.transaction { read_and_check('find', rack: true) } }
    check('non_joinable_fixture') do
      @connection.transaction(joinable: false) { read_and_check('find') }
    end
    check('outer_work') { outer_work }
    check('error_recovery') { error_recovery }
    timeout_supported = Woods::Console::AdapterFamily.for(@connection) != :sqlite
    check('timeout_restoration') { timeout_restoration } if timeout_supported
    check('concurrent_leases') { concurrent_leases }
    { adapter: @connection.adapter_name, checks: @checks, failures: @failures,
      skipped: timeout_supported ? [] : ['timeout_restoration: SQLite has no statement timeout'] }
  ensure
    @connection.drop_table(:woods_console_transaction_records, if_exists: true)
    @connection.drop_table(:woods_console_transaction_events, if_exists: true)
    @pool.disconnect!
  end

  private

  def ordinary_reads
    %w[find sample].each do |tool|
      check("dispatch_#{tool}_standalone") { read_and_check(tool) }
      check("dispatch_#{tool}_ambient") { @connection.transaction { read_and_check(tool) } }
    end
  end

  def check(name)
    ConsoleTransactionEvent.delete_all
    yield
    @checks << name
  rescue StandardError => e
    @failures << { check: name, error: "#{e.class}: #{e.message}" }
  end

  def assert(condition, message)
    raise message unless condition
  end

  def read_and_check(tool, rack: false, expected: [])
    before = ConsoleTransactionRecord.observed_callbacks
    args = { model: 'ConsoleTransactionRecord' }
    args[:id] = @record_id if tool == 'find'
    result = dispatch(tool, args, rack: rack)
    assert(result.dig('result', 'isError') == false, "read failed: #{result}")
    assert(ConsoleTransactionRecord.observed_callbacks > before, 'read callback did not run')
    assert(ConsoleTransactionEvent.pluck(:label) == expected, 'Console callback write escaped rollback')
  end
end

Dir.mktmpdir('woods-console-transactions') do |directory|
  puts JSON.generate(ConsoleTransactionProbe.new(directory).run)
end
