# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'woods'
require 'woods/console/embedded_executor'
require 'woods/console/sql_table_scanner'
require 'woods/console/table_gate'
require 'woods/console/server'
require 'woods/extractors/configuration_extractor'
require 'woods/extractors/middleware_argument'
require 'woods/extractors/package_extractor'
require 'woods/git_command'
require 'woods/git_history'
require 'woods/git_provenance'
require 'woods/mcp/origin_policy'
require 'woods/storage/qdrant'
require 'woods/util/host_guard'

RSpec.describe 'Wave 2 security hardening (2.1.2)' do
  describe Woods::GitCommand do
    it 'sets safe git config overrides including hooksPath and protocol.file.allow' do
      argv = described_class.argv('/tmp', 'status')
      expect(argv).to include(
        'core.fsmonitor=false', 'core.hooksPath=/dev/null', 'core.pager=cat',
        'diff.external=', 'protocol.ext.allow=never', 'protocol.file.allow=never', 'core.sshCommand=false'
      )
      expect(described_class.safe_ref?('--upload-pack=sh')).to be(false)
      expect(described_class.safe_ref?('main')).to be(true)
    end
  end

  describe Woods::Console::SqlTableScanner do
    it 'does not terminate FROM scan on keyword-named columns' do
      sql = 'SELECT b.* FROM users u JOIN (SELECT 1 AS "where") a ON a.where = 1, vault_items b LIMIT 2'
      expect(described_class.identifiers_in(sql)).to include('vault_items')
    end
  end

  describe Woods::Console::TableGate do
    it 'blocks sqlite_dbpage and dbstat even when console_blocked_tables is empty' do
      gate = described_class.new(blocked_tables: [], model_tables: {})
      expect { gate.check_sql!('SELECT data FROM sqlite_dbpage') }.to raise_error(Woods::Console::TableGateError)
      expect { gate.check_sql!('SELECT * FROM dbstat') }.to raise_error(Woods::Console::TableGateError)
    end
  end

  describe Woods::Console::EmbeddedExecutor do
    let(:model_validator) do
      double('ModelValidator', columns_for_table: %w[id email api_token]).tap do |mv|
        allow(mv).to receive(:columns_for_table) { |t| t == 'users' ? %w[id email api_token] : nil }
      end
    end
    let(:safe_context) { Woods::Console::SafeContext.new(redacted_columns: %w[api_token]) }
    let(:executor) do
      described_class.allocate.tap do |e|
        e.instance_variable_set(:@model_validator, model_validator)
        e.instance_variable_set(:@safe_context, safe_context)
        e.instance_variable_set(:@connection, double('Conn'))
      end
    end

    it 'refuses T1-T8 PostgreSQL row-function attribute calls and preserves ordinary derived/CTE queries' do
      [
        'WITH a AS (SELECT id FROM users), x AS (SELECT * FROM users) SELECT x.concat FROM x LIMIT 1',
        'SELECT "u".concat FROM users "u" LIMIT 1',
        'SELECT 1 IS DISTINCT FROM 2, u.concat FROM users u LIMIT 1',
        'WITH "x"AS (SELECT * FROM users) SELECT x.concat FROM x LIMIT 1',
        'WITH é AS (SELECT * FROM users) SELECT é.concat FROM é LIMIT 1',
        'SELECT x.concat FROM users x WHERE EXISTS (SELECT 1 FROM (SELECT 1 AS concat) x) LIMIT 1',
        'SELECT x.concat FROM (SELECT ALL*, count(*) OVER concat FROM users WINDOW concat AS ()) x LIMIT 1',
        'SELECT x.concat FROM posts p CROSS JOIN LATERAL (SELECT * FROM users) x LIMIT 1',
        'SELECT t.concat FROM tenant2.people t LIMIT 1',
        "SELECT concat('a', u.*, 'b') FROM users u"
      ].each do |attack|
        expect { executor.send(:refuse_postgres_attribute_function_calls!, attack) }
          .to raise_error(Woods::Console::ValidationError), "Expected refusal for: #{attack}"
      end

      expect do
        executor.send(:refuse_composite_sql_projection!, 'SELECT 1 IS DISTINCT FROM 2, u::text FROM users u LIMIT 1')
      end.to raise_error(Woods::Console::ValidationError)

      [
        'SELECT x.id FROM (SELECT * FROM users) x LIMIT 1',
        'SELECT x.lower FROM (SELECT lower(email) FROM users) x LIMIT 1',
        'WITH t AS (SELECT user_id FROM orders) SELECT u.id FROM users u JOIN t ON t.user_id = u.id',
        'SELECT u.id FROM users u WHERE u.id IN (SELECT u.user_id FROM posts u)'
      ].each do |benign|
        expect { executor.send(:refuse_postgres_attribute_function_calls!, benign) }
          .not_to raise_error, "Unexpected refusal for: #{benign}"
      end

      pg_conn = double('PgConn', adapter_name: 'PostgreSQL', select_values: ['custom_row_leak'])
      executor.instance_variable_set(:@connection, pg_conn)
      expect do
        executor.send(
          :refuse_postgres_attribute_function_calls!,
          'SELECT x.custom_row_leak FROM (SELECT * FROM users) x'
        )
      end.to raise_error(Woods::Console::ValidationError)
    end

    it 'strips PostgreSQL multiline E-string continuations without hiding trailing SQL (R5)' do
      sql = "SELECT E'a'\n'b\\' || ' AS c, ssn AS s FROM users WHERE ssn <> ' || ' --'"
      stripped = Woods::Console::SqlNoiseStripper.strip_noise(sql, dialect: :postgres)
      expect(stripped).to include('ssn AS s FROM users')

      sleep_sql = "SELECT E'a'\n'b\\' || ' AS c, pg_sleep(1.5) WHERE 'x' <> ' || ' --'"
      expect { Woods::Console::SqlValidator.new.validate!(sleep_sql) }
        .to raise_error(Woods::Console::SqlValidationError)
    end

    it 'extracts table name from 3-part catalog.schema.table references' do
      expect(executor.send(:sql_relation_names, 'appdb.public.users')).to eq(['users'])
    end
  end

  describe Woods::Extractors::PackageExtractor do
    it 'treats absent packwerk.yml cleanly without recording a consumer failure' do
      Dir.mktmpdir('woods-pkg-212') do |dir|
        logger = instance_double('Logger', warn: nil, error: nil, info: nil, debug: nil)
        stub_const('Rails', double('Rails', root: Pathname.new(dir), logger: logger))
        extractor = described_class.new
        expect(extractor.send(:load_packwerk_config)).to eq({})
        expect(logger).not_to have_received(:warn)
        expect(logger).not_to have_received(:error)
      end
    end
  end

  describe Woods::Extractors::ConfigurationExtractor do
    it 'preserves benign host hashes in production.rb while redacting credentials' do
      extractor = described_class.allocate
      sample = "config.action_mailer.default_url_options = { host: 'example.com' }\n"
      expect(extractor.send(:redact_extracted_source, sample)).to eq(sample)
    end
  end

  describe Woods::Storage::VectorStore::Qdrant do
    it 'accepts valid Qdrant names with dots or @ while rejecting path/query injection' do
      %w[myapp.production app@prod woods_units].each do |valid|
        expect do
          described_class.new(url: 'http://127.0.0.1:6333', collection: valid, allow_private_hosts: true)
        end.not_to raise_error
      end

      %w[../cluster foo/bar foo?wait=false foo#frag].each do |bad|
        expect do
          described_class.new(url: 'http://127.0.0.1:6333', collection: bad, allow_private_hosts: true)
        end.to raise_error(Woods::ConfigurationError, /Qdrant collection name/i)
      end
    end

    it 'redacts passwords in invalid URL errors' do
      expect do
        described_class.validate_url!('http://user:topsecret@bad host:6333')
      end.to raise_error(ArgumentError) { |err| expect(err.message).not_to include('topsecret') }
    end
  end

  describe Woods::MCP::OriginPolicy do
    it 'rejects nil and empty Host headers' do
      policy = described_class.new
      expect(policy.host_allowed?(nil)).to be(false)
      expect(policy.host_allowed?('')).to be(false)
      expect(policy.host_allowed?('localhost')).to be(true)
    end
  end

  describe Woods::DiagnosticRedaction do
    it 'preserves English "bearer token" prose while redacting real and dotted Bearer secrets (T9)' do
      msg = 'ConfigurationError: bearer token must be at least 32 characters (got 5)'
      expect(described_class.redact(msg)).to eq(msg)
      expect(described_class.redact('Authorization: Bearer tok-secret-999'))
        .to eq('Authorization: Bearer [REDACTED]')
      %w[header.payload.signature token.xyz auth.secret credentials.abc].each do |dotted|
        expect(described_class.redact("Bearer #{dotted}")).to eq('Bearer [REDACTED]')
      end
    end
  end

  describe 'GitCommand::CHILD_ENV propagation in GitProvenance and GitHistory' do
    it 'passes CHILD_ENV to Open3 in GitProvenance#rev_parse and GitHistory#repository_prefix' do
      ok = instance_double(Process::Status, success?: true)
      expect(Open3).to receive(:capture3).with(Woods::GitCommand::CHILD_ENV, 'git', any_args).twice
                                         .and_return(["main\n", '', ok])
      Woods::GitProvenance.new(root: '/tmp').send(:rev_parse, 'HEAD')
      Woods::GitHistory.new(root: '/tmp', logger: double.as_null_object).send(:repository_prefix)
    end
  end
end
