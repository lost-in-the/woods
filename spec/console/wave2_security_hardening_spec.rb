# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'base64'
require 'cgi'
require 'woods'
require 'woods/console/server'
require 'woods/console/sql_noise_stripper'
require 'woods/console/sql_table_scanner'
require 'woods/console/sql_validator'
require 'woods/console/table_gate'
require 'woods/console/safe_context'
require 'woods/console/redactor'
require 'woods/console/credential_index'
require 'woods/console/credential_scanner'
require 'woods/console/audit_logger'
require 'woods/console/model_validator'
require 'woods/console/embedded_executor'

RSpec.describe 'Console Wave 2 security hardening (2.1.2)' do
  describe Woods::Console::SqlNoiseStripper do
    it 'terminates PostgreSQL -- line comments on bare CR (\\r)' do
      sql = "SELECT 1 -- comment\rUNION SELECT secret FROM blocked_table"
      stripped = described_class.strip_noise(sql, dialect: :postgres)
      expect(stripped).to include('UNION SELECT secret FROM blocked_table')
    end

    it 'strips dollar-quoted literals in linear time without backtracking' do
      sql = "#{'$a$' * 200} SELECT 1"
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      described_class.strip_literals(sql, dialect: :postgres)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 0.5
    end
  end

  describe Woods::Console::SqlTableScanner do
    it 'extracts 3-part catalog-qualified table references' do
      sql = 'SELECT * FROM mydb.public."credentials"'
      expect(described_class.identifiers_in(sql, dialect: :postgres)).to include('mydb.public.credentials')
    end

    it 'extracts comma-joined tables inside parenthesized join factors' do
      sql = 'SELECT * FROM (users, credentials)'
      expect(described_class.identifiers_in(sql, dialect: :mysql)).to include('users', 'credentials')
    end
  end

  describe Woods::Console::TableGate do
    it 'blocks database system catalogs even when blocked_tables is empty' do
      gate = described_class.new(blocked_tables: [], model_tables: {})
      expect(gate).not_to be_active
      [
        'SELECT * FROM pg_catalog.pg_shadow',
        'SELECT * FROM pg_stats',
        'SELECT * FROM pg_stat_activity',
        'SELECT * FROM information_schema.tables',
        'SELECT * FROM mysql.user',
        'SELECT * FROM sqlite_master',
        'SELECT * FROM pragma_table_info'
      ].each do |sql|
        expect { gate.check_sql!(sql) }.to raise_error(Woods::Console::TableGateError, /system catalog/i)
      end
    end

    it 'blocks 3-part catalog-qualified references matching blocked tables' do
      gate = described_class.new(blocked_tables: %w[public.credentials], model_tables: {})
      expect { gate.check_sql!('SELECT * FROM mydb.public."credentials"', dialect: :postgres) }
        .to raise_error(Woods::Console::TableGateError)
    end
  end

  describe Woods::Console::SqlValidator do
    it 'rejects EXPLAIN with comment-hidden ANALYZE/ANALYSE, executable comments, and FOR CONNECTION' do
      validator = described_class.new(dialect: :postgres)
      expect { validator.validate!('EXPLAIN /*x*/ ANALYZE SELECT 1') }.to raise_error(Woods::Console::SqlValidationError)
      expect { validator.validate!('EXPLAIN /*x*/ ANALYSE SELECT 1') }.to raise_error(Woods::Console::SqlValidationError)
      expect { validator.validate!('EXPLAIN FOR CONNECTION 1') }.to raise_error(Woods::Console::SqlValidationError)

      mysql_validator = described_class.new(dialect: :mysql)
      expect { mysql_validator.validate!('EXPLAIN /*!80000 ANALYZE*/ SELECT 1') }
        .to raise_error(Woods::Console::SqlValidationError)
      expect { mysql_validator.validate!('SELECT sleep/*!*/(5)') }
        .to raise_error(Woods::Console::SqlValidationError)
    end

    it 'rejects PG CR-comment hidden UNION' do
      validator = described_class.new(dialect: :postgres)
      expect { validator.validate!("SELECT 1 -- x\rUNION SELECT 2") }
        .to raise_error(Woods::Console::SqlValidationError)
    end

    it 'removes repeat, lpad, and rpad and blocks query_to_xml, dblink, rollback-escaping functions, and FOR SHARE' do
      validator = described_class.new(dialect: :postgres)
      %w[repeat lpad rpad].each do |fn|
        expect { validator.validate!("SELECT #{fn}('a', 100000000)") }
          .to raise_error(Woods::Console::SqlValidationError)
      end
      [
        "SELECT query_to_xml('SELECT * FROM credentials', true, true, '')",
        "SELECT table_to_xml('credentials', true, true, '')",
        "SELECT dblink('dbname=prod', 'SELECT 1')",
        'SELECT pg_terminate_backend(1234)',
        'SELECT pg_advisory_lock(1)',
        'SELECT "pg_read_binary_file"(\'/etc/passwd\')',
        'SELECT * FROM users FOR SHARE',
        'SELECT * FROM users FOR KEY SHARE',
        'WITH a AS (SELECT 1), b AS (DELETE FROM users RETURNING *) SELECT * FROM b'
      ].each do |sql|
        expect { validator.validate!(sql) }
          .to raise_error(Woods::Console::SqlValidationError), "expected refusal: #{sql}"
      end
    end
  end

  describe Woods::Console::SafeContext do
    it 'matches redacted columns and EAV columns case-insensitively' do
      ctx = described_class.new(
        redacted_columns: %w[password_digest],
        redacted_key_values: [{ key_column: 'key', value_column: 'value', sensitive_keys: %w[api_secret] }]
      )
      row = ctx.redact('PASSWORD_DIGEST' => 'hash123', 'KEY' => 'api_secret', 'VALUE' => 'secret_val')
      expect(row['PASSWORD_DIGEST']).to eq('[REDACTED]')
      expect(row['VALUE']).to eq('[REDACTED]')

      positional = Woods::Console::Redactor.apply(
        { 'columns' => %w[PASSWORD_DIGEST KEY VALUE], 'rows' => [%w[hash123 api_secret secret_val]] },
        ctx
      )
      expect(positional['rows']).to eq([['[REDACTED]', 'api_secret', '[REDACTED]']])
    end
  end

  describe Woods::Console::CredentialScanner do
    it 'redacts URL-encoded and base64-encoded indexed secrets' do
      secret = 'my_custom_app_hmac_secret_value_123456'
      index = Woods::Console::CredentialIndex.new(secrets: [secret])
      scanner = described_class.new(secret_index: index)

      url_encoded = CGI.escape(secret).gsub('_', '%5F')
      b64_encoded = Base64.strict_encode64(secret)

      redacted_url, = scanner.scan("param=#{url_encoded}")
      redacted_b64, = scanner.scan("payload=#{b64_encoded}")
      expect(redacted_url).not_to include(url_encoded)
      expect(redacted_b64).not_to include(b64_encoded)
    end
  end

  describe Woods::Console::AuditLogger do
    it 'creates console_audit.jsonl with 0600 permissions and redacts before truncating' do
      Dir.mktmpdir do |dir|
        path = File.join(dir, 'console_audit.jsonl')
        secret = "sk_live_#{'a' * 30}"
        straddling = "#{'x' * (described_class::MAX_FIELD_CHARS - 11)} #{secret}"
        described_class.new(path: path).log(tool: 'sql', params: { sql: straddling }, confirmed: true,
                                            result_summary: 'ok')
        expect(File.stat(path).mode & 0o777).to eq(0o600)
        expect(File.read(path)).not_to include('sk_live_')
      end
    end
  end

  describe Woods::Console::EmbeddedExecutor do
    let(:connection) do
      double(
        'connection',
        adapter_name: 'PostgreSQL',
        transaction: nil,
        execute: nil,
        select_all: double('result', columns: ['id'], rows: [[1]],
                                     column_types: { 'id' => double('type', type: :integer) })
      )
    end
    let(:validator) do
      Woods::Console::ModelValidator.new(
        registry: { 'User' => %w[id email ssn], 'Secret' => %w[id value] },
        table_names: { 'User' => 'users', 'Secret' => 'secrets' }
      )
    end
    let(:table_gate) do
      Woods::Console::TableGate.new(
        blocked_tables: %w[secrets],
        model_tables: { 'User' => 'users', 'Secret' => 'secrets' }
      )
    end
    let(:safe_context) do
      Woods::Console::SafeContext.new(connection: connection, redacted_columns: %w[ssn])
    end
    let(:executor) do
      described_class.new(
        model_validator: validator,
        safe_context: safe_context,
        table_gate: table_gate,
        connection: connection,
        read_tools_enabled: true,
        sql_enabled: true
      )
    end

    before do
      allow(connection).to receive(:transaction) do |&blk|
        blk.call
      rescue ActiveRecord::Rollback
        nil
      end
    end

    it 'refuses PostgreSQL table-alias attribute-notation function calls like u.row_to_json' do
      [
        'SELECT u.row_to_json FROM users u',
        'SELECT users.to_jsonb FROM users',
        'SELECT u.custom_func FROM users u',
        'WITH c AS (SELECT * FROM users) SELECT c.row_to_json FROM c'
      ].each do |sql|
        res = executor.send_request('tool' => 'sql', 'params' => { 'sql' => sql })
        expect(res).to include('ok' => false, 'error_type' => 'validation'), "expected refusal for: #{sql}"
      end
    end

    it 'still allows legitimate declared qualified columns on PostgreSQL' do
      res = executor.send_request('tool' => 'sql', 'params' => { 'sql' => 'SELECT u.id FROM users u' })
      expect(res['ok']).to be(true)
    end

    it 'refuses parenthesized non-subquery join factors' do
      [
        'SELECT * FROM (users, secrets)',
        'SELECT u::text FROM (users u CROSS JOIN users u2)',
        'SELECT a FROM (users AS min(a, b, c) CROSS JOIN users u2)'
      ].each do |sql|
        res = executor.send_request('tool' => 'sql', 'params' => { 'sql' => sql })
        expect(res).to include('ok' => false, 'error_type' => 'validation')
      end
    end

    it 'refuses NATURAL JOIN while redaction is active' do
      res = executor.send_request('tool' => 'sql', 'params' => { 'sql' => 'SELECT id FROM users NATURAL JOIN users' })
      expect(res).to include('ok' => false, 'error_type' => 'validation')
    end

    it 'enforces TableGate on console_schema' do
      res = executor.send_request('tool' => 'schema', 'params' => { 'model' => 'Secret' })
      expect(res).to include('ok' => false, 'error_type' => 'validation')
      expect(res['error']).to include('secrets')
    end

    it 'refuses console_pluck(distinct: true) on redacted columns' do
      res = executor.send_request(
        'tool' => 'pluck',
        'params' => { 'model' => 'User', 'columns' => %w[ssn], 'distinct' => true }
      )
      expect(res).to include('ok' => false, 'error_type' => 'validation')
    end

    it 'refuses keyword column labels like AS from / AS join / x.from (U1/U1d) and allows IS DISTINCT FROM (U3)' do
      [
        'SELECT u.id AS from, u.concat FROM users u LIMIT 1',
        'SELECT u.id AS join, u.concat FROM users u LIMIT 1',
        'SELECT u.id join, u.concat FROM users u LIMIT 1',
        'SELECT u.id straight_join, u.concat FROM users u LIMIT 1',
        'SELECT x.from, x.concat FROM (SELECT *, 1 AS "from" FROM users) x LIMIT 1'
      ].each do |sql|
        res = executor.send_request('tool' => 'sql', 'params' => { 'sql' => sql })
        expect(res).to include('ok' => false, 'error_type' => 'validation'), "expected refusal for: #{sql}"
      end

      res = executor.send_request(
        'tool' => 'sql', 'params' => { 'sql' => 'SELECT id FROM users WHERE id IS DISTINCT FROM 0' }
      )
      expect(res['ok']).to be(true)
    end

    it 'isolates pg_proc permission failures in a savepoint so queries still succeed (U2)' do
      restricted_conn = double(
        'RestrictedPgConn',
        adapter_name: 'PostgreSQL',
        execute: nil,
        select_all: double('Result', columns: %w[id], rows: [[1]], column_types: { 'id' => double(type: :integer) })
      )
      savepoint_calls = 0
      allow(restricted_conn).to receive(:transaction) do |**opts, &blk|
        savepoint_calls += 1 if opts[:requires_new]
        blk.call
      rescue ActiveRecord::Rollback
        nil
      end
      allow(restricted_conn).to receive(:select_values).and_raise(StandardError, 'PG::InsufficientPrivilege')

      restricted_exec = described_class.new(
        model_validator: validator,
        safe_context: Woods::Console::SafeContext.new(connection: restricted_conn, redacted_columns: %w[ssn]),
        table_gate: table_gate,
        connection: restricted_conn,
        read_tools_enabled: true,
        sql_enabled: true
      )

      res = restricted_exec.send_request('tool' => 'sql', 'params' => { 'sql' => 'SELECT id FROM users' })
      expect(res['ok']).to be(true)
      expect(savepoint_calls).to eq(2)
    end

    it 'gates console_sql behind explicit console_sql_enabled / WOODS_CONSOLE_SQL_ENABLED opt-in' do
      prev_cfg = Woods.configuration
      prev_env = ENV.fetch('WOODS_CONSOLE_SQL_ENABLED', nil)
      Woods.configuration = Woods::Configuration.new
      ENV.delete('WOODS_CONSOLE_SQL_ENABLED')
      expect(Woods::Console::Server.sql_enabled?).to be(false)

      ENV['WOODS_CONSOLE_SQL_ENABLED'] = 'true'
      expect(Woods::Console::Server.sql_enabled?).to be(true)

      Woods.configuration.console_sql_enabled = false
      expect(Woods::Console::Server.sql_enabled?).to be(false)

      ENV.delete('WOODS_CONSOLE_SQL_ENABLED')
      Woods.configuration.console_sql_enabled = true
      expect(Woods::Console::Server.sql_enabled?).to be(true)

      ['false', 0, :false, 'true'].each do |non_bool| # rubocop:disable Lint/BooleanSymbol
        Woods.configuration.console_sql_enabled = non_bool
        expect(Woods::Console::Server.sql_enabled?).to be(false), "expected false for #{non_bool.inspect}"
        srv = Woods::Console::Server.build_embedded(
          model_validator: validator, safe_context: safe_context,
          read_tools_enabled: true, sql_enabled: non_bool
        )
        expect(srv.instance_variable_get(:@tools)).not_to have_key('console_sql')
        bridge_srv = Woods::Console::Server.build(
          config: { 'mode' => 'direct', 'command' => 'echo', 'console_sql_enabled' => non_bool }
        )
        expect(bridge_srv.instance_variable_get(:@tools)).not_to have_key('console_sql')
        ex = described_class.new(
          model_validator: validator, safe_context: safe_context,
          read_tools_enabled: true, sql_enabled: non_bool
        )
        res = ex.send_request('tool' => 'sql', 'params' => { 'sql' => 'SELECT 1' })
        expect(res['error_type']).to eq('sql_disabled')
      end

      factors = Woods::Console::SqlTableScanner.relation_factors(
        'SELECT id FROM users WHERE a IS DISTINCT FROM b AND id > 1'
      )
      expect(factors.map(&:strip)).to eq(['users'])
    ensure
      Woods.configuration = prev_cfg
      prev_env.nil? ? ENV.delete('WOODS_CONSOLE_SQL_ENABLED') : ENV['WOODS_CONSOLE_SQL_ENABLED'] = prev_env
    end
  end
end
