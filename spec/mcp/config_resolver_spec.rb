# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'json'
require 'woods'
require 'woods/index_artifact'
require 'woods/resolved_config'
require 'woods/mcp/errors'
require 'woods/mcp/config_resolver'

RSpec.describe Woods::MCP::ConfigResolver do
  let(:blank_config) do
    cfg = Woods::Configuration.new
    cfg.vector_store = nil
    cfg.metadata_store = nil
    cfg.graph_store = nil
    cfg.embedding_provider = nil
    cfg.embedding_options = nil
    cfg
  end

  let(:ollama_config) do
    cfg = Woods::Configuration.new
    cfg.vector_store = :in_memory
    cfg.metadata_store = :in_memory
    cfg.graph_store = :in_memory
    cfg.embedding_provider = :ollama
    cfg.embedding_options = { host: 'http://localhost:11434', model: 'nomic-embed-text', dimension: 768 }
    cfg
  end

  # Minimal valid woods.json payload for a 768-dim Ollama provider
  let(:woods_json_hash) do
    {
      'schema_version' => 1,
      'gem_version' => '1.0.0',
      'created_at' => '2026-04-20T00:00:00Z',
      'embedding_provider' => {
        'class' => 'Woods::Embedding::Provider::Ollama',
        'model' => 'nomic-embed-text',
        'host' => 'http://localhost:11434',
        'dimension' => 768
      },
      'stores' => {
        'vector_store' => 'in_memory',
        'metadata_store' => 'in_memory',
        'graph_store' => 'in_memory'
      }
    }
  end

  def write_woods_json(dir, content = woods_json_hash)
    File.write(File.join(dir, 'woods.json'), JSON.generate(content))
  end

  describe '.resolve' do
    context 'woods.json present, host config compatible' do
      it 'returns [config, :snapshot] without raising' do
        Dir.mktmpdir do |dir|
          write_woods_json(dir)
          artifact = Woods::IndexArtifact.new(dir)
          config, source = described_class.resolve(ollama_config, artifact: artifact)
          expect(config).to eq(ollama_config)
          expect(source).to eq(:snapshot)
        end
      end

      it 'does not mutate the config object' do
        Dir.mktmpdir do |dir|
          write_woods_json(dir)
          artifact = Woods::IndexArtifact.new(dir)
          original_provider = ollama_config.embedding_provider
          described_class.resolve(ollama_config, artifact: artifact)
          expect(ollama_config.embedding_provider).to eq(original_provider)
        end
      end
    end

    # FIX 3 (P1): the config snapshot now lives inside the promoted dump
    # directory (IndexArtifact#read_config prefers it there). No root
    # woods.json exists in this scenario at all — read_stored_config must
    # not skip straight to `:host_config`/autodetect just because
    # artifact.config_path (the root file) is absent.
    context 'woods.json present only inside the promoted dump (no root woods.json)' do
      it 'still resolves from the snapshot' do
        Dir.mktmpdir do |dir|
          artifact = Woods::IndexArtifact.new(dir)
          dump_dir = artifact.new_dump_dir
          artifact.write_dump_config(dump_dir, woods_json_hash)
          artifact.promote(dump_dir)
          expect(artifact.config_path).not_to exist

          config, source = described_class.resolve(ollama_config, artifact: artifact)

          expect(config).to eq(ollama_config)
          expect(source).to eq(:snapshot)
        end
      end
    end

    context 'woods.json present, host has no provider — populates config from snapshot' do
      it 'returns [config, :snapshot] and sets embedding_provider' do
        Dir.mktmpdir do |dir|
          write_woods_json(dir)
          artifact = Woods::IndexArtifact.new(dir)
          config, source = described_class.resolve(blank_config, artifact: artifact)
          expect(config.embedding_provider).to eq(:ollama)
          expect(source).to eq(:snapshot)
        end
      end

      it 'sets store types from the snapshot' do
        Dir.mktmpdir do |dir|
          write_woods_json(dir)
          artifact = Woods::IndexArtifact.new(dir)
          config, = described_class.resolve(blank_config, artifact: artifact)
          expect(config.vector_store).to eq(:in_memory)
          expect(config.metadata_store).to eq(:in_memory)
          expect(config.graph_store).to eq(:in_memory)
        end
      end

      it 'falls back to :in_memory for blank store types recorded by an older embed run' do
        Dir.mktmpdir do |dir|
          stores = woods_json_hash['stores'].merge('metadata_store' => '', 'graph_store' => '')
          write_woods_json(dir, woods_json_hash.merge('stores' => stores))
          artifact = Woods::IndexArtifact.new(dir)
          config, = described_class.resolve(blank_config, artifact: artifact)
          expect(config.metadata_store).to eq(:in_memory)
          expect(config.graph_store).to eq(:in_memory)
        end
      end

      it 'anchors local artifact paths to the index directory, not the process cwd' do
        Dir.mktmpdir do |dir|
          local = woods_json_hash.merge(
            'stores' => woods_json_hash.fetch('stores').merge('metadata_store' => 'sqlite')
          )
          write_woods_json(dir, local)
          config, = described_class.resolve(blank_config, artifact: Woods::IndexArtifact.new(dir), env: {})

          expect(config.output_dir.to_s).to eq(dir)
          expect(config.metadata_store_options).to eq(database: File.join(dir, 'metadata.sqlite3'))
        end
      end

      it 'restores persisted Qdrant options and serve-time endpoint credentials' do
        Dir.mktmpdir do |dir|
          qdrant = woods_json_hash.merge(
            'stores' => woods_json_hash.fetch('stores').merge('vector_store' => 'qdrant'),
            'store_options' => {
              'vector_store' => { 'collection' => 'docs', 'dimensions' => 768, 'distance' => 'Dot' }
            }
          )
          write_woods_json(dir, qdrant)
          serve_env = {
            'WOODS_QDRANT_URL' => 'https://served.test', 'WOODS_QDRANT_API_KEY' => 'token'
          }
          config, = described_class.resolve(
            blank_config,
            artifact: Woods::IndexArtifact.new(dir),
            env: serve_env
          )

          expect(config.vector_store_options).to include(
            url: 'https://served.test', collection: 'docs', dimensions: 768, distance: 'Dot', api_key: 'token'
          )
        end
      end

      it 'uses WOODS_QDRANT_COLLECTION when the snapshot has no collection' do
        Dir.mktmpdir do |dir|
          write_woods_json(dir, woods_json_hash.merge(
                                  'stores' => woods_json_hash.fetch('stores').merge('vector_store' => 'qdrant')
                                ))

          config, = described_class.resolve(
            blank_config,
            artifact: Woods::IndexArtifact.new(dir),
            env: { 'WOODS_QDRANT_URL' => 'https://served.test', 'WOODS_QDRANT_COLLECTION' => 'served-docs' }
          )

          expect(config.vector_store_options).to include(url: 'https://served.test', collection: 'served-docs')
        end
      end

      it 'fails actionably when a legacy Qdrant snapshot has no endpoint' do
        Dir.mktmpdir do |dir|
          write_woods_json(dir, woods_json_hash.merge(
                                  'stores' => woods_json_hash.fetch('stores').merge('vector_store' => 'qdrant')
                                ))

          expect do
            described_class.resolve(blank_config, artifact: Woods::IndexArtifact.new(dir), env: {})
          end.to raise_error(Woods::MCP::ConfigMismatch, /WOODS_QDRANT_URL/)
        end
      end

      describe 'the pgvector connection' do
        let(:pg_url) { 'postgres://u-fakesecretmarker:pw%40fakesecretmarker@db-fakesecretmarker:5432/woods' }
        let(:adapter) { double('Adapter') }

        after { Woods::DiagnosticRedaction.clear! }

        def write_pgvector_snapshot(dir)
          write_woods_json(dir, woods_json_hash.merge(
                                  'stores' => woods_json_hash.fetch('stores').merge('vector_store' => 'pgvector'),
                                  'store_options' => { 'vector_store' => { 'dimensions' => 768 } }
                                ))
        end

        # Active Record's own pool class is left alone: the pool double has
        # exactly the methods one supported version's pools have.
        def stub_establish_connection(pool, raises)
          allow(described_class).to receive(:require).and_call_original
          allow(described_class).to receive(:require).with('active_record').and_return(true)
          stub_const('ActiveRecord::Base', double('Base'))
          stubbed = allow(ActiveRecord::Base).to receive(:establish_connection).with(pg_url)
          raises ? stubbed.and_raise(raises) : stubbed.and_return(pool)
        end

        def resolve_with_pool(pool = nil, raises: nil)
          stub_establish_connection(pool, raises)
          Dir.mktmpdir do |dir|
            write_pgvector_snapshot(dir)
            config, = described_class.resolve(blank_config, artifact: Woods::IndexArtifact.new(dir),
                                                            env: { 'WOODS_PG_URL' => pg_url })
            config
          end
        end

        it 'leases it from a pool that has only lease_connection, as on Active Record 8.0 and later' do
          pool = double('ConnectionPool', lease_connection: adapter)

          expect(resolve_with_pool(pool).vector_store_options).to include(connection: adapter, dimensions: 768)
        end

        it 'leases it from a pool that has both, as on Active Record 7.2, where connection is deprecated' do
          pool = double('ConnectionPool', lease_connection: adapter)
          allow(pool).to receive(:connection).and_raise('ConnectionPool#connection is deprecated')

          expect(resolve_with_pool(pool).vector_store_options).to include(connection: adapter)
        end

        it 'takes it with connection from a pool that has no lease_connection, as before Active Record 7.2' do
          pool = double('ConnectionPool', connection: adapter)

          expect(resolve_with_pool(pool).vector_store_options).to include(connection: adapter)
        end

        it 'reports a failed connection as one BootstrapError line naming WOODS_PG_URL, without the credentials' do
          error = StandardError.new(
            'connection to server at "db-fakesecretmarker" (10.1.2.3), port 5432 failed: FATAL:  password ' \
            "authentication failed for user \"u-fakesecretmarker\"\n(conninfo: host=db-fakesecretmarker " \
            "user=u-fakesecretmarker password=pw@fakesecretmarker, url #{pg_url}, pw@fakesecretmarker)"
          )

          expect { resolve_with_pool(raises: error) }.to raise_error(Woods::MCP::BootstrapError) do |raised|
            expect(raised.message).to start_with('pgvector index could not open a database connection through ' \
                                                 'WOODS_PG_URL: StandardError: connection to server at "[REDACTED]"')
            expect(raised.message).not_to include('fakesecretmarker', '10.1.2.3', "\n")
            expect(raised.details).to eq(vector_store: 'pgvector', env_var: 'WOODS_PG_URL')
            expect(raised.cause).to be_nil
          end
        end

        it 'reports a missing database adapter gem as the same BootstrapError' do
          error = LoadError.new("Error loading the 'postgresql' Active Record adapter. Missing a gem it depends on?")

          expect { resolve_with_pool(raises: error) }
            .to raise_error(Woods::MCP::BootstrapError, /WOODS_PG_URL: LoadError: Error loading the 'postgresql'/)
        end
      end

      it 'sets embedding_options with host and model from the snapshot' do
        Dir.mktmpdir do |dir|
          write_woods_json(dir)
          artifact = Woods::IndexArtifact.new(dir)
          config, = described_class.resolve(blank_config, artifact: artifact)
          expect(config.embedding_options[:host]).to eq('http://localhost:11434')
          expect(config.embedding_options[:model]).to eq('nomic-embed-text')
        end
      end

      it 'maps OpenAI class name back to :openai symbol when OPENAI_API_KEY is in env' do
        Dir.mktmpdir do |dir|
          openai_hash = woods_json_hash.merge(
            'embedding_provider' => {
              'class' => 'Woods::Embedding::Provider::OpenAI',
              'model' => 'text-embedding-3-small',
              'dimension' => 1536
            }
          )
          write_woods_json(dir, openai_hash)
          artifact = Woods::IndexArtifact.new(dir)
          config, = described_class.resolve(
            blank_config, artifact: artifact, env: { 'OPENAI_API_KEY' => 'sk-test' }
          )
          expect(config.embedding_provider).to eq(:openai)
          expect(config.embedding_options[:api_key]).to eq('sk-test')
        end
      end

      # #178 — a CI/sandbox host embeds with :fake, then boots woods-mcp
      # against the dump. The stored class name must round-trip back to the
      # :fake symbol Builder understands, carrying the recorded dimension.
      it 'maps the Fake class name back to :fake with no credential requirement' do
        Dir.mktmpdir do |dir|
          fake_hash = woods_json_hash.merge(
            'embedding_provider' => {
              'class' => 'Woods::Embedding::Provider::Fake',
              'model' => 'fake-embedding-test',
              'dimension' => 128
            }
          )
          write_woods_json(dir, fake_hash)
          artifact = Woods::IndexArtifact.new(dir)
          config, = described_class.resolve(blank_config, artifact: artifact, env: {})
          expect(config.embedding_provider).to eq(:fake)
          expect(config.embedding_options[:dimension]).to eq(128)

          # And Builder can construct the provider offline from that config.
          provider = Woods::Builder.new(config).build_embedding_provider
          expect(provider).to be_a(Woods::Embedding::Provider::Fake)
          expect(provider.dimensions).to eq(128)
        end
      end

      it 'raises MissingCredential when OpenAI snapshot is loaded without OPENAI_API_KEY' do
        Dir.mktmpdir do |dir|
          openai_hash = woods_json_hash.merge(
            'embedding_provider' => {
              'class' => 'Woods::Embedding::Provider::OpenAI',
              'model' => 'text-embedding-3-small',
              'dimension' => 1536
            }
          )
          write_woods_json(dir, openai_hash)
          artifact = Woods::IndexArtifact.new(dir)
          expect do
            described_class.resolve(blank_config, artifact: artifact, env: {})
          end.to raise_error(Woods::MCP::MissingCredential, /OPENAI_API_KEY/)
        end
      end

      # R1-5: the resolver-default path already treats a whitespace-only key as
      # absent (it falls through to the Ollama probe). The woods.json path must
      # agree — otherwise one env value produces two behaviors, and the operator
      # gets per-request OpenAI auth errors instead of the one-line M9 message.
      it 'raises MissingCredential when OPENAI_API_KEY is whitespace only' do
        Dir.mktmpdir do |dir|
          openai_hash = woods_json_hash.merge(
            'embedding_provider' => {
              'class' => 'Woods::Embedding::Provider::OpenAI',
              'model' => 'text-embedding-3-small',
              'dimension' => 1536
            }
          )
          write_woods_json(dir, openai_hash)
          artifact = Woods::IndexArtifact.new(dir)
          expect do
            described_class.resolve(blank_config, artifact: artifact, env: { 'OPENAI_API_KEY' => '  ' })
          end.to raise_error(Woods::MCP::MissingCredential, /OPENAI_API_KEY/)
        end
      end
    end

    context 'woods.json present but schema_version is unsupported' do
      it 'raises Woods::MCP::UnsupportedArtifact' do
        Dir.mktmpdir do |dir|
          write_woods_json(dir, woods_json_hash.merge('schema_version' => 99))
          artifact = Woods::IndexArtifact.new(dir)
          expect { described_class.resolve(blank_config, artifact: artifact) }
            .to raise_error(Woods::MCP::UnsupportedArtifact, /schema_version is not supported/) { |e|
              expect(e.message).not_to include('99')
            }
        end
      end
    end

    context 'woods.json present, live config has different dimension' do
      it 'raises Woods::MCP::DimensionMismatch' do
        Dir.mktmpdir do |dir|
          write_woods_json(dir)
          artifact = Woods::IndexArtifact.new(dir)
          cfg = Woods::Configuration.new
          cfg.vector_store = :in_memory
          cfg.metadata_store = :in_memory
          cfg.graph_store = :in_memory
          cfg.embedding_provider = :ollama
          cfg.embedding_options = { host: 'http://localhost:11434', model: 'nomic-embed-text', dimension: 1536 }
          expect { described_class.resolve(cfg, artifact: artifact) }
            .to raise_error(Woods::MCP::DimensionMismatch)
        end
      end
    end

    context 'woods.json present, host omits declared dimension (Ollama case)' do
      it 'probes the live provider and validates against stored dimension' do
        Dir.mktmpdir do |dir|
          write_woods_json(dir)
          artifact = Woods::IndexArtifact.new(dir)
          cfg = Woods::Configuration.new
          cfg.vector_store = :in_memory
          cfg.metadata_store = :in_memory
          cfg.graph_store = :in_memory
          cfg.embedding_provider = :ollama
          cfg.embedding_options = { host: 'http://localhost:11434', model: 'nomic-embed-text' }

          probe_provider = instance_double(Woods::Embedding::Provider::Ollama, dimensions: 768)
          allow_any_instance_of(Woods::Builder).to receive(:build_embedding_provider).and_return(probe_provider)

          expect { described_class.resolve(cfg, artifact: artifact) }.not_to raise_error
        end
      end

      it 'falls back gracefully when the provider probe raises, surfacing a typed mismatch' do
        Dir.mktmpdir do |dir|
          write_woods_json(dir)
          artifact = Woods::IndexArtifact.new(dir)
          cfg = Woods::Configuration.new
          cfg.vector_store = :in_memory
          cfg.metadata_store = :in_memory
          cfg.graph_store = :in_memory
          cfg.embedding_provider = :ollama
          cfg.embedding_options = { host: 'http://localhost:11434', model: 'nomic-embed-text' }

          probe_provider = instance_double(Woods::Embedding::Provider::Ollama)
          allow(probe_provider).to receive(:dimensions).and_raise(Errno::ECONNREFUSED)
          allow_any_instance_of(Woods::Builder).to receive(:build_embedding_provider).and_return(probe_provider)

          # Untyped network error must not escape — it's converted to a typed
          # DimensionMismatch (0 vs stored 768) the caller's BootstrapError
          # rescue can handle.
          expect { described_class.resolve(cfg, artifact: artifact) }
            .to raise_error(Woods::MCP::DimensionMismatch)
        end
      end
    end

    context 'woods.json present, live config has different provider model' do
      it 'raises Woods::MCP::ConfigMismatch' do
        Dir.mktmpdir do |dir|
          write_woods_json(dir)
          artifact = Woods::IndexArtifact.new(dir)
          cfg = Woods::Configuration.new
          cfg.vector_store = :in_memory
          cfg.metadata_store = :in_memory
          cfg.graph_store = :in_memory
          cfg.embedding_provider = :ollama
          cfg.embedding_options = { host: 'http://localhost:11434', model: 'mxbai-embed-large', dimension: 768 }
          expect { described_class.resolve(cfg, artifact: artifact) }
            .to raise_error(Woods::MCP::ConfigMismatch)
        end
      end
    end

    context 'no woods.json, host has embedding_provider set' do
      it 'returns [config, :host_config] without raising' do
        Dir.mktmpdir do |dir|
          artifact = Woods::IndexArtifact.new(dir)
          config, source = described_class.resolve(ollama_config, artifact: artifact)
          expect(config).to eq(ollama_config)
          expect(source).to eq(:host_config)
        end
      end
    end

    context 'no woods.json, no host provider, no credentials (extract-only default)' do
      it 'returns [config, :autodetect] in pattern-only mode instead of raising (#138)' do
        Dir.mktmpdir do |dir|
          artifact = Woods::IndexArtifact.new(dir)
          config, source = described_class.resolve(blank_config,
                                                   artifact: artifact,
                                                   env: {},
                                                   ollama_probe: -> { false })
          expect(config.embedding_provider).to be_nil
          expect(source).to eq(:autodetect)
        end
      end
    end

    context 'no woods.json, no host provider, WOODS_REQUIRE_INDEX=1 (strict opt-in)' do
      it 'raises Woods::MCP::MissingArtifact naming the strict flag' do
        Dir.mktmpdir do |dir|
          artifact = Woods::IndexArtifact.new(dir)
          env = { 'WOODS_REQUIRE_INDEX' => '1' }
          expect { described_class.resolve(blank_config, artifact: artifact, env: env, ollama_probe: -> { false }) }
            .to raise_error(Woods::MCP::MissingArtifact, /WOODS_REQUIRE_INDEX/)
        end
      end
    end

    context 'no woods.json, no host provider, OPENAI_API_KEY set' do
      it 'auto-detects :openai by default (no opt-in flag required)' do
        Dir.mktmpdir do |dir|
          artifact = Woods::IndexArtifact.new(dir)
          env = { 'OPENAI_API_KEY' => 'sk-test' }
          config, source = described_class.resolve(blank_config, artifact: artifact, env: env)
          expect(config.embedding_provider).to eq(:openai)
          expect(source).to eq(:autodetect)
        end
      end
    end

    context 'no woods.json, no host provider, OPENAI_API_KEY set to an empty string (M9)' do
      # An empty-but-set key is NOT a credential. Wiring :openai with
      # api_key: "" skips the Ollama probe a missing key gets, then dies
      # at Builder time with a raw ConfigurationError. A blank key must
      # behave exactly like an absent one.
      it 'treats the key as absent and lets the Ollama probe proceed' do
        Dir.mktmpdir do |dir|
          artifact = Woods::IndexArtifact.new(dir)
          env = { 'OPENAI_API_KEY' => '' }
          probe = -> { false }
          allow(probe).to receive(:call).and_call_original
          config, source = described_class.resolve(blank_config,
                                                   artifact: artifact,
                                                   env: env,
                                                   ollama_probe: probe)
          expect(config.embedding_provider).to be_nil
          expect(source).to eq(:autodetect)
          expect(probe).to have_received(:call)
        end
      end

      it 'falls through to :ollama when Ollama is reachable' do
        Dir.mktmpdir do |dir|
          artifact = Woods::IndexArtifact.new(dir)
          env = { 'OPENAI_API_KEY' => '   ' }
          config, = described_class.resolve(blank_config,
                                            artifact: artifact,
                                            env: env,
                                            ollama_probe: -> { true })
          expect(config.embedding_provider).to eq(:ollama)
        end
      end
    end

    context 'no woods.json, no host provider, Ollama reachable' do
      it 'auto-detects :ollama by default (no opt-in flag required)' do
        Dir.mktmpdir do |dir|
          artifact = Woods::IndexArtifact.new(dir)
          env = { 'OLLAMA_BASE_URL' => 'http://127.0.0.1:11434' }
          config, source = described_class.resolve(blank_config,
                                                   artifact: artifact,
                                                   env: env,
                                                   ollama_probe: -> { true })
          expect(config.embedding_provider).to eq(:ollama)
          expect(source).to eq(:autodetect)
        end
      end
    end

    context 'legacy WOODS_ALLOW_AUTODETECT=1 (back-compat no-op)' do
      it 'still auto-detects without error' do
        Dir.mktmpdir do |dir|
          artifact = Woods::IndexArtifact.new(dir)
          env = { 'WOODS_ALLOW_AUTODETECT' => '1' }
          config, source = described_class.resolve(blank_config,
                                                   artifact: artifact,
                                                   env: env,
                                                   ollama_probe: -> { false })
          expect(config.embedding_provider).to be_nil
          expect(source).to eq(:autodetect)
        end
      end
    end

    context 'nil artifact (no output_dir configured)' do
      it 'boots in pattern-only mode by default when host has no provider' do
        config, source = described_class.resolve(blank_config, artifact: nil, env: {}, ollama_probe: -> { false })
        expect(config.embedding_provider).to be_nil
        expect(source).to eq(:autodetect)
      end

      it 'raises Woods::MCP::MissingArtifact under WOODS_REQUIRE_INDEX=1' do
        expect do
          described_class.resolve(blank_config, artifact: nil, env: { 'WOODS_REQUIRE_INDEX' => '1' },
                                                ollama_probe: -> { false })
        end.to raise_error(Woods::MCP::MissingArtifact)
      end

      it 'returns [config, :host_config] when host has a provider' do
        config, source = described_class.resolve(ollama_config, artifact: nil)
        expect(config).to eq(ollama_config)
        expect(source).to eq(:host_config)
      end
    end
  end
end
