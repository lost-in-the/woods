# frozen_string_literal: true

require 'spec_helper'
require 'digest'
require 'fileutils'
require 'json'
require 'rake'
require 'stringio'
require 'woods'
require 'woods/dependency_graph'
require 'woods/diagrams'
require 'woods/flow_assembler'
require 'woods/flow_precomputer'
require 'woods/mcp/index_reader'
require 'woods/mcp/server'

# FlowAssembler reads the unit files a flow reaches as the Index Server's
# reader does: a unit file or type directory that is a symlink, a body naming
# another identifier, and a file that will not parse raise IOError, and so
# does a unit the dependency graph lists whose file is missing. No byte of a
# file outside the index reaches a flow, a diagram, a message or a recorded
# failure.
RSpec.describe 'FlowAssembler unit reads refuse untrusted unit files' do
  include DiagramIndex

  let(:marker) { 'OUTSIDE-INDEX-MARKER' }
  let(:payload) { File.join(diagram_root, 'payloads', 'gen-1') }
  let(:graph) { Woods::DependencyGraph.from_h(JSON.parse(File.read(File.join(payload, 'dependency_graph.json')))) }

  before { Woods::Diagrams::Cache.clear }

  def unit_filename(identifier)
    base = identifier.gsub('::', '__').gsub(/[^a-zA-Z0-9_-]/, '_')
    "#{base}_#{Digest::SHA256.hexdigest(identifier)[0, 8]}.json"
  end

  def outside_unit(identifier, type)
    path = File.join(diagram_root, "outside-#{identifier}.json")
    source = "class #{identifier}\n  def perform(id)\n    #{marker}.run\n  end\nend\n"
    File.write(path, JSON.generate('identifier' => identifier, 'type' => type, 'file_path' => "app/#{marker}.rb",
                                   'source_code' => source, 'metadata' => { 'note' => marker },
                                   'dependencies' => []))
    path
  end

  # Each damages one unit file (or its type directory) in the payload.
  def damage(form, dir, identifier, type)
    filename = unit_filename(identifier)
    path = File.join(payload, dir, filename)
    case form
    when :symlinked_file
      File.unlink(path)
      File.symlink(outside_unit(identifier, type), path)
    when :symlinked_directory
      link_directory(dir, filename, outside_unit(identifier, type))
    when :looped_directory
      loop_directory(dir)
    when :other_identifier
      body = JSON.parse(File.read(outside_unit(identifier, type))).merge('identifier' => 'Someone::Else')
      File.write(path, JSON.generate(body))
    when :missing
      File.unlink(path)
    when :unparseable
      File.write(path, "{#{marker}")
    end
  end

  def link_directory(dir, filename, outside_file)
    outside = File.join(diagram_root, "outside-#{dir}")
    FileUtils.mv(File.join(payload, dir), outside)
    File.write(File.join(outside, filename), File.read(outside_file))
    File.symlink(outside, File.join(payload, dir))
  end

  def loop_directory(dir)
    FileUtils.mv(File.join(payload, dir), File.join(diagram_root, "outside-#{dir}"))
    File.symlink(dir, File.join(payload, dir))
  end

  forms = {
    symlinked_file: %r{symlink unit file: jobs/(?: |\z)},
    symlinked_directory: /symlink unit directory: jobs/,
    looped_directory: /symlink unit directory: jobs/,
    other_identifier: %r{unit identity mismatch: jobs/(?: |\z)},
    missing: /missing unit file for a unit the dependency graph lists/,
    unparseable: %r{malformed unit file: jobs/ }
  }.freeze

  def assembler
    Woods::FlowAssembler.new(graph: graph, extracted_dir: payload)
  end

  def expect_refused(pattern)
    yield
    raise 'expected the read to be refused'
  rescue IOError => e
    expect(e.message).to match(pattern)
    expect(e.message).not_to include(marker)
  end

  def controller_unit
    path = File.join(payload, 'controllers', unit_filename('PostsController'))
    FileUtils.mkdir_p(File.dirname(path))
    source = <<~RUBY
      class PostsController
        def create
          NotifyJob.perform_later(1)
        end
      end
    RUBY
    File.write(path, JSON.generate('identifier' => 'PostsController', 'type' => 'controller',
                                   'file_path' => 'app/controllers/posts_controller.rb',
                                   'metadata' => { 'actions' => ['create'] }, 'source_code' => source))
    Woods::ExtractedUnit.new(type: :controller, identifier: 'PostsController',
                             file_path: 'app/controllers/posts_controller.rb').tap do |unit|
      unit.metadata = { actions: ['create'] }
    end
  end

  def call_tool(name, **arguments)
    server = Woods::MCP::Server.build(index_dir: diagram_root, response_format: :json, warmup: false)
    request = { jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name: name, arguments: arguments } }
    server.handle_json(JSON.generate(request))
  end

  def expect_corrupt_artifact(text)
    body = JSON.parse(text).fetch('result')
    expect(body['isError']).to be(true)
    expect(body.dig('_meta', 'error_code')).to eq('corrupt_artifact')
    expect(text).not_to include(marker)
  end

  def run_flow_task(entry_point)
    previous = [Rake.application, ENV.fetch('WOODS_OUTPUT', nil), $stdout]
    ENV['WOODS_OUTPUT'] = diagram_root
    @task_out = $stdout = StringIO.new
    Rake.application = Rake::Application.new
    Rake::Task.define_task(:environment)
    load File.expand_path('../lib/tasks/woods.rake', __dir__)
    Rake::Task['woods:flow'].invoke(entry_point)
  ensure
    Rake.application, output, $stdout = previous
    output.nil? ? ENV.delete('WOODS_OUTPUT') : ENV['WOODS_OUTPUT'] = output
  end

  it 'still assembles the flow a healthy index holds' do
    flow = assembler.assemble('Post#notify_followers', max_depth: 2).to_h
    expect(flow[:steps].map { |step| step[:unit] })
      .to eq(['Post#notify_followers', 'NotifyJob', 'Post', 'DigestMailer#weekly', 'AuditJob'])
    expect(flow[:steps][1][:file_path]).to eq('app/jobs/notify_job.rb')
  end

  it 'still answers an empty flow for an entry point the index does not hold' do
    expect(assembler.assemble('Nowhere#call').to_h[:steps]).to eq([])
  end

  it 'still treats a constant that is neither in the graph nor on disk as no unit' do
    job = DiagramIndex::UNITS.find { |unit| unit['identifier'] == 'NotifyJob' }
    source = "class NotifyJob\n  def perform\n    Nowhere.run\n  end\nend\n"
    File.write(File.join(payload, 'jobs', unit_filename('NotifyJob')),
               JSON.generate(job.merge('source_code' => source)))
    expect(assembler.assemble('NotifyJob#perform').to_h[:steps].map { |step| step[:unit] })
      .to eq(['NotifyJob#perform'])
  end

  it 'still reads a unit file under the legacy name' do
    jobs = File.join(payload, 'jobs')
    File.rename(File.join(jobs, unit_filename('NotifyJob')), File.join(jobs, 'NotifyJob.json'))
    expect(assembler.assemble('NotifyJob#perform').to_h[:steps].first[:file_path]).to eq('app/jobs/notify_job.rb')
  end

  it 'ignores a symlinked directory in the payload that holds no unit file the flow reaches' do
    outside = File.join(diagram_root, 'outside-extra')
    FileUtils.mkdir_p(outside)
    File.symlink(outside, File.join(payload, 'extra'))
    expect(assembler.assemble('Post#notify_followers', max_depth: 2).to_h[:steps].size).to eq(5)
  end

  it 'prints a healthy flow from the woods:flow task' do
    run_flow_task('Post#notify_followers')
    expect(@task_out.string).to include('NotifyJob', 'app/jobs/notify_job.rb')
  end

  forms.each do |form, pattern|
    context "when a reached unit file is #{form.to_s.tr('_', ' ')}" do
      before { damage(form, 'jobs', 'NotifyJob', 'job') }

      it 'refuses the flow through FlowAssembler' do
        expect_refused(pattern) { assembler.assemble('Post#notify_followers', max_depth: 2) }
      end

      it 'refuses the flow whose entry unit it is' do
        expect_refused(pattern) { assembler.assemble('NotifyJob#perform') }
      end

      it 'aborts a strict precompute, naming the file and not its content' do
        precomputer = Woods::FlowPrecomputer.new(units: [controller_unit], graph: graph, output_dir: payload)
        expect { precomputer.precompute }.to raise_error(Woods::ExtractionError) do |error|
          expect(error.message).to match(pattern)
          expect(error.message).not_to include(marker)
        end
      end

      it 'records the action as a best-effort failure and publishes no flow for it' do
        precomputer = Woods::FlowPrecomputer.new(units: [controller_unit], graph: graph, output_dir: payload,
                                                 best_effort: true, root: diagram_root)
        expect(precomputer.precompute).to eq({})
        failure = precomputer.failures.fetch('PostsController#create')
        expect(failure).to include('reason' => 'flow_assembly_error', 'error' => start_with('IOError: '))
        expect(failure['error']).to match(pattern)
        expect(JSON.generate(precomputer.failures)).not_to include(marker)
      end

      it 'answers corrupt_artifact from trace_flow when a unit the flow reaches is refused' do
        expect_corrupt_artifact(call_tool('trace_flow', entry_point: 'Post#notify_followers', depth: 2))
      end

      it 'fails the woods:flow task, naming the file and not its content' do
        expect_refused(pattern) { run_flow_task('Post#notify_followers') }
        expect(@task_out.string).not_to include(marker)
      end

      it 'refuses a lifecycle diagram that follows the unit every time, instead of drawing it shorter' do
        reader = Woods::MCP::IndexReader.new(diagram_root)
        2.times do
          expect_refused(pattern) { Woods::Diagrams.build(reader, kind: 'lifecycle', identifier: 'Post', depth: 1) }
          expect(Woods::Diagrams::Cache.size).to eq(0)
        end
      end

      it 'answers corrupt_artifact from the diagram tool as a tool result, caching nothing, and leaks nothing' do
        text = call_tool('diagram', kind: 'lifecycle', identifier: 'Post', depth: 1)
        expect(JSON.parse(text)).not_to have_key('error')
        expect_corrupt_artifact(text)
        expect(Woods::Diagrams::Cache.size).to eq(0)
      end
    end
  end
end
