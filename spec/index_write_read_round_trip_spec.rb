# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'pathname'
require 'tmpdir'
require 'active_support'
require 'active_support/core_ext/time'
require 'woods'
require 'woods/extractor'
require 'woods/extracted_unit'
require 'woods/index_artifact'
require 'woods/index_file'
require 'woods/index_write'
require 'woods/embedding/indexer'
require 'woods/mcp/index_reader'
require 'woods/mcp/server'
require 'woods/storage/snapshotter/vector'
require 'woods/temporal/json_snapshot_store'
require 'woods/session_tracer/file_store'

# A write must never succeed where the read of the same file refuses. For
# each write family, each damaged form either refuses the write, or the
# write and the family's own read both succeed.
RSpec.describe 'Index writes and reads agree' do
  around do |example|
    Dir.mktmpdir do |dir|
      @root = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@root, @outside])
      original = Woods.configuration
      Woods.configuration = Woods::Configuration.new
      Woods.configuration.output_dir = @root
      example.run
    ensure
      Woods.configuration = original
    end
  end

  before do
    stub_const('Rails', double('Rails'))
    allow(Rails).to receive(:root).and_return(Pathname.new(@root))
    allow(Rails).to receive(:logger).and_return(double('Logger').as_null_object)
  end

  let(:post) do
    Woods::ExtractedUnit.new(type: :model, identifier: 'Post', file_path: 'app/models/post.rb')
                        .tap { |u| u.source_code = 'class Post; end' }
  end

  # name => [directory the family writes in (nil: the root), write, read, link kind its read accepts]
  families = {
    'unit files' => ['models',
                     lambda { |root|
                       File.write(File.join(root, 'manifest.json'), '{}')
                       Woods::Extractor.new(output_dir: root)
                                       .tap { |e| e.instance_variable_set(:@results, { models: [post] }) }
                                       .send(:write_results)
                     },
                     ->(root) { Woods::MCP::IndexReader.new(root).find_unit('Post') },
                     :none],
    'precomputed flows' => ['flows',
                            lambda { |root|
                              Woods::IndexWrite.write(root, 'flows/A_b.json',
                                                      JSON.generate('entry_point' => 'A#b', 'steps' => []))
                            },
                            ->(root) { Woods::MCP::Server.send(:load_precomputed_flow, root, 'A#b') },
                            :none],
    'snapshots' => ['snapshots',
                    lambda { |root|
                      Woods::Temporal::JsonSnapshotStore.new(dir: root).capture({ 'git_sha' => 'abc1234' }, [])
                    },
                    ->(root) { Woods::Temporal::JsonSnapshotStore.new(dir: root).find('abc1234') },
                    :none],
    'sessions' => ['sessions',
                   lambda { |root|
                     Woods::SessionTracer::FileStore.new(base_dir: File.join(root, 'sessions')).record('a', 'p' => 1)
                   },
                   lambda { |root|
                     Woods::SessionTracer::FileStore.new(base_dir: File.join(root, 'sessions')).read('a').first
                   },
                   :none],
    'dumps' => ['dumps',
                lambda { |root|
                  artifact = Woods::IndexArtifact.new(root)
                  dump = artifact.new_dump_dir
                  store = Woods::Storage::VectorStore::InMemory.new
                  store.store('Post', [0.1, 0.2], {})
                  Woods::Storage::Snapshotter::Vector.dump(store, artifact, dump)
                  artifact.promote(dump)
                },
                lambda { |root|
                  Woods::Storage::Snapshotter::Vector.load_or_empty(Woods::IndexArtifact.new(root))
                                                     .search([0.1, 0.2], limit: 1).first
                },
                :contained],
    'checkpoint' => [nil,
                     ->(root) { Woods::IndexWrite.write(root, 'checkpoint.json', '{"Post":"h"}') },
                     lambda { |root|
                       JSON.parse(Woods::IndexFile.read(root, 'checkpoint.json'))
                     },
                     :none]
  }.freeze

  def damage(form, directory)
    case form
    when :directory_link_inside
      FileUtils.mkdir_p(File.join(@root, "kept-#{directory}"))
      File.symlink(File.join(@root, "kept-#{directory}"), File.join(@root, directory))
    when :directory_link_outside
      File.symlink(@outside, File.join(@root, directory))
    end
  end

  def outcome(write, read)
    begin
      instance_exec(@root, &write)
    rescue Woods::IndexFile::Refused
      return :write_refused
    end
    result = begin
      instance_exec(@root, &read)
    rescue IOError
      nil
    end
    result.nil? ? :read_failed : :both_succeed
  end

  families.each do |name, (directory, write, read, accepted_link)|
    describe name do
      it 'writes and reads a healthy index' do
        expect(outcome(write, read)).to eq(:both_succeed)
      end

      next unless directory

      it 'refuses the write under a directory linked outside the index' do
        damage(:directory_link_outside, directory)
        expect(outcome(write, read)).to eq(:write_refused)
        expect(Dir.children(@outside)).to be_empty
      end

      expected_inside = accepted_link == :contained ? :both_succeed : :write_refused
      it "#{expected_inside == :both_succeed ? 'writes and reads' : 'refuses the write'} under a " \
         'directory linked inside the index' do
        damage(:directory_link_inside, directory)
        result = outcome(write, read)
        expect(result).to eq(expected_inside)
        expect(Dir.children(File.join(@root, "kept-#{directory}"))).to be_empty if result == :write_refused
      end
    end
  end

  it 'refuses to write a file through a link, and the read refuses it too' do
    File.symlink(File.join(@outside, 'checkpoint.json'), File.join(@root, 'checkpoint.json'))
    expect { Woods::IndexWrite.write(@root, 'checkpoint.json', '{}') }.to raise_error(Woods::IndexFile::Refused)
    expect { Woods::IndexFile.read(@root, 'checkpoint.json') }.to raise_error(Woods::IndexFile::Refused)
    expect(File.exist?(File.join(@outside, 'checkpoint.json'))).to be(false)
  end
end
