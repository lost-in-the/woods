# frozen_string_literal: true

require 'json'
require_relative 'builder'
require_relative 'embedding/indexer'
require_relative 'embedding/text_preparer'
require_relative 'resolved_config'
require_relative 'index_file'

module Woods
  # Small helpers invoked from `lib/tasks/woods.rake`.
  #
  # Keeps rake task bodies to a couple of lines each so the real work lives in
  # plain Ruby that can be unit-tested without Rake's global state.
  module Tasks
    module_function

    # Build an {Embedding::Indexer} wired to the provider and stores described
    # by {Woods.configuration}. Uses {Builder} so `config.embedding_provider`,
    # `config.embedding_options`, and `config.vector_store(_options)` are all
    # honoured — prior to this the rake tasks hardcoded Ollama + InMemory and
    # silently ignored configuration, which was invisible until the provider
    # tried to reach an unreachable default host.
    #
    # The TextPreparer and SemanticChunker are tuned to the selected
    # provider so oversize units are split into chunks that fit the
    # provider's input budget (e.g. Ollama's num_ctx, OpenAI's 8k cap).
    #
    # @return [Embedding::Indexer]
    def build_embed_indexer
      config = Woods.configuration
      builder = Builder.new(config)
      provider = builder.build_embedding_provider

      # Wire the persistence-arc pieces (resolved_config, metadata_store,
      # dump_retention_count) so Indexer#persist_snapshot can write
      # woods.json, dump metadata, and honour the user's retention setting.
      # Without these kwargs, embed writes vectors.bin + latest pointer but
      # never writes woods.json — which breaks the standalone woods-mcp
      # Shape-2 boot path entirely.
      #
      # metadata_store and resolved_config are nil-safe — hosts that don't
      # configure metadata or that pre-date the persistence arc still work.
      Embedding::Indexer.new(
        provider: provider,
        text_preparer: builder.build_text_preparer(provider),
        vector_store: builder.build_vector_store,
        metadata_store: config.metadata_store ? builder.build_metadata_store : nil,
        resolved_config: build_resolved_config(config, provider: provider),
        chunker: builder.build_chunker(provider),
        dump_retention_count: config.dump_retention_count,
        output_dir: ENV.fetch('WOODS_OUTPUT', config.output_dir)
      )
    end

    # Build a ResolvedConfig snapshot from the live Woods::Configuration.
    # Returns nil if the configuration doesn't have enough to produce one
    # (pre-persistence-arc hosts) so the Indexer falls back to the legacy
    # dump-without-woods.json behaviour.
    #
    # Passes the live +provider+ so {ResolvedConfig.from_configuration} can
    # probe +provider.dimensions+ — without this, Ollama snapshots record
    # +dimension: 0+ and every subsequent MCP boot fails a spurious
    # dimension-mismatch check against the real stored vectors.
    def build_resolved_config(config, provider: nil)
      return nil unless config.embedding_provider

      ResolvedConfig.from_configuration(config, provider: provider)
    rescue StandardError
      nil
    end

    # Print an indexer stats hash in the format the rake tasks have historically
    # used. `mode:` only affects the header line.
    #
    # @param stats [Hash]
    # @param mode [Symbol] :full or :incremental
    def print_embed_stats(stats, mode:)
      header = mode == :incremental ? 'Incremental embedding complete!' : 'Embedding complete!'
      puts
      puts header
      puts "  Processed: #{stats[:processed]}"
      puts "  Skipped:   #{stats[:skipped]}"
      puts "  Errors:    #{stats[:errors]}"
    end

    # What a task tells the operator after an index file it could not use.
    REMEDY = 'Run woods:extract again, then retry.'

    # Run a task body, ending the task with one line when a read of the
    # index is refused ({IndexFile::Refused}): the index-relative path and
    # the reason, never a backtrace or the file's bytes. An index file that
    # does not parse or has the wrong shape ({IndexFile.parse_json}) ends it
    # the same way, with the remedy.
    #
    # @param task [String] task name for the message
    # @return [Object] the block's value
    def abort_on_refused_index_file(task)
      yield
    rescue IndexFile::Refused => e
      abort "#{task} refused a file in the index: #{e.message}"
    rescue JSON::ParserError => e
      abort "#{task}: #{IndexFile.client_detail(e)}. #{REMEDY}"
    end

    # What a task says after an unexpected value: the index may be damaged,
    # or the task has a bug that --trace shows.
    UNEXPECTED_VALUE_REMEDY = 'If the index may be damaged, run woods:extract again. ' \
                              'Otherwise rerun with --trace and report it.'

    # Run the body of a task that reads the index, ending it in one line as
    # {.abort_on_refused_index_file} does. A NoMethodError, TypeError or
    # KeyError raised in the body ends it too, naming the class and the
    # first source location in the gem's lib/, never the error's message:
    # before Ruby 3.3 a NoMethodError's message quotes its receiver, which can
    # be a value read from the index. Under --trace the error is raised as it
    # is, so the operator who asks for it sees it whole.
    #
    # @param task [String] task name for the message
    # @return [Object] the block's value
    def reading_index(task, &block)
      abort_on_refused_index_file(task, &block)
    rescue *IndexFile::UNEXPECTED_SHAPE => e
      raise if rake_trace?

      line = "#{task} stopped on an unexpected value while reading the index " \
             "(#{e.class}#{IndexFile.source_location(e)}). #{UNEXPECTED_VALUE_REMEDY}"
      warn line
      # No cause: the error's message is what this line leaves out.
      raise SystemExit.new(1, line), cause: nil
    end

    # @return [Boolean] whether rake runs with --trace
    def rake_trace?
      defined?(Rake.application) && Rake.application.options.trace ? true : false
    end

    # Parse a JSON file in the index for a task, ending the task with one
    # line when the read is refused or the file does not parse. The parser's
    # message is not printed: it quotes the file's bytes.
    #
    # @param output_dir [String, Pathname] the index directory
    # @param relative [String] the file, relative to +output_dir+
    # @param task [String] task name for the message
    # @param expect [Class] the file's top-level shape, Hash or Array
    # @return [Object] the parsed JSON
    def read_index_json(output_dir, relative, task:, expect:)
      abort_on_refused_index_file(task) do
        IndexFile.parse_json(IndexFile.read(output_dir, relative), relative, expect: expect)
      end
    rescue JSON::ParserError => e
      abort "#{task}: #{IndexFile.client_detail(e)}. #{REMEDY}"
    end
  end
end
