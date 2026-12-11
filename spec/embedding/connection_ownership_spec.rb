# frozen_string_literal: true

require 'spec_helper'
require 'woods/embedding/provider'
require 'woods/embedding/openai'
require 'woods/storage/qdrant'
require 'timeout'

# One request and its response on a shared persistent connection belong to one
# caller. Every adapter that keeps one Net::HTTP client runs against a real
# loopback connection here, because the defect lives in socket order: a second
# caller writing behind an unanswered request reads the first caller's reply.
RSpec.describe 'Connection ownership in the persistent-connection adapters' do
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

    it 'finishes the dropped client before it retries on a new one' do
      finishes = Queue.new
      allow_any_instance_of(Net::HTTP).to receive(:finish).and_wrap_original do |original, *args|
        finishes << true
        original.call(*args)
      end
      stub.drop_next!
      stub.release!

      expect(call('alpha')).to eq(expected('alpha'))
      expect(stub.log).to eq([['alpha', 1], ['alpha', 2]])
      expect(finishes.size).to eq(1)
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

    # A connection is reused only after an exchange that completed normally.
    # An interrupted exchange may have sent its request with the response
    # still unread, so the next caller must start on a new connection.
    def expect_next_caller_on_a_new_connection
      stub.release!
      expect(call('beta')).to eq(expected('beta'))
      expect(stub.log).to eq([['alpha', 1], ['beta', 2]])
    end

    it 'discards a connection whose exchange Timeout.timeout interrupted' do
      stub.hold_next!
      expect { Timeout.timeout(0.2) { call('alpha') } }.to raise_error(Timeout::Error)

      expect_next_caller_on_a_new_connection
    end

    it 'discards a connection whose caller was killed mid-exchange' do
      stub.hold_next!
      first = Thread.new { call('alpha') }
      expect(stub.wait_for_requests(1)).to be(true)
      first.kill
      expect(first.join(5)).not_to be_nil

      expect_next_caller_on_a_new_connection
    end

    it 'discards a connection whose exchange a non-StandardError left' do
      stub.hold_next!
      first = Thread.new do
        call('alpha')
      rescue Interrupt => e
        e
      end
      expect(stub.wait_for_requests(1)).to be(true)
      first.raise(Interrupt)
      expect(finished(first)).to be_a(Interrupt)

      expect_next_caller_on_a_new_connection
    end

    it 'waits thirty seconds for a busy connection by default, whatever its read timeout' do
      expect(adapter.connection_wait_timeout).to eq(30)
    end

    it 'refuses a connection_wait_timeout that is not a positive number of seconds' do
      ['45', 0, -1.5, Float::INFINITY].each do |bad|
        expect { build(connection_wait_timeout: bad) }
          .to raise_error(Woods::ConfigurationError, /connection_wait_timeout must be a positive number/)
      end
    end

    it 'fails a waiting caller fast once the connection stays held past its deadline' do
      waiting = build(connection_wait_timeout: 0.3)
      stub.hold_next!
      first = Thread.new { waiting_call(waiting, 'alpha') }
      expect(stub.wait_for_requests(1)).to be(true)

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect { waiting_call(waiting, 'beta') }
        .to raise_error(busy_error, /busy: another request has held its connection/)
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be_between(0.25, 2)
      expect(stub.log).to eq([['alpha', 1]])

      stub.release!
      expect(finished(first)).to eq(expected('alpha'))
    end
  end

  describe Woods::Embedding::Provider::Ollama do
    let(:adapter) { build }

    def build(**options) = described_class.new(host: "http://127.0.0.1:#{stub.port}", read_timeout: 5, **options)

    def label_for(body) = body.fetch('input')
    def reply_for(label) = JSON.generate('embeddings' => [expected(label)])
    def expected(label) = label == 'alpha' ? [1.0, 0.0] : [0.0, 1.0]
    def call(text) = adapter.embed(text)
    def waiting_call(waiting, text) = waiting.embed(text)
    def busy_error = Woods::Embedding::Provider::ConnectionBusy

    it_behaves_like 'an adapter that owns its connection for one exchange'
  end

  describe Woods::Embedding::Provider::OpenAI do
    let(:adapter) { build }

    def build(**options) = described_class.new(api_key: 'test-key', **options)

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
    def waiting_call(waiting, text) = waiting.embed(text)
    def busy_error = Woods::Embedding::Provider::ConnectionBusy

    it_behaves_like 'an adapter that owns its connection for one exchange'
  end

  describe Woods::Storage::VectorStore::Qdrant do
    let(:adapter) { build }

    def build(**options)
      described_class.new(url: "http://127.0.0.1:#{stub.port}", collection: 'units', allow_private_hosts: true,
                          **options)
    end

    def label_for(body) = body.fetch('vector') == [1.0, 0.0] ? 'alpha' : 'beta'
    def expected(label) = label.capitalize

    def reply_for(label)
      JSON.generate('result' => [{ 'id' => expected(label), 'score' => 1.0, 'payload' => {} }])
    end

    def call(label) = waiting_call(adapter, label)
    def waiting_call(store, label) = store.search(label == 'alpha' ? [1.0, 0.0] : [0.0, 1.0]).first.id
    def busy_error = Woods::Embedding::Provider::ConnectionBusy

    it_behaves_like 'an adapter that owns its connection for one exchange'
  end
  describe Woods::Embedding::Provider::ConnectionOwnership::ExchangeLock do
    let(:lock) { described_class.new }

    def wait_until_asleep(thread)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      Thread.pass until thread.status == 'sleep' || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    end

    # Two fibers on one thread are two callers: a fiber-based server runs
    # each request on its own fiber.
    it 'keeps a second fiber on the same thread out while the first holds the lock' do
      holder = Fiber.new do
        lock.synchronize(5) do
          Fiber.yield(:held)
          :first
        end
      end
      expect(holder.resume).to eq(:held)

      entered = false
      expect { lock.synchronize(0.2) { entered = true } }.to raise_error(described_class::Busy)
      expect(entered).to be(false)
      expect(lock.owned?).to be(false)

      expect(holder.resume).to eq(:first)
      expect(lock.synchronize(0.2) { :free }).to eq(:free)
    end

    it 'is free in a forked child while a fiber in the parent holds it', if: Process.respond_to?(:fork) do
      holder = Fiber.new { lock.synchronize(5) { Fiber.yield(:held) } }
      expect(holder.resume).to eq(:held)

      reader, writer = IO.pipe
      pid = fork do
        reader.close
        outcome = begin
          lock.synchronize(0.5) { 'child' }
        rescue StandardError => e
          e.class.name
        end
        writer.write(outcome)
        writer.close
        exit!(0)
      end
      writer.close
      outcome = reader.read
      reader.close
      Process.wait(pid)

      expect(outcome).to eq('child')
      holder.resume
    end

    # A waiter woken by a release can be interrupted before it takes the lock.
    # The release must still reach the waiters behind it, or they sit out
    # their whole deadline in front of a free connection.
    it 'hands a released lock to a waiter behind one that was interrupted on waking' do
      held = Queue.new
      release = Queue.new
      owner = Thread.new do
        lock.synchronize(5) do
          held << true
          release.pop
        end
      end
      held.pop
      first = Thread.new do
        lock.synchronize(30) { :first }
      rescue Interrupt => e
        e
      end
      wait_until_asleep(first)
      second = Thread.new { lock.synchronize(30) { :second } }
      wait_until_asleep(second)

      wakeup = lock.instance_variable_get(:@released)
      %i[signal broadcast].each do |name|
        wakeup.define_singleton_method(name) do
          super()
          first.raise(Interrupt)
        end
      end
      release << true

      expect(owner.join(5)).not_to be_nil
      expect(second.join(2)&.value).to eq(:second)
      expect(first.join(5)&.value).to be_a(Interrupt)
    end
  end
  # The discard that closes a connection must finish even when a second
  # interrupt lands while it runs.
  describe 'an exchange interrupted twice' do
    let(:client) do
      Class.new do
        attr_reader :closing, :closed

        def initialize
          @closing = false
          @closed = false
        end

        def started? = true

        def finish
          @closing = true
          sleep 0.3
          @closed = true
        end
      end.new
    end

    let(:adapter) do
      Class.new do
        include Woods::Embedding::Provider::ConnectionOwnership

        def initialize
          @connection_wait_timeout = 5
        end

        def exchange(client)
          with_http_client do
            owned_http_client { client }
            sleep
          end
        end
      end.new
    end

    def pass_until
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      Thread.pass until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    end

    it 'closes the connection although a second interrupt arrives during the discard' do
      worker = Thread.new do
        adapter.exchange(client)
      rescue Interrupt => e
        e
      end
      pass_until { worker.status == 'sleep' }
      worker.raise(Interrupt)
      pass_until { client.closing }
      worker.raise(Interrupt)

      expect(worker.join(5)&.value).to be_a(Interrupt)
      expect(client.closed).to be(true)
    end
  end
end
