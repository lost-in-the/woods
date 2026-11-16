# frozen_string_literal: true

require 'spec_helper'
require 'woods/embedding/provider'
require 'woods/embedding/openai'
require 'woods/storage/qdrant'

# One request and its response on a shared persistent connection belong to one
# caller. Every adapter that keeps one Net::HTTP client runs against a real
# loopback connection here, because the defect lives in socket order: a second
# caller writing behind an unanswered request reads the first caller's reply.
RSpec.describe Woods::Embedding::Provider::DiscardableClient do
  def finished(thread)
    raise 'caller did not finish' unless thread.join(10)

    thread.value
  end

  shared_examples 'an adapter that owns its connection for one exchange' do
    let(:stub) do
      LoopbackHttpStub.new do |_verb, _path, body|
        label = label_for(JSON.parse(body))
        [label, reply_for(label)]
      end
    end

    after { stub.close }

    it 'keeps a second caller off the connection until the first has read its response' do
      stub.hold_next!
      first = Thread.new { call('alpha') }
      expect(stub.wait_for_requests(1)).to be(true)

      second = Thread.new { call('beta') }
      expect(stub.wait_for_requests(2, timeout: 0.3)).to be(false)

      stub.release!
      expect([finished(first), finished(second)]).to eq([expected('alpha'), expected('beta')])
      expect(stub.log).to eq([['alpha', 1], ['beta', 1]])
    end

    it 'retries a dropped exchange on a new connection before the next caller sends' do
      stub.drop_next!
      first = Thread.new { call('alpha') }
      expect(stub.wait_for_requests(1)).to be(true)

      second = Thread.new { call('beta') }
      expect(stub.wait_for_requests(2, timeout: 0.3)).to be(false)

      stub.release!
      expect([finished(first), finished(second)]).to eq([expected('alpha'), expected('beta')])
      expect(stub.log).to eq([['alpha', 1], ['alpha', 2], ['beta', 2]])
    end

    it 'opens its own connection in a forked child and leaves the parent its socket',
       if: Process.respond_to?(:fork) do
      expect(call('alpha')).to eq(expected('alpha'))

      reader, writer = IO.pipe
      pid = fork do
        reader.close
        outcome = begin
          call('beta')
        rescue StandardError => e
          "#{e.class}: #{e.message}"
        end
        writer.write(Marshal.dump(outcome))
        writer.close
        exit!(0)
      end
      writer.close
      child_outcome = Marshal.load(reader.read) # rubocop:disable Security/MarshalLoad
      reader.close
      Process.wait(pid)

      expect(child_outcome).to eq(expected('beta'))
      expect(call('alpha')).to eq(expected('alpha'))
      expect(stub.log).to eq([['alpha', 1], ['beta', 2], ['alpha', 1]])
    end

    it 'refuses to hand out its client outside an exchange' do
      expect { adapter.send(:http_client) }.to raise_error(ThreadError, /with_http_client/)
    end
  end

  describe Woods::Embedding::Provider::Ollama do
    let(:adapter) do
      described_class.new(host: "http://127.0.0.1:#{stub.port}", expected_dimensions: 2, read_timeout: 5)
    end

    def label_for(body) = body.fetch('input')
    def reply_for(label) = JSON.generate('embeddings' => [expected(label)])
    def expected(label) = label == 'alpha' ? [1.0, 0.0] : [0.0, 1.0]
    def call(text) = adapter.embed(text)

    it_behaves_like 'an adapter that owns its connection for one exchange'
  end

  describe Woods::Embedding::Provider::OpenAI do
    let(:adapter) { described_class.new(api_key: 'test-key', dimensions: 2) }

    # The adapter always speaks TLS to its fixed endpoint; point the client it
    # builds at the plain loopback stub instead.
    before do
      port = stub.port
      allow(Net::HTTP).to receive(:new).and_wrap_original do |original, *_endpoint|
        original.call('127.0.0.1', port).tap { |http| http.define_singleton_method(:use_ssl=) { |_| nil } }
      end
    end

    def label_for(body) = body.fetch('input')
    def reply_for(label) = JSON.generate('data' => [{ 'index' => 0, 'embedding' => expected(label) }])
    def expected(label) = label == 'alpha' ? [1.0, 0.0] : [0.0, 1.0]
    def call(text) = adapter.embed(text)

    it_behaves_like 'an adapter that owns its connection for one exchange'
  end

  describe Woods::Storage::VectorStore::Qdrant do
    let(:adapter) do
      described_class.new(url: "http://127.0.0.1:#{stub.port}", collection: 'units', allow_private_hosts: true)
    end

    def label_for(body) = body.fetch('vector') == [1.0, 0.0] ? 'alpha' : 'beta'
    def expected(label) = label.capitalize

    def reply_for(label)
      JSON.generate('result' => [{ 'id' => 1, 'score' => 1.0, 'payload' => { 'woods_identifier' => expected(label) } }])
    end

    def call(label) = adapter.search(label == 'alpha' ? [1.0, 0.0] : [0.0, 1.0]).first.id

    it_behaves_like 'an adapter that owns its connection for one exchange'
  end
end
