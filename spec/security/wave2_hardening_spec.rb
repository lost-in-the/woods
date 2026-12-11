# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'pathname'
require 'tmpdir'
require 'woods'
require 'woods/diagnostic_redaction'
require 'woods/git_command'
require 'woods/safe_yaml'
require 'woods/source_file'
require 'woods/util/host_guard'
require 'woods/extractors/shared_utility_methods'
require 'woods/extractors/scheduled_job_extractor'
require 'woods/extractors/i18n_extractor'
require 'woods/extractors/middleware_extractor'
require 'woods/extractors/rake_task_extractor'
require 'woods/extractors/configuration_extractor'
require 'woods/notion/mappers/column_mapper'
require 'woods/obsidian/vault_exporter'
require 'woods/storage/metadata_store'
require 'woods/storage/pgvector'
require 'woods/storage/qdrant'
require 'woods/retrieval/context_assembler'
require 'woods/mcp/index_reader'
require 'woods/mcp/origin_policy'
require 'woods/mcp/errors'
require 'woods/console/sql_output_policy'
require 'woods/console/sql_table_scanner'
require 'woods/console/sql_validator'
require 'woods/console/table_gate'
require 'woods/console/server'
require 'woods/ruby_analyzer/mermaid_renderer'
require 'woods/session_tracer/file_store'

