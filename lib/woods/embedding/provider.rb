# frozen_string_literal: true

require 'net/http'
require 'json'
require 'fiber'
require_relative 'vector_configuration'
require_relative 'input_budget'

module Woods
  # Standalone-load guard — keeps `require 'woods/embedding/provider'`
  # working without the top-level woods.rb (same pattern as storage/
  # and console/). {Provider::RequestError} subclasses this at load time.
  class Error < StandardError; end unless defined?(Woods::Error)
  class ConfigurationError < Error; end unless defined?(Woods::ConfigurationError)

  module Embedding
    # Interface and adapters for embedding providers.
    #
    # All embedding providers implement the {Interface} module, which defines
    # the contract for generating vector embeddings from text.
    module Provider
      # Interface that all embedding providers must implement.
      #
      # Defines the contract for embedding text into vector representations.
      # Implementations must provide single-text embedding, batch embedding,
      # dimension reporting, and model identification.
      #
      # Implementations must be thread-safe. `woods-mcp-http` runs tool calls
      # on its Rack server's request threads, and every call shares the one
      # provider instance the server was built with. The built-in adapters
      # give each request and its response exclusive use of their connection
      # ({DiscardableClient}); a host-injected provider must do the same.
      module Interface
        # Embed a single text string into a vector.
        #
        # @param text [String] the text to embed
        # @return [Array<Float>] the embedding vector
        # @raise [NotImplementedError] if not implemented by the provider
        def embed(text)
          raise NotImplementedError
        end

        # Embed multiple texts into vectors in a single request.
        #
        # @param texts [Array<String>] the texts to embed
        # @return [Array<Array<Float>>] array of embedding vectors
        # @raise [NotImplementedError] if not implemented by the provider
        def embed_batch(texts)
          raise NotImplementedError
        end

        # Return the dimensionality of the embedding vectors.
        #
        # @return [Integer] number of dimensions
        # @raise [NotImplementedError] if not implemented by the provider
        def dimensions
          raise NotImplementedError
        end

        # Return the name of the embedding model.
        #
        # @return [String] model name
        # @raise [NotImplementedError] if not implemented by the provider
        def model_name
          raise NotImplementedError
        end

        # Return the maximum input length the provider will accept for a
        # single text, in tokens. Used by the indexer to decide when a unit
        # must be chunked before embedding.
        #
        # @return [Integer, nil] token budget, or nil if the provider has no hard cap
        # @raise [NotImplementedError] if not implemented by the provider
        def max_input_tokens
          raise NotImplementedError
        end
      end

      # Ownership of the one persistent Net::HTTP client an adapter keeps in
      # +@http_client+.
      #
      # A request and its response on that connection belong to one caller.
      # Net::HTTP reads whatever response arrives next, so two threads inside
      # the same client at once can each read the other's response.
      # {#with_http_client} holds the adapter's lock across the whole
      # exchange: creating the client, the request, the response read, a
      # discard and the one retry. {#owned_http_client} refuses to hand the
      # client out without that lock.
      #
      # A connection is reused only after an exchange that completed
      # normally. An exchange left any other way (an error, `Timeout.timeout`,
      # `Thread#kill`, `Interrupt`) may have sent its request with the
      # response still unread, so the connection is discarded before the lock
      # is released.
      #
      # Waiting for the lock has a deadline, {#connection_wait_timeout}: by
      # default {DEFAULT_CONNECTION_WAIT_TIMEOUT} seconds. A caller that cannot
      # get the connection in time fails with {#connection_busy_error}
      # instead of queueing behind a hung service.
      #
      # The client also belongs to the process that opened it. After a fork
      # the child drops the inherited reference and opens its own connection;
      # it never writes to, reads from or finishes the parent's socket.
      module DiscardableClient
        # Seconds a caller waits for another caller's exchange by default.
        DEFAULT_CONNECTION_WAIT_TIMEOUT = 30

        # Guards the lazy creation of each instance's lock, so two first
        # callers cannot each create a different one.
        LOCK_CREATION = Mutex.new
        private_constant :LOCK_CREATION

        # A reentrant lock whose wait has a deadline. Built on a Mutex and a
        # ConditionVariable, which every supported Ruby has. Interrupts are
        # deferred between taking ownership and entering the block, and while
        # releasing, so an interrupt cannot leave the lock owned.
        #
        # The owner is a fiber in a process: two fibers on one thread (a
        # fiber-based server) are two callers. A forked child never owns its
        # parent's hold, so the lock is free there.
        class ExchangeLock
          # Raised to the waiter when the deadline passes.
          class Busy < StandardError
            # @return [Float] seconds the current owner has held the lock
            attr_reader :held_for

            # @param held_for [Float]
            def initialize(held_for)
              @held_for = held_for
              super("held for #{held_for.round(1)} s")
            end
          end

          def initialize
            @mutex = Mutex.new
            @released = ConditionVariable.new
            @owner = nil
            @owner_pid = nil
            @depth = 0
            @held_since = nil
          end

          # @param timeout [Numeric] seconds to wait for another owner
          # @yield with the lock held
          # @raise [Busy] when the lock is still held at the deadline
          def synchronize(timeout, &block)
            Thread.handle_interrupt(Object => :on_blocking) do
              acquire(timeout)
              begin
                Thread.handle_interrupt(Object => :immediate, &block)
              ensure
                Thread.handle_interrupt(Object => :never) { release }
              end
            end
          end

          # @return [Boolean] whether the calling fiber holds the lock
          def owned?
            @mutex.synchronize { held_here? }
          end

          private

          def acquire(timeout)
            @mutex.synchronize do
              next @depth += 1 if held_here?

              deadline = now + timeout
              while held_elsewhere?
                left = deadline - now
                raise Busy, now - @held_since unless left.positive?

                @released.wait(@mutex, left)
              end
              @owner = Fiber.current
              @owner_pid = Process.pid
              @depth = 1
              @held_since = now
            end
          end

          def release
            @mutex.synchronize do
              @depth -= 1
              next if @depth.positive?

              @owner = nil
              # Every waiter, not one: a woken waiter can be interrupted
              # before it takes the lock, and a lone signal would die with it.
              @released.broadcast
            end
          end

          def held_here? = @owner_pid == Process.pid && @owner.equal?(Fiber.current)

          # A fiber that ended holding the lock can never release it.
          def held_elsewhere? = @owner_pid == Process.pid && @owner&.alive?

          def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        # Run one exchange with exclusive use of this adapter's connection.
        # Reentrant, so {#discard_http_client} can take the same lock. The
        # connection survives only a normal completion of the block.
        #
        # @yield the request, response read and any discard or retry
        # @return [Object] the block's result
        # @raise [StandardError] {#connection_busy_error} when the connection
        #   stays held past {#connection_wait_timeout}
        def with_http_client(&block)
          exclusive do
            completed = false
            result = block.call
            completed = true
            result
          ensure
            # A second interrupt must not skip the discard.
            Thread.handle_interrupt(Object => :never) { close_http_client } unless completed
          end
        end

        # Close the persistent connection before dropping the reference.
        #
        # @return [void]
        def discard_http_client
          exclusive { close_http_client }
        end

        # Seconds a caller waits for another caller's exchange to finish.
        #
        # @return [Numeric]
        def connection_wait_timeout
          @connection_wait_timeout || DEFAULT_CONNECTION_WAIT_TIMEOUT
        end

        private

        # @param value [Object] the configured connection_wait_timeout
        # @return [Numeric, nil]
        # @raise [Woods::ConfigurationError] unless nil or a positive, finite number
        def validated_connection_wait_timeout(value)
          return value if value.nil? || (value.is_a?(Numeric) && value.positive? && value.finite?)

          raise Woods::ConfigurationError,
                "connection_wait_timeout must be a positive number of seconds, got #{value.inspect}"
        end

        # Nil-ing +@http_client+ alone abandons the open socket — the
        # descriptor stays allocated until GC finalizes the object — so
        # finish it first. Finish raises IOError on a session that was never
        # started, and a connection that died mid-request can refuse to close
        # cleanly; the rescue keeps the discard best-effort and only
        # guarantees the reference is dropped. A client inherited across a
        # fork is dropped without finishing it: the socket is the parent's.
        # Callers hold the lock.
        def close_http_client
          @http_client&.finish if @http_client_pid == Process.pid
        rescue StandardError
          nil
        ensure
          @http_client = nil
        end

        def exclusive(&block)
          http_client_lock.synchronize(connection_wait_timeout, &block)
        rescue ExchangeLock::Busy => e
          raise connection_busy_error(e.held_for)
        end

        # The error a caller gets when the connection stays busy.
        #
        # @param held_for [Float] seconds the current exchange has held it
        # @return [StandardError]
        def connection_busy_error(held_for)
          ConnectionBusy.new("embedding provider busy: another request has held its connection for #{held_for.round} s",
                             held_for: held_for)
        end

        # The memoized, started client, built by the block when there is none
        # this process opened.
        #
        # @yieldreturn [Net::HTTP] a started client
        # @return [Net::HTTP]
        # @raise [ThreadError] when the caller does not hold {#with_http_client}
        def owned_http_client
          raise ThreadError, 'the HTTP client is used only inside with_http_client' unless http_client_lock.owned?

          @http_client = nil unless @http_client_pid == Process.pid
          return @http_client if @http_client&.started?

          client = yield
          @http_client_pid = Process.pid
          @http_client = client
        end

        def http_client_lock
          @http_client_lock || LOCK_CREATION.synchronize { @http_client_lock ||= ExchangeLock.new }
        end
      end

      # Raised when an embedding API answers with a non-success HTTP
      # response. Carries the HTTP status and the raw +Retry-After+ header
      # (when the server sent one) so {Woods::Resilience::RetryableProvider}
      # can distinguish transient failures (429 rate limits, 5xx) from
      # hopeless ones (400 bad request, 401 bad credentials) and honor the
      # server's requested back-off instead of its own schedule.
      #
      # Subclasses {Woods::Error}, so existing `rescue Woods::Error` call
      # sites keep working unchanged.
      class RequestError < Woods::Error
        # @return [Integer, nil] HTTP status code of the failed response
        attr_reader :http_status

        # @return [String, nil] raw +Retry-After+ header value (delta-seconds
        #   or HTTP-date form), or nil when the server sent none
        attr_reader :retry_after

        # @param message [String] human-readable error message
        # @param http_status [Integer, nil] HTTP status code
        # @param retry_after [String, nil] raw +Retry-After+ header value
        def initialize(message, http_status: nil, retry_after: nil)
          super(message)
          @http_status = http_status
          @retry_after = retry_after
        end
      end

      # Raised when a caller cannot get an adapter's connection before
      # {DiscardableClient#connection_wait_timeout}: another request still
      # holds it, usually because the service stopped answering.
      # {Woods::Resilience::RetryableProvider} does not retry it, and its
      # circuit breaker counts it as a failure, so callers stop queueing
      # behind the same stuck exchange.
      class ConnectionBusy < RequestError
        # @return [Float] seconds the stuck exchange had held the connection
        attr_reader :held_for

        # @param message [String]
        # @param held_for [Float]
        def initialize(message, held_for:)
          super(message)
          @held_for = held_for
        end
      end

      # Raised when a provider's embedding response is malformed: wrong
      # cardinality, missing/duplicate OpenAI response indexes, a
      # non-finite/non-numeric or empty vector, or a vector whose dimension
      # disagrees with the rest of the batch. Left unvalidated, any of
      # these stores nil or mis-paired vectors and silently corrupts the
      # vector store.
      class InvalidEmbeddingResponse < Woods::Error
        # @return [String] the provider label ("OpenAI", "Ollama")
        attr_reader :provider

        # @return [Integer] the number of texts in the request this response answers
        attr_reader :batch_size

        # @param message [String] what specifically was wrong with the response
        # @param provider [String] provider label
        # @param batch_size [Integer] number of texts requested
        def initialize(message, provider:, batch_size:)
          @provider = provider
          @batch_size = batch_size
          super("#{provider} embedding response invalid for batch of #{batch_size}: #{message}")
        end
      end

      # Shared response-shape validation for embedding providers. A short
      # or malformed provider response — fewer vectors than requested,
      # duplicate/missing OpenAI response indexes, a NaN/Infinity/nil
      # entry, or a dimension that drifts partway through a batch — would
      # otherwise store nil or mis-paired vectors with no error at all,
      # corrupting the index silently. Every provider's `embed`/
      # `embed_batch` must call {.validate!} before returning.
      module VectorValidation
        module_function

        # @param vectors [Array<Array<Numeric>>] vectors about to be returned/stored,
        #   in whatever order the caller has them (order doesn't matter for these checks)
        # @param expected_count [Integer] number of texts in the request
        # @param provider [String] provider label used in the raised error's message
        # @param indexes [Array<Integer>, nil] raw response `index` values, when the
        #   provider's wire format carries them (OpenAI). Ollama has no index field —
        #   its response order is positional — so callers pass nil there and this
        #   check is skipped.
        # @raise [InvalidEmbeddingResponse] on any violation
        # @return [void]
        def validate!(vectors, expected_count:, provider:, indexes: nil, expected_dimensions: nil)
          fail_with = lambda do |msg|
            raise InvalidEmbeddingResponse.new(msg, provider: provider, batch_size: expected_count)
          end

          unless vectors.size == expected_count
            fail_with.call("expected #{expected_count} vector(s), got #{vectors.size}")
          end

          validate_indexes!(indexes, expected_count, fail_with) if indexes

          validate_vector_shapes!(vectors, fail_with, expected_dimensions)
        end

        # @api private
        def validate_indexes!(indexes, expected_count, fail_with)
          if indexes.any? { |i| !i.is_a?(Integer) }
            fail_with.call("response indexes must all be integers, got #{indexes.inspect}")
          end
          fail_with.call("response indexes are not unique: #{indexes.sort}") if indexes.uniq.size != indexes.size

          expected_indexes = (0...expected_count).to_a
          return if indexes.sort == expected_indexes

          fail_with.call("response indexes #{indexes.sort} do not cover 0..#{expected_count - 1}")
        end
        private_class_method :validate_indexes!

        # @api private
        def validate_vector_shapes!(vectors, fail_with, dimension)
          vectors.each_with_index do |vector, i|
            check_vector_shape!(vector, i, fail_with)
            dimension ||= vector.size
            next if vector.size == dimension

            fail_with.call("vector at position #{i} has dimension #{vector.size}, expected #{dimension}")
          end
        end
        private_class_method :validate_vector_shapes!

        # @api private
        def check_vector_shape!(vector, index, fail_with)
          unless vector.is_a?(Array) && !vector.empty?
            fail_with.call("vector at position #{index} is not a non-empty array (got #{vector.class})")
          end
          return if vector.all? { |n| n.is_a?(Numeric) && n.finite? }

          fail_with.call("vector at position #{index} contains a non-finite or non-numeric value")
        end
        private_class_method :check_vector_shape!
      end

      # Ollama adapter for local embeddings via the Ollama HTTP API.
      #
      # Uses the `/api/embed` endpoint to generate embeddings. Requires a running
      # Ollama instance (default: localhost:11434) with the specified model pulled.
      #
      # @example
      #   provider = Woods::Embedding::Provider::Ollama.new
      #   vector = provider.embed("class User < ApplicationRecord; end")
      #   vectors = provider.embed_batch(["text1", "text2"])
      class Ollama # rubocop:disable Metrics/ClassLength
        include Interface
        include DiscardableClient
        include VectorConfiguration

        DEFAULT_MODEL = 'nomic-embed-text'
        DEFAULT_HOST = 'http://localhost:11434'

        # Ollama enforces the model's native context length on `/api/embed`
        # regardless of the `num_ctx` override — we've validated this
        # against 0.15.x for nomic-embed-text (rejects >2048) and bge-m3
        # (accepts up to 8192, silently truncates above). Advertise the
        # native ceiling so the chunker can size inputs correctly. Models
        # outside this registry fall back to Ollama's conservative 2048
        # default.
        #
        # See `docs/EMBEDDING_MODELS.md` for the tradeoff matrix and
        # instructions for adding a new model here.
        MODEL_CONTEXT_LENGTHS = {
          'nomic-embed-text' => 2048,
          'bge-m3' => 8192,
          'mxbai-embed-large' => 512,
          'snowflake-arctic-embed' => 512,
          'snowflake-arctic-embed2' => 8192,
          # all-minilm: 512 is the model's context length, NOT the 384
          # embedding dimension and NOT the 256 some sources confuse with
          # the dimension. With a 256-token budget the chunker formula
          # produces a negative max_chars and silently drops every chunk.
          'all-minilm' => 512
        }.freeze

        # Fallback when the configured model isn't in the registry.
        FALLBACK_NUM_CTX = 2048

        # Default read timeout for /api/embed. The previous 30s default
        # was too short for batched embed calls on cold models — Ollama
        # has to load the model on first call, and an N-item batch can
        # easily exceed 30s on a CPU-only host. 120s leaves headroom
        # without wedging the whole pipeline on a genuinely dead server.
        DEFAULT_READ_TIMEOUT = 120

        # @param model [String] Ollama model name (default: nomic-embed-text).
        #   Set to `"bge-m3"` or `"snowflake-arctic-embed2"` for an 8192-token
        #   context and skip most chunking for dense Rails units.
        # @param host [String] Ollama server URL (default: http://localhost:11434)
        # @param num_ctx [Integer, nil] Ollama context window in tokens. When
        #   `nil` (the default), the provider picks the model's native
        #   context from `MODEL_CONTEXT_LENGTHS`, falling back to 2048 for
        #   unknown models. Set explicitly only if running a model with a
        #   known-larger native context that isn't in the registry yet.
        # @param dimensions [Integer, nil] Requested output vector size.
        # @param expected_dimensions [Integer, nil] Expected width; never sent to the API.
        # @param read_timeout [Integer] HTTP read timeout in seconds.
        #   Bump this for slow / cold-start hosts or very large batches.
        # @param connection_wait_timeout [Numeric, nil] seconds a caller waits
        #   for another caller's request on the shared connection (default 30)
        def initialize(model: DEFAULT_MODEL, host: DEFAULT_HOST, num_ctx: nil, # rubocop:disable Metrics/ParameterLists
                       dimensions: nil, expected_dimensions: nil, read_timeout: DEFAULT_READ_TIMEOUT,
                       connection_wait_timeout: nil)
          @model = model
          @host = host
          @num_ctx = num_ctx || MODEL_CONTEXT_LENGTHS.fetch(model, FALLBACK_NUM_CTX)
          configure_dimensions(dimensions: dimensions, expected_dimensions: expected_dimensions)
          @read_timeout = read_timeout
          @connection_wait_timeout = validated_connection_wait_timeout(connection_wait_timeout)
          @uri = URI("#{host}/api/embed")
        end

        # Embed a single text string.
        #
        # @param text [String] the text to embed
        # @return [Array<Float>] the embedding vector
        # @raise [Woods::Error] if the API returns an error
        # @raise [ArgumentError] if the text is nil or empty (avoids provider 400)
        def embed(text)
          raise ArgumentError, 'embed(text) requires a non-empty string' if text.nil? || text.to_s.strip.empty?

          response = post_request(build_body(text))
          vectors = Array(response['embeddings'])
          validate_vectors!(vectors, expected_count: 1, provider: 'Ollama')
          vectors.first
        end

        # Embed multiple texts in a single request.
        #
        # @param texts [Array<String>] the texts to embed
        # @return [Array<Array<Float>>] array of embedding vectors
        # @raise [Woods::Error] if the API returns an error
        # @raise [ArgumentError] if the array is empty or any element is nil/empty
        def embed_batch(texts)
          raise ArgumentError, 'embed_batch(texts) requires a non-empty array' if texts.nil? || texts.empty?
          if texts.any? { |t| t.nil? || t.to_s.strip.empty? }
            raise ArgumentError, 'embed_batch(texts) rejects nil/empty entries'
          end

          response = post_request(build_body(texts))
          vectors = Array(response['embeddings'])
          validate_vectors!(vectors, expected_count: texts.size, provider: 'Ollama')
          vectors
        end

        # Return the dimensionality of vectors produced by this model.
        #
        # Determined dynamically by embedding a test string on first call.
        #
        # @return [Integer] number of dimensions
        def dimensions
          configured_dimensions || @observed_dimensions || embed('test').length
        end

        # Pure configuration identity; probes never change request semantics or keys.
        # @return [Array]
        def cache_identity
          [self.class.name, @host, @model, @num_ctx, requested_dimensions, configured_dimensions, 'truncate:false']
        end

        # Pure constructor settings for ResolvedConfig's allowlisted serialization.
        # The snapshot layer checks the endpoint before persisting it.
        def configuration_options
          { model: @model, host: @host, num_ctx: @num_ctx, read_timeout: @read_timeout,
            connection_wait_timeout: @connection_wait_timeout,
            dimensions: requested_dimensions, expected_dimensions: configured_dimensions || @observed_dimensions }
        end

        # Return the model name.
        #
        # @return [String] the Ollama model name
        def model_name
          @model
        end

        # Maximum input length Ollama will accept — tracks the configured
        # context window. Always populated: the constructor resolves
        # `num_ctx` to the model's registry entry or {FALLBACK_NUM_CTX},
        # so this method never returns nil for an Ollama provider.
        #
        # @return [Integer]
        def max_input_tokens
          @num_ctx
        end

        # A model-specific tokenizer is not available locally. This is a sizing
        # estimate; truncate:false makes the server reject an actual overflow.
        def input_budget
          @input_budget ||= InputBudget.new(limit: max_input_tokens, model: @model)
        end

        private

        # Cap interpolated response bodies so misconfigured Ollama responses
        # (e.g. proxied HTML error pages) don't unbounded-leak into logs or
        # re-raised error messages.
        #
        # @param body [String, nil]
        # @return [String]
        def truncate_response_body(body)
          return '' if body.nil?

          s = body.to_s
          s.length > 500 ? "#{s[0, 500]}... [truncated]" : s
        end

        # Request the configured context and explicitly refuse server truncation.
        # Unknown model tokenization remains server-authoritative.
        def build_body(input)
          body = { model: @model, input: input, truncate: false }
          body[:dimensions] = requested_dimensions if requested_dimensions
          body[:options] = { num_ctx: @num_ctx } if @num_ctx
          body
        end

        # Send a POST request to the Ollama API.
        #
        # @param body [Hash] request body
        # @return [Hash] parsed JSON response
        # @raise [Woods::Error] if the API returns a non-success status
        def post_request(body)
          request = Net::HTTP::Post.new(@uri.path, 'Content-Type' => 'application/json')
          request.body = body.to_json
          with_http_client do
            response = http_client.request(request)

            raise request_error(response) unless response.is_a?(Net::HTTPSuccess)

            JSON.parse(response.body)
          rescue Errno::ECONNRESET, Net::OpenTimeout, Net::ReadTimeout, IOError
            # Connection dropped — reset and retry once
            discard_http_client
            begin
              response = http_client.request(request)
            rescue StandardError => retry_error
              raise Woods::Error, "Ollama API error (retry failed): #{retry_error.message}"
            end
            raise request_error(response) unless response.is_a?(Net::HTTPSuccess)

            JSON.parse(response.body)
          end
        end

        # Build a {RequestError} from a non-success Ollama response,
        # attaching the HTTP status and any +Retry-After+ header so the
        # resilience layer can classify the failure and honor the
        # server-requested back-off.
        #
        # @param response [Net::HTTPResponse]
        # @return [RequestError]
        def request_error(response)
          RequestError.new(
            "Ollama API error: #{response.code} #{truncate_response_body(response.body)}",
            http_status: response.code.to_i,
            retry_after: response['Retry-After']
          )
        end

        # Return a reusable, started HTTP client for the Ollama API.
        # Callers hold {#with_http_client}.
        #
        # @return [Net::HTTP]
        def http_client
          owned_http_client do
            http = Net::HTTP.new(@uri.host, @uri.port)
            http.use_ssl = @uri.scheme == 'https'
            http.open_timeout = 10
            http.read_timeout = @read_timeout
            http.keep_alive_timeout = 30
            http.start
            http
          end
        end
      end
    end
  end
end
