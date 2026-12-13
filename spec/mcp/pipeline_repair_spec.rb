# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods/coordination/pipeline_lock'
require 'woods/mcp/server'
require 'woods/operator/pipeline_guard'

RSpec.describe 'Index MCP pipeline repair contract' do
  let(:fixture_dir) { File.expand_path('../fixtures/woods', __dir__) }
  let(:state_dir) { Dir.mktmpdir('woods-mcp-repair') }
  let(:lock_path) { File.join(state_dir, 'extraction.lock') }
  let(:guard_state_path) { File.join(state_dir, 'pipeline_guard.json') }
  let(:repair_lock) do
    Woods::Coordination::PipelineLock.new(
      lock_dir: state_dir, name: 'extraction', stale_timeout: 60
    )
  end
  let(:guard) { Woods::Operator::PipelineGuard.new(state_dir: state_dir, cooldown: 300) }
  let(:server) do
    Woods::MCP::Server.build(
      index_dir: fixture_dir,
      operator: { pipeline_lock: repair_lock, pipeline_guard: guard },
      response_format: :json,
      warmup: false
    )
  end

  after { FileUtils.rm_rf(state_dir) }

  it 'refuses to clear an active lock and preserves its owner' do
    holder = Woods::Coordination::PipelineLock.new(
      lock_dir: state_dir, name: 'extraction', stale_timeout: 60
    )
    expect(holder.acquire).to be(true)
    token = JSON.parse(File.read(lock_path)).fetch('token')

    result = repair('clear_locks')

    expect(result['isError']).to be(true)
    expect(result.dig('_meta', 'error_code')).to eq('lock_active')
    expect(result.dig('_meta', 'action')).to eq('clear_locks')
    expect(JSON.parse(File.read(lock_path)).fetch('token')).to eq(token)
  ensure
    holder&.release
  end

  it 'clears a genuinely stale lock and reports the real repair' do
    holder = Woods::Coordination::PipelineLock.new(
      lock_dir: state_dir, name: 'extraction', stale_timeout: 60
    )
    expect(holder.acquire).to be(true)
    File.utime(Time.now - 120, Time.now - 120, lock_path)

    result = repair('clear_locks')

    expect(result['isError']).to be(false)
    expect(result.dig('structuredContent', 'data')).to eq(
      'repaired' => true, 'action' => 'clear_locks', 'outcome' => 'cleared'
    )
    expect(File.exist?(lock_path)).to be(false)
  ensure
    holder&.release
  end

  it 'preserves a fresh successor that wins the stale retirement race' do
    holder = Woods::Coordination::PipelineLock.new(
      lock_dir: state_dir, name: 'extraction', stale_timeout: 60
    )
    expect(holder.acquire).to be(true)
    File.utime(Time.now - 120, Time.now - 120, lock_path)
    successor_token = 'mcp-race-successor'
    original_rename = File.method(:rename)
    raced = false

    allow(File).to receive(:rename).and_call_original
    allow(File).to receive(:rename).with(lock_path, kind_of(String)) do |source, destination|
      unless raced
        raced = true
        retired = "#{lock_path}.raced-stale"
        original_rename.call(source, retired)
        File.write(source, JSON.generate(pid: Process.pid, token: successor_token))
        FileUtils.rm_f(retired)
      end
      original_rename.call(source, destination)
    end

    result = repair('clear_locks')

    expect(result['isError']).to be(true)
    expect(result.dig('_meta', 'error_code')).to eq('lock_active')
    expect(JSON.parse(File.read(lock_path)).fetch('token')).to eq(successor_token)
  end

  it 'reports a missing lock as a stable no-op error' do
    result = repair('clear_locks')

    expect(result['isError']).to be(true)
    expect(result.dig('_meta', 'error_code')).to eq('lock_missing')
    expect(result.dig('_meta', 'action')).to eq('clear_locks')
    expect(result.dig('structuredContent', 'data')).to be_nil
  end

  it 'resets real cooldowns and allows both pipeline operations immediately' do
    guard.record!(:extraction)
    guard.record!(:embedding)
    guard.record!(:custom_operation)
    expect(guard.allow?(:extraction)).to be(false)
    expect(guard.allow?(:embedding)).to be(false)

    result = repair('reset_cooldowns')

    expect(result['isError']).to be(false)
    expect(result.dig('structuredContent', 'data')).to eq(
      'repaired' => true, 'action' => 'reset_cooldowns', 'outcome' => 'reset'
    )
    expect(guard.allow?(:extraction)).to be(true)
    expect(guard.allow?(:embedding)).to be(true)
    expect(guard.allow?(:custom_operation)).to be(false)
  end

  it 'reports absent cooldown state as a stable no-op error' do
    result = repair('reset_cooldowns')

    expect(result['isError']).to be(true)
    expect(result.dig('_meta', 'error_code')).to eq('cooldown_state_missing')
    expect(result.dig('_meta', 'action')).to eq('reset_cooldowns')
    expect(result.dig('structuredContent', 'data')).to be_nil
  end

  it 'reports missing read-only cooldown state without creating an artifact' do
    server
    File.chmod(0o500, state_dir)

    result = repair('reset_cooldowns')

    expect(result['isError']).to be(true)
    expect(result.dig('_meta', 'error_code')).to eq('cooldown_state_missing')
    expect(result.dig('_meta', 'error_code')).not_to eq('corrupt_artifact')
    expect(File.exist?(guard_state_path)).to be(false)
  ensure
    File.chmod(0o700, state_dir)
  end

  it 'reports irrelevant read-only cooldown state without changing it' do
    guard.record!(:custom_operation)
    original = File.binread(guard_state_path)
    server
    File.chmod(0o400, guard_state_path)
    File.chmod(0o500, state_dir)

    result = repair('reset_cooldowns')

    expect(result['isError']).to be(true)
    expect(result.dig('_meta', 'error_code')).to eq('cooldown_state_missing')
    expect(File.binread(guard_state_path)).to eq(original)
  ensure
    File.chmod(0o700, state_dir)
    File.chmod(0o600, guard_state_path) if File.exist?(guard_state_path)
  end

  ['{not-json', '[1,2,3]', 'null', ''].each do |content|
    it "repairs corrupt cooldown state #{content.inspect} through the configured operator" do
      File.write(guard_state_path, content)
      expect(guard.allow?(:extraction)).to be(false)

      result = repair('reset_cooldowns')

      expect(result['isError']).to be(false)
      expect(result.dig('structuredContent', 'data')).to eq(
        'repaired' => true, 'action' => 'reset_cooldowns', 'outcome' => 'reset'
      )
      expect(JSON.parse(File.read(guard_state_path))).to eq({})
      expect(guard.state_status).to eq(:ok)
      expect(guard.allow?(:extraction)).to be(true)
      expect(guard.allow?(:embedding)).to be(true)
    end
  end

  it 'reports a write-open failure without claiming corrupt state was repaired' do
    File.write(guard_state_path, '{not-json')
    server
    allow(File).to receive(:open).and_call_original
    allow(File).to receive(:open).with(guard_state_path, File::RDWR | File::NOFOLLOW | File::NONBLOCK).and_raise(Errno::EACCES)

    result = repair('reset_cooldowns')

    expect(result['isError']).to be(true)
    expect(result.dig('structuredContent', 'data')).to be_nil
    expect(File.binread(guard_state_path)).to eq('{not-json')
    expect(guard.allow?(:extraction)).to be(false)
  end

  context 'when the guard state directory is a link' do
    let(:outside) { Dir.mktmpdir('woods-mcp-repair-outside') }
    let(:guard) do
      linked = File.join(state_dir, 'guard-state')
      File.symlink(outside, linked)
      Woods::Operator::PipelineGuard.new(state_dir: linked, cooldown: 300)
    end

    after { FileUtils.rm_rf(outside) }

    it 'refuses to reset cooldowns through it and names the real remedy' do
      File.write(File.join(outside, 'pipeline_guard.json'), '{}')
      result = repair('reset_cooldowns')
      expect(result['isError']).to be(true)
      expect(result.dig('_meta', 'error_code')).to eq('cooldown_state_dir_refused')
      expect(result.dig('_meta', 'repaired')).to be(false)
      expect(result.dig('content', 0, 'text')).to include('state directory is a link').and include('state_dir')
      expect(result.dig('content', 0, 'text')).not_to include('pipeline_guard.json')
      expect(File.read(File.join(outside, 'pipeline_guard.json'))).to eq('{}')
    end

    it 'reports the refused directory, not corrupt state, when a pipeline tool checks the cooldown' do
      response = Woods::MCP::Server.send(:cooldown_error, guard, :extraction, 'pipeline_extract')
      expect(response.to_h.dig(:_meta, :error_code)).to eq(:cooldown_state_dir_refused)
    end
  end

  def repair(action)
    request = {
      jsonrpc: '2.0',
      id: 1,
      method: 'tools/call',
      params: {
        name: 'pipeline_repair',
        arguments: { action: action },
        _meta: {
          'io.modelcontextprotocol/protocolVersion' => '2026-07-28',
          'io.modelcontextprotocol/clientInfo' => { 'name' => 'repair-spec', 'version' => '1.0' },
          'io.modelcontextprotocol/clientCapabilities' => {}
        }
      }
    }
    JSON.parse(server.handle_json(JSON.generate(request))).fetch('result')
  end
end
