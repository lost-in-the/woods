# frozen_string_literal: true

require 'spec_helper'
require 'woods'
require 'woods/embedding/provider'
require 'woods/embedding/openai'

RSpec.describe Woods::Embedding::Provider::OpenAI do
  subject(:provider) { described_class.new(api_key: 'test-key') }

  let(:vector_width) { 1536 }
  let(:single_embedding) { Array.new(vector_width, 0.1) }
  let(:batch_embeddings) { [Array.new(vector_width, 0.2), Array.new(vector_width, 0.3)] }

  let(:single_response_body) do
    { 'data' => [{ 'embedding' => single_embedding, 'index' => 0 }] }.to_json
  end

  let(:batch_response_body) do
    {
      'data' => [
        { 'embedding' => batch_embeddings[1], 'index' => 1 },
        { 'embedding' => batch_embeddings[0], 'index' => 0 }
      ]
    }.to_json
  end

  let(:success_response) do
    instance_double(Net::HTTPSuccess, body: single_response_body)
  end

  let(:batch_success_response) do
    instance_double(Net::HTTPSuccess, body: batch_response_body)
  end

  let(:http_double) { instance_double(Net::HTTP) }

  before do
    allow(Net::HTTP).to receive(:new).and_return(http_double)
    allow(http_double).to receive(:use_ssl=)
    allow(http_double).to receive(:open_timeout=)
    allow(http_double).to receive(:read_timeout=)
    allow(http_double).to receive(:keep_alive_timeout=)
    allow(http_double).to receive(:start).and_return(http_double)
    allow(http_double).to receive(:started?).and_return(true)
    allow(http_double).to receive(:finish)
    allow(success_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)
    allow(batch_success_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)
  end

  describe '#embed' do
    before { allow(http_double).to receive(:request).and_return(success_response) }

    it 'returns a vector array' do
      result = provider.embed('hello world')
      expect(result).to eq(single_embedding)
    end

    it 'sends the correct request body' do
      provider.embed('hello world')
      expect(http_double).to have_received(:request) do |req|
        body = JSON.parse(req.body)
        expect(body['model']).to eq('text-embedding-3-small')
        expect(body['input']).to eq('hello world')
      end
    end

    it 'sends the Authorization header' do
      provider.embed('hello world')
      expect(http_double).to have_received(:request) do |req|
        expect(req['Authorization']).to eq('Bearer test-key')
      end
    end

    it 'enables SSL on the HTTP connection' do
      provider.embed('hello world')
      expect(http_double).to have_received(:use_ssl=).with(true)
    end
  end

  describe '#embed_batch' do
    before { allow(http_double).to receive(:request).and_return(batch_success_response) }

    it 'returns an array of vectors sorted by index' do
      result = provider.embed_batch(%w[text1 text2])
      expect(result).to eq(batch_embeddings)
    end

    it 'sends all texts in a single request' do
      provider.embed_batch(%w[text1 text2])
      expect(http_double).to have_received(:request) do |req|
        body = JSON.parse(req.body)
        expect(body['input']).to eq(%w[text1 text2])
      end
    end
  end

  describe 'response validation (silent index corruption)' do
    it 'raises a typed error when embed gets a short (empty) data array' do
      empty_response = instance_double(Net::HTTPSuccess, body: { 'data' => [] }.to_json)
      allow(empty_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)
      allow(http_double).to receive(:request).and_return(empty_response)

      expect { provider.embed('hello world') }
        .to raise_error(Woods::Embedding::Provider::InvalidEmbeddingResponse)
    end

    it 'raises a typed error when embed_batch gets fewer vectors than texts requested' do
      short_response = instance_double(
        Net::HTTPSuccess,
        body: { 'data' => [{ 'embedding' => [0.1, 0.2], 'index' => 0 }] }.to_json
      )
      allow(short_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)
      allow(http_double).to receive(:request).and_return(short_response)

      expect { provider.embed_batch(%w[text1 text2]) }
        .to raise_error(Woods::Embedding::Provider::InvalidEmbeddingResponse)
    end

    it 'raises a typed error when embed_batch gets a duplicate response index' do
      duplicate_index_response = instance_double(
        Net::HTTPSuccess,
        body: {
          'data' => [
            { 'embedding' => [0.1, 0.2], 'index' => 0 },
            { 'embedding' => [0.3, 0.4], 'index' => 0 }
          ]
        }.to_json
      )
      allow(duplicate_index_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)
      allow(http_double).to receive(:request).and_return(duplicate_index_response)

      expect { provider.embed_batch(%w[text1 text2]) }
        .to raise_error(Woods::Embedding::Provider::InvalidEmbeddingResponse, /index/i)
    end

    it 'raises a typed error when a returned vector contains a null entry' do
      # NaN/Infinity cannot round-trip through JSON at all (JSON.generate
      # raises before the request is even sent), so `null` — a value the
      # wire format genuinely allows — is what exercises this path for
      # real. The full non-finite/non-numeric matrix is covered directly
      # against the validator in vector_validation_spec.rb.
      null_entry_response = instance_double(
        Net::HTTPSuccess,
        body: { 'data' => [{ 'embedding' => [0.1, nil], 'index' => 0 }] }.to_json
      )
      allow(null_entry_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)
      allow(http_double).to receive(:request).and_return(null_entry_response)

      expect { provider.embed('hello world') }
        .to raise_error(Woods::Embedding::Provider::InvalidEmbeddingResponse)
    end

    it 'does not raise for a well-formed batch response' do
      allow(http_double).to receive(:request).and_return(batch_success_response)
      expect { provider.embed_batch(%w[text1 text2]) }.not_to raise_error
    end
  end

  describe '#dimensions' do
    it 'returns known dimensions for text-embedding-3-small' do
      expect(provider.dimensions).to eq(1536)
    end

    it 'returns known dimensions for text-embedding-3-large' do
      large_provider = described_class.new(api_key: 'test-key', model: 'text-embedding-3-large')
      expect(large_provider.dimensions).to eq(3072)
    end

    it 'falls back to embed call for unknown models' do
      allow(http_double).to receive(:request).and_return(success_response)
      custom_provider = described_class.new(api_key: 'test-key', model: 'custom-model')
      expect(custom_provider.dimensions).to eq(vector_width)
      expect(http_double).to have_received(:request).once
    end

    it 'returns an explicitly requested dimension without probing the API' do
      allow(http_double).to receive(:request)
      custom_provider = described_class.new(api_key: 'test-key', dimensions: 256)

      expect(custom_provider.dimensions).to eq(256)
      expect(http_double).not_to have_received(:request)
    end
  end

  describe '#model_name' do
    it 'returns the default model name' do
      expect(provider.model_name).to eq('text-embedding-3-small')
    end

    it 'returns a custom model name' do
      custom_provider = described_class.new(api_key: 'test-key', model: 'text-embedding-3-large')
      expect(custom_provider.model_name).to eq('text-embedding-3-large')
    end
  end

  describe '#max_input_tokens' do
    it 'returns the OpenAI embedding model budget (8191 — the actual API cap)' do
      expect(provider.max_input_tokens).to eq(8191)
    end
  end

  describe 'HTTP timeout configuration' do
    before { allow(http_double).to receive(:request).and_return(success_response) }

    it 'sets open_timeout on the HTTP connection' do
      provider.embed('hello')
      expect(http_double).to have_received(:open_timeout=).with(10)
    end

    it 'sets read_timeout on the HTTP connection' do
      provider.embed('hello')
      expect(http_double).to have_received(:read_timeout=).with(30)
    end
  end

  describe 'error handling' do
    let(:error_429_response) do
      instance_double(Net::HTTPTooManyRequests, code: '429', body: 'rate limit exceeded')
    end

    let(:error_500_response) do
      instance_double(Net::HTTPInternalServerError, code: '500', body: 'internal server error')
    end

    before do
      allow(error_429_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(false)
      allow(error_429_response).to receive(:[]).with('Retry-After').and_return('12')
      allow(error_500_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(false)
      allow(error_500_response).to receive(:[]).with('Retry-After').and_return(nil)
    end

    it 'raises Woods::Error on 429 response' do
      allow(http_double).to receive(:request).and_return(error_429_response)
      expect { provider.embed('text') }.to raise_error(
        Woods::Error, /OpenAI API error: 429 rate limit exceeded/
      )
    end

    it 'raises Woods::Error on 500 response' do
      allow(http_double).to receive(:request).and_return(error_500_response)
      expect { provider.embed('text') }.to raise_error(
        Woods::Error, /OpenAI API error: 500 internal server error/
      )
    end

    # #188 — the error must carry the HTTP status and Retry-After header so
    # RetryableProvider can classify it and honor the server's back-off.
    it 'attaches http_status and Retry-After to a 429 error' do
      allow(http_double).to receive(:request).and_return(error_429_response)

      expect { provider.embed('text') }
        .to raise_error(Woods::Embedding::Provider::RequestError) do |error|
          expect(error.http_status).to eq(429)
          expect(error.retry_after).to eq('12')
        end
    end

    it 'attaches http_status (and nil retry_after) to a 500 error' do
      allow(http_double).to receive(:request).and_return(error_500_response)

      expect { provider.embed('text') }
        .to raise_error(Woods::Embedding::Provider::RequestError) do |error|
          expect(error.http_status).to eq(500)
          expect(error.retry_after).to be_nil
        end
    end
  end

  describe 'connection retry' do
    it 'retries once on ECONNRESET' do
      allow(http_double).to receive(:request)
        .and_raise(Errno::ECONNRESET)
      retry_http = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http_double, retry_http)
      allow(retry_http).to receive(:use_ssl=)
      allow(retry_http).to receive(:open_timeout=)
      allow(retry_http).to receive(:read_timeout=)
      allow(retry_http).to receive(:keep_alive_timeout=)
      allow(retry_http).to receive(:start).and_return(retry_http)
      allow(retry_http).to receive(:started?).and_return(true)
      allow(retry_http).to receive(:finish)
      allow(retry_http).to receive(:request).and_return(success_response)

      result = provider.embed('hello')
      expect(result).to eq(single_embedding)
    end

    it 'closes the discarded connection before issuing the retry (no leaked socket)' do
      allow(http_double).to receive(:request).and_raise(Errno::ECONNRESET)
      retry_http = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http_double, retry_http)
      allow(retry_http).to receive(:use_ssl=)
      allow(retry_http).to receive(:open_timeout=)
      allow(retry_http).to receive(:read_timeout=)
      allow(retry_http).to receive(:keep_alive_timeout=)
      allow(retry_http).to receive(:start).and_return(retry_http)
      allow(retry_http).to receive(:started?).and_return(true)
      allow(retry_http).to receive(:finish)
      allow(retry_http).to receive(:request).and_return(success_response)

      provider.embed('hello')

      expect(http_double).to have_received(:finish)
    end

    # Flipped pin (L17): this spec used to pin the raw
    # Errno::ECONNRESET escaping post_request when the one retry also failed.
    # That leaked an untyped transport error to callers that rescue
    # Woods::Error; Ollama and Qdrant already wrap this path, so OpenAI now
    # raises RequestError with retry-failed context instead.
    it 'wraps a second-attempt failure in a typed RequestError with retry-failed context' do
      allow(http_double).to receive(:request)
        .and_raise(Errno::ECONNRESET)
      retry_http = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http_double, retry_http)
      allow(retry_http).to receive(:use_ssl=)
      allow(retry_http).to receive(:open_timeout=)
      allow(retry_http).to receive(:read_timeout=)
      allow(retry_http).to receive(:keep_alive_timeout=)
      allow(retry_http).to receive(:start).and_return(retry_http)
      allow(retry_http).to receive(:started?).and_return(true)
      allow(retry_http).to receive(:finish)
      allow(retry_http).to receive(:request).and_raise(Errno::ECONNRESET, 'second drop')

      expect { provider.embed('hello') }.to raise_error(
        Woods::Embedding::Provider::RequestError,
        /OpenAI API error \(retry failed\): .*second drop/
      )
    end

    # STO-15. Net::ReadTimeout descends from Timeout::Error, not IOError, so
    # it slipped past this rescue and escaped as a raw stdlib exception —
    # asymmetric with Ollama, which has pinned this since it was written.
    it 'retries once on Net::ReadTimeout' do
      allow(http_double).to receive(:request).and_raise(Net::ReadTimeout)
      retry_http = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http_double, retry_http)
      allow(retry_http).to receive(:use_ssl=)
      allow(retry_http).to receive(:open_timeout=)
      allow(retry_http).to receive(:read_timeout=)
      allow(retry_http).to receive(:keep_alive_timeout=)
      allow(retry_http).to receive(:start).and_return(retry_http)
      allow(retry_http).to receive(:started?).and_return(true)
      allow(retry_http).to receive(:finish)
      allow(retry_http).to receive(:request).and_return(success_response)

      expect(provider.embed('hello')).to eq(single_embedding)
    end

    it 'wraps a second Net::ReadTimeout in a typed RequestError' do
      allow(http_double).to receive(:request).and_raise(Net::ReadTimeout)
      retry_http = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http_double, retry_http)
      allow(retry_http).to receive(:use_ssl=)
      allow(retry_http).to receive(:open_timeout=)
      allow(retry_http).to receive(:read_timeout=)
      allow(retry_http).to receive(:keep_alive_timeout=)
      allow(retry_http).to receive(:start).and_return(retry_http)
      allow(retry_http).to receive(:started?).and_return(true)
      allow(retry_http).to receive(:finish)
      allow(retry_http).to receive(:request).and_raise(Net::ReadTimeout)

      expect { provider.embed('hello') }.to raise_error(
        Woods::Embedding::Provider::RequestError, /OpenAI API error \(retry failed\)/
      )
    end
  end

  describe 'custom configuration' do
    let(:vector_width) { 3072 }
    subject(:custom_provider) do
      described_class.new(api_key: 'custom-key', model: 'text-embedding-3-large')
    end

    before { allow(http_double).to receive(:request).and_return(success_response) }

    it 'uses the custom model name' do
      expect(custom_provider.model_name).to eq('text-embedding-3-large')
    end

    it 'connects to the OpenAI endpoint' do
      custom_provider.embed('text')
      expect(Net::HTTP).to have_received(:new).with('api.openai.com', 443)
    end

    it 'sends the custom model in requests' do
      custom_provider.embed('text')
      expect(http_double).to have_received(:request) do |req|
        body = JSON.parse(req.body)
        expect(body['model']).to eq('text-embedding-3-large')
      end
    end

    it 'uses the custom API key in Authorization header' do
      custom_provider.embed('text')
      expect(http_double).to have_received(:request) do |req|
        expect(req['Authorization']).to eq('Bearer custom-key')
      end
    end

    context 'with an explicit output width' do
      let(:vector_width) { 256 }

      it 'sends explicitly configured dimensions in single and batch requests' do
        dimensioned = described_class.new(api_key: 'custom-key', dimensions: 256)
        allow(http_double).to receive(:request).and_return(success_response, batch_success_response)

        dimensioned.embed('text')
        dimensioned.embed_batch(%w[first second])

        expect(http_double).to have_received(:request).twice do |request|
          expect(JSON.parse(request.body)['dimensions']).to eq(256)
        end
      end
    end
  end
end
