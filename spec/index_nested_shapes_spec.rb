# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'open3'
require 'rake'
require 'tmpdir'
require 'woods'
require 'woods/dependency_graph'
require 'woods/rake_helpers'
require 'woods/tasks'

# An index file of the right top-level shape can still hold a string or an
# array where an inner object belongs. Before Ruby 3.3 the NoMethodError a
# reader then raises quotes its receiver, so a rake task that reads the index
# ends on one line naming the error class and the Woods source line instead.
RSpec.describe 'Index files of the wrong inner shape' do
  let(:marker) { 'OUTSIDE-INDEX-MARKER' }
  let(:type_line) do
    lambda do |task, file|
      Regexp.new("\\A#{Regexp.escape(task)} stopped on an unexpected value while reading the index " \
                 "\\(TypeError at lib/woods/#{Regexp.escape(file)}:\\d+\\)\\. " \
                 'If the index may be damaged, run woods:extract again\\. ' \
                 'Otherwise rerun with --trace and report it\\.\\n\\z')
    end
  end
  let(:abort_line) do
    lambda do |task, file|
      Regexp.new("\\A#{Regexp.escape(task)} stopped on an unexpected value while reading the index " \
                 "\\(NoMethodError for \\w+ on \\w+ at lib/woods/#{Regexp.escape(file)}:\\d+\\)\\. " \
                 'If the index may be damaged, run woods:extract again\\. ' \
                 'Otherwise rerun with --trace and report it\\.\\n\\z')
    end
  end

  around do |example|
    Dir.mktmpdir('woods-nested') do |dir|
      @index = dir
      example.run
    end
  end

  def write(relative, data)
    path = File.join(@index, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.generate(data))
  end

  def guarded(task, &block)
    Woods::RakeHelpers.woods_abort_on_refused_index_file(task, &block)
  end

  describe 'the rake boundary' do
    it 'ends a task on one line naming the class and the Woods line for a node that is a string' do
      data = { 'nodes' => { 'Post' => marker }, 'edges' => {} }
      expect { guarded('woods:flow') { Woods::DependencyGraph.from_h(data) } }
        .to raise_error(SystemExit).and output(type_line.call('woods:flow', 'dependency_graph.rb')).to_stderr
    end

    it 'ends woods:stats on one line for a graph whose nodes are a string' do
      write('dependency_graph.json', 'nodes' => marker, 'edges' => {})
      expect { guarded('woods:stats') { Woods::Tasks.code_reference_counts(@index) } }
        .to raise_error(SystemExit).and output(abort_line.call('woods:stats', 'tasks.rb')).to_stderr
    end

    it 'refuses skipped-files counts that are not an object, naming the field instead of the value' do
      write('skipped_files.json', 'counts' => [marker], 'total' => 1)
      expect { Woods::RakeHelpers.woods_skipped_files_summary(@index) }
        .to raise_error(JSON::ParserError, 'skipped_files.json counts is not a JSON object (JSON::ParserError)')
    end

    it 'leaves out the woods:extract remedy under the tasks that rebuild the index' do
      data = { 'nodes' => { 'Post' => marker }, 'edges' => {} }
      %w[woods:extract woods:seed].each do |task|
        expect { guarded(task) { Woods::DependencyGraph.from_h(data) } }
          .to raise_error(SystemExit)
          .and output(/stopped on an unexpected value .*\. Rerun with --trace and report it\.\n\z/).to_stderr
      end
    end

    it 'names a NoMethodError by its method and receiver class, never the receiver' do
      error = begin
        marker.transform_values { nil }
      rescue NoMethodError => e
        e
      end
      expect(Woods::RakeHelpers.woods_error_parts(error)).to eq('NoMethodError for transform_values on String')
      anonymous = Class.new.new
      error = begin
        anonymous.fetch
      rescue NoMethodError => e
        e
      end
      expect(Woods::RakeHelpers.woods_error_parts(error)).to eq('NoMethodError for fetch')
      expect(Woods::RakeHelpers.woods_error_parts(TypeError.new(marker))).to eq('TypeError')
    end

    it 'lets a NoMethodError raised outside Woods code surface as it is' do
      expect { guarded('woods:stats') { nil.fetch('k') } }.to raise_error(NoMethodError)
    end

    it 'lets every error surface under rake --trace' do
      write('dependency_graph.json', 'nodes' => marker, 'edges' => {})
      allow(Rake.application.options).to receive(:trace).and_return(true)
      expect { guarded('woods:stats') { Woods::Tasks.code_reference_counts(@index) } }
        .to raise_error(NoMethodError)
    end

    it 'wraps the actions of a named task, keeping its arguments' do
      app = Rake::Application.new
      allow(Rake).to receive(:application).and_return(app)
      seen = nil
      Rake::Task.define_task(:probe_task, [:name]) { |_task, args| seen = args[:name] }
      Rake::Task.define_task(:probe_bug) { Woods::Tasks.code_reference_counts(@index) }
      Woods::RakeHelpers.woods_guard_index_tasks('probe_task', 'probe_bug')
      Rake::Task[:probe_task].invoke('kept')
      expect(seen).to eq('kept')
      write('dependency_graph.json', 'nodes' => marker, 'edges' => {})
      expect { Rake::Task[:probe_bug].invoke }
        .to raise_error(SystemExit).and output(abort_line.call('probe_bug', 'tasks.rb')).to_stderr
    end
  end

  describe Woods::DependencyGraph do
    %w[nodes edges].each do |field|
      it "refuses a graph whose #{field} are not an object, naming the field only" do
        data = { 'nodes' => {}, 'edges' => {} }.merge(field => [marker])
        expect { described_class.from_h(data) }
          .to raise_error(JSON::ParserError, "dependency_graph.json #{field} is not a JSON object (JSON::ParserError)")
      end
    end

    it 'still loads a graph with no nodes or edges recorded' do
      expect { described_class.from_h({}) }.not_to raise_error
    end
  end

  # The tasks themselves, through rake's own error printer.
  describe 'rake tasks' do
    def rake(task, index)
      root = File.expand_path('..', __dir__)
      File.write(File.join(index, 'Rakefile'), <<~RUBY)
        $LOAD_PATH.unshift(#{File.join(root, 'lib').inspect})
        require 'rake'
        require 'pathname'
        require 'woods'
        module Rails
          def self.root
            Pathname.new(#{index.inspect})
          end
        end
        task :environment
        load #{File.join(root, 'lib/tasks/woods.rake').inspect}
      RUBY
      Open3.capture3({ 'WOODS_OUTPUT' => index }, RbConfig.ruby, File.join(root, 'bin/rake'), *task, chdir: index)
    end

    it 'ends woods:stats on one line for manifest counts that are not an object' do
      write('manifest.json', 'counts' => marker)
      output, error, status = rake(['woods:stats'], @index)
      expect(status.exitstatus).to eq(1)
      expect(error).to include('woods:stats could not read manifest.json in the index (counts is not a JSON object)')
      expect(output + error).not_to include(marker)
    end

    it 'ends woods:stats on one line for graph nodes that are a string' do
      write('manifest.json', 'counts' => {})
      write('dependency_graph.json', 'nodes' => marker, 'edges' => {})
      output, error, status = rake(['woods:stats'], @index)
      expect(status.exitstatus).not_to eq(0)
      expect(output + error).not_to include(marker)
    end

    it 'refuses a woods:flow graph whose nodes are a string by the field name' do
      write('manifest.json', 'counts' => {})
      write('dependency_graph.json', 'nodes' => marker, 'edges' => {})
      output, error, status = rake(['woods:flow[PostsController#index]'], @index)
      expect(status.exitstatus).not_to eq(0)
      expect(output + error).not_to include(marker)
    end
  end
end
