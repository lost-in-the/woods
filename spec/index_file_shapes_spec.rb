# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'
require 'woods'
require 'woods/builder'
require 'woods/index_artifact'
require 'woods/mcp/server'
require 'woods/resolved_config'
require 'woods/unblocked/sync_manifest'

# A well-formed index file of the wrong shape is refused where it is parsed,
# with the same named error as a file that does not parse. An error a tool
# did not expect reaches the client as its class only: before Ruby 3.3 a
# NoMethodError's message quotes the receiver, which can be a value read
# from an index file.
RSpec.describe 'Index files of the wrong shape' do
  let(:marker) { 'SHAPE-MARKER-4K9' }
  let(:fixture_dir) { File.expand_path('fixtures/woods', __dir__) }
  let(:post_file) { 'models/Post_a5554622.json' }

  around do |example|
    Dir.mktmpdir('woods-shape') do |dir|
      @index = File.join(dir, 'index')
      FileUtils.cp_r(fixture_dir, @index)
      example.run
    end
  end

  def write(relative, value)
    File.write(File.join(@index, relative), JSON.generate(value))
  end

  def expect_named(name, wording, &block)
    expect(&block).to raise_error(JSON::ParserError, "#{name} #{wording}") { |error| expect(error.cause).to be_nil }
  end

  describe 'IndexFile.parse_json' do
    it 'refuses a top-level value of the wrong shape with the parse error class and the file name only' do
      [marker, [marker], 7, nil].each do |value|
        expect_named('manifest.json', 'is not a JSON object') do
          Woods::IndexFile.parse_json(JSON.generate(value), 'manifest.json', expect: Hash)
        end
      end
      [marker, { 'a' => marker }, 7, nil].each do |value|
        expect_named('models/_index.json', 'is not a JSON array') do
          Woods::IndexFile.parse_json(JSON.generate(value), 'models/_index.json', expect: Array)
        end
      end
    end

    it 'returns the value of the expected shape, and any value when the caller checks the shape itself' do
      expect(Woods::IndexFile.parse_json('{"a": 1}', 'manifest.json', expect: Hash)).to eq('a' => 1)
      expect(Woods::IndexFile.parse_json('[1]', 'models/_index.json', expect: Array)).to eq([1])
      expect(Woods::IndexFile.parse_json('"x"', 'unit.json', expect: nil)).to eq('x')
    end

    it 'marks a parse or shape error as one whose message Woods wrote' do
      expect { Woods::IndexFile.parse_json('{"a": x}', 'a.json', expect: Hash) }
        .to raise_error(Woods::IndexFile::OwnMessage)
      expect { Woods::IndexFile.parse_json('[]', 'a.json', expect: Hash) }.to raise_error(Woods::IndexFile::OwnMessage)
    end
  end

  describe 'the Index Server dispatch' do
    let(:server) { Woods::MCP::Server.build(index_dir: @index, response_format: :json, warmup: false) }

    def rpc(method, params)
      JSON.parse(server.handle_json(JSON.generate(jsonrpc: '2.0', id: 1, method: method, params: params)))
    end

    def quoting_error
      NoMethodError.new(%(undefined method `each' for "#{marker}":String))
    end

    it 'answers an error a tool did not expect with the tool name and the error class only' do
      allow_any_instance_of(Woods::MCP::IndexReader).to receive(:find_unit).and_raise(quoting_error)
      response = rpc('tools/call', name: 'lookup', arguments: { identifier: 'Post' })
      expect(response.dig('error', 'data')).to eq('Internal error calling tool lookup (NoMethodError)')
      expect(JSON.generate(response)).not_to include(marker)
    end

    it 'keeps the text of an error whose message Woods wrote' do
      write('graph_analysis.json', [marker])
      response = rpc('tools/call', name: 'graph_analysis', arguments: {})
      expect(response.dig('error', 'data'))
        .to eq('Internal error calling tool graph_analysis: graph_analysis.json is not a JSON object')
      response = rpc('tools/call', name: 'no_such_tool', arguments: {})
      expect(response.dig('error', 'data')).to include('no_such_tool')
    end

    it 'logs one stderr line naming the tool, the class and the first Woods frame, never the message' do
      allow_any_instance_of(Woods::MCP::IndexReader).to receive(:find_unit).and_raise(quoting_error)
      expect { rpc('tools/call', name: 'lookup', arguments: { identifier: 'Post' }) }
        .to output(%r{\A\[woods-mcp\] tool lookup failed: NoMethodError at lib/woods/mcp/server\.rb:\d+\n\z}).to_stderr
    end

    it 'logs nothing for an error whose message Woods wrote' do
      write('graph_analysis.json', [marker])
      expect { rpc('tools/call', name: 'graph_analysis', arguments: {}) }.not_to output(/failed/).to_stderr
    end

    it 'answers a resource read that fails unexpectedly without the error message' do
      allow_any_instance_of(Woods::MCP::IndexReader).to receive(:find_unit).and_raise(quoting_error)
      response = rpc('resources/read', uri: 'codebase://unit/Post')
      expect(response.dig('error', 'data')).to eq('Internal error handling resources/read request')
    end
  end

  # The packaged executable over stdio, with every tool and every resource.
  describe 'the woods-mcp executable' do
    tool_args = {
      'lookup' => { identifier: 'Post' }, 'search' => { query: 'Post' }, 'dependencies' => { identifier: 'Post' },
      'dependents' => { identifier: 'Post' }, 'framework' => { keyword: 'ActiveRecord' },
      'trace_flow' => { entry_point: 'PostsController#index' }, 'session_trace' => { session_id: 'x' },
      'pipeline_diagnose' => { error_class: 'X', error_message: 'y' }, 'pipeline_repair' => { action: 'clear_locks' },
      'retrieval_rate' => { query: 'q', score: 3 }, 'codebase_retrieve' => { query: 'post' },
      'retrieval_report_gap' => { query: 'q', missing_unit: 'Post', unit_type: 'model' }
    }
    resources = %w[codebase://manifest codebase://graph codebase://unit/Post codebase://type/model]

    def run_server(requests)
      lines = requests.map.with_index(1) do |(method, params), id|
        JSON.generate(jsonrpc: '2.0', id: id, method: method, params: params)
      end
      out, err, = Open3.capture3({ 'OPENAI_API_KEY' => nil }, Gem.ruby, File.expand_path('../exe/woods-mcp', __dir__),
                                 @index, stdin_data: "#{lines.join("\n")}\n")
      [out.lines.filter_map { |l| JSON.parse(l) rescue nil }, err] # rubocop:disable Style/RescueModifier
    end

    define_method(:every_call) do
      names = run_server([['tools/list', {}]]).first.first.dig('result', 'tools').map { |t| t['name'] }
      names.map { |name| ['tools/call', { name: name, arguments: tool_args.fetch(name, {}) }] } +
        resources.map { |uri| ['resources/read', { uri: uri }] } + [['tools/call', { name: 'reload', arguments: {} }]]
    end

    hash_files = %w[manifest.json dependency_graph.json graph_analysis.json models/Post_a5554622.json
                    rails_source/ActiveRecord__Base_902403fd.json]
    array_files = %w[models/_index.json rails_source/_index.json]

    it 'answers every tool and resource without a value read from a top-level value of the wrong shape' do
      calls = every_call
      cases = hash_files.product(->(m) { [m, [m], 7, nil] }.call(marker)) +
              array_files.product(->(m) { [m, { 'a' => m }, 7, nil] }.call(marker))
      leaks = cases.filter_map do |relative, value|
        FileUtils.cp(File.join(fixture_dir, relative), File.join(@index, relative))
        write(relative, value)
        responses, err = run_server(calls)
        FileUtils.cp(File.join(fixture_dir, relative), File.join(@index, relative))
        leaked = JSON.generate(responses).include?(marker) || err.include?(marker)
        "#{relative} #{value.inspect}" if responses.size < calls.size || leaked
      end
      expect(leaks).to eq([])
    end

    it 'answers a nested value of the wrong shape with no error naming the value' do
      unit = JSON.parse(File.read(File.join(fixture_dir, post_file)))
      write(post_file, unit.merge('metadata' => marker, 'dependencies' => marker, 'chunks' => marker))
      graph = JSON.parse(File.read(File.join(fixture_dir, 'dependency_graph.json')))
      write('dependency_graph.json', graph.merge('nodes' => marker, 'edges' => marker, 'reverse' => marker))
      responses, err = run_server(every_call)
      errors = responses.select { |r| r['error'] || r.dig('result', 'isError') }
      expect(errors).not_to be_empty
      expect(JSON.generate(errors)).not_to include(marker)
      expect(err).not_to include(marker)
    end
  end

  describe 'woods.json' do
    def resolve(value)
      write('woods.json', value)
      Woods::MCP::Bootstrapper.send(:resolve_config, Woods::IndexArtifact.new(@index))
    end

    before { require 'woods/mcp/bootstrapper' }

    it 'refuses a top-level value that is not an object with one line naming the file' do
      message = 'woods.json is not a JSON object; run woods:embed again to rewrite it'
      expect { resolve([marker]) }.to raise_error(Woods::MCP::UnsupportedArtifact, message)
    end

    it 'refuses a field of the wrong shape by its name, never its value' do
      base = { 'schema_version' => 1, 'gem_version' => '1.6.4', 'created_at' => '2026-01-01T00:00:00Z',
               'embedding_provider' => { 'class' => 'Woods::Embedding::Provider::Ollama', 'model' => 'm' },
               'stores' => { 'vector_store' => 'in_memory' } }
      { 'embedding_provider' => marker, 'stores' => [marker], 'created_at' => [marker],
        'schema_version' => [marker] }.each do |field, value|
        expect { Woods::ResolvedConfig.from_hash(base.merge(field => value)) }
          .to raise_error(Woods::MCP::UnsupportedArtifact) { |error|
            expect(error.message).to include(field).and(excluding(marker))
            expect(error.details.to_s).not_to include(marker)
          }
      end
      expect { Woods::ResolvedConfig.from_hash(base.merge('created_at' => 'zz')) }
        .to raise_error(Woods::MCP::UnsupportedArtifact, 'woods.json created_at is not a time; run woods:embed again')
    end
  end

  describe 'values read from index-side files' do
    it 'reports a dump with the wrong magic by its size, never its bytes' do
      require 'woods/storage/snapshotter/vector'
      path = Pathname.new(File.join(@index, 'dumps', 'd1', 'vectors.bin'))
      expect { Woods::Storage::Snapshotter::Vector.send(:validate_magic!, 'QZ7X', path) }
        .to raise_error(Woods::MCP::UnsupportedArtifact) { |error|
          expect(error.details).to eq(path: 'dumps/d1/vectors.bin', expected: 'WVF1', found_bytes: 4)
          expect("#{error.message}#{error.details.inspect}").not_to include('QZ7X')
        }
    end

    it 'names the provider fields that differ and the host configuration, never the stored values' do
      config = lambda do |klass, model|
        provider = { 'class' => klass, 'model' => model, 'dimension' => 768 }
        Woods::ResolvedConfig.from_hash('schema_version' => 1, 'embedding_provider' => provider)
      end
      host = config.call('Woods::Embedding::Provider::Ollama', 'nomic-embed-text')
      stored = config.call("Woods::#{marker}", marker)
      expect { host.assert_compatible!(stored) }.to raise_error(Woods::MCP::ConfigMismatch) { |error|
        expect(error.message).to include('class and model').and(include('Ollama/nomic-embed-text'))
        expect("#{error.message}#{error.details.inspect}").not_to include(marker)
        expect(error.details[:differing_fields]).to eq(%w[class model])
      }
    end

    it 'reports a boot reason or a hydration failure Woods did not write by its class' do
      require 'woods/mcp/bootstrapper'
      state = Woods::MCP::BootstrapState.new
      state.mark(:degraded, reason: ArgumentError.new(%(no time information in "#{marker}")))
      expect(state.to_h[:reason]).to eq('ArgumentError')
      failure = Woods::MCP::Bootstrapper.send(:hydration_failure, ArgumentError.new(marker), 'dependency_graph.json')
      expect(failure).to eq('ArgumentError')
    end

    it 'names the setting and the values it accepts, never the value read' do
      config = Woods::Configuration.new
      %i[embedding_provider vector_store metadata_store graph_store].each do |setting|
        config.public_send("#{setting}=", marker.to_sym)
        builder = Woods::Builder.new(config)
        method = setting == :embedding_provider ? :build_embedding_provider : :"build_#{setting}"
        expect { builder.public_send(method) }.to raise_error(ArgumentError) { |error|
          expect(error.message).to include(setting.to_s).and(excluding(marker))
        }
        config.public_send("#{setting}=", nil)
      end
    end

    it 'discards an Unblocked sync manifest naming the field, never the value read' do
      path = File.join(@index, 'unblocked_sync_manifest.json')
      [{ 'version' => marker }, { 'version' => Woods::Unblocked::SyncManifest::VERSION, 'collection_id' => marker }]
        .each do |data|
        File.write(path, JSON.generate(data))
        expect { Woods::Unblocked::SyncManifest.new(path: path, collection_id: 'c').send(:load) }
          .to output(satisfy { |text| text.include?('discarding sync manifest') && !text.include?(marker) })
          .to_stderr
      end
    end
  end

  RSpec::Matchers.define_negated_matcher :excluding, :include unless RSpec::Matchers.method_defined?(:excluding)
end
