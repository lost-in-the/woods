# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/index_file'
require 'woods/embedding/indexer'
require 'woods/embedding/text_preparer'
require 'woods/storage/vector_store'

# woods:embed reads every unit file in the index directory and sends its
# source to the embedding provider. A symlinked or non-regular unit file is
# refused before anything is embedded; its target never reaches the provider.
RSpec.describe Woods::Embedding::Indexer, 'reads of untrusted index paths' do
  let(:secret) { 'OUTSIDE-SECRET-CONTENT' }

  let(:provider_class) do
    Class.new do
      attr_reader :texts

      def initialize
        @texts = []
      end

      def embed(text)
        @texts << text
        [0.1, 0.2]
      end

      def embed_batch(texts)
        @texts.concat(texts)
        Array.new(texts.length) { [0.1, 0.2] }
      end
    end
  end
  let(:provider) { provider_class.new }
  let(:vector_store) { Woods::Storage::VectorStore::InMemory.new }

  def unit(identifier, source)
    { 'type' => 'model', 'identifier' => identifier, 'file_path' => "app/models/#{identifier.downcase}.rb",
      'source_code' => source, 'dependencies' => [], 'chunks' => [], 'source_hash' => identifier }
  end

  around do |example|
    Dir.mktmpdir do |dir|
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([File.join(@index, 'models'), @outside])
      File.write(File.join(@index, 'models', 'Post.json'), JSON.generate(unit('Post', 'class Post; end')))
      File.write(File.join(@outside, 'unit.json'), JSON.generate(unit('Leak', secret)))
      example.run
    end
  end

  let(:indexer) do
    described_class.new(provider: provider, text_preparer: Woods::Embedding::TextPreparer.new,
                        vector_store: vector_store, output_dir: @index, chunker: nil)
  end

  it 'refuses a unit file that is a symlink before embedding anything' do
    File.symlink(File.join(@outside, 'unit.json'), File.join(@index, 'models', 'Leak.json'))
    expect { indexer.index_all }.to raise_error(Woods::IndexFile::Refused, %r{models/Leak\.json})
    expect(provider.texts.join).not_to include(secret)
    expect(vector_store.count).to eq(0)
  end

  it 'stops on a type directory linked outside the index instead of skipping it' do
    FileUtils.mkdir_p(File.join(@outside, 'services'))
    FileUtils.cp(File.join(@outside, 'unit.json'), File.join(@outside, 'services', 'Leak.json'))
    File.symlink(File.join(@outside, 'services'), File.join(@index, 'services'))
    expect { indexer.index_all }.to raise_error(Woods::IndexFile::Refused, 'index path leaves the index root: services')
    expect(provider.texts.join).not_to include(secret)
  end

  it 'embeds through a directory link that resolves inside the index (must keep)' do
    File.symlink(File.join(@index, 'models'), File.join(@index, 'models-alias'))
    expect(indexer.index_incremental[:processed]).to eq(1)
  end

  it 'refuses a unit file that is a FIFO without blocking' do
    File.mkfifo(File.join(@index, 'models', 'Fifo.json'))
    expect { indexer.index_all }.to raise_error(Woods::IndexFile::Refused, /not a regular file/)
  end

  it 'reads a symlinked checkpoint as a corrupt one, and refuses to write through it' do
    outside_checkpoint = File.join(@outside, 'checkpoint.json')
    File.write(outside_checkpoint, JSON.generate('Post' => 'Post'))
    File.symlink(outside_checkpoint, File.join(@index, 'checkpoint.json'))
    expect { indexer.index_incremental }.to raise_error(Woods::IndexFile::Refused, /checkpoint\.json/)
    expect(provider.texts.join).to include('class Post; end')
    expect(File.read(outside_checkpoint)).to eq(JSON.generate('Post' => 'Post'))
  end

  it 'embeds healthy units through a symlinked index root (must keep)' do
    root_link = "#{@index}-link"
    File.symlink(@index, root_link)
    linked = described_class.new(provider: provider, text_preparer: Woods::Embedding::TextPreparer.new,
                                 vector_store: vector_store, output_dir: root_link, chunker: nil)
    expect(linked.index_incremental[:processed]).to eq(1)
    expect(provider.texts.join).to include('class Post; end')
  end
end
