# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'
require 'woods/tasks'

# A well-formed index file with a nested value of the wrong shape (a plain
# string where an inner object belongs) stops an index-reading rake task in
# one line naming the task, the error class, the first source location in
# the gem's lib/ and the remedy. Before Ruby 3.3 a NoMethodError's message
# quotes its receiver, so the value never reaches rake's error printer. Each
# task runs in its own Ruby process, as rake does.
RSpec.describe 'Rake tasks over index files of the wrong shape' do
  let(:gem_root) { File.expand_path('..', __dir__) }
  let(:fixture_dir) { File.expand_path('fixtures/woods', __dir__) }
  let(:token) { 'NESTED-SHAPE-TOKEN' }
  let(:remedy) { 'Run woods:extract again, then retry.' }

  around do |example|
    Dir.mktmpdir do |dir|
      @base = dir
      @index = File.join(dir, 'index')
      FileUtils.cp_r(fixture_dir, @index)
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
      require 'logger'
      require 'woods'
      require 'woods/tasks'
      module Rails
        def self.root = Pathname.new(#{@base.inspect})
        def self.logger = Logger.new(IO::NULL)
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
      Rake.application.options.trace = ENV['PROBE_TRACE'] == '1'
      Rake.application.standard_exception_handling { Rake::Task[name].invoke(*args) }
    RUBY
  end

  def run_task(task, env = {})
    out, err, status = Open3.capture3({ 'WOODS_OUTPUT' => @index }.merge(env), Gem.ruby, '-e', task_script(task))
    [out.force_encoding(Encoding::UTF_8).scrub, err.force_encoding(Encoding::UTF_8).scrub, status]
  end

  def rewrite(relative)
    path = File.join(@index, relative)
    File.write(path, JSON.generate(yield(JSON.parse(File.read(path)))))
  end

  def expect_one_line_abort(task, err, status, detail)
    expect(status.success?).to be(false)
    expect(err.lines.size).to eq(1), err
    expect(err).to start_with("#{task}: ").and include(detail).and end_with("#{remedy}\n")
    expect_no_value(err)
  end

  unexpected_end = 'If the index may be damaged, run woods:extract again. Otherwise rerun with --trace and report it.'

  # The line for a NoMethodError, TypeError or KeyError while a task reads
  # the index: the class and a code-chosen source line, never the message.
  define_method(:expect_unexpected_value_line) do |task, err, status|
    expect(status.success?).to be(false)
    expect(err.lines.size).to eq(1), err
    line = "#{task} stopped on an unexpected value while reading the index (CLASS at LOCATION). #{unexpected_end}\n"
    expect(err.sub(%r{\((?:NoMethodError|TypeError|KeyError) at lib/\S+:\d+\)}, '(CLASS at LOCATION)')).to eq(line)
    expect_no_value(err)
  end

  def expect_no_value(err)
    expect(err).not_to include(token)
    expect(err).not_to include(@base)
  end

  { 'woods:validate' => 'manifest.json', 'woods:stats' => 'manifest.json' }.each do |task, file|
    it "stops #{task} in one line on a manifest whose counts are a string" do
      rewrite(file) { |data| data.merge('counts' => token) }
      _out, err, status = run_task(task)
      expect_unexpected_value_line(task, err, status)
    end
  end

  %w[woods:embed woods:embed_incremental].each do |task|
    it "stops #{task} in one line on a unit whose chunks are a string" do
      rewrite('models/Post_a5554622.json') { |data| data.merge('chunks' => token) }
      _out, err, status = run_task(task)
      expect_unexpected_value_line(task, err, status)
    end
  end

  { 'woods:flow[PostsController#create]' => 'woods:flow',
    'woods:incremental' => 'woods:incremental' }.each do |invocation, task|
    it "stops #{task} in one line on a dependency graph whose edges are a string" do
      rewrite('dependency_graph.json') { |data| data.merge('edges' => token) }
      _out, err, status = run_task(invocation, 'CHANGED_FILES' => 'app/models/post.rb')
      expect_one_line_abort(task, err, status, 'dependency_graph.json edges is not a JSON object')
    end
  end

  it 'stops woods:flow in one line on a unit whose metadata is a string' do
    rewrite('controllers/PostsController_517acb6e.json') { |data| data.merge('metadata' => token) }
    _out, err, status = run_task('woods:flow[PostsController#create]')
    expect_unexpected_value_line('woods:flow', err, status)
  end

  it 'reports a dependency graph whose nodes hold a string by name, in every task that loads it' do
    rewrite('dependency_graph.json') { |data| data.merge('nodes' => data['nodes'].merge('Post' => token)) }
    _out, err, status = run_task('woods:flow[PostsController#create]')
    expect_one_line_abort('woods:flow', err, status, 'dependency_graph.json nodes entry is not a JSON object')
  end

  it 'still runs a healthy index (must keep)' do
    _out, err, status = run_task('woods:stats')
    expect(status.success?).to be(true), err
  end

  describe 'the boundary' do
    def chain(error)
      list = [error]
      list << error while (error = error.cause)
      list
    end

    it 'aborts a shape error read inside it with no token in the message or its cause chain' do
      expect { Woods::Tasks.reading_index('woods:stats') { { 'counts' => token }['counts'].each { nil } } }
        .to raise_error(SystemExit) { |error|
          expect(chain(error).map(&:message).join("\n")).not_to include(token)
        }
        .and output(/\Awoods:stats stopped on an unexpected value while reading the index \(NoMethodError[ )]/)
        .to_stderr
    end

    it 'raises the error as it is under --trace, so the operator can see it' do
      rewrite('manifest.json') { |data| data.merge('counts' => token) }
      _out, err, status = run_task('woods:stats', 'PROBE_TRACE' => '1')
      expect(status.success?).to be(false)
      expect(err).to include('NoMethodError').and include('woods.rake')
      expect(err).not_to include('JSON::ParserError')
    end

    it 'lets a NoMethodError from code that reads no index surface as it is' do
      expect { Woods::Tasks.abort_on_refused_index_file('woods:extract') { nil.not_a_method } }
        .to raise_error(NoMethodError)
    end
  end
end
