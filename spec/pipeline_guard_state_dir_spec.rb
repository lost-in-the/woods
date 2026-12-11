# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/extractor'
require 'woods/mcp/server'
require 'woods/operator/pipeline_guard'
require 'woods/session_tracer/file_store'

# A pipeline guard's state directory and a session store's directory are
# resolved once, when they are created. A guard whose state directory is a
# link (or not a directory) records no run, so the pipeline tools refuse to
# start one, and a run whose record is refused ends before it starts.
RSpec.describe 'Pipeline guard and session store directories' do
  let(:fixture_dir) { File.expand_path('fixtures/woods', __dir__) }

  around do |example|
    Dir.mktmpdir('woods-state-dir') do |dir|
      @index = File.join(dir, 'index')
      FileUtils.mkdir_p(@index)
      example.run
    end
  end

  describe 'state directories given as relative paths' do
    it 'resolves a pipeline guard state directory once, when the guard is created' do
      Dir.chdir(@index) do
        guard = Woods::Operator::PipelineGuard.new(state_dir: 'state')
        FileUtils.mkdir_p('elsewhere')
        Dir.chdir('elsewhere') { guard.record!(:extraction) }
      end
      expect(File).to exist(File.join(@index, 'state', 'pipeline_guard.json'))
      expect(File).not_to exist(File.join(@index, 'elsewhere', 'state'))
    end

    it 'resolves a session store directory once, when the store is created' do
      Dir.chdir(@index) do
        store = Woods::SessionTracer::FileStore.new(base_dir: 'sessions')
        FileUtils.mkdir_p('elsewhere')
        Dir.chdir('elsewhere') { store.record('abc', { 'path' => '/' }) }
      end
      expect(File).to exist(File.join(@index, 'sessions', 'abc.jsonl'))
      expect(File).not_to exist(File.join(@index, 'elsewhere', 'sessions'))
    end
  end

  describe 'a pipeline guard whose state directory is a link' do
    before do
      FileUtils.cp_r("#{fixture_dir}/.", @index)
      FileUtils.mkdir_p(File.join(@index, 'outside'))
      File.symlink(File.join(@index, 'outside'), File.join(@index, 'state'))
    end

    let(:guard) { Woods::Operator::PipelineGuard.new(state_dir: File.join(@index, 'state')) }
    let(:server) do
      Woods::MCP::Server.build(index_dir: @index, response_format: :json, warmup: false,
                               operator: { pipeline_guard: guard })
    end

    def dispatch(name, arguments = {})
      JSON.parse(server.handle_json(JSON.generate(jsonrpc: '2.0', id: 1, method: 'tools/call',
                                                  params: { name: name, arguments: arguments })))
    end

    after { Woods::MCP::Server.send(:pipeline_finish, :extraction) }

    it 'refuses the run with a code naming the state directory, and never marks the pipeline running' do
      allow(Woods::Extractor).to receive(:new)
      2.times do
        response = dispatch('pipeline_extract')
        expect(response.dig('result', 'isError')).to be(true)
        expect(response.dig('result', '_meta', 'error_code')).to eq('cooldown_state_dir_refused')
      end
      expect(Woods::Extractor).not_to have_received(:new)
      expect(File).not_to exist(File.join(@index, 'outside', 'pipeline_guard.json'))
    end

    it 'ends a run whose record is refused, so the next request is not told one is running' do
      state = File.join(@index, 'real-state')
      FileUtils.mkdir_p(state)
      File.write(File.join(state, 'pipeline_guard.json'), '{}')
      File.link(File.join(state, 'pipeline_guard.json'), File.join(@index, 'second-name.json'))
      allow(Woods::Extractor).to receive(:new)
      hard_linked = Woods::Operator::PipelineGuard.new(state_dir: state)
      linked = Woods::MCP::Server.build(index_dir: @index, response_format: :json, warmup: false,
                                        operator: { pipeline_guard: hard_linked })
      2.times do
        response = JSON.parse(linked.handle_json(JSON.generate(jsonrpc: '2.0', id: 1, method: 'tools/call',
                                                               params: { name: 'pipeline_extract', arguments: {} })))
        expect(response.dig('result', 'content', 0, 'text'))
          .to eq('Could not record the extraction run: hard-linked file in the index: pipeline_guard.json')
      end
      expect(Woods::Extractor).not_to have_received(:new)
    end
  end
end
