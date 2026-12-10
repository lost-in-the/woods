# frozen_string_literal: true

require 'spec_helper'
require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'
require 'woods/embedding/indexer'
require 'woods/embedding/text_preparer'
require 'woods/index_artifact'
require 'woods/storage/metadata_store'
require 'woods/storage/snapshotter'
require 'woods/storage/vector_store'

# A dumps/latest pointer the index read refuses (here: a dump directory that
# is a link resolving outside the index) stops an embed before it promotes a
# new dump, and woods:embed reports it as one operator line, not a backtrace.
RSpec.describe 'Embedding over a refused dump pointer' do
  let(:root) { File.expand_path('../..', __dir__) }

  around do |example|
    Dir.mktmpdir('woods-refused-pointer') do |dir|
      @base = dir
      @output = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@output, @outside])
      example.run
    end
  end

  # Stands in for an embedding provider: two dimensions, one vector per text.
  def provider
    Object.new.tap { |stub| def stub.embed_batch(texts) = texts.map { [0.1, 0.2] } }
  end

  def indexer
    Woods::Embedding::Indexer.new(provider: provider, text_preparer: Woods::Embedding::TextPreparer.new,
                                  vector_store: Woods::Storage::VectorStore::InMemory.new,
                                  metadata_store: Woods::Storage::MetadataStore::InMemory.new,
                                  output_dir: @output, batch_size: 1)
  end

  def write_unit(identifier)
    source = "class #{identifier}; end"
    File.write(File.join(@output, "#{identifier}.json"),
               JSON.generate(type: 'model', identifier: identifier, file_path: "#{identifier}.rb",
                             source_code: source, source_hash: Digest::SHA256.hexdigest(source),
                             dependencies: [], chunks: []))
  end

  def dumps
    File.join(@output, 'dumps')
  end

  # Embed once, then swap the promoted dump directory for a link out of the index.
  def promote_and_link_outside
    write_unit('Keep')
    indexer.index_all
    name = File.read(File.join(dumps, 'latest')).strip
    FileUtils.mv(File.join(dumps, name), File.join(@outside, name))
    File.symlink(File.join(@outside, name), File.join(dumps, name))
    write_unit('Added')
    name
  end

  it 'refuses a full and an incremental run before promoting a new dump' do
    name = promote_and_link_outside
    before = Dir.children(dumps).sort

    %i[index_all index_incremental].each do |run|
      expect { indexer.public_send(run) }
        .to raise_error(Woods::IndexFile::Refused, "index path leaves the index root: dumps/#{name}")
    end
    expect(File.read(File.join(dumps, 'latest')).strip).to eq(name)
    expect(Dir.children(dumps).sort).to eq(before)
  end

  %w[woods:embed woods:embed_incremental].each do |task|
    it "fails #{task} with one operator line and no backtrace" do
      name = promote_and_link_outside
      rakefile = File.join(@base, 'Rakefile')
      File.write(rakefile, <<~RUBY)
        $LOAD_PATH.unshift(#{File.join(root, 'lib').inspect})
        require 'rake'
        require 'woods'
        require 'woods/tasks'
        require 'woods/embedding/indexer'
        require 'woods/embedding/text_preparer'

        module Rails
          def self.version = '8.0.0'
          def self.root = Pathname.new(#{@base.inspect})
        end

        provider = Object.new
        def provider.embed_batch(texts) = texts.map { [0.1, 0.2] }
        Woods::Tasks.define_singleton_method(:build_embed_indexer) do
          Woods::Embedding::Indexer.new(provider: provider, text_preparer: Woods::Embedding::TextPreparer.new,
                                        vector_store: Woods::Storage::VectorStore::InMemory.new,
                                        metadata_store: Woods::Storage::MetadataStore::InMemory.new,
                                        output_dir: #{@output.inspect}, batch_size: 1)
        end

        task :environment
        load #{File.join(root, 'lib/tasks/woods.rake').inspect}
      RUBY
      env = { 'WOODS_IGNORE_WATCH' => '1', 'WOODS_OUTPUT' => @output }
      _out, err, status = Open3.capture3(env, RbConfig.ruby, File.join(root, 'bin/rake'), '--rakefile', rakefile,
                                         task, chdir: @base)

      expect(status.exitstatus).to eq(1)
      lines = err.lines.map(&:chomp).reject(&:empty?)
      expect(lines.grep(/refused/)).to eq(
        ["#{task} refused a file in the index: index path leaves the index root: dumps/#{name}. " \
         'Replace the link or rebuild that directory inside the index, then run it again.']
      )
      expect(err).not_to include('rake aborted', '.rb:', @outside)
    end
  end
end
