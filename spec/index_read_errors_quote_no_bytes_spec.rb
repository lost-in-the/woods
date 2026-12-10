# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'pathname'
require 'tmpdir'
require 'woods'
require 'woods/extractor'
require 'woods/index_artifact'
require 'woods/mcp/bootstrapper'
require 'woods/mcp/index_reader'
require 'woods/mcp/server'
require 'woods/resilience/index_validator'
require 'woods/storage/metadata_store'
require 'woods/tasks'
require 'woods/temporal/json_snapshot_store'

# A JSON parser's message quotes the bytes it stopped at. An index file that
# fails to parse is named by its file and the error's class, never by the
# parser's message, and no Woods error keeps the parser's error as its
# cause, so no byte of an index file reaches a log, stderr, rake's error
# printer or an MCP client.
RSpec.describe 'Index reads that fail to parse' do
  let(:marker) { 'QUOTED-FILE-BYTES' }
  let(:broken) { %({"a": #{marker}}) }
  let(:fixture_dir) { File.expand_path('fixtures/woods', __dir__) }
  let(:logger) { double('Logger').as_null_object }

  around do |example|
    Dir.mktmpdir('woods-parse') do |dir|
      @index = File.join(dir, 'index')
      FileUtils.mkdir_p(@index)
      example.run
    end
  end

  def write(relative, content = broken)
    path = File.join(@index, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def parse_error
    JSON.parse(broken)
  rescue JSON::ParserError => e
    e
  end

  # Every message and cause in the chain, as a client or a log could see it.
  def expect_clean_chain(error)
    chain = []
    while error
      chain << error
      error = error.cause
    end
    expect(chain.map(&:message).join("\n")).not_to include(marker)
    expect(chain.grep(JSON::ParserError).map(&:message)).to all(match(/ does not parse \(JSON::ParserError\)\z/))
  end

  def expect_named_parse_error(name, &block)
    expect(&block).to raise_error(JSON::ParserError, "#{name} does not parse (JSON::ParserError)") { |error|
      expect(error.cause).to be_nil
    }
  end

  it 'uses a payload the running json version quotes back, so every check here can fail' do
    expect { JSON.parse(broken) }.to raise_error(JSON::ParserError, /#{marker}/)
  end

  describe 'IndexFile' do
    it 'parses an index file, naming the file and the class only, with no cause' do
      expect(Woods::IndexFile.parse_json('{"a": 1}', 'manifest.json', expect: Hash)).to eq('a' => 1)
      expect(Woods::IndexFile.parse_json('{"a": 1}', 'manifest.json', expect: Hash, symbolize_names: true)).to eq(a: 1)
      expect_named_parse_error('models/Post.json') { Woods::IndexFile.parse_json(broken, 'models/Post.json', expect: Hash) }
    end

    def encoding_error
      "\xFF".dup.force_encoding(Encoding::BINARY).encode(Encoding::UTF_8)
    rescue EncodingError => e
      e
    end

    it 'summarizes a parse, encoding or system error by its class and keeps none of them as a cause' do
      expect(Woods::IndexFile.failure_summary(encoding_error)).to eq(encoding_error.class.name)
      expect(Woods::IndexFile.failure_summary(parse_error)).to eq('JSON::ParserError')
      expect(Woods::IndexFile.failure_detail(parse_error)).to eq('JSON::ParserError')
      expect(Woods::IndexFile.failure_summary(Errno::EACCES.new('x'))).to eq('Errno::EACCES')
      expect(Woods::IndexFile.failure_detail(Errno::EACCES.new('x'))).to eq('Errno::EACCES')
      expect(Woods::IndexFile.failure_cause(parse_error)).to be_nil
      expect(Woods::IndexFile.failure_cause(encoding_error)).to be_nil
      expect(Woods::IndexFile.failure_cause(Woods::IndexFile::Refused.new(:symlink, 'x'))).to be_nil
      expect(Woods::IndexFile.failure_cause(ArgumentError.new('x'))).to be_a(ArgumentError)
    end
  end

  describe 'the extractor' do
    before do
      stub_const('Rails', double('Rails', root: Pathname.new(File.dirname(@index)), logger: logger))
    end

    let(:extractor) { Woods::Extractor.new(output_dir: @index) }

    it 'names only the previous dependency graph an incremental run cannot parse' do
      write('dependency_graph.json')
      expect_named_parse_error('dependency_graph.json') { extractor.extract_changed(['app/models/post.rb']) }
    end

    it 'names only the unit file a type index rebuild cannot parse' do
      write('models/Post.json')
      expect_named_parse_error('models/Post.json') { extractor.send(:regenerate_type_index, :models) }
    end

    it 'logs only the class for a manifest the snapshot capture cannot parse' do
      write('manifest.json')
      allow(Woods.configuration).to receive(:enable_snapshots).and_return(true)
      extractor.send(:capture_snapshot)
      expect(logger).to have_received(:error)
        .with(a_string_including('Snapshot capture failed (JSON::ParserError)').and(excluding(marker)))
    end
  end

  it 'names only the woods.json an artifact cannot parse' do
    write('woods.json')
    expect_named_parse_error('woods.json') { Woods::IndexArtifact.new(@index).read_config }
  end

  it 'answers a reload whose stores cannot re-read woods.json without the parser message' do
    write('woods.json')
    expect { Woods::MCP::Bootstrapper.reload_stores!(double('Retriever'), index_dir: @index) }
      .to raise_error(JSON::ParserError) { |error| expect_clean_chain(error) }
  end

  it 'names only the file and class for a validator type index or unit file that does not parse' do
    write('models/_index.json')
    validator = Woods::Resilience::IndexValidator.new(index_dir: @index)
    expect_named_parse_error('models/_index.json') { validator.validate }
    write('models/_index.json', JSON.generate([{ 'identifier' => 'Post' }]))
    write('models/Post.json')
    expect_named_parse_error('models/Post.json') { validator.validate }
  end

  it 'names only the file and class for a snapshot it cannot load' do
    store = Woods::Temporal::JsonSnapshotStore.new(dir: @index)
    write('snapshots/abc1234.json')
    expect_named_parse_error('snapshots/abc1234.json') { store.find('abc1234') }
    expect_named_parse_error('snapshots/abc1234.json') { store.diff('abc1234', 'abc1234') }
  end

  it 'names only the store and class for a SQLite row that does not parse' do
    store = Woods::Storage::MetadataStore::SQLite.new(File.join(@index, 'metadata.sqlite3'))
    store.instance_variable_get(:@db)
         .execute('INSERT INTO units (id, type, data, updated_at) VALUES (?, ?, ?, ?)', ['Post', 'model', broken, 'x'])
    name = 'metadata store row'
    expect_named_parse_error(name) { store.find('Post') }
    expect_named_parse_error(name) { store.find_batch(['Post']) }
    expect_named_parse_error(name) { store.find_by_type('model') }
  end

  it 'aborts a rake task on a malformed index file with no parse error in the cause chain' do
    write('manifest.json')
    expect { Woods::Tasks.read_index_json(@index, 'manifest.json', task: 'woods:stats', expect: Hash) }
      .to raise_error(SystemExit) { |error| expect_clean_chain(error) }
      .and output("woods:stats: manifest.json does not parse (JSON::ParserError). #{Woods::Tasks::REMEDY}\n").to_stderr
  end

  describe 'the Index Server' do
    before { FileUtils.cp_r("#{fixture_dir}/.", @index) }

    let(:reloader) { -> { raise parse_error } }
    let(:server) do
      Woods::MCP::Server.build(index_dir: @index, response_format: :json, warmup: false,
                               retriever: double('Retriever'), retriever_reloader: reloader)
    end

    def dispatch(name, arguments)
      JSON.parse(server.handle_json(JSON.generate(jsonrpc: '2.0', id: 1, method: 'tools/call',
                                                  params: { name: name, arguments: arguments })))
    end

    it 'names only the file and class for an index file the reader cannot parse' do
      reader = Woods::MCP::IndexReader.new(@index)
      write('manifest.json')
      expect_named_parse_error('manifest.json') { reader.manifest }
      write('models/_index.json')
      expect_named_parse_error('models/_index.json') { reader.list_units(type: 'model') }
    end

    it 'answers a lookup of a unit file that does not parse without the parser message' do
      write('models/Post_a5554622.json')
      response = dispatch('lookup', identifier: 'Post')
      expect(JSON.generate(response)).not_to include(marker)
      expect(JSON.generate(response)).to include('models/Post_a5554622.json does not parse (JSON::ParserError)')
    end

    it 'answers a reload whose retriever refresh fails on a parse error with the class only' do
      response = dispatch('reload', {})
      expect(JSON.generate(response)).not_to include(marker)
      expect(JSON.parse(response.dig('result', 'content', 0, 'text'))['retriever'])
        .to eq('error' => 'JSON::ParserError')
    end
  end

  # Every JSON.parse in lib, the rake tasks and the executables is the one in
  # IndexFile.parse_json, round-trips Woods' own data, or parses input that
  # is not an index file (listed by file and method, with the reason). A
  # rescue around a raw parse is not enough: a well-formed file of the wrong
  # shape passes it.
  describe 'JSON.parse across lib, the rake tasks and the executables' do
    gem_root = File.expand_path('..', __dir__)
    sources = lambda do
      Dir.chdir(gem_root) { (Dir['lib/**/*.rb'] + Dir['lib/tasks/*.rake'] + Dir['exe/*']).sort }
    end
    not_index_input = {
      'lib/woods/index_file/parse.rb#parse_json' => 'the helper itself',
      'lib/tasks/woods.rake#task:self_analyze' => "the gem checkout's own tmp/woods_self manifest",
      'lib/woods/cache/redis_cache_store.rb#read' => 'a value read from Redis',
      'lib/woods/cache/solid_cache_store.rb#read' => 'a value read from Solid Cache',
      'lib/woods/console/bridge.rb#parse_request' => 'a request line the Console client writes to the bridge',
      'lib/woods/console/connection_manager.rb#send_request' => 'a response line from the Console bridge process',
      'lib/woods/console/dispatch_pipeline.rb#render_response' => 'a round-trip of the Console tool response',
      'lib/woods/embedding/openai.rb#post_request' => 'an HTTP response body from the embedding service',
      'lib/woods/embedding/provider.rb#post_request' => 'an HTTP response body from the embedding service',
      'lib/woods/evaluation/query_set.rb#load' => 'an evaluation query set the operator supplies',
      'lib/woods/notion/client.rb#request' => 'an HTTP response body from Notion',
      'lib/woods/notion/client.rb#raise_api_error' => 'an HTTP error body from Notion',
      'lib/woods/session_tracer/redis_store.rb#read' => 'a value read from Redis',
      'lib/woods/session_tracer/solid_cache_store.rb#record' => 'a value read from Solid Cache',
      'lib/woods/session_tracer/solid_cache_store.rb#read' => 'a value read from Solid Cache',
      'lib/woods/session_tracer/solid_cache_store.rb#read_index' => 'a value read from Solid Cache',
      'lib/woods/storage/pgvector.rb#row_to_result' => 'a metadata column of the PostgreSQL store',
      'lib/woods/storage/qdrant.rb#request' => 'an HTTP response body from the vector store',
      'lib/woods/unblocked/client.rb#parse_response' => 'an HTTP response body from Unblocked',
      'lib/woods/unblocked/client.rb#raise_api_error' => 'an HTTP error body from Unblocked',
      'lib/woods/update_check.rb#read_cache' => 'the per-user update cache under ~/.cache or the tmpdir',
      'lib/woods/update_check.rb#fetch_latest_version' => 'a RubyGems API response'
    }
    uncovered = lambda do
      Dir.chdir(gem_root) do
        sources.call.flat_map do |path|
          UncoveredJsonParse.sites(path, rescues_cover: false)
                            .map { |site| ["#{path}##{site.scope}", "#{path}:#{site.line}"] }
        end
      end
    end

    it 'finds an uncovered parse by method and leaves a covered one and a round trip alone' do
      path = write('sample.rb', <<~RUBY)
        def bare(text)
          JSON.parse(text)
        end
        def covered(text)
          JSON.parse(text)
        rescue JSON::ParserError
          nil
        end
        def round_trip(data)
          JSON.parse(JSON.generate(data))
        end
        task build: :environment do
          JSON.parse(File.read('x'))
        end
      RUBY
      expect(UncoveredJsonParse.sites(path).map(&:to_a)).to eq([[2, 'bare'], [13, 'task:build']])
      expect(UncoveredJsonParse.sites(path, rescues_cover: false).map(&:line)).to eq([2, 5, 13])
    end

    it 'parses every index file through IndexFile.parse_json' do
      expect(uncovered.call.reject { |key, _| not_index_input.key?(key) }.map(&:last)).to eq([])
    end

    it 'lists only methods that still parse input that is not an index file' do
      expect(uncovered.call.map(&:first).uniq & not_index_input.keys).to match_array(not_index_input.keys)
    end
  end

  # A rescue that names a parse or encoding error never uses the error's
  # message, and the catch-all rescues of the modules that read index files
  # report through IndexFile.failure_summary or failure_detail.
  describe 'the message rule across lib' do
    lib = File.expand_path('../lib', __dir__)

    # Methods whose parse errors are about input that is not an index file.
    not_index_methods = {
      'woods/console/bridge.rb#parse_request' => 'a request line the Console client writes to the bridge',
      'woods/evaluation/query_set.rb#load' => 'an evaluation query set the operator supplies'
    }

    catch_all_files = %w[
      woods/embedding/indexer.rb woods/extractor.rb woods/flow_precomputer.rb woods/mcp/bootstrapper.rb
      woods/mcp/server.rb woods/notion/exporter.rb woods/obsidian/vault_exporter.rb woods/unblocked/exporter.rb
    ]

    # Each rescue naming +pattern+ whose body uses the rescued error's
    # message, as "file#method:line".
    message_rescues = lambda do |relative, pattern|
      lines = File.readlines(File.join(lib, relative))
      lines.each_with_index.filter_map do |line, index|
        match = line.match(/^(\s*)rescue\b(.*)=>\s*(\w+)/)
        next unless match && match[2].match?(pattern)

        body = lines[(index + 1)..].take_while { |l| l.strip.empty? || l[/^\s*/].size > match[1].size }
        next unless body.any? { |l| l.match?(/\b#{match[3]}\.(?:full_)?message\b|#\{#{match[3]}\}/) }

        method = lines[0..index].reverse.find { |l| l.match?(/^\s*def\s/) }&.[](/def\s+(?:self\.)?(\w+[?!]?)/, 1)
        "#{relative}##{method}:#{index + 1}"
      end
    end
    relative_files = Dir[File.join(lib, '**/*.rb')].map { |path| path.delete_prefix("#{lib}/") }.sort

    it 'never uses the message of a parse or encoding error outside the methods that read no index' do
      found = relative_files.flat_map { |relative| message_rescues.call(relative, /JSON::ParserError|EncodingError/) }
      expect(found.reject { |site| not_index_methods.key?(site.split(':').first) }).to eq([])
    end

    it 'allowlists only methods that still use a parse error message' do
      used = relative_files.flat_map do |relative|
        message_rescues.call(relative, /JSON::ParserError|EncodingError/).map { |site| site.split(':').first }
      end
      expect(used.uniq & not_index_methods.keys).to match_array(not_index_methods.keys)
    end

    it 'reports catch-all failures of the index readers and writers without the raw message' do
      expect(catch_all_files.flat_map { |relative| message_rescues.call(relative, /StandardError/) }).to eq([])
    end

    index_modules = catch_all_files + %w[
      woods/coordination/pipeline_lock.rb woods/index_artifact.rb woods/mcp/bootstrap_state.rb
      woods/mcp/index_reader.rb woods/operator/pipeline_guard.rb woods/operator/status_reporter.rb
      woods/resilience/index_validator.rb woods/tasks.rb woods/temporal/json_snapshot_store.rb
      woods/unblocked/sync_manifest.rb
    ]

    # Each listed line reads an error whose message Woods wrote itself, or
    # only after ruling out a parse error.
    own_messages = {
      'woods/mcp/server.rb' => "\#{error.message}\", code: :internal_error", # an IOError refusal
      'woods/unblocked/exporter.rb' => "error.message.include?('daily budget exhausted')",
      'woods/temporal/json_snapshot_store.rb' => 'JSON::ParserError) ? error.class.name : error.message'
    }

    # A kept error read as text: its message, its full message or the error
    # interpolated. A rescue variable (`e`) is judged by the rescue scans
    # above, against the classes it rescues.
    error_name = /@?\w*(?:error|failure)\w*|ex|exception/
    kept_error_read = /\b(?:#{error_name}|reason)&?\.(?:full_)?message\b|\.full_message\b|#\{(?:#{error_name})\}/

    it 'never reads the raw message of a kept error in a module that reads index files' do
      found = index_modules.flat_map do |relative|
        File.readlines(File.join(lib, relative)).each_with_index.filter_map do |line, index|
          next if line.lstrip.start_with?('#') || (own_messages[relative] && line.include?(own_messages[relative]))

          "#{relative}:#{index + 1}" if line.match?(kept_error_read)
        end
      end
      expect(found).to eq([])
    end

    # A raise inside a rescue that can catch a parse error keeps that error as
    # its cause unless told otherwise; every one names its cause.
    implicit_causes = lambda do |path|
      lines = File.readlines(path)
      lines.each_index.flat_map do |index|
        match = lines[index].match(/^(\s*)rescue(\s+[^=]*)?(?:=>\s*\w+)?\s*$/)
        classes = match && match[2].to_s
        next [] unless classes && (classes.strip.empty? || classes.match?(/JSON::ParserError|EncodingError|Standard/))

        indent = match[1].size
        body = ((index + 1)...lines.size).take_while { |at| lines[at].strip.empty? || lines[at][/^\s*/].size > indent }
        body.filter_map do |at|
          next unless lines[at].match?(/^\s*raise\b/) && !lines[at].strip.match?(/\Araise(\s+(if|unless)\b.*)?\z/)

          statement = lines[at]
          stop = at
          while stop + 1 < lines.size && (statement.count('(') > statement.count(')') ||
                                          statement.rstrip.end_with?(',', '\\'))
            statement += lines[stop += 1]
          end
          at + 1 unless statement.include?('cause:')
        end
      end
    end

    it 'names the cause of every raise that can follow a parse error in a module that reads index files' do
      found = index_modules.flat_map do |relative|
        implicit_causes.call(File.join(lib, relative)).map { |line| "#{relative}:#{line}" }
      end
      expect(found).to eq([])
    end
  end

  RSpec::Matchers.define_negated_matcher :excluding, :include
end
