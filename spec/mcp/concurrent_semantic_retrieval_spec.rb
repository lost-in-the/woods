# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'rack/mock'
require 'tmpdir'
require 'woods/builder'
require 'woods/embedding/provider'
require 'woods/mcp/origin_guard'
require 'woods/mcp/server'
require 'woods/storage/graph_store'
require 'woods/storage/metadata_store'
require 'woods/storage/vector_store'

# Two codebase_retrieve calls overlap on the stateless HTTP stack, the way a
# threaded Rack server runs them, through one shared Ollama provider wrapped by
# the Builder's resilience stack. Each call must be ranked by its own query.
RSpec.describe 'Concurrent semantic retrieval over the HTTP transport' do
  let(:vectors) { { 'alpha' => [1.0, 0.0], 'beta' => [0.0, 1.0] } }
  let(:stub) do
    LoopbackHttpStub.new do |_verb, _path, body|
      input = JSON.parse(body).fetch('input')
      [input, JSON.generate('embeddings' => [vectors.fetch(input)])]
    end
  end
  let(:index_dir) { Dir.mktmpdir('woods-concurrent-retrieval') }

  let(:app) do
    FileUtils.cp_r(File.join(File.expand_path('../fixtures/woods', __dir__), '.'), index_dir)
    config = Woods::Configuration.new
    config.embedding_provider = Woods::Embedding::Provider::Ollama.new(
      host: "http://127.0.0.1:#{stub.port}", expected_dimensions: 2, read_timeout: 5
    )
    retriever = Woods::Builder.new(config).build_retriever(
      vector_store: vector_store, metadata_store: metadata_store, graph_store: Woods::Storage::GraphStore::Memory.new
    )
    server = Woods::MCP::Server.build(index_dir: index_dir, retriever: retriever, warmup: false)
    policy = Woods::MCP::OriginPolicy.new
    transport = MCP::Server::Transports::StreamableHTTPTransport.new(server, stateless: true,
                                                                             **policy.transport_options)
    server.transport = transport
    Woods::MCP::OriginGuard.new(proc { |env| transport.handle_request(Rack::Request.new(env)) }, policy: policy)
  end

  let(:metadata_store) do
    Woods::Storage::MetadataStore::InMemory.new.tap do |store|
      vectors.each_key do |name|
        store.store(name.capitalize, { 'type' => 'model', 'identifier' => name.capitalize,
                                       'file_path' => "app/models/#{name}.rb",
                                       'source_code' => "class #{name.capitalize}; end",
                                       'metadata' => {}, 'dependencies' => [] })
      end
    end
  end

  let(:vector_store) do
    Woods::Storage::VectorStore::InMemory.new.tap do |store|
      vectors.each do |name, vector|
        store.store(name.capitalize, vector, { type: 'model', identifier: name.capitalize })
      end
    end
  end

  after do
    stub.close
    FileUtils.rm_rf(index_dir)
  end

  def first_hit(query, id)
    body = JSON.generate(jsonrpc: '2.0', id: id, method: 'tools/call',
                         params: { name: 'codebase_retrieve', arguments: { query: query } })
    headers = { 'CONTENT_TYPE' => 'application/json', 'HTTP_ACCEPT' => 'application/json, text/event-stream',
                'HTTP_HOST' => 'localhost', 'HTTP_MCP_PROTOCOL_VERSION' => '2025-11-25' }
    env = Rack::MockRequest.env_for('http://localhost/', method: 'POST', input: body, **headers)
    status, _headers, response = app.call(env)
    text = +''
    response.each { |part| text << part }
    reply = JSON.parse(text)
    raise "codebase_retrieve failed: #{status} #{text[0, 300]}" unless status == 200 && !reply.dig('result', 'isError')

    reply.dig('result', 'content', 0, 'text')[/^## (\w+)/, 1]
  end

  def finished(thread)
    raise 'retrieval did not finish' unless thread.join(15)

    thread.value
  end

  it 'ranks each overlapping call by its own query' do
    app
    stub.hold_next!
    alpha = Thread.new { first_hit('alpha', 1) }
    expect(stub.wait_for_requests(1)).to be(true)

    beta = Thread.new { first_hit('beta', 2) }
    expect(stub.wait_for_requests(2, timeout: 0.3)).to be(false)

    stub.release!
    expect(alpha: finished(alpha), beta: finished(beta)).to eq(alpha: 'Alpha', beta: 'Beta')
  end
end
