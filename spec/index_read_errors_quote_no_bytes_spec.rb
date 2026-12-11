# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'pathname'
require 'stringio'
require 'tmpdir'
require 'woods'
require 'woods/embedding/corpus'
require 'woods/export/typed_reader'
require 'woods/extractor'
require 'woods/flow_precomputer'
require 'woods/index_artifact'
require 'woods/mcp/bootstrap_state'
require 'woods/mcp/bootstrapper'
require 'woods/mcp/index_reader'
require 'woods/mcp/published_lexical_retriever'
require 'woods/mcp/tasks/store'
require 'woods/rake_helpers'
require 'woods/source_inputs/manifest'
require 'woods/source_references/cache'
require 'woods/resilience/index_validator'
require 'woods/temporal/json_snapshot_store'
require 'woods/watch/status'

# A JSON parser's message quotes the bytes it stopped at. An index read that
# fails to parse names the error's class, never its message, and keeps no
# cause, so no byte of an index file reaches a log, a report or stderr.
RSpec.describe 'Index reads that fail to parse' do
  let(:secret) { 'QUOTED-FILE-BYTES' }
  let(:broken) { "{#{secret}" }
  let(:logger) { double('Logger').as_null_object }

  around do |example|
    Dir.mktmpdir('woods-parse') do |dir|
      @index = File.join(dir, 'index')
      FileUtils.mkdir_p(@index)
      example.run
    end
  end

  before { stub_const('Rails', double('Rails', root: Pathname.new(File.dirname(@index)), logger: logger)) }

  def write(relative, content = broken)
    path = File.join(@index, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  def expect_class_only(&block)
    expect(&block).to raise_error(Woods::ExtractionError) { |error|
      expect(error.message).to include('JSON::ParserError')
      expect(error.message).not_to include(secret)
      expect(error.cause).to be_nil
    }
  end

  def extractor_over(payload)
    Woods::Extractor.new(output_dir: @index).tap { |e| e.instance_variable_set(:@payload_dir, Pathname.new(payload)) }
  end

  it 'names only the class for a previous flow index the precomputer cannot parse' do
    write('flows/flow_index.json')
    precomputer = Woods::FlowPrecomputer.new(units: [], graph: Woods::DependencyGraph.new, output_dir: @index)
    expect_class_only { precomputer.send(:previous_flow_index) }
  end

  it 'names only the class for flow and unit files an incremental run cannot parse' do
    write('flows/flow_index.json')
    write('models/Post.json')
    extractor = extractor_over(@index)
    expect_class_only { extractor.send(:previous_flow_index_entries) }
    flow_index = Pathname.new(@index).join('flows/flow_index.json')
    expect_class_only { extractor.send(:parse_flow_index_for_sweep, flow_index) }
    allow(extractor).to receive(:collision_safe_filename).and_return('Post.json')
    expect_class_only { extractor.send(:unit_from_payload, :models, 'Post') }
  end

  it 'logs only the class for a type index the manifest counts cannot parse' do
    write('models/_index.json')
    extractor_over(@index).send(:persisted_index_stats)
    expect(logger).to have_received(:warn).with(a_string_including('JSON::ParserError').and(excluding(secret)))
  end

  it 'reports only the class for an artifact the validator cannot parse' do
    path = write('flows/flow_index.json')
    validator = Woods::Resilience::IndexValidator.new(index_dir: @index)
    errors = []
    validator.send(:parse_artifact, path, 'flows/flow_index.json', errors)
    expect(errors).to eq(['flows/flow_index.json: invalid JSON (JSON::ParserError)'])
  end

  it 'warns only the class for a snapshot it cannot parse' do
    store = Woods::Temporal::JsonSnapshotStore.new(dir: @index)
    path = write('snapshots/abc123.json')
    expect { expect(store.send(:read_snapshot, path)).to be_nil }
      .to output(/Skipping corrupt snapshot abc123\.json: JSON::ParserError\n\z/).to_stderr
  end

  it 'reports only the class for a watch status file it cannot parse' do
    write(Woods::Watch::Status::FILENAME)
    expect(Woods::Watch::Status.new(output_dir: @index).read)
      .to eq('state' => 'stopped', 'reason' => 'unreadable status file: JSON::ParserError')
  end

  def parse_error
    JSON.parse(broken)
  rescue JSON::ParserError => e
    e
  end

  it 'logs only the index-relative name and class for a unit file a package or git rewrite cannot parse' do
    path = write('models/Post.json')
    extractor = extractor_over(@index)
    allow(extractor).to receive(:collision_safe_filename).and_return('Post.json')
    extractor.send(:reannotate_unit_file, path, 'models')
    extractor.send(:rewrite_unit_json_of_type, 'Post', :model, Set.new, refresh_dependents: false, git_data: nil)
    named = a_string_including('models/Post.json: JSON::ParserError').and(excluding(secret)).and(excluding(@index))
    expect(logger).to have_received(:warn).with(named).twice
  end

  it 'names only the class when embedding input does not parse' do
    write(Woods::Generation::FILENAME)
    expect { Woods::Embedding::Corpus.new(@index).load }
      .to raise_error(Woods::Embedding::Corpus::Incomplete) { |error|
        expect(error.message).to include('JSON::ParserError').and(excluding(secret))
        expect(error.cause).to be_nil
      }
  end

  it 'reports only the index-relative name and class for unit files and indexes the validator cannot parse' do
    path = write('models/Post.json')
    validator = Woods::Resilience::IndexValidator.new(index_dir: @index)
    errors = []
    validator.send(:validate_unit_file, path, :model, Hash.new { |h, k| h[k] = [] }, errors)
    expect(errors).to eq(['models/Post.json: invalid JSON (JSON::ParserError)'])
    allow(validator).to receive(:payload_type_dirs).and_raise(parse_error)
    expect(validator.validate.errors.last).to eq('Cannot read published index: JSON::ParserError')
  end

  it 'names only the class when an export reads a unit or an index that does not parse' do
    reader = double('IndexReader')
    allow(reader).to receive(:find_unit).and_raise(parse_error)
    allow(reader).to receive(:each_unit).and_raise(parse_error)
    typed = Woods::Export::TypedReader.new(reader)
    expect_class_only { typed.find('Post', 'model') }
    expect_class_only { typed.all }
  end

  it 'still shows the refusal text when a type index or snapshot is a link' do
    outside = File.join(File.dirname(@index), 'outside.json')
    File.write(outside, '[]')
    FileUtils.mkdir_p(File.join(@index, 'models'))
    File.symlink(outside, File.join(@index, 'models', '_index.json'))
    extractor_over(@index).send(:persisted_index_stats)
    expect(logger).to have_received(:warn).with(a_string_including('symlink below the index root: models/_index.json'))
    store = Woods::Temporal::JsonSnapshotStore.new(dir: @index)
    File.symlink(outside, File.join(@index, 'snapshots', 'abc123.json'))
    expect { store.send(:read_snapshot, File.join(@index, 'snapshots', 'abc123.json')) }
      .to output(/Skipping unreadable snapshot abc123\.json: symlink below the index root/).to_stderr
  end

  it 'reports only the class in woods_status for a store that failed to hydrate on a parse error' do
    state = Woods::MCP::BootstrapState.new
    state.record_hydration_failure(:graph, parse_error)
    state.record_hydration_failure(:vector, Woods::IndexFile::Refused.new(:symlink, 'dumps'))
    expect(state.to_h[:hydration_failures])
      .to eq(graph: 'JSON::ParserError', vector: 'Woods::IndexFile::Refused: symlink below the index root: dumps')
  end

  it 'keeps no parse error as the cause of a refused task record, source manifest or reference cache' do
    store = Woods::MCP::Tasks::Store.new(@index)
    task = store.create!(tool: 'pipeline_extract')
    File.write(Dir[File.join(@index, 'tasks', '*.json')].first, broken)
    expect { store.get(task.id) }.to raise_error(Woods::MCP::Tasks::Store::CorruptRecordError) { |error|
      expect(error.cause).to be_nil
    }
    expect { Woods::SourceInputs::Manifest.parse(broken) }
      .to raise_error(Woods::SourceInputs::Manifest::Invalid) { |error| expect(error.cause).to be_nil }
    path = write('source_references.json')
    expect { Woods::SourceReferences::Cache.read(path) }
      .to raise_error(Woods::SourceReferences::Cache::Invalid) { |error| expect(error.cause).to be_nil }
  end

  it 'summarizes a parse or system error by its class and keeps neither as a cause' do
    expect(Woods::IndexFile.failure_summary(parse_error)).to eq('JSON::ParserError')
    expect(Woods::IndexFile.failure_summary(Errno::EACCES.new('x'))).to eq('Errno::EACCES')
    expect(Woods::IndexFile.failure_cause(parse_error)).to be_nil
    expect(Woods::IndexFile.failure_cause(Woods::IndexFile::Refused.new(:symlink, 'x'))).to be_nil
    expect(Woods::IndexFile.failure_cause(Errno::EACCES.new('x'))).to be_nil
    expect(Woods::IndexFile.failure_cause(IOError.new('x'))).to be_a(IOError)
  end

  # A static rule over lib: a rescue that names a parse or encoding error
  # never uses the error's message, and the catch-all rescues of the index
  # readers and writers report through IndexFile.failure_summary/detail.
  describe 'the message rule across lib' do
    lib = File.expand_path('../lib', __dir__)

    # Files whose parse errors are about input that is not an index file.
    not_index_files = {
      'woods/agent_configuration/document.rb' => 'the client MCP configuration the operator edits',
      'woods/evaluation/ablation_task_set.rb' => 'an evaluation task set the operator supplies',
      'woods/evaluation/query_set.rb' => 'an evaluation query set the operator supplies',
      'woods/release/preflight.rb' => 'a GitHub API response read by the release checks',
      'woods/storage/qdrant.rb' => 'an HTTP response body from the vector store'
    }

    catch_all_files = %w[
      woods/coordination/lock_heartbeat.rb woods/embedding/indexer.rb woods/extractor.rb
      woods/flow_precomputer.rb woods/mcp/bootstrapper.rb woods/mcp/published_lexical_retriever.rb
      woods/mcp/server.rb woods/obsidian/vault_exporter.rb woods/retriever.rb
      woods/temporal/json_snapshot_store.rb woods/watch/daemon.rb
    ]

    # Line numbers of each rescue naming +pattern+ whose body uses the
    # rescued error's message.
    message_rescues = lambda do |path, pattern|
      lines = File.readlines(path)
      lines.each_with_index.filter_map do |line, index|
        match = line.match(/^(\s*)rescue\b(.*)=>\s*(\w+)/)
        next unless match && match[2].match?(pattern)

        body = lines[(index + 1)..].take_while { |l| l.strip.empty? || l[/^\s*/].size > match[1].size }
        index + 1 if body.any? { |l| l.match?(/\b#{match[3]}\.(?:full_)?message\b|#\{#{match[3]}\}/) }
      end
    end

    it 'never uses the message of a parse or encoding error outside the files that read no index' do
      found = Dir[File.join(lib, '**/*.rb')].flat_map do |path|
        relative = path.delete_prefix("#{lib}/")
        next [] if not_index_files.key?(relative)

        message_rescues.call(path, /JSON::ParserError|EncodingError/).map { |line| "#{relative}:#{line}" }
      end
      expect(found).to eq([])
    end

    it 'allowlists only files that still use a parse error message' do
      used = not_index_files.keys.select do |relative|
        message_rescues.call(File.join(lib, relative), /JSON::ParserError|EncodingError/).any?
      end
      expect(used).to eq(not_index_files.keys)
    end

    it 'reports catch-all failures of the index readers and writers without the raw message' do
      found = catch_all_files.flat_map do |relative|
        message_rescues.call(File.join(lib, relative), /StandardError/).map { |line| "#{relative}:#{line}" }
      end
      expect(found).to eq([])
    end

    index_modules = catch_all_files + %w[
      woods/coordination/pipeline_lock.rb woods/embedding/corpus.rb woods/generation.rb woods/index_artifact.rb
      woods/mcp/bootstrap_state.rb woods/mcp/index_reader.rb woods/payload_store.rb woods/rake_helpers.rb
      woods/resilience/index_validator.rb woods/watch/status.rb woods/source_references/extraction.rb
    ]

    # Each listed line reads an error whose message Woods wrote itself.
    own_messages = {
      'woods/embedding/indexer.rb' => 'error.message[/vector at position',
      'woods/extractor.rb' => '@publication_error.message',
      'woods/rake_helpers.rb' => 'failure}',
      'woods/watch/daemon.rb' => '@reload_error}'
    }

    # A kept error read as text: its message, its full message or the error
    # interpolated. A rescue variable (`e`, `err`) is judged by the rescue
    # scans above, against the classes it rescues.
    error_name = /@?\w*(?:error|failure)\w*|ex|exception/
    kept_error_read = /\b(?:#{error_name})&?\.(?:full_)?message\b|\.full_message\b|#\{(?:#{error_name})\}/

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
        parse_capable = /JSON::ParserError|EncodingError|StandardError|IOError/
        next [] unless classes && (classes.strip.empty? || classes.match?(parse_capable))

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

  it 'uses a payload the running json version quotes back, so every check here can fail' do
    expect { JSON.parse(broken) }.to raise_error(JSON::ParserError, /#{secret}/)
  end

  # Every message and cause in the chain, as a client or a log could see it.
  def expect_clean_chain(error)
    chain = []
    while error
      chain << error
      error = error.cause
    end
    expect(chain.map(&:message).join("\n")).not_to include(secret)
    expect(chain.grep(JSON::ParserError)).to eq([])
  end

  it 'keeps no parse error in the cause of a lexical index that cannot load or reload' do
    allow(Woods::MCP::PublishedLexicalRetriever).to receive(:new).and_raise(parse_error)
    expect { Woods::MCP::Bootstrapper.send(:build_lexical_retriever, @index) }
      .to raise_error(Woods::MCP::BootstrapError) { |error| expect_clean_chain(error) }
    reader = instance_double(Woods::MCP::IndexReader, loaded_generation: 3)
    expect { Woods::MCP::Bootstrapper.send(:reload_lexical_stores!, nil, @index, reader, nil, nil) }
      .to raise_error(Woods::MCP::ReloadDegraded) { |error|
        expect_clean_chain(error)
        expect(error.cause_error).to be_nil
      }
  end

  it 'keeps no parse error in the cause of a flow document that cannot be written' do
    precomputer = Woods::FlowPrecomputer.new(units: [], graph: Woods::DependencyGraph.new, output_dir: @index)
    assembler = double('FlowAssembler')
    allow(assembler).to receive(:assemble).and_raise(parse_error)
    expect { precomputer.send(:assemble_and_write, assembler, 'PostsController#index', 'PostsController', 'index') }
      .to raise_error(Woods::ExtractionError) { |error| expect_clean_chain(error) }
  end

  it 'parses an index file through IndexFile.parse_json, naming the file and the class only, with no cause' do
    expect { Woods::IndexFile.parse_json(broken, 'models/Post.json') }
      .to raise_error(JSON::ParserError, 'models/Post.json does not parse (JSON::ParserError)') { |error|
        expect(error.cause).to be_nil
      }
    write('manifest.json')
    expect { Woods::MCP::IndexReader.new(@index).send(:parse_json, 'manifest.json') }
      .to raise_error(JSON::ParserError, 'manifest.json does not parse (JSON::ParserError)')
    extractor = extractor_over(@index)
    write(File.join('models', extractor.send(:collision_safe_filename, 'Post')))
    expect { extractor.send(:source_reference_caller_record, :model, 'Post') }
      .to raise_error(JSON::ParserError, %r{\Amodels/Post_\h+\.json does not parse \(JSON::ParserError\)\z})
  end

  # Every JSON.parse in lib, the rake tasks and the executables parses an
  # index file through IndexFile.parse_json, is covered by a rescue in its
  # own method, round-trips Woods' own data, or parses input that is not an
  # index file. Each exception is one method (or rake task) of one file.
  describe 'JSON.parse across lib' do
    lib_root = File.expand_path('..', __dir__)
    not_index_input = {
      'lib/woods/console/dispatch_pipeline.rb#send_to_bridge' => 'a console bridge response',
      'lib/woods/embedding/openai.rb#post_request' => 'an HTTP response body from the embedding service',
      'lib/woods/embedding/provider.rb#post_request' => 'an HTTP response body from the embedding service',
      'lib/woods/notion/client.rb#request' => 'an HTTP response body from Notion',
      'lib/woods/hooks/refresh.rb#initialize' => 'a batch the hook passes in its environment',
      'lib/woods/hooks/context_cli.rb#emit' => 'the hook event the client writes to stdin',
      "lib/woods/watch/guardian.rb##{UncoveredJsonParse::OUTSIDE}" => 'the configuration its owner writes to a pipe',
      'lib/woods/evaluation/baseline.rb#load' => 'an operator-supplied evaluation baseline',
      'lib/woods/release_v2/surface_inventory.rb#verify!' => 'the inventory checked into the gem',
      'lib/woods/source_inputs/handoff.rb#private_data' => 'a private 0600 handoff file its parent process wrote',
      'lib/woods/storage/pgvector.rb#row_to_result' => 'a column on the PostgreSQL server, not a file in the index'
    }
    sites_in = lambda do |path|
      UncoveredJsonParse.sites(path).map { |line, method| ["#{path}##{method}", line] }
    end
    scanned = lambda do
      scripts = Dir['exe/*'].select { |path| File.file?(path) && File.foreach(path).first.to_s.match?(/ruby/) }
      Dir['lib/**/*.rb'] + Dir['lib/tasks/*.rake'] + scripts
    end

    it 'anchors a parse in a rake task on the task' do
      path = write('sample.rake', "task :one do\n  JSON.parse(ENV['X'])\nend\n")
      expect(UncoveredJsonParse.sites(path)).to eq([[2, 'task one']])
    end

    it 'finds an uncovered parse and leaves a covered one and a round trip alone' do
      path = write('sample.rb', <<~RUBY)
        def bare(text) = JSON.parse(text)
        def covered(text)
          JSON.parse(text)
        rescue JSON::ParserError
          nil
        end
        def round_trip(data) = JSON.parse(JSON.generate(data))
      RUBY
      expect(UncoveredJsonParse.lines(path)).to eq([1])
    end

    it 'parses every index file through IndexFile.parse_json or under a rescue' do
      found = Dir.chdir(lib_root) { scanned.call.flat_map { |path| sites_in.call(path) } }
      expect(found.reject { |entry, _| not_index_input.key?(entry) }.map { |entry, line| "#{entry}:#{line}" }).to eq([])
    end

    it 'lists only methods that still parse input that is not an index file' do
      used = Dir.chdir(lib_root) { scanned.call.flat_map { |path| sites_in.call(path) }.map(&:first) }
      expect(not_index_input.keys - used).to eq([])
    end

    # A caller that indexes or iterates a parsed index file states its shape,
    # so a well-formed file of another shape is refused before a method is
    # called on it.
    checks_its_own_shape = {
      'lib/woods/embedding/corpus.rb#legacy_units' => 'keeps only objects that carry a type and an identifier',
      'lib/woods/flow_assembler.rb#read_unit' => 'raises unless it is the requested unit object',
      'lib/woods/generation.rb#current' => 'raises TypeError unless it is an object',
      'lib/woods/resilience/index_validator.rb#parse_artifact' => 'its callers check the shape and name what they need'
    }
    it 'states the shape of every parsed index file a caller indexes or iterates' do
      found = Dir.chdir(lib_root) do
        scanned.call.flat_map { |path| UnstatedShape.sites(path).map { |_line, method| "#{path}##{method}" } }
      end
      expect(found - checks_its_own_shape.keys).to eq([])
      expect(checks_its_own_shape.keys - found).to eq([])
    end

    # A rescue around JSON.parse does not cover a well-formed file of the
    # wrong shape: the error comes from the first method called on it. So a
    # raw JSON.parse, covered or not, either reads input that is not an
    # index-side file or checks the parsed value's shape before any method
    # call. Every other read goes through IndexFile.parse_json with `expect:`.
    not_index_side = 'not an index-side file: '
    checks_shape_first = 'checks the shape before any method call: '
    raw_parses = {
      'lib/woods/agent_configuration/document.rb#json' => "#{not_index_side}an agent configuration file",
      'lib/woods/agent_configuration/preflight.rb#call' => "#{not_index_side}the output of a command it runs",
      'lib/woods/cache/redis_cache_store.rb#read' => "#{not_index_side}a Redis cache value",
      'lib/woods/cache/solid_cache_store.rb#read' => "#{not_index_side}a Solid Cache value",
      'lib/woods/console/dispatch_pipeline.rb#send_to_bridge' => "#{not_index_side}a console bridge response",
      'lib/woods/embedding/indexer.rb#load_checkpoint' => "#{checks_shape_first}checkpoint_hashes",
      'lib/woods/embedding/openai.rb#post_request' => "#{not_index_side}an HTTP response body",
      'lib/woods/embedding/provider.rb#post_request' => "#{not_index_side}an HTTP response body",
      'lib/woods/evaluation/ablation_agent_payload.rb#parse' => "#{not_index_side}a line an evaluated agent printed",
      'lib/woods/evaluation/ablation_task_set.rb#load' => "#{not_index_side}an operator-supplied task set",
      'lib/woods/evaluation/baseline.rb#load' => "#{not_index_side}an operator-supplied baseline",
      'lib/woods/evaluation/query_set.rb#load' => "#{not_index_side}an operator-supplied query set",
      'lib/woods/generation.rb#current!' => "#{checks_shape_first}valid_marker_data?",
      'lib/woods/hooks/context_cli.rb#emit' => "#{not_index_side}the hook event the client writes to stdin",
      'lib/woods/hooks/context_state.rb#read_state' => "#{checks_shape_first}valid_state?",
      'lib/woods/hooks/refresh.rb#initialize' => "#{not_index_side}a batch the hook passes in its environment",
      'lib/woods/index_file.rb#parse_json_text' => 'the helper itself',
      'lib/woods/mcp/server.rb#text_response' => "#{not_index_side}a tool's own JSON answer",
      'lib/woods/mcp/tasks/store.rb#read' => "#{checks_shape_first}valid_record?",
      'lib/woods/notion/client.rb#request' => "#{not_index_side}an HTTP response body",
      'lib/woods/notion/client.rb#raise_ambiguous_response_error' => "#{not_index_side}an HTTP response body",
      'lib/woods/notion/client.rb#raise_api_error' => "#{not_index_side}an HTTP response body",
      'lib/woods/notion/sync_manifest.rb#load' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/obsidian/destination_plan.rb#read_receipt' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/operator/pipeline_guard.rb#parse_state' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/operator/pipeline_guard.rb#state_file_status' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/release/preflight.rb#check_environment_protection' => "#{not_index_side}the GitHub CLI's output",
      'lib/woods/release_v2/surface_inventory.rb#verify!' => "#{not_index_side}the inventory checked into the gem",
      'lib/woods/resilience/index_validator.rb#validate_unit_file' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/session_tracer/redis_store.rb#read' => "#{not_index_side}a Redis value",
      'lib/woods/session_tracer/solid_cache_store.rb#parse_record' => "#{not_index_side}a Solid Cache value",
      'lib/woods/session_tracer/solid_cache_store.rb#payload_sequence' => "#{not_index_side}a Solid Cache value",
      'lib/woods/session_tracer/solid_cache_store.rb#payload_token' => "#{not_index_side}a Solid Cache value",
      'lib/woods/session_tracer/solid_cache_store.rb#parse_membership' => "#{not_index_side}a Solid Cache value",
      'lib/woods/source_inputs/handoff.rb#validate_output!' => "#{not_index_side}a handoff token",
      'lib/woods/source_inputs/handoff.rb#read' => "#{not_index_side}a handoff token",
      'lib/woods/source_inputs/handoff.rb#private_data' => "#{not_index_side}a private 0600 handoff file",
      'lib/woods/source_inputs/handoff.rb#unavailable_evidence' => "#{not_index_side}an environment variable",
      'lib/woods/source_inputs/handoff.rb#extra_roots' => "#{not_index_side}a handoff token",
      'lib/woods/source_inputs/manifest.rb#parse' => "#{not_index_side}the handoff's source manifest",
      'lib/woods/source_inputs/status.rb#transport_options' => "#{not_index_side}options passed on the command line",
      'lib/woods/source_references/cache.rb#read' => "#{checks_shape_first}validate! (parsed with object_class:)",
      'lib/woods/storage/pgvector.rb#row_to_result' => "#{not_index_side}a PostgreSQL column",
      'lib/woods/storage/qdrant.rb#parse_response' => "#{not_index_side}an HTTP response body",
      'lib/woods/storage_identity.rb#parts' => "#{not_index_side}a storage key Woods encoded",
      'lib/woods/temporal/json_snapshot_store.rb#read_snapshot' => "#{checks_shape_first}validate_snapshot_shape!",
      'lib/woods/unblocked/client.rb#raise_ambiguous_response_error' => "#{not_index_side}an HTTP response body",
      'lib/woods/unblocked/client.rb#parse_response' => "#{not_index_side}an HTTP response body",
      'lib/woods/unblocked/client.rb#raise_api_error' => "#{not_index_side}an HTTP response body",
      'lib/woods/unblocked/sync_manifest.rb#load' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/update_check.rb#read_cache' => "#{not_index_side}a cache in the user's home directory",
      'lib/woods/update_check.rb#fetch_latest_version' => "#{not_index_side}an HTTP response body",
      'lib/woods/watch/claim_lease.rb#validate_claim' => "#{checks_shape_first}valid_record?",
      'lib/woods/watch/daemon.rb#restore_pending' => "#{checks_shape_first}is_a?(Array)",
      'lib/woods/watch/daemon.rb#own_claim?' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/watch/event_stream.rb#remember_child' => "#{not_index_side}a line from the child's pipe",
      "lib/woods/watch/guardian.rb##{UncoveredJsonParse::OUTSIDE}" => "#{not_index_side}its owner's pipe",
      'lib/woods/watch/lifecycle.rb#accept' => "#{not_index_side}a line from a private descriptor",
      'lib/woods/watch/supervision_records.rb#read_record' => "#{checks_shape_first}valid_record?"
    }

    it 'finds a raw parse whether or not a rescue covers it' do
      path = write('raw.rb', "def covered(text)\n  JSON.parse(text)\nrescue JSON::ParserError\n  nil\nend\n" \
                             "def round_trip(data) = JSON.parse(JSON.generate(data))\n")
      expect(RawJsonParse.sites(path)).to eq([[2, 'covered']])
    end

    it 'parses an index-side file only through IndexFile.parse_json' do
      found = Dir.chdir(lib_root) do
        scanned.call.flat_map { |path| RawJsonParse.sites(path).map { |_line, method| "#{path}##{method}" } }
      end
      expect(found.uniq - raw_parses.keys).to eq([])
      expect(raw_parses.keys - found).to eq([])
    end
  end

  # metadata.sqlite3 and woods.sqlite3 live in the index directory: a row
  # that does not parse is named by the store and the class only.
  def expect_no_secret(&block)
    expect(&block).to raise_error(JSON::ParserError) { |error|
      messages = []
      while error
        messages << error.message
        error = error.cause
      end
      expect(messages.join("\n")).not_to include(secret)
    }
  end

  it 'names no bytes of a malformed metadata row, read singly, in a batch or by type' do
    require 'woods/storage/metadata_store'
    store = Woods::Storage::MetadataStore::SQLite.new(database: File.join(@index, 'metadata.sqlite3'))
    store.store('Post', { 'type' => 'model', 'identifier' => 'Post' })
    store.instance_variable_get(:@db).execute('UPDATE units SET data = ? WHERE id = ?', [broken, 'Post'])
    expect_no_secret { store.find('Post') }
    expect_no_secret { store.find_batch(['Post']) }
    expect_no_secret { store.find_by_type('model') }
  end

  it 'names no bytes of a malformed snapshot row that capturing the next snapshot reads' do
    require 'sqlite3'
    require 'woods/db/migrator'
    require 'woods/temporal/snapshot_store'
    db = SQLite3::Database.new(File.join(@index, 'woods.sqlite3'))
    db.results_as_hash = true
    Woods::Db::Migrator.new(connection: db).migrate!
    store = Woods::Temporal::SnapshotStore.new(connection: db)
    manifest = { 'git_sha' => 'aaa1111', 'git_branch' => 'main', 'extracted_at' => '2026-01-01T10:00:00Z',
                 'total_units' => 1, 'counts' => { 'models' => 1 } }
    unit = { identifier: 'Post', type: 'model', source_hash: 'h', metadata_hash: 'm', dependencies_hash: 'd' }
    store.capture(manifest, [unit])
    db.execute('UPDATE woods_snapshots SET unit_counts = ? WHERE git_sha = ?', [broken, 'aaa1111'])
    next_manifest = manifest.merge('git_sha' => 'bbb2222', 'extracted_at' => '2026-01-02T10:00:00Z')
    expect_no_secret { store.capture(next_manifest, [unit]) }
  end

  it 'aborts a task on a malformed index file naming the file and class only' do
    expect { Woods::RakeHelpers.woods_parse_index_json(broken, 'woods:stats', 'manifest.json', expect: Hash) }
      .to raise_error(SystemExit).and output(<<~TEXT).to_stderr
        woods:stats could not parse manifest.json in the index (JSON::ParserError). Run woods:extract again, then retry.
      TEXT
    parsed = Woods::RakeHelpers.woods_parse_index_json('{"a": 1}', 'woods:stats', 'manifest.json', expect: Hash)
    expect(parsed).to eq('a' => 1)
  end

  it 'refuses a malformed woods.json as a configuration error naming the class only, with no cause' do
    write('woods.json')
    expect { Woods::IndexArtifact.new(@index).read_config }
      .to raise_error(Woods::ConfigurationError,
                      'woods.json does not parse as a JSON object (JSON::ParserError); run woods:embed again') { |error|
        expect(error.cause).to be_nil
      }
  end

  describe 'index files of the wrong top-level shape' do
    {
      'a string' => %("QUOTED-FILE-BYTES"),
      'an array' => %(["QUOTED-FILE-BYTES"]),
      'a number' => '12345',
      'null' => 'null'
    }.each do |shape, text|
      it "refuses #{shape} where an object is needed, naming the file and the class only" do
        expect { Woods::IndexFile.parse_json(text, 'manifest.json', expect: Hash) }
          .to raise_error(JSON::ParserError, 'manifest.json is not a JSON object (JSON::ParserError)') { |e|
            expect(e.cause).to be_nil
          }
      end
    end

    it 'refuses an object where an array is needed' do
      expect { Woods::IndexFile.parse_json(%({"#{secret}": 1}), 'models/_index.json', expect: Array) }
        .to raise_error(JSON::ParserError, 'models/_index.json is not a JSON array (JSON::ParserError)')
    end

    def expect_named_shape_error(name, &block)
      expect(&block).to raise_error(StandardError) { |error|
        messages = []
        while error
          messages << error.message
          error = error.cause
        end
        expect(messages.join("\n")).not_to include(secret)
        expect(messages.join("\n")).to match(/#{Regexp.escape(name)} is not a JSON (object|array)|JSON::ParserError/)
      }
    end

    it 'refuses a woods.json, manifest, graph and type index of the wrong shape at boot and on reload' do
      write('woods.json', %(["#{secret}"]))
      expect_named_shape_error('woods.json') { Woods::IndexArtifact.new(@index).read_config }
      write('manifest.json', '{}')
      reader = Woods::MCP::IndexReader.new(@index)
      write('manifest.json', %("#{secret}"))
      expect_named_shape_error('manifest.json') { reader.send(:parse_json, 'manifest.json') }
      write('dependency_graph.json', %(["#{secret}"]))
      expect_named_shape_error('dependency_graph.json') { reader.send(:parse_json, 'dependency_graph.json') }
      write('models/_index.json', %({"#{secret}": 1}))
      expect_named_shape_error('models/_index.json') { reader.send(:read_index, 'models') }
    end

    it 'refuses a graph the validator reads of the wrong shape' do
      write('dependency_graph.json', %("#{secret}"))
      errors = []
      Woods::Resilience::IndexValidator.new(index_dir: @index).send(:validate_dependency_graph, @index, errors)
      expect(errors).to eq(['dependency_graph.json: invalid JSON'])
    end

    it 'aborts a task on an index file of the wrong shape as on a malformed one' do
      wrong_shape = %(["#{secret}"])
      expect { Woods::RakeHelpers.woods_parse_index_json(wrong_shape, 'woods:stats', 'manifest.json', expect: Hash) }
        .to raise_error(SystemExit).and output(<<~TEXT).to_stderr
          woods:stats could not parse manifest.json in the index (JSON::ParserError). Run woods:extract again, then retry.
        TEXT
    end

    it 'names only the class of a NoMethodError, whose message can name the receiver' do
      error = begin
        secret.fetch
      rescue NoMethodError => e
        e
      end
      expect(Woods::IndexFile.failure_detail(error)).to eq('NoMethodError')
      expect(Woods::IndexFile.failure_summary(error)).to eq('NoMethodError')
    end
  end

  # A value read from woods.json or a sync manifest is never echoed into a
  # message: the message names the field and what Woods accepts.
  describe 'values read from index-side files' do
    it 'never echoes an unknown setting or a parsed field in a message' do
      root = File.expand_path('..', __dir__)
      # Host configuration and client input, never a file in the index.
      not_index_values = {
        'lib/woods/builder.rb' => ["Unknown preset: \#{name}", "Unknown cache_store: \#{@config"],
        'lib/woods/console/model_validator.rb' => ["Unknown model: \#{model_name}"],
        'lib/woods/mcp/tool_response_renderer.rb' => ["Unknown format: \#{format"], # a client's response_format
        'lib/woods/evaluation/ablation_task_set.rb' => ["task['id'].inspect"] # an operator-supplied task set
      }
      echoes = /Unknown\ [a-z_]+:\ \#\{ |
                \#\{(?:parsed|data|manifest|marker|stored)\[[^\]]+\](?:\.inspect)?(?:\ \|\|\ [^}]+)?\} |
                \[['"][a-z_]+['"]\]\.inspect/x
      # The pattern can fail: each form it stands for is caught.
      [%(raise "Unknown vector_store: \#{value}"), %(discard("version \#{parsed['version'].inspect}")),
       %(raise "got \#{header['magic'].inspect}")].each { |line| expect(line).to match(echoes) }
      found = Dir.chdir(root) do
        (Dir['lib/**/*.rb'] + Dir['lib/tasks/*.rake']).flat_map do |path|
          File.readlines(path).each_with_index.filter_map do |line, index|
            next unless line.match?(echoes) && line.match?(/raise|warn|discard|logger|error|reason/)
            next if Array(not_index_values[path]).any? { |fragment| line.include?(fragment) }

            "#{path}:#{index + 1}"
          end
        end
      end
      expect(found).to eq([])
    end

    it 'names the field, not the value, for an unknown store or provider in woods.json' do
      require 'woods/builder'
      config = Woods::Configuration.new
      config.vector_store = secret.to_sym
      config.graph_store = secret.to_sym
      builder = Woods::Builder.new(config)
      expect { builder.build_vector_store }
        .to raise_error(ArgumentError) { |e| expect(e.message).not_to include(secret) }
      expect { builder.build_graph_store }
        .to raise_error(ArgumentError) { |e| expect(e.message).not_to include(secret) }
      config.embedding_provider = secret.to_sym
      expect { builder.build_embedding_provider }
        .to raise_error(ArgumentError) { |e| expect(e.message).not_to include(secret) }
    end

    it 'names the field, not the value, when a sync manifest or one of its scopes is discarded' do
      require 'woods/unblocked/sync_manifest'
      require 'woods/notion/sync_manifest'
      path = write('unblocked_sync_manifest.json',
                   JSON.generate('version' => secret, 'collection_id' => secret, 'scopes' => {}))
      expect { Woods::Unblocked::SyncManifest.new(path: path, collection_id: 'c1').empty? }
        .not_to output(/#{secret}/o).to_stderr
      path = write('notion_sync_manifest.json', JSON.generate('version' => secret))
      expect { Woods::Notion::SyncManifest.new(path: path, database_ids: {}).empty? }
        .not_to output(/#{secret}/o).to_stderr
      path = write('notion_sync_manifest.json',
                   JSON.generate('version' => Woods::Notion::SyncManifest::VERSION,
                                 'databases' => { secret => secret }, 'pages' => { secret => { 'k' => {} } }))
      expect { Woods::Notion::SyncManifest.new(path: path, database_ids: {}).empty? }
        .not_to output(/#{secret}/o).to_stderr
    end

    it 'names the field, not the value, for a metadata dump header' do
      require 'woods/storage/snapshotter/metadata'
      header = { 'magic' => secret }
      expect { Woods::Storage::Snapshotter::Metadata.send(:validate_header!, header, 'metadata.msgpack') }
        .to raise_error(Woods::MCP::UnsupportedArtifact) { |e| expect(e.message).not_to include(secret) }
    end
  end

  RSpec::Matchers.define_negated_matcher :excluding, :include
end
