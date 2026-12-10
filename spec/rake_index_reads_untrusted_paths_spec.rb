# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'

# woods:embed, woods:validate, woods:stats and woods:flow read the index
# directory. A refused read (a symlink, a non-regular file) or a file that
# does not parse is reported in one line naming the index-relative file: no
# backtrace, no absolute path, no file bytes. Each task runs in its own Ruby
# process, as rake does.
RSpec.describe 'Rake task reads of untrusted index paths' do
  let(:gem_root) { File.expand_path('..', __dir__) }
  let(:fixture_dir) { File.expand_path('fixtures/woods', __dir__) }
  let(:secret) { 'OUTSIDE-SECRET-CONTENT' }

  around do |example|
    Dir.mktmpdir do |dir|
      @base = dir
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.cp_r(fixture_dir, @index)
      FileUtils.mkdir_p(@outside)
      File.write(File.join(@outside, 'secret.txt'), "#{secret}\n")
      example.run
    end
  end

  # Loads woods.rake with a stand-in Rails and an embed indexer over a
  # stand-in provider, then invokes one task under rake's own error display.
  def task_script(task)
    <<~RUBY
      $LOAD_PATH.unshift(#{File.join(gem_root, 'lib').inspect})
      require 'rake'
      require 'pathname'
      require 'woods'
      require 'woods/tasks'
      module Rails
        def self.root = Pathname.new(#{@base.inspect})
      end
      Woods.configuration = Woods::Configuration.new
      provider = Class.new { def embed_batch(texts) = texts.map { [0.1, 0.2] } }
      Woods::Tasks.define_singleton_method(:build_embed_indexer) do
        Woods::Embedding::Indexer.new(provider: provider.new, text_preparer: Woods::Embedding::TextPreparer.new,
                                      vector_store: Woods::Storage::VectorStore::InMemory.new,
                                      output_dir: ENV.fetch('WOODS_OUTPUT'), chunker: nil)
      end
      task(:environment)
      load #{File.join(gem_root, 'lib/tasks/woods.rake').inspect}
      name, args = Rake.application.parse_task_string(#{task.inspect})
      Rake.application.standard_exception_handling { Rake::Task[name].invoke(*args) }
    RUBY
  end

  def run_task(task)
    script = task_script(task)
    out, err, status = Open3.capture3({ 'WOODS_OUTPUT' => @index }, Gem.ruby, '-e', script)
    [out.force_encoding(Encoding::UTF_8).scrub, err.force_encoding(Encoding::UTF_8).scrub, status]
  end

  def link(relative, target = File.join(@outside, 'secret.txt'))
    path = File.join(@index, relative)
    FileUtils.rm_rf(path)
    File.symlink(target, path)
  end

  def expect_clean(text)
    expect(text).not_to include(secret)
    expect(text).not_to include(@base)
    expect(text).not_to match(/\.rb:\d+:in /)
  end

  describe 'woods:embed' do
    it 'stops in one line on a symlinked unit file' do
      link('models/Post_a5554622.json')
      out, err, status = run_task('woods:embed')
      expect(status.success?).to be(false)
      expect(err.lines.size).to eq(1), err
      expect(err).to start_with('woods:embed refused a file in the index: ' \
                                'symlink below the index root: models/Post_a5554622.json')
      expect_clean(out + err)
    end

    it 'stops in one line on a type directory linked outside the index' do
      FileUtils.cp_r(File.join(@index, 'models'), File.join(@outside, 'models'))
      link('models', File.join(@outside, 'models'))
      _out, err, status = run_task('woods:embed')
      expect(status.success?).to be(false)
      expect(err).to start_with('woods:embed refused a file in the index: index path leaves the index root: models')
      expect_clean(err)
    end

    it 'embeds a healthy index (must keep)' do
      out, _err, status = run_task('woods:embed')
      expect(status.success?).to be(true)
      expect(out).to include('Embedding complete!')
    end
  end

  describe 'woods:validate' do
    it 'lists a symlinked unit file as an error, naming the relative path' do
      link('models/Post_a5554622.json')
      out, err, status = run_task('woods:validate')
      expect(status.success?).to be(false)
      expect(out).to include('symlink below the index root: models/Post_a5554622.json')
      expect_clean(out + err)
    end

    it 'lists a unit file that does not parse without its bytes or absolute path' do
      File.write(File.join(@index, 'models', 'Post_a5554622.json'), "{#{secret}")
      out, err, status = run_task('woods:validate')
      expect(status.success?).to be(false)
      expect(out).to include('models/Post_a5554622.json: invalid JSON (JSON::ParserError)')
      expect_clean(out + err)
    end

    it 'stops in one line on a symlinked manifest' do
      link('manifest.json')
      out, err, status = run_task('woods:validate')
      expect(status.success?).to be(false)
      expect(err).to eq("woods:validate refused a file in the index: symlink below the index root: manifest.json\n")
      expect_clean(out + err)
    end

    it 'validates a healthy index (must keep)' do
      out, _err, _status = run_task('woods:validate')
      expect(out).to include('Validating index...')
      expect(out).not_to include('invalid JSON')
    end
  end

  describe 'woods:stats' do
    it 'stops in one line on a manifest that does not parse, without its bytes' do
      File.write(File.join(@index, 'manifest.json'), "{#{secret}")
      out, err, status = run_task('woods:stats')
      expect(status.success?).to be(false)
      expect(err).to eq('woods:stats: manifest.json does not parse (JSON::ParserError). ' \
                        "Run woods:extract again, then retry.\n")
      expect_clean(out + err)
    end

    it 'stops in one line on a symlinked _index.json' do
      File.write(File.join(@outside, '_index.json'), JSON.generate([{ 'chunk_count' => secret }]))
      link('models/_index.json', File.join(@outside, '_index.json'))
      out, err, status = run_task('woods:stats')
      expect(status.success?).to be(false)
      expect(err).to eq("woods:stats refused a file in the index: symlink below the index root: models/_index.json\n")
      expect_clean(out + err)
    end

    it 'sizes a linked unit file by the link, not by the file outside it points at' do
      File.write(File.join(@outside, 'big.json'), 'x' * 300_000)
      link('models/Big.json', File.join(@outside, 'big.json'))
      out, _err, status = run_task('woods:stats')
      expect(status.success?).to be(true)
      kilobytes = out[/^  model\w*\s*:.*?([\d.]+) KB$/, 1].to_f
      expect(kilobytes).to be < 100
    end

    it 'prints statistics for a healthy index (must keep)' do
      out, _err, status = run_task('woods:stats')
      expect(status.success?).to be(true)
      expect(out).to include('Woods Index Statistics')
    end
  end

  describe 'woods:obsidian' do
    it 'stops in one line on a vault directory linked outside the vault' do
      FileUtils.mkdir_p(File.join(@index, 'obsidian_vault'))
      FileUtils.mkdir_p(File.join(@outside, 'models'))
      link('obsidian_vault/models', File.join(@outside, 'models'))
      out, err, status = run_task('woods:obsidian')
      expect(status.success?).to be(false)
      expect(err).to eq("woods:obsidian refused a file in the index: symlink below the index root: models\n")
      expect(Dir.children(File.join(@outside, 'models'))).to be_empty
      # The task's own banner prints the output and vault paths, as before.
      expect(out).not_to include(secret)
      expect_clean(err)
    end
  end

  describe 'woods:flow' do
    it 'stops in one line on a symlinked dependency graph' do
      link('dependency_graph.json')
      out, err, status = run_task('woods:flow[PostsController#index]')
      expect(status.success?).to be(false)
      expect(err).to eq("woods:flow refused a file in the index: symlink below the index root: dependency_graph.json\n")
      expect_clean(out + err)
    end

    it 'stops in one line on a symlinked unit file' do
      link('controllers/PostsController_517acb6e.json')
      _out, err, status = run_task('woods:flow[PostsController#index]')
      expect(status.success?).to be(false)
      expect(err).to start_with('woods:flow refused a file in the index: symlink below the index root: controllers/')
      expect_clean(err)
    end
  end
end
