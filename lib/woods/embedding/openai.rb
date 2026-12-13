# frozen_string_literal: true

require 'net/http'
require 'json'
require_relative 'provider'
require_relative 'input_budget'

module Woods
  module Embedding
    module Provider
      # OpenAI adapter for cloud embeddings via the OpenAI HTTP API.
      #
      # Uses the `/v1/embeddings` endpoint to generate embeddings. Requires a valid
      # OpenAI API key.
      #
      # @example
      #   provider = Woods::Embedding::Provider::OpenAI.new(api_key: ENV['OPENAI_API_KEY'])
      #   vector = provider.embed("class User < ApplicationRecord; end")
      #   vectors = provider.embed_batch(["text1", "text2"])
      class OpenAI # rubocop:disable Metrics/ClassLength
        include Interface
        include DiscardableClient
        include VectorConfiguration

        ENDPOINT = URI('https://api.openai.com/v1/embeddings')
        DEFAULT_MODEL = 'text-embedding-3-small'
        DIMENSIONS = {
          'text-embedding-3-small' => 1536,
          'text-embedding-3-large' => 3072,
          'text-embedding-ada-002' => 1536
        }.freeze
        # Conservatively chunk below OpenAI's 8192-token input limit across
        # text-embedding-3-small / -3-large / ada-002. The chunker uses
        # 8191 as its ceiling, checked against complete input bytes for known
        # byte-BPE models (including every context-prefix character).
        MAX_INPUT_TOKENS = 8191

        # The API accepts at most 2048 inputs and 300,000 total tokens per
        # request, with 8192 tokens per valid input. At most 36 inputs keeps
        # even maximum-size texts below both limits without token estimates.
        # https://developers.openai.com/api/reference/resources/embeddings/methods/create
        MAX_REQUEST_INPUTS = 36
        private_constant :MAX_REQUEST_INPUTS

        # @param api_key [String] OpenAI API key
        # @param model [String] OpenAI embedding model name (default: text-embedding-3-small)
        # @param dimensions [Integer, nil] Requested output size for text-embedding-3 models
        # @param expected_dimensions [Integer, nil] Expected width; never sent to the API
        # @param connection_wait_timeout [Numeric, nil] seconds a caller waits for another
        #   caller's request on the shared connection (default 30)
        def initialize(api_key:, model: DEFAULT_MODEL, dimensions: nil, expected_dimensions: nil,
                       connection_wait_timeout: nil)
          @api_key = api_key
          @connection_wait_timeout = validated_connection_wait_timeout(connection_wait_timeout)
          @model = model
          configure_dimensions(dimensions: dimensions, expected_dimensions: expected_dimensions)
          validate_model_dimensions!
        end

        # Embed a single text string.
        #
        # @param text [String] the text to embed
        # @return [Array<Float>] the embedding vector
        # @raise [Woods::Error] if the API returns an error
        # @raise [ArgumentError] if the text is nil or empty (OpenAI rejects these with 400)
        def embed(text)
          raise ArgumentError, 'embed(text) requires a non-empty string' if text.nil? || text.to_s.strip.empty?

          input_budget.validate!(text)
          response = post_request(request_body(text))
          vectors = Array(response['data']).map { |item| item['embedding'] }
          validate_vectors!(vectors, expected_count: 1, provider: 'OpenAI')
          vectors.first
        end

        # Embed multiple texts in bounded requests, preserving input order.
        #
        # Sorts results by the index field to guarantee ordering matches input.
        #
        # @param texts [Array<String>] the texts to embed
        # @return [Array<Array<Float>>] array of embedding vectors
        # @raise [Woods::Error] if the API returns an error
        # @raise [ArgumentError] if the array is empty or any element is nil/empty
        def embed_batch(texts)
          validate_inputs!(texts)

          vectors = texts.each_slice(MAX_REQUEST_INPUTS).flat_map do |slice|
            response = post_request(request_body(slice))
            extract_validated_batch(response, slice.size)
          end
          validate_vectors!(vectors, expected_count: texts.size, provider: 'OpenAI')
          vectors
        end

        # Return the dimensionality of vectors produced by this model.
        #
        # Uses the known dimensions for standard models, falling back to a
        # test embedding for unknown models.
        #
        # @return [Integer] number of dimensions
        def dimensions
          configured_dimensions || @observed_dimensions || embed('test').length
        end

        # @return [Integer, nil] expected width without a network probe
        def configured_dimensions
          super || DIMENSIONS[@model]
        end

        # API keys do not change embeddings and are deliberately excluded.
        # @return [Array]
        def cache_identity
          [self.class.name, ENDPOINT.to_s, @model, requested_dimensions, configured_dimensions]
        end

        # Pure constructor settings; credentials are supplied by the reader's host.
        def configuration_options
          { model: @model, dimensions: requested_dimensions,
            expected_dimensions: configured_dimensions || @observed_dimensions }
        end

        # Return the model name.
        #
        # @return [String] the OpenAI model name
        def model_name
          @model
        end

        # Maximum input length OpenAI will accept for a single embedding
        # text. All current text-embedding-* models cap at ~8k tokens.
        #
        # @return [Integer]
        def max_input_tokens
          MAX_INPUT_TOKENS
        end

        # Known cl100k byte-BPE models have a dependency-free UTF-8 byte bound.
        # Unknown future/custom model names retain honest sizing estimates;
        # the API remains authoritative and rejects over-limit input.
        def input_budget
          @input_budget ||= InputBudget.new(limit: max_input_tokens, model: @model,
                                            method: DIMENSIONS.key?(@model) ? 'utf8_bytes_bound' : 'estimate')
        end

        private

        def validate_inputs!(texts)
          raise ArgumentError, 'embed_batch(texts) requires a non-empty array' if texts.nil? || texts.empty?
          if texts.any? { |t| t.nil? || t.to_s.strip.empty? }
            raise ArgumentError, 'embed_batch(texts) rejects nil/empty entries (OpenAI returns 400)'
          end

          texts.each { |text| input_budget.validate!(text) }
        end

        # Validate the batch response's shape/cardinality/indexes and
        # return vectors reordered to match the input order.
        #
        # @param response [Hash] parsed JSON response
        # @param expected_count [Integer] number of texts requested
        # @return [Array<Array<Float>>]
        def extract_validated_batch(response, expected_count)
          data = Array(response['data'])
          validate_vectors!(
            data.map { |item| item['embedding'] },
            expected_count: expected_count,
            provider: 'OpenAI',
            indexes: data.map { |item| item['index'] }
          )
          data.sort_by { |item| item['index'] }.map { |item| item['embedding'] }
        end

        def request_body(input)
          { model: @model, input: input }.tap do |body|
            body[:dimensions] = requested_dimensions if requested_dimensions
          end
        end

        def validate_model_dimensions!
          native = DIMENSIONS[@model]
          return unless native

          width = configured_dimensions
          raise ArgumentError, "#{@model} supports at most #{native} dimensions" if width > native

          return validate_ada_dimensions!(width, native) if @model == 'text-embedding-ada-002'

          return unless !requested_dimensions && width != native

          raise ArgumentError, "expected dimensions #{width} do not match #{@model} output #{native}; " \
                               'set dimensions explicitly to request a reduction'
        end

        def validate_ada_dimensions!(width, native)
          raise ArgumentError, "#{@model} requires dimensions #{native}" unless width == native

          # ada has a fixed width and does not accept the dimensions parameter,
          # even when a caller explicitly declares the matching native width.
          @requested_dimensions = nil
        end

        # Cap interpolated response bodies so misconfigured API errors
        # (which occasionally echo request metadata, including headers) don't
        # unbounded-leak into logs or re-raised messages.
        #
        # @param body [String, nil]
        # @return [String]
        def truncate_response_body(body)
          return '' if body.nil?

          s = body.to_s
          s.length > 500 ? "#{s[0, 500]}... [truncated]" : s
        end

        # Send a POST request to the OpenAI embeddings API.
        #
        # @param body [Hash] request body
        # @return [Hash] parsed JSON response
        # @raise [Woods::Error] if the API returns a non-success status
        def post_request(body)
          request = embeddings_request(body)
          with_http_client do
            response = http_client.request(request)

            raise request_error(response) unless response.is_a?(Net::HTTPSuccess)

            JSON.parse(response.body)
          rescue Errno::ECONNRESET, Net::OpenTimeout, Net::ReadTimeout, IOError
            # Connection dropped — reset and retry once. A second transport
            # failure is wrapped (mirroring Ollama) rather than left to escape
            # as a raw Errno, so callers rescuing Woods::Error see a typed,
            # context-bearing failure.
            #
            # Net::ReadTimeout descends from Timeout::Error, not IOError, so it
            # needs naming explicitly or a stalled response escapes both the
            # retry and the typing (STO-15).
            discard_http_client
            begin
              response = http_client.request(request)
            rescue StandardError => retry_error
              raise RequestError, "OpenAI API error (retry failed): #{redact_secret(retry_error.message)}", cause: nil
            end
            raise request_error(response) unless response.is_a?(Net::HTTPSuccess)

            JSON.parse(response.body)
          end
        end

        # @param body [Hash] request body
        # @return [Net::HTTP::Post]
        def embeddings_request(body)
          request = Net::HTTP::Post.new(ENDPOINT.path)
          request['Content-Type'] = 'application/json'
          request['Authorization'] = "Bearer #{@api_key}"
          request.body = body.to_json
          request
        end

        # Build a {RequestError} from a non-success OpenAI response,
        # attaching the HTTP status and any +Retry-After+ header so the
        # resilience layer can classify the failure (429/5xx retryable,
        # 400/401 not) and honor the server-requested back-off.
        #
        # @param response [Net::HTTPResponse]
        # @return [RequestError]
        def request_error(response)
          RequestError.new(
            "OpenAI API error: #{response.code} #{redact_secret(truncate_response_body(response.body))}",
            http_status: response.code.to_i,
            retry_after: response['Retry-After']
          )
        end

        def redact_secret(text)
          scrubbed = text.to_s
          scrubbed = scrubbed.gsub(@api_key, '[REDACTED]') if @api_key && !@api_key.empty?
          defined?(Woods::DiagnosticRedaction) ? Woods::DiagnosticRedaction.redact(scrubbed) : scrubbed
        end

        # Return a reusable, started HTTP client for the OpenAI API.
        # Calling http.start opens a persistent TCP connection so
        # keep_alive_timeout actually takes effect across requests.
        # Callers hold {#with_http_client}.
        #
        # @return [Net::HTTP]
        def http_client
          owned_http_client do
            http = Net::HTTP.new(ENDPOINT.host, ENDPOINT.port)
            http.use_ssl = true
            http.open_timeout = 10
            http.read_timeout = 30
            http.keep_alive_timeout = 30
            http.start
            http
          end
        end
      end
    end
  end
end
