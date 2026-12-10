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

    it 'refuses derived-table alias attribute notation calls and qualified star function args' do
      expect do
        executor.send(
          :refuse_postgres_attribute_function_calls!,
          'SELECT x.concat FROM (SELECT * FROM users) x LIMIT 1'
        )
      end.to raise_error(Woods::Console::ValidationError)

      expect do
        executor.send(:refuse_postgres_attribute_function_calls!, "SELECT concat('a', u.*, 'b') FROM users u")
      end.to raise_error(Woods::Console::ValidationError)
    end

    it 'extracts table name from 3-part catalog.schema.table references' do
      expect(executor.send(:sql_relation_names, 'appdb.public.users')).to eq(['users'])
    end
  end

  describe Woods::Extractors::PackageExtractor do
    it 'treats absent packwerk.yml cleanly without recording a consumer failure' do
      Dir.mktmpdir('woods-pkg-212') do |dir|
        stub_const('Rails', double('Rails', root: Pathname.new(dir), logger: double.as_null_object))
        extractor = described_class.new
        expect(extractor.send(:load_packwerk_config)).to eq({})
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
end
