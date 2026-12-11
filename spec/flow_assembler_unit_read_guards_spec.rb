# frozen_string_literal: true

require 'spec_helper'
require 'digest'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/dependency_graph'
require 'woods/extracted_unit'
require 'woods/flow_assembler'
require 'woods/flow_precomputer'
require 'woods/mcp/server'

# FlowAssembler reads the unit files a flow reaches as the Index Server's
# reader does: a unit file or type directory that is a symlink, a unit path
# that is not a regular file, and a body naming another identifier raise
# IOError, so the flow fails instead of following the link or coming out
# shorter. No byte of a file outside the index reaches a flow, a message or a
# tool result. The precomputed flow documents trace_flow prefers, and the
# previous flow index an incremental precompute carries forward, are read
# through Woods::IndexFile.
RSpec.describe 'FlowAssembler unit reads refuse untrusted unit files' do
  let(:marker) { 'OUTSIDE-INDEX-MARKER' }
  let(:fixture_dir) { File.expand_path('fixtures/woods', __dir__) }
  let(:graph) { Woods::DependencyGraph.from_h(JSON.parse(File.read(File.join(@index_dir, 'dependency_graph.json')))) }

  around do |example|
    Dir.mktmpdir('woods-flow-guards') do |dir|
      @root = dir
      @index_dir = File.join(dir, 'index')
      FileUtils.cp_r(fixture_dir, @index_dir)
      example.run
    end
  end

  def unit_filename(identifier)
    base = identifier.gsub('::', '__').gsub(/[^a-zA-Z0-9_-]/, '_')
    "#{base}_#{Digest::SHA256.hexdigest(identifier)[0, 8]}.json"
  end

  def outside_unit(identifier, type)
    path = File.join(@root, "outside-#{identifier}.json")
    source = "class #{identifier}\n  def self.find(id)\n    #{marker}.run\n  end\nend\n"
    File.write(path, JSON.generate('identifier' => identifier, 'type' => type, 'file_path' => "app/#{marker}.rb",
                                   'source_code' => source, 'metadata' => { 'note' => marker },
                                   'dependencies' => []))
    path
  end

  # Each damages one unit file (or its type directory) in the index.
  def damage(form, dir, identifier, type)
    filename = unit_filename(identifier)
    path = File.join(@index_dir, dir, filename)
    case form
    when :symlinked_file
      File.unlink(path)
      File.symlink(outside_unit(identifier, type), path)
    when :symlinked_directory then link_directory(dir, filename, outside_unit(identifier, type))
    when :looped_directory then loop_directory(dir)
    when :directory
      File.unlink(path)
      FileUtils.mkdir_p(path)
    when :other_identifier
      body = JSON.parse(File.read(outside_unit(identifier, type))).merge('identifier' => 'Someone::Else')
      File.write(path, JSON.generate(body))
    end
  end

  def link_directory(dir, filename, outside_file)
    outside = File.join(@root, "outside-#{dir}")
    FileUtils.mv(File.join(@index_dir, dir), outside)
    File.write(File.join(outside, filename), File.read(outside_file))
    File.symlink(outside, File.join(@index_dir, dir))
  end

  def loop_directory(dir)
    FileUtils.mv(File.join(@index_dir, dir), File.join(@root, "outside-#{dir}"))
    File.symlink(dir, File.join(@index_dir, dir))
  end

  forms = {
    symlinked_file: %r{symlink unit file: models/(?: |\z)},
    symlinked_directory: /symlink unit directory: models/,
    looped_directory: /symlink unit directory: models/,
    directory: %r{non-regular unit file: models/(?: |\z)},
    other_identifier: %r{unit identity mismatch: models/(?: |\z)}
  }.freeze

  def assembler
    Woods::FlowAssembler.new(graph: graph, extracted_dir: @index_dir)
  end

  def steps(entry_point)
    assembler.assemble(entry_point, max_depth: 2).to_h[:steps].map { |step| [step[:unit], step[:file_path]] }
  end

  def expect_refused(pattern)
    yield
    raise 'expected the read to be refused'
  rescue IOError => e
    expect(e.message).to match(pattern)
    expect(e.message).not_to include(marker, @root)
  end

  def controller_unit
    Woods::ExtractedUnit.new(type: :controller, identifier: 'PostsController',
                             file_path: 'app/controllers/posts_controller.rb').tap do |unit|
      unit.metadata = { actions: ['show'] }
    end
  end

  def call_tool(name, **arguments)
    server = Woods::MCP::Server.build(index_dir: @index_dir, response_format: :json, warmup: false)
    request = { jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name: name, arguments: arguments } }
    server.handle_json(JSON.generate(request))
  end

  let(:healthy_steps) do
    [%w[PostsController#show app/controllers/posts_controller.rb], %w[Post app/models/post.rb]]
  end

  it 'still assembles the flow a healthy index holds' do
    expect(steps('PostsController#show')).to eq(healthy_steps)
  end

  it 'still answers an empty flow for an entry point the index does not hold' do
    expect(assembler.assemble('Nowhere#call').to_h[:steps]).to eq([])
  end

  it 'still reads a unit file under the legacy name' do
    models = File.join(@index_dir, 'models')
    File.rename(File.join(models, unit_filename('Post')), File.join(models, 'Post.json'))
    expect(steps('PostsController#show')).to eq(healthy_steps)
  end

  it 'still passes over a unit file that does not parse, as before' do
    File.write(File.join(@index_dir, 'models', unit_filename('Post')), "{#{marker}")
    expect(steps('PostsController#show').map(&:first)).to eq(['PostsController#show'])
  end

  it 'ignores a symlinked directory in the index that holds no unit file the flow reaches' do
    outside = File.join(@root, 'outside-extra')
    FileUtils.mkdir_p(outside)
    File.symlink(outside, File.join(@index_dir, 'extra'))
    expect(steps('PostsController#show')).to eq(healthy_steps)
  end

  forms.each do |form, pattern|
    context "when a reached unit file is #{form.to_s.tr('_', ' ')}" do
      before { damage(form, 'models', 'Post', 'model') }

      it 'refuses the flow through FlowAssembler' do
        expect_refused(pattern) { assembler.assemble('PostsController#show', max_depth: 2) }
      end

      it 'refuses the flow whose entry unit it is' do
        expect_refused(pattern) { assembler.assemble('Post#publish') }
      end

      it 'aborts a precompute, naming the file and not its content' do
        precomputer = Woods::FlowPrecomputer.new(units: [controller_unit], graph: graph, output_dir: @index_dir)
        expect { precomputer.precompute }.to raise_error(Woods::ExtractionError) { |error|
          expect(error.message).to match(pattern)
          expect(error.message).not_to include(marker, @root)
        }
      end

      it 'answers corrupt_artifact from trace_flow when a unit the flow reaches is refused' do
        text = call_tool('trace_flow', entry_point: 'PostsController#show', depth: 2)
        body = JSON.parse(text).fetch('result')
        expect(body['isError']).to be(true)
        expect(body.dig('_meta', 'error_code')).to eq('corrupt_artifact')
        expect(text).not_to include(marker)
      end
    end
  end

  describe 'precomputed flow documents' do
    let(:flow_name) { Woods::FilenameUtils.flow_filename('PostsController', 'show') }

    def outside_flow
      path = File.join(@root, 'outside-flow.json')
      File.write(path, JSON.generate('entry_point' => 'PostsController#show', 'route' => nil, 'max_depth' => 2,
                                     'generated_at' => '2026-01-01T00:00:00Z',
                                     'steps' => [{ 'unit' => marker, 'type' => 'controller',
                                                   'file_path' => "app/#{marker}.rb", 'operations' => [] }]))
      path
    end

    def trace
      text = call_tool('trace_flow', entry_point: 'PostsController#show', depth: 2)
      [JSON.parse(text).fetch('result'), text]
    end

    it 'still serves a healthy precomputed flow' do
      FileUtils.mkdir_p(File.join(@index_dir, 'flows'))
      File.write(File.join(@index_dir, 'flows', flow_name), File.read(outside_flow).gsub(marker, 'Precomputed'))
      _body, text = trace
      expect(text).to include('app/Precomputed.rb')
    end

    it 'reassembles instead of serving a symlinked flow document' do
      FileUtils.mkdir_p(File.join(@index_dir, 'flows'))
      File.symlink(outside_flow, File.join(@index_dir, 'flows', flow_name))
      body, text = trace
      expect(body['isError']).to be_falsey
      expect(text).to include('app/models/post.rb')
      expect(text).not_to include(marker)
    end

    it 'reassembles instead of serving a flow document under a symlinked flows/ directory' do
      outside = File.join(@root, 'outside-flows')
      FileUtils.mkdir_p(outside)
      FileUtils.cp(outside_flow, File.join(outside, flow_name))
      File.symlink(outside, File.join(@index_dir, 'flows'))
      body, text = trace
      expect(body['isError']).to be_falsey
      expect(text).to include('app/models/post.rb')
      expect(text).not_to include(marker)
    end
  end

  describe 'the previous flow index an incremental precompute carries' do
    def recompute
      Woods::FlowPrecomputer.new(units: [], graph: graph, output_dir: @index_dir)
                            .recompute_delta(touched_units: [controller_unit])
    end

    it 'still carries a healthy previous index forward' do
      FileUtils.mkdir_p(File.join(@index_dir, 'flows'))
      File.write(File.join(@index_dir, 'flows', 'flow_index.json'),
                 JSON.generate('OtherController#index' => 'flows/OtherController_index.json'))
      recompute
      index = JSON.parse(File.read(File.join(@index_dir, 'flows', 'flow_index.json')))
      expect(index.keys).to contain_exactly('OtherController#index', 'PostsController#show')
    end

    it 'aborts over a symlinked previous index, naming it and not its content' do
      FileUtils.mkdir_p(File.join(@index_dir, 'flows'))
      outside = File.join(@root, 'outside-flow-index.json')
      File.write(outside, JSON.generate("#{marker}#index" => 'flows/x.json'))
      File.symlink(outside, File.join(@index_dir, 'flows', 'flow_index.json'))
      expect { recompute }.to raise_error(Woods::ExtractionError) { |error|
        expect(error.message).to include('flows/flow_index.json')
        expect(error.message).not_to include(marker, @root)
      }
    end
  end
end
