# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'pathname'
require 'tmpdir'
require 'woods'
require 'woods/dependency_graph'
require 'woods/embedding/corpus'
require 'woods/extraction/flow_reach'
require 'woods/flow_document'
require 'woods/flow_precomputer'
require 'woods/index_artifact'
require 'woods/mcp/bootstrapper'
require 'woods/mcp/server'
require 'woods/resolved_config'
require 'woods/storage/snapshotter'

# Index reads whose content can reach an MCP client or an export go through
# Woods::IndexFile: a symlink below the root, a final entry that is not a
# regular file, and a content-supplied path that is absolute or leaves the
# root are refused, in each caller's own corrupt-artifact contract, and no
# byte of the file outside the index (or its absolute path) reaches a result
# or a message.
RSpec.describe 'Index reads refuse untrusted paths' do
  let(:marker) { 'OUTSIDE-INDEX-MARKER' }

  around do |example|
    Dir.mktmpdir('woods-untrusted-paths') do |dir|
      @base = dir
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p(@outside)
      example.run
    end
  end

  def outside_file(name, content)
    File.join(@outside, name).tap { |path| File.write(path, content) }
  end

  def expect_clean(text)
    expect(text).not_to include(marker)
    expect(text).not_to include(@base)
  end

  # Replace +path+ (a file) with the form under test, pointing outside.
  def damage_file(form, path, outside_content)
    FileUtils.rm_rf(path)
    case form
    when :symlinked_file then File.symlink(outside_file(File.basename(path), outside_content), path)
    when :symlinked_directory
      dir = File.dirname(path)
      moved = File.join(@outside, "dir-#{File.basename(dir)}")
      FileUtils.mv(dir, moved)
      File.write(File.join(moved, File.basename(path)), outside_content)
      File.symlink(moved, dir)
    when :non_regular then FileUtils.mkdir_p(path)
    end
  end

  def flow_doc(entry_point, unit)
    JSON.generate(Woods::FlowDocument.new(entry_point: entry_point,
                                          steps: [{ unit: unit, type: 'model', operations: [] }]).to_h)
  end

  describe 'a precomputed flow document served by trace_flow' do
    let(:index_dir) { File.join(@base, 'index') }
    let(:doc_path) { File.join(index_dir, 'flows', 'PostsController_index.json') }

    before do
      FileUtils.cp_r(File.expand_path('fixtures/woods', __dir__), index_dir)
      FileUtils.mkdir_p(File.dirname(doc_path))
      File.write(doc_path, flow_doc('PostsController#index', 'PrecomputedStep'))
    end

    def trace
      server = Woods::MCP::Server.build(index_dir: index_dir, response_format: :json, warmup: false)
      request = { jsonrpc: '2.0', id: 1, method: 'tools/call',
                  params: { name: 'trace_flow', arguments: { entry_point: 'PostsController#index' } } }
      server.handle_json(JSON.generate(request))
    end

    it 'serves a healthy precomputed document' do
      expect(trace).to include('PrecomputedStep')
    end

    %i[symlinked_file symlinked_directory non_regular].each do |form|
      it "reassembles the flow from the units instead of serving a #{form.to_s.tr('_', ' ')} document" do
        damage_file(form, doc_path, flow_doc('PostsController#index', marker))
        text = trace
        expect(JSON.parse(text).dig('result', 'isError')).to be(false)
        expect(text).to include('PostsController#index').and(include('Post'))
        expect(text).not_to include('PrecomputedStep')
        expect_clean(text)
      end
    end
  end

  # The previous flow index's values name documents; an incremental run
  # reads them only inside the payload.
  shared_examples 'a reader of documents named by the previous flow index' do
    let(:payload) { File.join(@base, 'payload') }
    let(:relative) { 'flows/PostsController_show.json' }

    before do
      FileUtils.mkdir_p(File.join(payload, 'flows'))
      File.write(File.join(payload, relative), flow_doc('PostsController#show', 'Tracker'))
    end

    it 'reads a healthy document' do
      expect(healthy?).to be(true)
    end

    { absolute: 'index path is absolute', escapes: 'index path leaves the index root' }.each do |form, message|
      it "refuses a #{form} value, naming neither the value nor the file" do
        outside = outside_file('doc.json', flow_doc('PostsController#show', marker))
        value = form == :absolute ? outside : "../outside/#{File.basename(outside)}"
        expect { read_with(value) }.to raise_error(Woods::ExtractionError) { |error|
          expect(error.message).to include(message)
          expect_clean(error.message)
        }
      end
    end

    %i[symlinked_file symlinked_directory non_regular].each do |form|
      it "refuses a #{form.to_s.tr('_', ' ')} document" do
        damage_file(form, File.join(payload, relative), flow_doc('PostsController#show', marker))
        expect { read_with(relative) }.to raise_error(Woods::ExtractionError) { |error| expect_clean(error.message) }
      end
    end
  end

  describe Woods::Extraction::FlowReach do
    it_behaves_like 'a reader of documents named by the previous flow index' do
      def read_with(value)
        described_class.new(payload_dir: Pathname.new(payload), index_entries: { 'PostsController#show' => value })
                       .controllers_through(['Tracker'])
      end

      def healthy?
        read_with(relative) == Set['PostsController']
      end
    end

    it 'refuses a symlinked flow inverse' do
      payload = File.join(@base, 'payload')
      FileUtils.mkdir_p(File.join(payload, 'flows'))
      File.symlink(outside_file('by_unit.json', JSON.generate(marker => {})), File.join(payload, 'flows/by_unit.json'))
      reach = described_class.new(payload_dir: Pathname.new(payload), index_entries: {})
      expect { reach.controllers_through(['Tracker']) }.to raise_error(Woods::ExtractionError) { |error|
        expect(error.message).to include('symlink below the index root: flows/by_unit.json')
        expect_clean(error.message)
        expect(error.cause).to be_nil
      }
    end
  end

  describe Woods::FlowPrecomputer do
    def precomputer
      described_class.new(units: [], graph: Woods::DependencyGraph.new, output_dir: payload)
    end

    it_behaves_like 'a reader of documents named by the previous flow index' do
      def read_with(value)
        File.write(File.join(payload, 'flows', 'flow_index.json'), JSON.generate('PostsController#show' => value))
        precomputer.recompute_delta(touched_units: [])
      end

      def healthy?
        read_with(relative)
        JSON.parse(File.read(File.join(payload, 'flows', 'by_unit.json'))) ==
          { 'Tracker' => { 'model' => ['PostsController#show'] } }
      end
    end

    it 'refuses a symlinked previous flow index' do
      payload = File.join(@base, 'payload')
      FileUtils.mkdir_p(File.join(payload, 'flows'))
      File.symlink(outside_file('flow_index.json', JSON.generate("#{marker}#x" => 'flows/x.json')),
                   File.join(payload, 'flows/flow_index.json'))
      subject = described_class.new(units: [], graph: Woods::DependencyGraph.new, output_dir: payload)
      expect { subject.recompute_delta(touched_units: []) }.to raise_error(Woods::ExtractionError) { |error|
        expect(error.message).to include('symlink below the index root: flows/flow_index.json')
        expect_clean(error.message)
        expect(error.cause).to be_nil
      }
    end
  end

  describe Woods::IndexArtifact do
    let(:root) { File.join(@base, 'index') }
    let(:artifact) { described_class.new(root) }
    let(:dump_name) { '2026-11-15T00-00-00Z' }

    before do
      FileUtils.mkdir_p(File.join(root, 'dumps', dump_name))
      File.write(File.join(root, 'dumps', 'latest'), dump_name)
    end

    def expect_refused(message, &block)
      expect(&block).to raise_error(Woods::IndexFile::Refused) { |error|
        expect(error.message).to include(message)
        expect_clean(error.message)
      }
    end

    it 'resolves a healthy pointer, and nil for a missing, blank or stale one' do
      expect(artifact.latest_dump_path).to eq(Pathname.new(File.join(root, 'dumps', dump_name)))
      File.write(File.join(root, 'dumps', 'latest'), "  \n")
      expect(artifact.latest_dump_path).to be_nil
      File.write(File.join(root, 'dumps', 'latest'), 'gone')
      expect(artifact.latest_dump_path).to be_nil
      File.unlink(File.join(root, 'dumps', 'latest'))
      expect(artifact.latest_dump_path).to be_nil
    end

    it 'refuses a pointer that names anything but one entry of dumps/' do
      [@outside, '../outside', 'a/b', '..'].each do |name|
        File.write(File.join(root, 'dumps', 'latest'), name)
        expect_refused('index path') { artifact.latest_dump_path }
      end
    end

    # The documented layout lets dumps/ and the dump directory be links that
    # resolve inside the index root, as validate_dump_dir! and
    # Generation#payload_dir do; a link resolving outside is refused.
    it 'serves a dump directory or dumps/ that is a link resolving inside the index root' do
      FileUtils.mv(File.join(root, 'dumps', dump_name), File.join(root, 'kept-dump'))
      File.symlink(File.join(root, 'kept-dump'), File.join(root, 'dumps', dump_name))
      expect(artifact.latest_dump_path).to eq(Pathname.new(File.join(root, 'dumps', dump_name)))

      FileUtils.mv(File.join(root, 'dumps'), File.join(root, 'kept-dumps'))
      File.symlink(File.join(root, 'kept-dumps'), File.join(root, 'dumps'))
      expect(artifact.latest_dump_path).to eq(Pathname.new(File.join(root, 'dumps', dump_name)))
    end

    it 'refuses a dump directory or dumps/ that resolves outside the index root, and a symlinked pointer' do
      FileUtils.rm_rf(File.join(root, 'dumps', dump_name))
      File.symlink(@outside, File.join(root, 'dumps', dump_name))
      expect_refused("index path leaves the index root: dumps/#{dump_name}") { artifact.latest_dump_path }

      File.unlink(File.join(root, 'dumps', dump_name))
      File.unlink(File.join(root, 'dumps', 'latest'))
      File.symlink(outside_file('latest', dump_name), File.join(root, 'dumps', 'latest'))
      expect_refused('symlink below the index root: latest') { artifact.latest_dump_path }

      FileUtils.mv(File.join(root, 'dumps'), File.join(@outside, 'dumps'))
      File.symlink(File.join(@outside, 'dumps'), File.join(root, 'dumps'))
      expect_refused('index path leaves the index root: dumps') { artifact.latest_dump_path }
    end

    it 'refuses a file below a contained dump directory that is a symlink' do
      embedded = File.join(root, 'dumps', dump_name, 'woods.json')
      FileUtils.mv(File.join(root, 'dumps', dump_name), File.join(root, 'kept-dump'))
      File.symlink(File.join(root, 'kept-dump'), File.join(root, 'dumps', dump_name))
      File.symlink(outside_file('woods.json', JSON.generate('note' => marker)), embedded)
      expect_refused('symlink below the index root: woods.json') { artifact.read_config }
    end

    it 'refuses a symlinked embedded config and still reads a healthy one' do
      embedded = File.join(root, 'dumps', dump_name, 'woods.json')
      File.write(embedded, JSON.generate('dimension' => 4))
      expect(artifact.read_config).to eq('dimension' => 4)
      File.unlink(embedded)
      File.symlink(outside_file('woods.json', JSON.generate('note' => marker)), embedded)
      expect_refused('symlink below the index root: woods.json') { artifact.read_config }
    end
  end

  describe 'vector and metadata dumps' do
    let(:root) { File.join(@base, 'index') }

    around do |example|
      original = Woods.configuration
      Woods.configuration = Woods::Configuration.new
      Woods.configuration.vector_store = :in_memory
      Woods.configuration.metadata_store = :in_memory
      Woods.configuration.graph_store = :in_memory
      Woods.configuration.embedding_provider = :ollama
      Woods.configuration.embedding_options = { host: 'http://127.0.0.1:19999', model: 'nomic-embed-text',
                                                dimension: 4 }
      example.run
    ensure
      Woods.configuration = original
    end

    def write_dump
      artifact = Woods::IndexArtifact.new(root)
      resolved = Woods::ResolvedConfig.from_configuration(Woods.configuration)
      vectors = Woods::Storage::VectorStore::InMemory.new
      vectors.store('Foo', [0.5, 0.5, 0.5, 0.5], { 'type' => 'model' })
      metadata = Woods::Storage::MetadataStore::InMemory.new
      metadata.store('Foo', { 'type' => 'model' })
      dump_dir = artifact.new_dump_dir
      Woods::Storage::Snapshotter::Vector.dump(vectors, artifact, dump_dir, resolved_config: resolved)
      Woods::Storage::Snapshotter::Metadata.dump(metadata, artifact, dump_dir, resolved_config: resolved)
      artifact.write_config(resolved.to_snapshot_json)
      artifact.promote(dump_dir)
      dump_dir
    end

    { 'vectors.bin' => Woods::Storage::Snapshotter::Vector,
      'metadata.msgpack' => Woods::Storage::Snapshotter::Metadata }.each do |file, snapshotter|
      it "refuses a symlinked #{file} and records a hydration failure at boot" do
        dump_dir = write_dump
        FileUtils.mv(dump_dir.join(file), File.join(@outside, file))
        File.symlink(File.join(@outside, file), dump_dir.join(file))

        expect { snapshotter.load_dump_dir(dump_dir) }
          .to raise_error(Woods::IndexFile::Refused, "symlink below the index root: #{file}")
        state = nil
        expect { _, state = Woods::MCP::Bootstrapper.build_retriever(index_dir: root) }
          .to output(/hydration failed \(Woods::IndexFile::Refused: symlink below the index root: #{file}\)/)
          .to_stderr
        expect(state.to_h.to_s).not_to include(@base)
      end
    end
  end

  describe 'a refused dumps/latest pointer at boot and on reload' do
    let(:root) { File.join(@base, 'index') }

    around do |example|
      original = Woods.configuration
      Woods.configuration = Woods::Configuration.new
      Woods.configuration.vector_store = :in_memory
      Woods.configuration.metadata_store = :in_memory
      Woods.configuration.graph_store = :in_memory
      Woods.configuration.embedding_provider = :ollama
      Woods.configuration.embedding_options = { host: 'http://127.0.0.1:19999', model: 'nomic-embed-text',
                                                dimension: 4 }
      example.run
    ensure
      Woods.configuration = original
    end

    def promote_dump
      artifact = Woods::IndexArtifact.new(root)
      resolved = Woods::ResolvedConfig.from_configuration(Woods.configuration)
      dump_dir = artifact.new_dump_dir
      Woods::Storage::Snapshotter::Vector.dump(Woods::Storage::VectorStore::InMemory.new, artifact, dump_dir,
                                               resolved_config: resolved)
      Woods::Storage::Snapshotter::Metadata.dump(Woods::Storage::MetadataStore::InMemory.new, artifact, dump_dir,
                                                 resolved_config: resolved)
      artifact.write_config(resolved.to_snapshot_json)
      artifact.promote(dump_dir)
      dump_dir
    end

    def link_dump(dump_dir)
      FileUtils.mv(dump_dir, File.join(@outside, 'dump'))
      File.symlink(File.join(@outside, 'dump'), dump_dir)
    end

    it 'fails boot with the one-line bootstrap error, naming no absolute path' do
      link_dump(promote_dump)
      expect { Woods::MCP::Bootstrapper.build_retriever(index_dir: root) }
        .to raise_error(Woods::MCP::UnsupportedArtifact, %r{\Aindex path leaves the index root: dumps/}) { |error|
          expect(error.cause).to be_nil
          expect(error.message).not_to include(@base)
          expect(error.details).to eq({})
        }
    end

    it 'fails boot the same way over a symlinked woods.json' do
      promote_dump
      config = File.join(root, 'woods.json')
      File.rename(config, File.join(@outside, 'woods.json'))
      File.symlink(File.join(@outside, 'woods.json'), config)
      FileUtils.rm_f(Dir.glob(File.join(root, 'dumps', '*', 'woods.json')))
      expect { Woods::MCP::Bootstrapper.build_retriever(index_dir: root) }
        .to raise_error(Woods::MCP::UnsupportedArtifact, /\Asymlink below the index root: woods\.json/) { |error|
          expect(error.cause).to be_nil
        }
    end

    it 'degrades a reload and keeps serving' do
      dump_dir = promote_dump
      retriever, state = Woods::MCP::Bootstrapper.build_retriever(index_dir: root)
      link_dump(dump_dir)
      expect { Woods::MCP::Bootstrapper.reload_stores!(retriever, index_dir: root, state: state) }
        .to raise_error(Woods::MCP::ReloadDegraded, /promoted dump pointer refused: index path leaves the index root/)
    end
  end

  # The documented layout lets the payload pointer name a link that resolves
  # inside the index root (Generation#payload_dir checks it by realpath).
  # That resolved directory is then the root for everything below it, so a
  # link below the payload directory is refused even when it stays inside.
  describe 'the payload directory as the root' do
    let(:root) { File.join(@base, 'index') }

    before do
      FileUtils.mkdir_p(File.join(root, 'payloads'))
      FileUtils.cp_r(File.expand_path('fixtures/woods', __dir__), File.join(root, 'payloads', 'real'))
      File.symlink(File.join(root, 'payloads', 'real'), File.join(root, 'payloads', 'current'))
      File.write(File.join(root, 'generation.json'),
                 JSON.generate('number' => 1, 'token' => 'contained', 'payload' => 'payloads/current'))
    end

    it 'serves a payload pointer that names a link resolving inside the index root' do
      reader = Woods::MCP::IndexReader.new(root)
      expect(reader.payload_dir.to_s).to eq(File.join(root, 'payloads', 'current'))
      expect(reader.find_unit('Post').fetch('identifier')).to eq('Post')
      expect(reader.summary).to be_a(String)
    end

    it 'refuses a link below the payload directory, even one that stays inside the index root' do
      models = File.join(root, 'payloads', 'real', 'models')
      FileUtils.mv(models, File.join(root, 'kept-models'))
      File.symlink(File.join(root, 'kept-models'), models)

      reader = Woods::MCP::IndexReader.new(root)
      expect { reader.find_unit('Post') }
        .to raise_error(IOError, 'symlink unit directory: models') { |e| expect(e.cause).to be_nil }
    end
  end

  describe Woods::Embedding::Corpus do
    let(:root) { File.join(@base, 'index') }

    before do
      FileUtils.mkdir_p(File.join(root, 'models'))
      File.write(File.join(root, 'models', 'Post.json'), JSON.generate('identifier' => 'Post', 'type' => 'model'))
    end

    it 'loads a healthy legacy index' do
      expect(described_class.new(root).load.map { |unit| unit['identifier'] }).to eq(['Post'])
    end

    it 'refuses a symlinked unit file instead of embedding or skipping it' do
      File.symlink(outside_file('unit.json', JSON.generate('identifier' => marker, 'type' => 'model')),
                   File.join(root, 'models', 'Linked.json'))
      expect { described_class.new(root).load }.to raise_error(Woods::Embedding::Corpus::Incomplete) { |error|
        expect(error.message).to include('symlink below the index root: models/Linked.json')
        expect_clean(error.message)
      }
    end

    it 'refuses a linked type directory instead of silently embedding without its units' do
      FileUtils.mkdir_p(File.join(@outside, 'services'))
      File.write(File.join(@outside, 'services', 'Billing.json'),
                 JSON.generate('identifier' => marker, 'type' => 'service'))
      File.symlink(File.join(@outside, 'services'), File.join(root, 'services'))
      expect { described_class.new(root).load }.to raise_error(Woods::Embedding::Corpus::Incomplete) { |error|
        expect(error.message).to include('symlink below the index root: services')
        expect_clean(error.message)
      }
    end

    it 'still loads beside a dumps/ directory that is a link' do
      FileUtils.mkdir_p(File.join(root, 'kept-dumps'))
      File.symlink(File.join(root, 'kept-dumps'), File.join(root, 'dumps'))
      expect(described_class.new(root).load.map { |unit| unit['identifier'] }).to eq(['Post'])
    end

    it 'refuses a FIFO named like a unit file instead of blocking on it' do
      File.mkfifo(File.join(root, 'models', 'Fifo.json'))
      expect { described_class.new(root).load }
        .to raise_error(Woods::Embedding::Corpus::Incomplete, %r{not a regular file in the index: models/Fifo\.json})
    end
  end

  describe 'the type index behind an untyped lookup' do
    let(:index_dir) { File.join(@base, 'index') }

    before do
      FileUtils.cp_r(File.expand_path('fixtures/woods', __dir__), index_dir)
      path = File.join(index_dir, 'models', '_index.json')
      File.unlink(path)
      File.symlink(outside_file('_index.json', JSON.generate([{ 'identifier' => marker }])), path)
    end

    it 'refuses a symlinked _index.json' do
      expect { Woods::MCP::IndexReader.new(index_dir).find_unit('Post') }
        .to raise_error(IOError, 'symlink below the index root: models/_index.json')
    end

    it 'answers corrupt_artifact from lookup and leaks nothing' do
      server = Woods::MCP::Server.build(index_dir: index_dir, response_format: :json, warmup: false)
      request = { jsonrpc: '2.0', id: 1, method: 'tools/call',
                  params: { name: 'lookup', arguments: { identifier: 'Post' } } }
      text = server.handle_json(JSON.generate(request))
      expect(JSON.parse(text).dig('result', '_meta', 'error_code')).to eq('corrupt_artifact')
      expect_clean(text)
    end
  end
end
