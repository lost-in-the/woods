# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'pathname'
require 'tmpdir'
require 'woods'
require 'woods/dependency_graph'
require 'woods/embedding/indexer'
require 'woods/embedding/text_preparer'
require 'woods/extractor'
require 'woods/flow_assembler'
require 'woods/index_artifact'
require 'woods/index_file'
require 'woods/mcp/index_reader'
require 'woods/mcp/server'
require 'woods/session_tracer/file_store'
require 'woods/storage/snapshotter/vector'
require 'woods/temporal/json_snapshot_store'

# The rule "no symlink below the root, only regular files" is applied by
# Woods::IndexFile at every site that reads the index directory. The same
# damage forms go through each of those entry points here, so they cannot
# drift apart. Two contracts differ on purpose and are stated per entry:
# a precomputed flow document that is refused answers nil (trace_flow
# reassembles), and a dump directory may be a link that resolves inside the
# index root.
RSpec.describe 'The index read guards agree' do
  let(:marker) { 'OUTSIDE-INDEX-MARKER' }

  around do |example|
    Dir.mktmpdir('woods-guards-agree') do |dir|
      @root = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p(@outside)
      FileUtils.cp_r(File.expand_path('fixtures/woods', __dir__), @root)
      FileUtils.mkdir_p(File.join(@root, 'flows'))
      File.write(File.join(@root, 'flows', 'PostsController_index.json'),
                 JSON.generate('entry_point' => 'PostsController#index', 'steps' => []))
      example.run
    end
  end

  before do
    stub_const('Rails', double('Rails'))
    allow(Rails).to receive(:root).and_return(Pathname.new(@root))
    allow(Rails).to receive(:logger).and_return(double('Logger').as_null_object)
    @original_config = Woods.configuration
    Woods.configuration = Woods::Configuration.new
  end

  after { Woods.configuration = @original_config }

  def promote_dump(root)
    artifact = Woods::IndexArtifact.new(root)
    dump_dir = artifact.new_dump_dir
    artifact.promote(dump_dir)
    store = Woods::Storage::VectorStore::InMemory.new
    store.store('Post', [0.1, 0.2], {})
    Woods::Storage::Snapshotter::Vector.dump(store, artifact, dump_dir)
    "dumps/#{dump_dir.basename}/vectors.bin"
  end

  def graph(root)
    Woods::DependencyGraph.from_h(JSON.parse(File.read(File.join(root, 'dependency_graph.json'))))
  end

  file_forms = %i[file_link_outside file_link_inside directory_entry fifo].freeze
  all_forms = (file_forms + %i[directory_link_outside directory_link_inside]).freeze

  # name => [forms, contract, setup (returns the damaged file's relative path), read]
  guards = {
    'Woods::IndexFile.read' => [all_forms, :raise, ->(_root) { 'models/Post_a5554622.json' },
                                ->(root) { Woods::IndexFile.read(root, 'models/Post_a5554622.json') }],
    'IndexReader#find_unit' => [all_forms, :raise, ->(_root) { 'models/Post_a5554622.json' },
                                ->(root) { Woods::MCP::IndexReader.new(root).find_unit('Post') }],
    'IndexReader#list_units' => [all_forms, :raise, ->(_root) { 'models/_index.json' },
                                 ->(root) { Woods::MCP::IndexReader.new(root).list_units(type: 'model').first }],
    'FlowAssembler unit read' => [all_forms, :raise, ->(_root) { 'controllers/PostsController_517acb6e.json' },
                                  lambda { |root|
                                    Woods::FlowAssembler.new(graph: graph(root), extracted_dir: root)
                                                        .assemble('PostsController#index').steps.first
                                  }],
    'Server precomputed flow document' => [all_forms, :nil, ->(_root) { 'flows/PostsController_index.json' },
                                           lambda { |root|
                                             Woods::MCP::Server.send(:load_precomputed_flow, root,
                                                                     'PostsController#index')
                                           }],
    'JsonSnapshotStore#find' => [all_forms, :raise,
                                 lambda { |root|
                                   Woods::Temporal::JsonSnapshotStore.new(dir: root)
                                                                     .capture({ 'git_sha' => 'aaa1111' }, [])
                                   'snapshots/aaa1111.json'
                                 },
                                 ->(root) { Woods::Temporal::JsonSnapshotStore.new(dir: root).find('aaa1111') }],
    'Snapshotter::Vector dump file' => [all_forms - %i[directory_link_inside], :raise,
                                        ->(root) { promote_dump(root) },
                                        lambda { |root|
                                          Woods::Storage::Snapshotter::Vector
                                            .load_or_empty(Woods::IndexArtifact.new(root))
                                            .search([0.1, 0.2], limit: 1).first
                                        }],
    'SessionTracer::FileStore#read' => [file_forms, :raise,
                                        lambda { |root|
                                          Woods::SessionTracer::FileStore.new(base_dir: root)
                                                                         .record('abc', 'path' => '/posts')
                                          'abc.jsonl'
                                        },
                                        lambda { |root|
                                          Woods::SessionTracer::FileStore.new(base_dir: root).read('abc').first
                                        }],
    'Embedding::Indexer unit read' => [file_forms, :raise, ->(_root) { 'models/Post_a5554622.json' },
                                       lambda { |root|
                                         provider = Class.new { def embed_batch(texts) = texts.map { [0.1, 0.2] } }
                                         Woods::Embedding::Indexer.new(
                                           provider: provider.new, text_preparer: Woods::Embedding::TextPreparer.new,
                                           vector_store: Woods::Storage::VectorStore::InMemory.new,
                                           output_dir: root, chunker: nil
                                         ).index_incremental[:processed].positive? || nil
                                       }],
    'Extractor type listing rebuild' => [all_forms, :raise, ->(_root) { 'models/Post_a5554622.json' },
                                         lambda { |root|
                                           Woods::Extractor.new(output_dir: root)
                                                           .send(:regenerate_type_index, :models)
                                           JSON.parse(File.read(File.join(root, 'models', '_index.json'))).first
                                         }]
  }.freeze

  def outside_copy(path)
    File.join(@outside, File.basename(path)).tap do |copy|
      bytes = File.binread(path)
      bytes = bytes.start_with?('{') ? bytes.sub('{', %({"note":"#{marker}",)) : marker.b + bytes
      File.binwrite(copy, bytes)
    end
  end

  def damage(form, relative)
    path = File.join(@root, relative)
    case form
    when :file_link_outside
      copy = outside_copy(path)
      File.unlink(path)
      File.symlink(copy, path)
    when :file_link_inside then move_and_link(path, File.join(@root, "kept-#{File.basename(path)}"))
    when :directory_link_outside then move_and_link(File.dirname(path), File.join(@outside, 'dir'))
    when :directory_link_inside then move_and_link(File.dirname(path), File.join(@root, 'kept-dir'))
    when :directory_entry
      File.unlink(path)
      FileUtils.mkdir_p(path)
    when :fifo
      File.unlink(path)
      File.mkfifo(path)
    end
  end

  def move_and_link(path, target)
    FileUtils.mv(path, target)
    File.symlink(target, path)
  end

  guards.each do |name, (forms, contract, setup, read)|
    describe name do
      before { @relative = instance_exec(@root, &setup) }

      it 'reads a healthy file' do
        expect(instance_exec(@root, &read)).not_to be_nil
      end

      forms.each do |form|
        it "refuses a #{form.to_s.tr('_', ' ')}" do
          damage(form, @relative)
          if contract == :nil
            expect(instance_exec(@root, &read)).to be_nil
          else
            expect { instance_exec(@root, &read) }.to raise_error(IOError) { |error|
              expect(error.message).not_to include(marker)
              expect(error.message).not_to include(File.dirname(@root))
              expect(error.cause).to be_nil
            }
          end
        end
      end
    end
  end

  describe 'Snapshotter::Vector dump file' do
    it 'reads a dump directory that is a link resolving inside the index root' do
      relative = promote_dump(@root)
      move_and_link(File.join(@root, File.dirname(relative)), File.join(@root, 'kept-dump'))
      expect(Woods::Storage::Snapshotter::Vector.load_or_empty(Woods::IndexArtifact.new(@root)).count).to eq(1)
    end
  end
end
