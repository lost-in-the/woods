# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'set'
require 'tmpdir'
require 'woods'
require 'woods/extractor'
require 'woods/index_artifact'
require 'woods/mcp/bootstrap_state'
require 'woods/mcp/bootstrapper'
require 'woods/mcp/hydration'
require 'woods/mcp/index_reader'
require 'woods/mcp/published_lexical_retriever'
require 'woods/rake_helpers'
require 'woods/resilience/index_validator'
require 'woods/skipped_files'
require 'woods/storage/metadata_store'
require 'woods/temporal/json_snapshot_store'
require 'woods/watch/status'

# A JSON parser's message quotes the bytes it could not parse. A warning, a
# log line or a status field about a malformed index file names the file
# (index-relative) and the error class only; a refusal keeps its own text.
RSpec.describe 'Parse failures of index files name no file bytes' do
  let(:marker) { 'OUTSIDE-INDEX-MARKER' }
  # An unquoted token after a key: the parser quotes it back in its message.
  let(:malformed) { %({"a": #{marker}}) }

  around do |example|
    Dir.mktmpdir('woods-parse') do |dir|
      @base = dir
      @index = File.join(dir, 'index')
      FileUtils.mkdir_p(@index)
      example.run
    end
  end

  it 'uses a payload the running json version quotes back, so every marker check here can fail' do
    expect { JSON.parse(malformed) }.to raise_error(JSON::ParserError, /#{marker}/)
  end

  describe Woods::Temporal::JsonSnapshotStore do
    let(:store) { described_class.new(dir: @index) }

    it 'warns exactly the snapshot name and the parse error class' do
      store
      File.write(File.join(@index, 'snapshots', 'bbb222.json'), malformed)
      expect { expect(store.find('bbb222')).to be_nil }
        .to output("[Woods] Skipping corrupt snapshot bbb222.json: JSON::ParserError\n").to_stderr
    end

    it 'still shows the refusal for a linked snapshot' do
      store
      outside = File.join(@base, 'outside.json')
      File.write(outside, JSON.generate('git_sha' => 'ccc333', 'note' => marker))
      File.symlink(outside, File.join(@index, 'snapshots', 'ccc333.json'))
      expect { store.find('ccc333') }
        .to output(%r{Skipping unreadable snapshot ccc333\.json: symlink below the index root: snapshots/ccc333\.json})
        .to_stderr
    end
  end

  describe Woods::Extractor do
    let(:logger) { double('Logger').as_null_object }
    let(:extractor) { described_class.new(output_dir: @index) }

    before { stub_const('Rails', double('Rails', root: Pathname.new(@base), logger: logger)) }

    def unit_file(identifier)
      path = extractor.payload_dir.join('models', extractor.send(:collision_safe_filename, identifier))
      FileUtils.mkdir_p(path.dirname)
      File.write(path, malformed)
      path
    end

    it 'logs exactly the unit file and the class when re-annotating a malformed unit' do
      path = unit_file('Post')
      expect(logger).to receive(:warn).with("[Woods] Could not re-annotate package on models/#{path.basename}: " \
                                            'JSON::ParserError')
      expect(extractor.send(:reannotate_unit_file, path.to_s, 'models')).to be_nil
    end

    it 'logs exactly the unit file and the class when finalizing a malformed unit' do
      path = unit_file('Post')
      expect(logger).to receive(:warn).with("[Woods] Could not finalize models/#{path.basename}: JSON::ParserError")
      extractor.send(:rewrite_unit_json_of_type, 'Post', :model, Set.new, refresh_dependents: true, git_data: nil)
    end

    it 'logs exactly the type index and the class when counting a malformed type index' do
      FileUtils.mkdir_p(extractor.payload_dir.join('models'))
      File.write(extractor.payload_dir.join('models', '_index.json'), malformed)
      expect(logger).to receive(:warn).with('[Woods] Skipping unreadable models/_index.json in manifest counts ' \
                                            'and summary totals: JSON::ParserError')
      expect(extractor.send(:persisted_index_stats)).to eq({})
    end

    it 'keeps the refusal text when a type index is a link' do
      FileUtils.mkdir_p(extractor.payload_dir.join('models'))
      outside = File.join(@base, 'outside.json')
      File.write(outside, malformed)
      File.symlink(outside, extractor.payload_dir.join('models', '_index.json'))
      expect(logger).to receive(:warn).with(%r{symlink below the index root: models/_index\.json\z})
      extractor.send(:persisted_index_stats)
    end
  end

  describe Woods::Resilience::IndexValidator do
    let(:validator) { described_class.new(index_dir: @index) }

    it 'reports a malformed unit file and a malformed flow artifact by the parse error class only' do
      FileUtils.mkdir_p(File.join(@index, 'models'))
      unit = File.join(@index, 'models', 'Post.json')
      File.write(unit, malformed)
      errors = []
      validator.validate_unit_file(unit, 'models', Hash.new { |hash, key| hash[key] = [] }, errors)
      expect(errors).to eq(["#{unit}: invalid JSON - JSON::ParserError"])
      flows = File.join(@index, 'flows')
      FileUtils.mkdir_p(flows)
      File.write(File.join(flows, 'top_level_constants.json'), malformed)
      errors = []
      validator.send(:validate_top_level_constants, flows, errors)
      expect(errors).to eq(['flows/top_level_constants.json: invalid JSON - JSON::ParserError'])
    end
  end

  describe 'Woods::IndexFile.parse_json' do
    it 'raises a parse error naming the file and the class only, with no cause' do
      expect { Woods::IndexFile.parse_json(malformed, 'models/Post.json') }
        .to raise_error(JSON::ParserError, 'models/Post.json does not parse (JSON::ParserError)') { |e|
          expect(e.cause).to be_nil
        }
      expect(Woods::IndexFile.parse_json('{"a": 1}', 'x.json', symbolize_names: true)).to eq(a: 1)
    end

    it 'names no bytes when the reader behind woods:diagram parses a malformed payload file' do
      File.write(File.join(@index, 'manifest.json'), malformed)
      reader = Woods::MCP::IndexReader.new(@index)
      expect { reader.send(:parse_json, 'manifest.json') }
        .to raise_error(JSON::ParserError, 'manifest.json does not parse (JSON::ParserError)')
    end

    it 'names no bytes when a refresh reads back a malformed source-reference caller unit' do
      stub_const('Rails', double('Rails', root: Pathname.new(@base), logger: double('Logger').as_null_object))
      extractor = Woods::Extractor.new(output_dir: @index)
      FileUtils.mkdir_p(extractor.payload_dir.join('models'))
      File.write(extractor.payload_dir.join('models', extractor.send(:collision_safe_filename, 'Post')), malformed)
      expect { extractor.send(:source_reference_caller_record, :model, 'Post') }
        .to raise_error(JSON::ParserError, %r{\Amodels/Post_\h+\.json does not parse \(JSON::ParserError\)\z})
    end
  end

  # Every JSON.parse in lib, the rake tasks and the executables either parses
  # an index file through IndexFile.parse_json (which names the file and the
  # class only), is covered by a rescue in its own method, round-trips Woods'
  # own data, or parses input that is not an index file. Each exception is
  # one method (or rake task) of one file, with the reason.
  describe 'JSON.parse across lib' do
    not_index_input = {
      'lib/woods/embedding/openai.rb#post_request' => 'an HTTP response body from the embedding service',
      'lib/woods/embedding/provider.rb#post_request' => 'an HTTP response body from the embedding service',
      'lib/woods/notion/client.rb#request' => 'an HTTP response body from Notion',
      'lib/woods/hooks/refresh.rb#initialize' => 'a batch the hook passes in its environment',
      'lib/woods/hooks/context_cli.rb#emit' => 'the hook event the client writes to stdin',
      "lib/woods/watch/guardian.rb##{UncoveredJsonParse::OUTSIDE}" => 'the configuration its owner writes to a pipe',
      'lib/woods/evaluation/baseline.rb#load' => 'an operator-supplied evaluation baseline',
      'lib/woods/release_v2/surface_inventory.rb#verify!' => 'the inventory checked into the gem',
      'lib/woods/source_inputs/handoff.rb#private_data' => 'a private 0600 handoff file its parent process wrote',
      'lib/woods/storage/metadata_store.rb#store' => 'JSON Woods generated from the metadata a line above',
      'lib/woods/storage/pgvector.rb#row_to_result' => 'a column on the PostgreSQL server, not a file in the index',
      'lib/woods/mcp/server.rb#define_lookup_tool' => 'a lookup page Woods has just rendered',
      'lib/generators/woods/mcp_configuration.rb#merged' => 'an agent configuration file outside the index',
      'lib/tasks/woods.rake#task self_impact' => 'the options the WOODS_SELF_IMPACT_OPTIONS variable carries'
    }

    def scanned_files
      ruby_scripts = Dir['exe/*'].select { |path| File.file?(path) && File.foreach(path).first.to_s.match?(/ruby/) }
      Dir['lib/**/*.rb'] + Dir['lib/tasks/*.rake'] + ruby_scripts
    end

    # @return [Array<String>] "path#method:line" for each uncovered parse
    def uncovered_parses(path)
      UncoveredJsonParse.sites(path).map { |line, method| "#{path}##{method}:#{line}" }
    end

    def entry(site)
      site.sub(/:\d+\z/, '')
    end

    it 'finds an uncovered parse and leaves a covered one and a round trip alone' do
      Dir.mktmpdir('uncovered-parse') do |dir|
        path = File.join(dir, 'sample.rb')
        File.write(path, <<~RUBY)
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
    end

    it 'anchors a parse in a rake task on the task' do
      Dir.mktmpdir('uncovered-parse') do |dir|
        path = File.join(dir, 'sample.rake')
        File.write(path, "task :one do\n  JSON.parse(ENV['X'])\nend\n" \
                         "task two: :environment do\n  JSON.parse('{}')\nend\n")
        expect(UncoveredJsonParse.sites(path)).to eq([[2, 'task one'], [5, 'task two']])
      end
    end

    it 'parses every index file through IndexFile.parse_json or under a rescue' do
      root = File.expand_path('..', __dir__)
      found = Dir.chdir(root) { scanned_files.flat_map { |path| uncovered_parses(path) } }
      expect(found.reject { |site| not_index_input.key?(entry(site)) }).to eq([])
    end

    it 'lists only methods that still parse input that is not an index file' do
      root = File.expand_path('..', __dir__)
      used = Dir.chdir(root) { scanned_files.flat_map { |path| uncovered_parses(path) }.map { |site| entry(site) } }
      expect(not_index_input.keys - used).to eq([])
    end

    # A caller that indexes or iterates a parsed index file states its shape,
    # so a well-formed file of another shape is refused before a method is
    # called on it. Each exception checks the shape itself.
    checks_its_own_shape = {
      'lib/woods/embedding/corpus.rb#legacy_units' => 'keeps only objects that carry a type and an identifier',
      'lib/woods/embedding/indexer.rb#recorded_worklist' => 'raises unless it is an array of names',
      'lib/woods/generation.rb#current' => 'raises TypeError unless it is an object',
      'lib/woods/generation_pins.rb#valid_artifact?' => 'answers whether it is an object',
      'lib/woods/resilience/index_validator.rb#parse_artifact' => 'its callers check the shape and name what they need'
    }

    def unstated_shapes(path)
      UnstatedShape.sites(path).map { |line, method| "#{path}##{method}:#{line}" }
    end

    it 'states the shape of every parsed index file a caller indexes or iterates' do
      root = File.expand_path('..', __dir__)
      found = Dir.chdir(root) { scanned_files.flat_map { |path| unstated_shapes(path) } }
      expect(found.reject { |site| checks_its_own_shape.key?(entry(site)) }).to eq([])
      expect(checks_its_own_shape.keys - found.map { |site| entry(site) }).to eq([])
    end

    # A rescue around JSON.parse does not cover a well-formed file of the
    # wrong shape: the error comes from the first method called on it. So a
    # raw JSON.parse, covered or not, either reads input that is not an
    # index-side file or checks the parsed value's shape before any method
    # call. Every other read goes through IndexFile.parse_json with `expect:`.
    not_index_side = 'not an index-side file: '
    checks_shape_first = 'checks the shape before any method call: '
    raw_parses = {
      'lib/generators/woods/mcp_configuration.rb#skip_reason' => "#{not_index_side}an agent configuration file",
      'lib/generators/woods/mcp_configuration.rb#merged' => "#{not_index_side}an agent configuration file",
      'lib/tasks/woods.rake#task self_impact' => "#{not_index_side}the WOODS_SELF_IMPACT_OPTIONS variable",
      'lib/tasks/woods.rake#task watch' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/agent_configuration/document.rb#json' => "#{not_index_side}an agent configuration file",
      'lib/woods/agent_configuration/entry_form.rb#recorded_form' => "#{not_index_side}a setup receipt",
      'lib/woods/agent_configuration/preflight.rb#call' => "#{not_index_side}the output of a command it runs",
      'lib/woods/cache/redis_cache_store.rb#read' => "#{not_index_side}a Redis cache value",
      'lib/woods/cache/solid_cache_store.rb#read' => "#{not_index_side}a Solid Cache value",
      'lib/woods/coordination/pipeline_lock.rb#holder' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/coordination/pipeline_lock.rb#gone_holder_verdict' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/coordination/pipeline_lock.rb#abandoned?' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/embedding/indexer.rb#load_checkpoint' => "#{checks_shape_first}checkpoint_hashes",
      'lib/woods/embedding/openai.rb#post_request' => "#{not_index_side}an HTTP response body",
      'lib/woods/embedding/provider.rb#post_request' => "#{not_index_side}an HTTP response body",
      'lib/woods/evaluation/ablation_agent_payload.rb#parse' => "#{not_index_side}a line an evaluated agent printed",
      'lib/woods/evaluation/ablation_task_set.rb#load' => "#{not_index_side}an operator-supplied task set",
      'lib/woods/evaluation/baseline.rb#load' => "#{not_index_side}an operator-supplied baseline",
      'lib/woods/evaluation/query_set.rb#load' => "#{not_index_side}an operator-supplied query set",
      'lib/woods/extraction/flow_reach.rb#inverse' => "#{checks_shape_first}membership_map?",
      'lib/woods/extraction/flow_reach.rb#flow_document' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/extractor.rb#previous_top_level_constants' => "#{checks_shape_first}FlowAssembler.published_names",
      'lib/woods/generation.rb#current!' => "#{checks_shape_first}valid_marker_data?",
      'lib/woods/generation_pins.rb#pins' => "#{checks_shape_first}valid_state?",
      'lib/woods/hooks/context_cli.rb#emit' => "#{not_index_side}the hook event the client writes to stdin",
      'lib/woods/hooks/context_state.rb#read_state' => "#{checks_shape_first}valid_state?",
      'lib/woods/hooks/refresh.rb#initialize' => "#{not_index_side}a batch the hook passes in its environment",
      'lib/woods/impact/store.rb#serialize' => "#{not_index_side}a report Woods is about to save",
      'lib/woods/impact/task.rb#parse' => "#{not_index_side}an environment variable",
      'lib/woods/index_file/files.rb#parse_json_text' => 'the helper itself',
      'lib/woods/mcp/index_wait.rb#bootstrap' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/mcp/served_identity.rb#read_manifest' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/mcp/server.rb#text_response' => "#{not_index_side}a tool's own JSON answer",
      'lib/woods/mcp/server.rb#define_lookup_tool' => "#{not_index_side}a lookup page Woods has just rendered",
      'lib/woods/mcp/stdio_transport.rb#frame_rejection' => "#{not_index_side}a frame the client sent",
      'lib/woods/mcp/tasks/store.rb#read' => "#{checks_shape_first}valid_record?",
      'lib/woods/notion/client.rb#request' => "#{not_index_side}an HTTP response body",
      'lib/woods/notion/client.rb#raise_ambiguous_response_error' => "#{not_index_side}an HTTP response body",
      'lib/woods/notion/client.rb#raise_api_error' => "#{not_index_side}an HTTP response body",
      'lib/woods/notion/sync_manifest.rb#load' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/obsidian/destination_plan.rb#read_receipt' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/operator/pipeline_guard.rb#parse_state' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/operator/pipeline_guard.rb#state_file_status' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/published_index/commit_table.rb#load' => "#{checks_shape_first}CommitTable#validate!",
      'lib/woods/release/preflight.rb#check_environment_protection' => "#{not_index_side}the GitHub CLI's output",
      'lib/woods/release_v2/surface_inventory.rb#verify!' => "#{not_index_side}the inventory checked into the gem",
      'lib/woods/resilience/index_validator.rb#validate_unit_file' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/session_tracer/redis_store.rb#read' => "#{not_index_side}a Redis value",
      'lib/woods/session_tracer/solid_cache_store.rb#parse_record' => "#{not_index_side}a Solid Cache value",
      'lib/woods/session_tracer/solid_cache_store.rb#payload_sequence' => "#{not_index_side}a Solid Cache value",
      'lib/woods/session_tracer/solid_cache_store.rb#payload_token' => "#{not_index_side}a Solid Cache value",
      'lib/woods/session_tracer/solid_cache_store.rb#parse_membership' => "#{not_index_side}a Solid Cache value",
      'lib/woods/source_inputs/handoff.rb#validate_output!' => "#{not_index_side}a handoff token",
      'lib/woods/source_inputs/handoff.rb#consume' => "#{not_index_side}a handoff token",
      'lib/woods/source_inputs/handoff.rb#private_data' => "#{not_index_side}a private 0600 handoff file",
      'lib/woods/source_inputs/handoff.rb#unavailable_evidence' => "#{not_index_side}an environment variable",
      'lib/woods/source_inputs/handoff.rb#extra_roots' => "#{not_index_side}a handoff token",
      'lib/woods/source_inputs/manifest.rb#parse' => "#{not_index_side}the handoff's source manifest",
      'lib/woods/source_inputs/status.rb#transport_options' => "#{not_index_side}options passed on the command line",
      'lib/woods/source_references/cache.rb#read' => "#{checks_shape_first}validate! (parsed with object_class:)",
      'lib/woods/storage/metadata_store.rb#store' => "#{not_index_side}JSON Woods generated a line above",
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
      'lib/woods/watch/claim_lease.rb#owner' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/watch/claim_lease.rb#retire_stopped' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/watch/claim_lease.rb#validate_claim' => "#{checks_shape_first}valid_record?",
      'lib/woods/watch/daemon.rb#restore_pending' => "#{checks_shape_first}is_a?(Array)",
      'lib/woods/watch/daemon.rb#own_claim?' => "#{checks_shape_first}is_a?(Hash)",
      'lib/woods/watch/event_stream.rb#remember_child' => "#{not_index_side}a line from the child's pipe",
      "lib/woods/watch/guardian.rb##{UncoveredJsonParse::OUTSIDE}" => "#{not_index_side}its owner's pipe",
      'lib/woods/watch/lifecycle.rb#accept' => "#{not_index_side}a line from a private descriptor",
      'lib/woods/watch/supervision_records.rb#read_record' => "#{checks_shape_first}valid_record?"
    }

    def raw_parses_in(path)
      RawJsonParse.sites(path).map { |line, method| "#{path}##{method}:#{line}" }
    end

    it 'finds a raw parse whether or not a rescue covers it' do
      Dir.mktmpdir('raw-parse') do |dir|
        path = File.join(dir, 'sample.rb')
        File.write(path, "def covered(text)\n  JSON.parse(text)\nrescue JSON::ParserError\n  nil\nend\n" \
                         "def round_trip(data) = JSON.parse(JSON.generate(data))\n")
        expect(RawJsonParse.sites(path)).to eq([[2, 'covered']])
      end
    end

    it 'parses an index-side file only through IndexFile.parse_json' do
      root = File.expand_path('..', __dir__)
      found = Dir.chdir(root) { scanned_files.flat_map { |path| raw_parses_in(path) } }
      expect(found.reject { |site| raw_parses.key?(entry(site)) }).to eq([])
      expect(raw_parses.keys - found.map { |site| entry(site) }).to eq([])
    end
  end

  describe 'index files of the wrong top-level shape' do
    {
      'a string' => '"OUTSIDE-INDEX-MARKER"',
      'an array' => '["OUTSIDE-INDEX-MARKER"]',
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
      expect { Woods::IndexFile.parse_json(%({"#{marker}": 1}), 'models/_index.json', expect: Array) }
        .to raise_error(JSON::ParserError, 'models/_index.json is not a JSON array (JSON::ParserError)')
    end

    def plant(relative, text)
      path = File.join(@index, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, text)
    end

    def expect_named_shape_error(name, &block)
      expect(&block).to raise_error(StandardError) { |error|
        messages = []
        while error
          messages << error.message
          error = error.cause
        end
        expect(messages.join("\n")).not_to include(marker)
        expect(messages.join("\n")).to match(/#{Regexp.escape(name)} is not a JSON (object|array)|JSON::ParserError/)
      }
    end

    it 'refuses a woods.json, manifest, graph and type index of the wrong shape at boot and on reload' do
      plant('woods.json', %(["#{marker}"]))
      expect_named_shape_error('woods.json') { Woods::IndexArtifact.new(@index).read_config }
      plant('manifest.json', '{}')
      reader = Woods::MCP::IndexReader.new(@index)
      plant('manifest.json', %("#{marker}"))
      expect_named_shape_error('manifest.json') { reader.send(:parse_json, 'manifest.json') }
      plant('dependency_graph.json', %(["#{marker}"]))
      expect_named_shape_error('dependency_graph.json') { reader.send(:parse_json, 'dependency_graph.json') }
      plant('models/_index.json', %({"#{marker}": 1}))
      expect_named_shape_error('models/_index.json') { reader.send(:read_index, 'models') }
    end

    # The readers the booted wrong-shape probe reached through a covered raw
    # JSON.parse, before each one stated its shape.
    it 'refuses a skipped-files report and a graph the validator reads of the wrong shape' do
      plant('skipped_files.json', %("#{marker}"))
      expect_named_shape_error('skipped_files.json') { Woods::SkippedFiles.read(Pathname.new(@index)) }
      plant('dependency_graph.json', %("#{marker}"))
      errors = []
      Woods::Resilience::IndexValidator.new(index_dir: @index).send(:validate_dependency_graph, @index, errors)
      expect(errors).to eq(['dependency_graph.json: invalid JSON'])
    end

    it 'names only the class of a NoMethodError, whose message can name the receiver' do
      error = begin
        marker.fetch
      rescue NoMethodError => e
        e
      end
      expect(Woods::IndexFile.failure_detail(error)).to eq('NoMethodError')
      expect(Woods::IndexFile.failure_summary(error)).to eq('NoMethodError')
    end
  end

  # A value read from woods.json, a sync manifest or a seed manifest is
  # never echoed into a message: the message names the field and what
  # Woods accepts.
  describe 'values read from index-side files' do
    it 'never echoes an unknown setting or a parsed field in a message' do
      root = File.expand_path('..', __dir__)
      # Host configuration and client input, never a file in the index.
      not_index_values = {
        'lib/woods/builder.rb' => ["Unknown preset: \#{name}", "Unknown cache_store: \#{@config"],
        'lib/woods/console/model_validator.rb' => ["Unknown model: \#{model_name}"],
        'lib/woods/mcp/tool_response_renderer.rb' => ["Unknown format: \#{format"], # a client's response_format
        'lib/woods/evaluation/ablation_task_set.rb' => ["task['id'].inspect"], # an operator-supplied task set
        'lib/woods/session_tracer/solid_cache_store.rb' => ["attributes['session_id'].inspect"] # a cache record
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
      config.vector_store = marker.to_sym
      config.graph_store = marker.to_sym
      builder = Woods::Builder.new(config)
      expect { builder.build_vector_store }
        .to raise_error(ArgumentError) { |e| expect(e.message).not_to include(marker) }
      expect { builder.build_graph_store }
        .to raise_error(ArgumentError) { |e| expect(e.message).not_to include(marker) }
      config.embedding_provider = marker.to_sym
      expect { builder.build_embedding_provider }
        .to raise_error(ArgumentError) { |e| expect(e.message).not_to include(marker) }
    end

    it 'names the field, not the value, when a sync manifest is discarded' do
      require 'woods/unblocked/sync_manifest'
      require 'woods/notion/sync_manifest'
      File.write(File.join(@index, 'unblocked_sync_manifest.json'),
                 JSON.generate('version' => marker, 'collection_id' => marker, 'scopes' => {}))
      unblocked = Woods::Unblocked::SyncManifest.new(path: File.join(@index, 'unblocked_sync_manifest.json'),
                                                     collection_id: 'c1')
      expect { unblocked.empty? }.not_to output(/#{marker}/o).to_stderr
      File.write(File.join(@index, 'notion_sync_manifest.json'), JSON.generate('version' => marker))
      notion = Woods::Notion::SyncManifest.new(path: File.join(@index, 'notion_sync_manifest.json'), database_ids: {})
      expect { notion.empty? }.not_to output(/#{marker}/o).to_stderr
    end

    it 'names the field, not the value, for a notion scope, a commit table and a metadata dump header' do
      require 'woods/notion/sync_manifest'
      require 'woods/published_index/optional_artifacts'
      require 'woods/published_index/commit_table'
      require 'woods/storage/snapshotter/metadata'
      path = File.join(@index, 'notion_sync_manifest.json')
      File.write(path, JSON.generate('version' => Woods::Notion::SyncManifest::VERSION,
                                     'databases' => { marker => marker }, 'pages' => { marker => { 'k' => {} } }))
      expect { Woods::Notion::SyncManifest.new(path: path, database_ids: {}).empty? }
        .not_to output(/#{marker}/o).to_stderr
      expect { Woods::PublishedIndex::CommitTable.new('schema_version' => marker) }
        .to raise_error(Woods::PublishedIndex::CorruptArtifactError) { |e| expect(e.message).not_to include(marker) }
      header = { 'magic' => marker }
      expect { Woods::Storage::Snapshotter::Metadata.send(:validate_header!, header, 'metadata.msgpack') }
        .to raise_error(Woods::MCP::UnsupportedArtifact) { |e| expect(e.message).not_to include(marker) }
    end
  end

  # metadata.sqlite3 and woods.sqlite3 live in the index directory: a row
  # that does not parse is named by the store and the class only.
  describe 'malformed rows of the SQLite stores in the index' do
    def expect_no_marker(&block)
      expect(&block).to raise_error(JSON::ParserError) { |error|
        chain = []
        while error
          chain << error
          error = error.cause
        end
        expect(chain.map(&:message).join("\n")).not_to include(marker)
      }
    end

    it 'names no bytes of a malformed metadata row, read singly, in a batch or by type' do
      store = Woods::Storage::MetadataStore::SQLite.new(database: File.join(@index, 'metadata.sqlite3'))
      store.store('Post', { 'type' => 'model', 'identifier' => 'Post' })
      store.instance_variable_get(:@db).execute('UPDATE units SET data = ? WHERE id = ?', [malformed, 'Post'])
      expect_no_marker { store.find('Post') }
      expect_no_marker { store.find_batch(['Post']) }
      expect_no_marker { store.find_by_type('model') }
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
      db.execute('UPDATE woods_snapshots SET unit_counts = ? WHERE git_sha = ?', [malformed, 'aaa1111'])
      next_manifest = manifest.merge('git_sha' => 'bbb2222', 'extracted_at' => '2026-01-02T10:00:00Z')
      expect_no_marker { store.capture(next_manifest, [unit]) }
    end
  end

  describe Woods::SkippedFiles do
    it 'refuses a malformed skipped_files.json naming the class only, with no cause' do
      File.write(File.join(@index, Woods::SkippedFiles::FILENAME), malformed)
      expect { described_class.read(Pathname.new(@index)) }
        .to raise_error(Woods::ExtractionError, 'skipped_files.json does not parse (JSON::ParserError)') { |e|
          expect(e.cause).to be_nil
        }
    end
  end

  describe Woods::RakeHelpers do
    it 'aborts a task on a malformed index file naming the file and class only' do
      expect { described_class.woods_parse_index_json(malformed, 'woods:stats', 'manifest.json', expect: Hash) }
        .to raise_error(SystemExit).and output(<<~TEXT).to_stderr
          woods:stats could not parse manifest.json in the index (JSON::ParserError). Run woods:extract again, then retry.
        TEXT
      parsed = described_class.woods_parse_index_json('{"a": 1}', 'woods:stats', 'manifest.json', expect: Hash)
      expect(parsed).to eq('a' => 1)
    end

    it 'aborts a task on an index file of the wrong shape the same way' do
      expect { described_class.woods_parse_index_json('["OUTSIDE"]', 'woods:stats', 'manifest.json', expect: Hash) }
        .to raise_error(SystemExit).and output(<<~TEXT).to_stderr
          woods:stats could not parse manifest.json in the index (JSON::ParserError). Run woods:extract again, then retry.
        TEXT
    end
  end

  describe Woods::IndexArtifact do
    it 'refuses a malformed woods.json as a configuration error naming the class only, with no cause' do
      File.write(File.join(@index, 'woods.json'), malformed)
      expect { described_class.new(@index).read_config }
        .to raise_error(Woods::ConfigurationError,
                        'woods.json does not parse as a JSON object (JSON::ParserError); run woods:embed again') { |e|
          expect(e.cause).to be_nil
        }
    end
  end

  describe Woods::MCP::Hydration do
    it 'reports a warm-up that failed on a malformed index file by the parse error class only' do
      hydration = described_class.new(mode: :before_handshake) { JSON.parse(malformed) }
      expect { hydration.run! }.to raise_error(JSON::ParserError)
      expect(hydration.to_h[:error]).to eq(class: 'JSON::ParserError', message: 'JSON::ParserError')
      expect(JSON.generate(hydration.to_h)).not_to include(marker)
    end
  end

  describe Woods::Watch::Status do
    it 'reports a malformed status file by the parse error class only' do
      File.write(File.join(@index, Woods::Watch::Status::FILENAME), malformed)
      expect(described_class.new(output_dir: @index).read)
        .to eq('state' => 'stopped', 'reason' => 'unreadable status file: JSON::ParserError')
    end
  end

  # A rescue that names a parse or encoding error is about a file's bytes,
  # and the error's message can quote them. Only files whose parsed input is
  # never an index file may print it.
  describe 'rescues of parse errors in lib' do
    # File => why its parse errors are not about index bytes.
    not_index_files = {
      'lib/woods/agent_configuration/document.rb' => 'the client configuration file the operator edits',
      'lib/woods/evaluation/ablation_task_set.rb' => 'an operator-supplied evaluation task set',
      'lib/woods/evaluation/query_set.rb' => 'an operator-supplied evaluation query set',
      'lib/woods/release/preflight.rb' => 'release metadata in the gem checkout',
      'lib/woods/storage/qdrant.rb' => 'an HTTP response body from the vector service'
    }

    def message_echoes(path)
      lines = File.readlines(path)
      lines.each_with_index.flat_map do |line, index|
        match = line.match(/^(\s*)rescue\b(.*\b(?:JSON::ParserError|EncodingError)\b.*)=>\s*(\w+)/)
        next [] unless match

        body = lines[(index + 1)..].take_while { |text| text.strip.empty? || text[/^\s*/].size > match[1].size }
        body.grep(/\b#{match[3]}\.(?:full_)?message\b|#\{#{match[3]}\}/).map { path }
      end
    end

    it 'never prints the message of a parse error outside the listed files' do
      root = File.expand_path('..', __dir__)
      found = Dir.chdir(root) { Dir['lib/**/*.rb'].flat_map { |path| message_echoes(path) }.uniq }
      expect(found - not_index_files.keys).to eq([])
    end

    it 'allowlists only files that still print a parse error message' do
      root = File.expand_path('..', __dir__)
      used = Dir.chdir(root) { not_index_files.keys.select { |path| message_echoes(path).any? } }
      expect(used).to eq(not_index_files.keys)
    end

    # A catch-all in a module that reads or writes index files can receive
    # a parse error from below; it reports through IndexFile.failure_detail
    # or failure_summary, never the raw message.
    index_modules = %w[
      lib/woods/coordination/lock_heartbeat.rb lib/woods/coordination/pipeline_lock.rb
      lib/woods/embedding/corpus.rb lib/woods/embedding/indexer.rb lib/woods/extractor.rb
      lib/woods/flow_precomputer.rb lib/woods/generation.rb lib/woods/mcp/bootstrap_state.rb
      lib/woods/mcp/bootstrapper.rb lib/woods/mcp/build_gap.rb lib/woods/mcp/hydration.rb
      lib/woods/mcp/index_reader.rb lib/woods/mcp/published_lexical_retriever.rb lib/woods/mcp/server.rb
      lib/woods/mcp/worktree_routing.rb lib/woods/obsidian/vault_exporter.rb lib/woods/payload_store.rb
      lib/woods/rake_helpers.rb lib/woods/resilience/index_validator.rb lib/woods/retriever.rb
      lib/woods/temporal/json_snapshot_store.rb lib/woods/watch/daemon.rb lib/woods/watch/status.rb
      lib/woods/worktree_seed.rb lib/woods/source_references/extraction.rb lib/woods/diagrams.rb
    ] + Dir[File.expand_path('../lib/woods/diagrams/*.rb', __dir__)].map do |path|
      "lib/woods/diagrams/#{File.basename(path)}"
    end

    def catch_all_echoes(path)
      lines = File.readlines(path)
      lines.each_with_index.flat_map do |line, index|
        match = line.match(/^(\s*)rescue(?:\s+[^=]*\b(?:StandardError|ScriptError|Exception)\b[^=]*)?\s*=>\s*(\w+)/)
        next [] unless match

        body = lines[(index + 1)..].take_while { |text| text.strip.empty? || text[/^\s*/].size > match[1].size }
        body.grep(/\b#{match[2]}\.(?:full_)?message\b|#\{#{match[2]}\}/).map { "#{path}:#{index + 1}" }
      end
    end

    it 'never prints the raw message from a catch-all in a module that reads index files' do
      root = File.expand_path('..', __dir__)
      expect(Dir.chdir(root) { index_modules.flat_map { |path| catch_all_echoes(path) } }).to eq([])
    end

    # An error kept and read later (a status field, a reason, a re-raised
    # message) is reported the same way. Each listed line reads an error
    # whose message Woods wrote itself.
    own_messages = {
      'lib/woods/embedding/indexer.rb' => ['error.message[/vector at position', 'keeps only a fixed dimension phrase'],
      'lib/woods/extractor.rb' => ['@publication_error.message', 'built from IndexFile.failure_summary'],
      'lib/woods/mcp/server.rb' => ['error.message}. Run woods:validate', 'a Generation::InvalidMarker'],
      'lib/woods/mcp/worktree_routing.rb' => ['text: error.message', 'a routing refusal Woods composes'],
      'lib/woods/rake_helpers.rb' => ['failure}', 'the git command failure woods_changed_paths_for_range returns'],
      'lib/woods/watch/daemon.rb' => [
        %w[@reload_error} @marker_error}],
        'kept as IndexFile.failure_summary or InvalidMarker'
      ]
    }

    # A kept error read as text: its message, its full message or the error
    # interpolated. A rescue variable (`e`, `err`) is judged by the rescue
    # scans above, against the classes it rescues.
    def kept_error_read
      error = /@?\w*(?:error|failure)\w*|ex|exception/
      /\b(?:#{error})&?\.(?:full_)?message\b|\.full_message\b|#\{(?:#{error})\}/
    end

    def stored_error_reads(path)
      File.readlines(path).each_with_index.filter_map do |line, index|
        next if line.lstrip.start_with?('#')

        "#{path}:#{index + 1}" if line.match?(kept_error_read)
      end
    end

    it 'never reads the raw message of a kept error in a module that reads index files' do
      root = File.expand_path('..', __dir__)
      found = Dir.chdir(root) do
        index_modules.flat_map do |path|
          stored_error_reads(path).reject do |site|
            own = own_messages[path]
            line = File.readlines(path)[site.split(':').last.to_i - 1]
            own && Array(own.first).any? { |marker| line.include?(marker) }
          end
        end
      end
      expect(found).to eq([])
    end

    # A raise inside a rescue that can catch a parse error keeps that error
    # as its cause unless told otherwise; every one names its cause, through
    # IndexFile.failure_cause (nil for a parse or encoding error).
    # @return [Array<Integer>] line indexes of the body of a rescue that can catch a parse error
    def parse_capable_rescue_body(lines, index)
      match = lines[index].match(/^(\s*)rescue(\s+[^=]*)?(?:=>\s*\w+)?\s*$/)
      classes = match && match[2].to_s
      parse_capable = /\b(?:JSON::ParserError|EncodingError|StandardError|IOError)\b/
      return [] unless classes && (classes.strip.empty? || classes.match?(parse_capable))

      ((index + 1)...lines.size).take_while { |at| lines[at].strip.empty? || lines[at][/^\s*/].size > match[1].size }
    end

    # @return [String] the raise statement starting at +at+, continued lines included
    def statement_at(lines, at)
      statement = lines[at]
      while at + 1 < lines.size && (statement.count('(') > statement.count(')') ||
                                    statement.rstrip.end_with?(',', '\\'))
        statement += lines[at += 1]
      end
      statement
    end

    def implicit_causes(path)
      lines = File.readlines(path)
      lines.each_index.flat_map do |index|
        parse_capable_rescue_body(lines, index).filter_map do |at|
          next unless lines[at].match?(/^\s*raise\b/) && !lines[at].strip.match?(/\Araise(\s+(if|unless)\b.*)?\z/)

          "#{path}:#{at + 1}" unless statement_at(lines, at).include?('cause:')
        end
      end
    end

    it 'names the cause of every raise that can follow a parse error in a module that reads index files' do
      root = File.expand_path('..', __dir__)
      expect(Dir.chdir(root) { index_modules.flat_map { |path| implicit_causes(path) } }).to eq([])
    end
  end

  # Every message and cause in the chain, as a client or a log could see it.
  def error_chain(error)
    chain = []
    while error
      chain << error
      error = error.cause
    end
    chain
  end

  def expect_clean_chain(error)
    chain = error_chain(error)
    expect(chain.map(&:message).join("\n")).not_to include(marker)
    expect(chain.grep(JSON::ParserError)).to eq([])
  end

  describe Woods::MCP::Bootstrapper do
    def parse_error
      JSON.parse(malformed)
    rescue JSON::ParserError => e
      e
    end

    it 'loads no parse error into the cause of a lexical index that cannot load' do
      allow(Woods::MCP::PublishedLexicalRetriever).to receive(:new).and_raise(parse_error)
      expect { described_class.send(:build_lexical_retriever, @index) }
        .to raise_error(Woods::MCP::BootstrapError) { |e| expect_clean_chain(e) }
    end

    it 'loads no parse error into the cause or error of a lexical reload that cannot read the index' do
      allow(Woods::MCP::PublishedLexicalRetriever).to receive(:new).and_raise(parse_error)
      reader = instance_double(Woods::MCP::IndexReader, loaded_generation: 3)
      expect { described_class.send(:reload_lexical_stores!, nil, @index, reader, nil, nil) }
        .to raise_error(Woods::MCP::ReloadDegraded) { |e|
          expect_clean_chain(e)
          expect(e.cause_error).to be_nil
        }
    end

    it 'warns and reports a malformed dependency graph by its class only' do
      File.write(File.join(@index, 'dependency_graph.json'), malformed)
      state = Woods::MCP::BootstrapState.new
      config = Woods::Configuration.new.tap { |c| c.graph_store = :in_memory }
      expect do
        described_class.send(:hydrated_graph_store, config, Woods::IndexArtifact.new(@index), state)
      end.to output(/graph hydration failed \(JSON::ParserError\)/).to_stderr
      expect(JSON.generate(state.to_h)).not_to include(marker)
      expect(state.to_h[:hydration_failures]).to eq(graph: 'JSON::ParserError')
    end

    it 'keeps the message of a failure that is not a parse error' do
      state = Woods::MCP::BootstrapState.new
      state.record_hydration_failure(:vector, Woods::IndexFile::Refused.new(:symlink, 'dumps'))
      expect(state.to_h[:hydration_failures])
        .to eq(vector: 'Woods::IndexFile::Refused: symlink below the index root: dumps')
    end
  end
end