RSpec.describe 'Wave 2 non-Console security hardening (1.6.6)' do
  describe Woods::GitCommand do
    it 'disables untrusted git config hooks and fsmonitor' do
      argv = described_class.argv('/tmp', 'status')
      expect(argv).to include(
        'core.fsmonitor=false', 'core.hooksPath=/dev/null', 'core.pager=cat',
        'diff.external=', 'protocol.file.allow=never', 'protocol.ext.allow=never',
        'core.sshCommand=false'
      )
      expect(described_class::CHILD_ENV['GIT_OPTIONAL_LOCKS']).to eq('0')
      expect(described_class.safe_ref?('--upload-pack=sh')).to be(false)
      expect(described_class.safe_ref?('main')).to be(true)
    end
  end

  describe Woods::SafeYaml do
    it 'neutralizes ERB tags without executing Ruby code' do
      marker = File.join(Dir.tmpdir, "woods-erb-166-#{Process.pid}-#{rand(100_000)}")
      yaml = "job:\n  class: <%= File.write(#{marker.inspect}, 'pwn') %>CleanupJob\n"
      parsed = described_class.load(described_class.neutralize_erb(yaml))
      expect(File.exist?(marker)).to be(false)
      expect(parsed).to be_a(Hash)
    ensure
      FileUtils.rm_f(marker) if marker
    end

    it 'rejects YAML alias bombs' do
      lines = ['a: &a [x, x, x, x, x, x, x, x, x, x]']
      lines << 'b: &b [*a, *a, *a, *a, *a, *a, *a, *a, *a, *a]'
      lines << 'c: &c [*b, *b, *b, *b, *b, *b, *b, *b, *b, *b]'
      lines << 'd: &d [*c, *c, *c, *c, *c, *c, *c, *c, *c, *c]'
      lines << 'e: [*d, *d, *d, *d, *d, *d, *d, *d, *d, *d]'
      expect { described_class.load(lines.join("\n")) }.to raise_error(Woods::SafeYaml::ExpansionError)
    end
  end

  describe Woods::Extractors::SharedUtilityMethods do
    let(:helper) { Object.new.extend(described_class) }

    it 'rejects sibling directory prefix collision in app_source?' do
      expect(helper.app_source?('/app-secret/models/user.rb', '/app')).to be(false)
      expect(helper.app_source?('/app/models/user.rb', '/app')).to be(true)
    end
  end

  describe Woods::Extractors::MiddlewareExtractor do
    it 'redacts sensitive runtime hash keys and credential URLs' do
      mw = double('Middleware', name: 'SessionStore', args: [
                    { api_key: 'super-secret', url: 'redis://:s3cr3t@redis.internal:6379/0', safe: 'ok' }
                  ])
      stack = [mw]
      stub_const('Rails', double('Rails', application: double('App', middleware: stack), logger: double.as_null_object))
      unit = described_class.new.extract_all.first

      expect(unit.source_code).not_to include('super-secret')
      expect(unit.source_code).not_to include('s3cr3t')
      expect(unit.source_code).to include('[REDACTED]')
      expect(unit.source_code).to include('ok')
    end
  end

  describe Woods::Notion::Mappers::ColumnMapper do
    it 'redacts credential-shaped column defaults' do
      props = described_class.new.map(
        { 'name' => 'dsn', 'type' => 'string', 'null' => false, 'default' => 'postgres://admin:topsecret@db/app' }
      )
      content = props['Default Value'][:rich_text].first[:text][:content]
      expect(content).not_to include('topsecret')
      expect(content).to include('[REDACTED]')
    end
  end

  describe Woods::Obsidian::VaultExporter do
    it 'sanitizes crafted type segments to prevent path traversal' do
      Dir.mktmpdir('woods-vault-166') do |tmp|
        index_dir = File.join(tmp, 'index')
        vault_dir = File.join(tmp, 'vault')
        FileUtils.mkdir_p(File.join(index_dir, 'models'))
        File.write(File.join(index_dir, 'manifest.json'), JSON.generate('rails_version' => '7.2'))
        File.write(File.join(index_dir, 'models', '_index.json'), JSON.generate([{ 'identifier' => 'User' }]))
        digest = Digest::SHA256.hexdigest('User')[0, 8]
        File.write(File.join(index_dir, 'models', "User_#{digest}.json"),
                   JSON.generate('identifier' => 'User', 'type' => 'model', 'metadata' => {}))
        File.write(File.join(index_dir, 'dependency_graph.json'),
                   JSON.generate('nodes' => { 'User' => { 'type' => '../../escape' } }, 'edges' => {}, 'reverse' => {}))

        described_class.new(index_dir: index_dir, vault_path: vault_dir).export_all
        expect(Dir.glob(File.join(tmp, 'escape*'))).to be_empty
      end
    end
  end

  describe Woods::Storage::MetadataStore::SQLite do
    it 'rejects SQL injection via search fields' do
      store = described_class.new(':memory:')
      store.store('User', { 'type' => 'model', 'name' => 'User' })
      expect do
        store.search('x', fields: ["name') OR 1=1 --"])
      end.to raise_error(ArgumentError, /Invalid metadata search field/)
    end
  end

  describe Woods::Storage::VectorStore::Pgvector do
    it 'rejects non-integer or non-positive dimensions' do
      expect { described_class.new(connection: double('Conn'), dimensions: '1); DROP TABLE users; --') }
        .to raise_error(ArgumentError, /positive Integer/)
      expect { described_class.new(connection: double('Conn'), dimensions: 0) }
        .to raise_error(ArgumentError, /positive Integer/)
    end
  end

  describe Woods::Storage::VectorStore::Qdrant do
    it 'accepts valid dotted/@ collection names and rejects traversal and ::ffff:0.0.0.0' do
      %w[myapp.production app@prod woods_units].each do |valid|
        expect { described_class.new(url: 'https://qdrant.example.com', collection: valid) }.not_to raise_error
      end
      expect { described_class.new(url: 'https://qdrant.example.com', collection: '../cluster?x=1#') }
        .to raise_error(Woods::ConfigurationError, /Invalid Qdrant collection name/)
      expect { described_class.validate_url!('http://[::ffff:0.0.0.0]:6333') }
        .to raise_error(ArgumentError, %r{private/loopback})
    end

    it 'redacts credentials in invalid URL errors' do
      expect { described_class.validate_url!('http://user:s3cr3t@bad host:6333') }
        .to raise_error(ArgumentError) { |err| expect(err.message).not_to include('s3cr3t') }
    end

    it 'redacts api_key and bearer tokens from error responses' do
      store = described_class.new(url: 'https://qdrant.example.com', collection: 'woods_units', api_key: 'qkey-999')
      truncated = store.send(:truncate_response_body, 'Failed with qkey-999 and Authorization: Bearer tok123456')
      expect(truncated).not_to include('qkey-999')
      expect(truncated).not_to include('tok123456')
    end
  end

  describe Woods::Util::HostGuard do
    it 'rejects hex, octal, and shorthand IPv4 addresses' do
      expect(described_class.suspicious_numeric_host?('0x7f.1')).to be(true)
      expect(described_class.suspicious_numeric_host?('0177.0.0.1')).to be(true)
      expect(described_class.suspicious_numeric_host?('127.1')).to be(true)
    end
  end

  describe Woods::MCP::OriginPolicy do
    it 'rejects missing or empty Host header' do
      policy = described_class.new
      expect(policy.host_allowed?(nil)).to be(false)
      expect(policy.host_allowed?('')).to be(false)
      expect(policy.host_allowed?('localhost')).to be(true)
    end
  end

  describe Woods::MCP::ProviderUnreachable do
    it 'redacts credentials from url and message' do
      err = described_class.new(url: 'http://user:s3cr3t@ollama.internal:11434', reason: 'timeout')
      expect(err.message).not_to include('s3cr3t')
      expect(err.url).not_to include('s3cr3t')
    end
  end

  describe Woods::RubyAnalyzer::MermaidRenderer do
    it 'sanitizes newlines and Mermaid control characters from labels' do
      unit = double('Unit', identifier: "A\nclick A \"https://evil\"",
                            dependencies: [{ target: 'B', via: "has\n```" }])
      output = described_class.new.render_call_graph([unit])
      expect(output).not_to include("\nclick A")
      expect(output).not_to include('```')
    end
  end

  describe Woods::SessionTracer::FileStore do
    it 'prevents lossy session ID collisions and enforces 0o600 permissions and caps' do
      Dir.mktmpdir('woods-sess-166') do |dir|
        store = described_class.new(base_dir: dir, max_sessions: 2, max_requests_per_session: 2)
        store.record('a:b', { 'path' => '/one' })
        store.record('a/b', { 'path' => '/two' })
        expect(store.read('a:b').map { |r| r['path'] }).to eq(['/one'])
        expect(store.read('a/b').map { |r| r['path'] }).to eq(['/two'])

        files = Dir.glob(File.join(dir, '*.jsonl'))
        files.each do |file|
          expect(File.stat(file).mode & 0o777).to eq(0o600)
        end

        expect { store.record('x' * 181, { 'path' => '/long' }) }.to raise_error(ArgumentError, /180 bytes/)
      end
    end
  end

  describe 'Wave 2 review-follow-up guards (1.6.6)' do
    it 'blocks sqlite_dbpage, dbstat, ts_stat, and MATERIALIZED writable CTEs' do
      gate = Woods::Console::TableGate.new(blocked_tables: [], model_tables: {})
      expect { gate.check_sql!('SELECT * FROM sqlite_dbpage') }.to raise_error(Woods::Console::TableGateError)
      expect { gate.check_sql!('SELECT * FROM dbstat') }.to raise_error(Woods::Console::TableGateError)

      validator = Woods::Console::SqlValidator.new
      [
        "SELECT * FROM ts_stat('SELECT 1')",
        "SELECT table_to_xml_and_xmlschema('vault_items', true, false, '')",
        "SELECT pg_sleep_for('1 second')",
        'SELECT pg_sleep_until(now())',
        'SELECT pg_advisory_xact_lock_shared(1)',
        'WITH d AS MATERIALIZED (UPDATE users SET a = 1 RETURNING *) SELECT * FROM d'
      ].each do |sql|
        expect { validator.validate!(sql) }.to raise_error(Woods::Console::SqlValidationError)
      end
    end

    it 'strips PostgreSQL multiline E-string continuations without hiding trailing SQL (R5)' do
      sql = "SELECT E'a'\n'b\\' || ' AS c, ssn AS s FROM users WHERE ssn <> ' || ' --'"
      stripped = Woods::Console::SqlNoiseStripper.strip_noise(sql, dialect: :postgres)
      expect(stripped).to include('ssn AS s FROM users')
    end

    it 'allows explicitly projected derived/CTE columns while refusing attribute calls (R8)' do
      policy = Class.new { include Woods::Console::SqlOutputPolicy }.allocate
      mv = double('ModelValidator')
      allow(mv).to receive(:columns_for_table) { |t| t == 'users' ? %w[id email] : nil }
      policy.instance_variable_set(:@model_validator, mv)
      policy.instance_variable_set(:@connection, double('Conn'))

      expect do
        policy.send(:refuse_postgres_attribute_function_calls!, 'SELECT x.id FROM (SELECT id FROM users) x LIMIT 1')
      end.not_to raise_error
      expect do
        policy.send(
          :refuse_postgres_attribute_function_calls!,
          'WITH t AS (SELECT user_id FROM orders) SELECT u.id FROM users u JOIN t ON t.user_id = u.id'
        )
      end.not_to raise_error
      expect do
        policy.send(:refuse_postgres_attribute_function_calls!, 'SELECT x.concat FROM (SELECT * FROM users) x LIMIT 1')
      end.to raise_error(Woods::Console::ValidationError)
      expect do
        policy.send(:refuse_postgres_attribute_function_calls!, 'SELECT x.id FROM (SELECT id FROM users) x(a) LIMIT 1')
      end.to raise_error(Woods::Console::ValidationError)
    end

    it 'keeps FROM scanning past keyword-named columns and preserves benign production.rb' do
      sql = 'SELECT * FROM users a JOIN blocked b ON a.where = b.id'
      expect(Woods::Console::SqlTableScanner.identifiers_in(sql)).to include('users', 'blocked')

      extractor = Woods::Extractors::ConfigurationExtractor.allocate
      sample = "config.action_mailer.default_url_options = { host: 'example.com' }\n"
      expect(extractor.send(:redact_source, sample)).to eq(sample)
    end

    it 'does not hang on FIFO .md entries when scanning Obsidian frontmatter' do
      Dir.mktmpdir('woods-fifo-166') do |dir|
        fifo = File.join(dir, 'trap.md')
        File.mkfifo(fifo)
        exporter = Woods::Obsidian::VaultExporter.allocate
        expect(exporter.send(:frontmatter_head, fifo)).to be_nil
      end
    end
  end
end
