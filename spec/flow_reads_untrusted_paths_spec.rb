# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/dependency_graph'
require 'woods/flow_assembler'
require 'woods/mcp/server'

# trace_flow reads a precomputed flow document and, failing that, unit files
# through FlowAssembler. Neither may follow a symlink below the index root or
# serve a unit body that names another identifier.
RSpec.describe 'Flow reads of untrusted index paths' do
  let(:fixture_dir) { File.expand_path('fixtures/woods', __dir__) }
  let(:secret) { 'OUTSIDE-SECRET-CONTENT' }
  let(:controller_file) { 'controllers/PostsController_517acb6e.json' }

  around do |example|
    Dir.mktmpdir do |dir|
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.cp_r(fixture_dir, @index)
      FileUtils.mkdir_p([@outside, File.join(@index, 'flows')])
      File.write(File.join(@outside, 'secret.txt'), "#{secret}\n")
      File.write(File.join(@outside, 'controller.json'),
                 JSON.generate('type' => 'controller', 'identifier' => 'PostsController',
                               'file_path' => 'app/controllers/posts_controller.rb',
                               'source_code' => "class PostsController\n  def index\n    #{secret}.call\n  end\nend\n"))
      File.write(File.join(@outside, 'flow.json'),
                 JSON.generate('entry_point' => 'PostsController#index',
                               'steps' => [{ 'unit' => secret, 'type' => 'controller', 'operations' => [] }]))
      example.run
    end
  end

  let(:server) { Woods::MCP::Server.build(index_dir: @index, response_format: :json, warmup: false) }

  def link(relative, target)
    path = File.join(@index, relative)
    FileUtils.rm_rf(path)
    File.symlink(target, path)
  end

  def trace(entry_point)
    server.instance_variable_get(:@tools).fetch('trace_flow')
          .call(entry_point: entry_point, server_context: {})
  end

  def text_of(response)
    response.content.first[:text]
  end

  def assembler
    graph = Woods::DependencyGraph.from_h(JSON.parse(File.read(File.join(@index, 'dependency_graph.json'))))
    Woods::FlowAssembler.new(graph: graph, extracted_dir: @index)
  end

  describe 'a precomputed flow document that is a symlink' do
    before { link('flows/PostsController_index.json', File.join(@outside, 'flow.json')) }

    it 'is not loaded' do
      expect(Woods::MCP::Server.send(:load_precomputed_flow, @index, 'PostsController#index')).to be_nil
    end

    it 'falls back to reassembly over the unit files, without the outside content' do
      response = trace('PostsController#index')
      expect(response.error?).to be(false)
      expect(text_of(response)).to include('PostsController#index')
      expect(text_of(response)).not_to include(secret)
    end
  end

  describe 'a precomputed flow document that is a FIFO' do
    it 'is not loaded and does not block' do
      File.mkfifo(File.join(@index, 'flows', 'PostsController_index.json'))
      expect(Woods::MCP::Server.send(:load_precomputed_flow, @index, 'PostsController#index')).to be_nil
    end
  end

  shared_examples 'a refused flow' do |pattern|
    it 'raises IOError from the assembler' do
      expect { assembler.assemble('PostsController#index') }.to raise_error(IOError, pattern)
    end

    it 'answers trace_flow with an error that carries no outside content' do
      response = trace('PostsController#index')
      expect(response.error?).to be(true)
      expect(text_of(response)).to match(pattern)
      expect(text_of(response)).not_to include(secret)
      expect(text_of(response)).not_to include(@outside)
    end
  end

  describe 'a unit file that is a symlink to a unit-shaped file outside the index' do
    before { link(controller_file, File.join(@outside, 'controller.json')) }

    it_behaves_like 'a refused flow', %r{symlink below the index root: controllers/PostsController_517acb6e\.json}
  end

  describe 'a unit file that is a symlink to a non-JSON file outside the index' do
    before { link(controller_file, File.join(@outside, 'secret.txt')) }

    it_behaves_like 'a refused flow', /symlink below the index root/
  end

  describe 'a type directory that is a symlink' do
    before do
      copy = File.join(@outside, 'controllers')
      FileUtils.cp_r(File.join(@index, 'controllers'), copy)
      FileUtils.cp(File.join(@outside, 'controller.json'), File.join(copy, File.basename(controller_file)))
      link('controllers', copy)
    end

    it_behaves_like 'a refused flow', /symlink below the index root: controllers/
  end

  describe 'a digest-named unit body that names another identifier' do
    before do
      body = JSON.parse(File.read(File.join(@outside, 'controller.json'))).merge('identifier' => 'OtherController')
      File.write(File.join(@index, controller_file), JSON.generate(body))
    end

    it_behaves_like 'a refused flow', %r{unit identity mismatch: controllers/PostsController_517acb6e\.json}
  end

  describe 'a unit file that is a directory' do
    before do
      FileUtils.rm_f(File.join(@index, controller_file))
      FileUtils.mkdir_p(File.join(@index, controller_file))
    end

    it_behaves_like 'a refused flow', /not a regular file in the index/
  end

  describe 'legacy unit file names (must keep)' do
    before { FileUtils.rm_f(File.join(@index, controller_file)) }

    it 'reads a healthy legacy-named unit' do
      FileUtils.cp(File.join(fixture_dir, controller_file), File.join(@index, 'controllers', 'PostsController.json'))
      flow = assembler.assemble('PostsController#index')
      expect(flow.steps.map { |step| step[:unit] }).to include('PostsController#index')
    end

    it 'passes over a legacy-named body for another identifier that sanitizes to the same name' do
      body = JSON.parse(File.read(File.join(fixture_dir, controller_file))).merge('identifier' => 'Posts::Controller')
      File.write(File.join(@index, 'controllers', 'Posts__Controller.json'), JSON.generate(body))
      expect(assembler.assemble('Posts__Controller#index').steps).to be_empty
    end
  end

  describe 'healthy reads (must keep)' do
    it 'assembles from the unit files' do
      flow = assembler.assemble('PostsController#index')
      expect(flow.steps.map { |step| step[:unit] }).to include('PostsController#index')
    end

    it 'serves a precomputed flow document' do
      File.write(File.join(@index, 'flows', 'PostsController_index.json'),
                 JSON.generate('entry_point' => 'PostsController#index', 'steps' => []))
      expect(Woods::MCP::Server.send(:load_precomputed_flow, @index, 'PostsController#index'))
        .to be_a(Woods::FlowDocument)
    end

    it 'reads through a symlinked index root' do
      root_link = "#{@index}-link"
      File.symlink(@index, root_link)
      graph = Woods::DependencyGraph.from_h(JSON.parse(File.read(File.join(@index, 'dependency_graph.json'))))
      flow = Woods::FlowAssembler.new(graph: graph, extracted_dir: root_link).assemble('PostsController#index')
      expect(flow.steps.map { |step| step[:unit] }).to include('PostsController#index')
    end

    it 'answers an identifier with no unit file as before' do
      expect(assembler.assemble('Nothing#index').steps).to be_empty
    end
  end
end
