# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'base64'
require 'json'
require 'woods/source_inputs/launcher'

RSpec.describe Woods::SourceInputs::Launcher do
  let(:root) { File.expand_path('../..', __dir__) }

  around do |example|
    Dir.mktmpdir('woods-launcher') do |app|
      @app = app
      @output = File.join(app, 'index')
      @record = File.join(app, 'child.json')
      @child = File.join(app, 'child.rb')
      File.write(@child, <<~RUBY)
        require 'json'
        descriptor = JSON.parse(ENV.fetch('WOODS_SOURCE_CAPTURE'))
        capture = JSON.parse(File.read(descriptor.fetch('path')))
        File.write('child.json', JSON.generate(descriptor: descriptor, capture: capture, arguments: ARGV,
                                                output: ENV.fetch('WOODS_OUTPUT'), pid: Process.pid))
        exit Integer(ENV.fetch('WOODS_FIXTURE_EXIT', '0'))
      RUBY
      example.run
    end
  end

  def run_launcher(*args)
    described_class.run(['--root', @app, '--output', @output, *args], command: [RbConfig.ruby, @child])
  end

  def child
    JSON.parse(File.read(@record))
  end

  it 'uses an executable application rake binstub from the selected root' do
    binstub = File.join(@app, 'bin/rake')
    FileUtils.mkdir_p(File.dirname(binstub))
    File.write(binstub, "#!#{RbConfig.ruby}\n#{File.read(@child)}")
    File.chmod(0o755, binstub)
    expect(described_class.run(['--root', @app, '--output', @output, 'full'])).to eq(0)
    expect(child.fetch('arguments')).to eq(['woods:extract'])
  end

  [false, true].each do |exists|
    it "uses bundle exec rake when the application binstub is #{exists ? 'not executable' : 'absent'}" do
      if exists
        FileUtils.mkdir_p(File.join(@app, 'bin'))
        File.write(File.join(@app, 'bin/rake'), 'not executable')
      end
      status = double('process status', exitstatus: 0)
      expect(Process).to receive(:spawn).with(kind_of(Hash), 'bundle', 'exec', 'rake', 'woods:extract',
                                              chdir: @app, pgroup: true).and_return(12_345)
      allow(Process).to receive(:wait2).with(12_345).and_return([12_345, status])
      expect(described_class.run(['--root', @app, '--output', @output, 'full'])).to eq(0)
    end
  end

  it 'uses the same roots for a nested declaration and its parent in the boot handoff' do
    FileUtils.mkdir_p(File.join(@app, 'packs/billing'))
    expect(run_launcher('--source-root', 'packs', '--source-root', 'packs/billing', 'full')).to eq(0)

    expect(child.fetch('descriptor').fetch('extra_roots')).to eq(['packs'])
    parent = Woods::SourceInputs::Scopes.new(extra_roots: ['packs'])
    expect(child.fetch('capture').fetch('rules')).to eq(parent.fingerprint)
  end

  it 'captures before a fresh child and cleans the private handoff after success' do
    FileUtils.mkdir_p(File.join(@app, 'app/services'))
    File.write(File.join(@app, 'app/services/pay.rb'), 'before boot')
    expect(run_launcher('full')).to eq(0)
    record = child
    expect(record.fetch('pid')).not_to eq(Process.pid)
    expect(record.fetch('capture').fetch('snapshot').fetch('files').keys).to eq(['app/services/pay.rb'])
    expect(record.fetch('arguments')).to eq(['woods:extract'])
    expect(record.fetch('capture')).to include('root' => @app, 'output' => @output, 'operation' => 'full')
    expect(record.fetch('capture').fetch('nonce')).to eq(record.fetch('descriptor').fetch('nonce'))
    expect(File.exist?(record.fetch('descriptor').fetch('path'))).to be(false)
  end

  it 'hands off a complete capture of an unchanged tree that load slows past the quick-reader budget' do
    FileUtils.mkdir_p(File.join(@app, 'app/models'))
    FileUtils.mkdir_p(File.join(@app, 'lib'))
    40.times { |i| File.write(File.join(@app, "app/models/model_#{i}.rb"), "class Model#{i}; end") }
    File.write(File.join(@app, 'lib/ledger_client.rb'), 'module LedgerClient; end')
    allow_any_instance_of(Woods::SourceInputs::Scanner).to receive(:monotonic) do |scanner|
      1_000.0 + (scanner.instance_variable_get(:@visited).to_i * 0.5)
    end

    expect(run_launcher('full')).to eq(0)
    snapshot = child.fetch('capture').fetch('snapshot')
    expect(snapshot).to include('complete' => true, 'errors' => [])
    expect(snapshot.fetch('files')).to have_key('lib/ledger_client.rb')
  end

  it 'binds the capture to the physical root when --root is a symlink alias (F4)' do
    alias_root = File.join(Dir.mktmpdir('woods-launcher-alias'), 'alias')
    File.symlink(@app, alias_root)
    FileUtils.mkdir_p(File.join(@app, 'app/models'))
    File.write(File.join(@app, 'app/models/post.rb'), 'class Post; end')

    expect(described_class.run(['--root', alias_root, '--output', @output, 'full'],
                               command: [RbConfig.ruby, @child])).to eq(0)
    expect(child.fetch('capture')).to include('root' => File.realpath(@app))
    expect(child.fetch('capture').fetch('snapshot').fetch('files').keys).to eq(['app/models/post.rb'])
  ensure
    FileUtils.rm_rf(File.dirname(alias_root)) if alias_root
  end

  it 'accepts incremental paths named through the alias, present or deleted (F4)' do
    alias_root = File.join(Dir.mktmpdir('woods-launcher-alias'), 'alias')
    File.symlink(@app, alias_root)
    FileUtils.mkdir_p(File.join(@app, 'app/models'))
    File.write(File.join(@app, 'app/models/post.rb'), 'class Post; end')

    expect(described_class.run(['--root', alias_root, '--output', @output, 'incremental',
                                File.join(alias_root, 'app/models/post.rb'),
                                File.join(alias_root, 'app/models/gone.rb')],
                               command: [RbConfig.ruby, @child])).to eq(0)
    task = child.fetch('arguments').fetch(0)
    batch = JSON.parse(Base64.strict_decode64(task[/\Awoods:hook_refresh\[(.*)\]\z/, 1]))
    expect(batch.fetch('events').map { |event| event.fetch('path') })
      .to eq(['app/models/post.rb', 'app/models/gone.rb'])
    expect(described_class.run(['--root', alias_root, '--output', @output, 'incremental',
                                File.join(File.dirname(alias_root), 'outside.rb')],
                               command: [RbConfig.ruby, @child])).to eq(1)
  ensure
    FileUtils.rm_rf(File.dirname(alias_root)) if alias_root
  end

  it 'keeps the in-tree path of a symlinked source, whether its target is inside or outside the root' do
    outside = Dir.mktmpdir('woods-launcher-outside')
    FileUtils.mkdir_p(File.join(@app, 'app/models'))
    FileUtils.mkdir_p(File.join(@app, 'lib'))
    File.write(File.join(@app, 'lib/real.rb'), 'class Real; end')
    File.write(File.join(outside, 'shared.rb'), 'class Shared; end')
    File.symlink(File.join(@app, 'lib/real.rb'), File.join(@app, 'app/models/real.rb'))
    File.symlink(File.join(outside, 'shared.rb'), File.join(@app, 'app/models/shared.rb'))

    expect(run_launcher('incremental', 'app/models/real.rb', File.join(@app, 'app/models/shared.rb'))).to eq(0)
    task = child.fetch('arguments').fetch(0)
    batch = JSON.parse(Base64.strict_decode64(task[/\Awoods:hook_refresh\[(.*)\]\z/, 1]))
    expect(batch.fetch('events').map { |event| event.fetch('path') })
      .to eq(%w[app/models/real.rb app/models/shared.rb])
  ensure
    FileUtils.rm_rf(outside) if outside
  end

  it 'preserves a JSON incremental path and restart escalation through the hook task' do
    expect(run_launcher('incremental', "app/services/a,b c\nd.rb")).to eq(0)
    record = child
    encoded = record.fetch('arguments').first.split('[', 2).last.delete_suffix(']')
    batch = JSON.parse(Base64.strict_decode64(encoded))
    expect(batch.fetch('events').first.fetch('path')).to eq("app/services/a,b c\nd.rb")
    expect(record.fetch('capture').fetch('operation')).to eq('incremental')
    expect(run_launcher('incremental', 'config/initializers/pay.rb')).to eq(0)
    expect(child.fetch('capture').fetch('operation')).to eq('full')
    expect(child.fetch('arguments').first).to start_with('woods:hook_refresh[')
  end

  it 'validates operation/path arguments before creating output or starting a child' do
    [%w[unknown], %w[full extra], %w[incremental], %w[incremental ../outside.rb],
     %w[refresh unknown], %w[refresh routes,models], %w[--source-root ../outside full]].each do |args|
      expect(run_launcher(*args)).to eq(1)
      expect(File.exist?(@record)).to be(false)
      expect(File.directory?(@output)).to be(false)
    end
  end

  it 'forwards requested refresh types as one validated rake argument' do
    expect(run_launcher('refresh', 'routes', 'controllers')).to eq(0)
    expect(child.fetch('arguments')).to eq(['woods:refresh[routes,controllers]'])
    expect(child.fetch('capture').fetch('operation')).to eq('refresh')
  end

  it 'propagates daemon deferral and failure codes and cleans the handoff' do
    [75, 1].each do |code|
      previous = ENV.fetch('WOODS_FIXTURE_EXIT', nil)
      begin
        ENV['WOODS_FIXTURE_EXIT'] = code.to_s
        expect(run_launcher('incremental', 'app/services/pay.rb')).to eq(code)
      ensure
        ENV['WOODS_FIXTURE_EXIT'] = previous
      end
      expect(File.exist?(child.fetch('descriptor').fetch('path'))).to be(false)
    end
  end

  %i[mode symlink fifo malformed].each do |kind|
    it "refuses a #{kind} identity key with safe, actionable diagnostics" do
      FileUtils.mkdir_p(@output)
      path = File.join(@output, Woods::SourceInputs::PrivateKey::FILE_NAME)
      case kind
      when :fifo then File.mkfifo(path, 0o600)
      when :symlink then File.symlink(@child, path)
      else
        File.binwrite(path, 'private-key-bytes'.ljust(kind == :mode ? 32 : 20, '!'))
        File.chmod(kind == :mode ? 0o644 : 0o600, path)
      end
      previous = File.lstat(path)
      expected = /#{Regexp.escape(path)}.*(?:owner|regular|32 bytes|symlink)/m

      Timeout.timeout(2) do
        expect { expect(run_launcher('full')).to eq(1) }.to output(expected).to_stderr
      end
      expect(File.exist?(@record)).to be(false)
      expect(File.lstat(path).mode).to eq(previous.mode)
      expect(File.lstat(path).ino).to eq(previous.ino)
    end
  end

  it 'names the key ownership requirement without changing bytes or freshness reason codes' do
    FileUtils.mkdir_p(@output)
    path = File.join(@output, Woods::SourceInputs::PrivateKey::FILE_NAME)
    bytes = 'never-print-private-key-material!'
    File.binwrite(path, bytes)
    File.chmod(0o600, path)
    allow(Process).to receive(:uid).and_return(File.stat(path).uid + 1)

    expect { expect(run_launcher('full')).to eq(1) }
      .to output(/insecure_identity_key: #{Regexp.escape(path.inspect)}.*owned by this UID/).to_stderr
    expect(File.binread(path)).to eq(bytes)
    expect(File.stat(path).mode & 0o777).to eq(0o600)
    expect(File.exist?(@record)).to be(false)
  end
end
