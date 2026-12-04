# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'openssl'
require 'timeout'
require 'woods/source_inputs/scanner'

RSpec.describe Woods::SourceInputs::Scanner do
  around do |example|
    Dir.mktmpdir('woods-source') do |root|
      @root = root
      @output = File.join(@root, 'index')
      @key = Woods::SourceInputs::PrivateKey.new(output_dir: @output, create: true)
      example.run
    end
  end

  def write(path, content)
    target = File.join(@root, path)
    FileUtils.mkdir_p(File.dirname(target))
    File.binwrite(target, content)
    target
  end

  def scan(**limits)
    described_class.new(root: @root, output_dir: @output, key: @key, **limits).call
  end

  it 'records the capture start before walking rather than when the scan finishes' do
    started = Time.at(1_790_000_000.75)
    scanner = described_class.new(root: @root, output_dir: @output, key: @key)
    allow(Time).to receive(:now).and_return(started)
    allow(scanner).to receive(:walk).and_wrap_original do |method|
      allow(Time).to receive(:now).and_return(started + 60)
      method.call
    end

    expect(scanner.call.fetch('captured_at')).to eq(started.to_f)
  end

  it 'captures shared input scopes without booting a Rails application' do
    write('app/services/pay.rb', 'class Pay; end')
    write('config/locales/en.yml', 'en: {}')
    write('notes/README.md', 'unrelated')
    result = scan
    expect(result['complete']).to be(true)
    expect(result['files'].keys).to eq(%w[app/services/pay.rb config/locales/en.yml])
    expect(result['scope_paths']).to include(
      'file:services' => ['app/services/pay.rb'], 'whole:events' => ['app/services/pay.rb'],
      'runtime' => ['app/services/pay.rb'], 'file:i18n' => ['config/locales/en.yml']
    )
  end

  it 'covers launcher boot files and declared roots while retaining generated-directory exclusions' do
    paths = %w[Rakefile config.ru application.gemspec config/application_config.rb .custom/loader.rb]
    paths.each { |path| write(path, 'input') }
    write('.agents/skills/noise.rb', 'ignored')
    rules = Woods::SourceInputs::Scopes.new(extra_roots: ['.custom'])
    result = described_class.new(root: @root, output_dir: @output, key: @key, scopes: rules).call
    expect(result['files'].keys).to eq(paths.sort)
    expect(result['scope_paths']['boot']).to eq((paths - ['.custom/loader.rb']).sort)
    expect(result['scope_paths']['declared']).to eq(['.custom/loader.rb'])
  end

  it 'uses keyed identities for every file, including low entropy secrets' do
    write('.env', 'SECRET=1234')
    result = scan
    digest = result['files'].fetch('.env')
    expect(digest).to eq(OpenSSL::HMAC.hexdigest('SHA256', @key.bytes, 'SECRET=1234'))
    expect(digest).not_to eq(Digest::SHA256.hexdigest('SECRET=1234'))
    expect(JSON.generate(result)).not_to include('SECRET=1234', @key.bytes.unpack1('H*'))
    expect(result['scope_paths']['boot']).to eq(['.env'])
  end

  it 'detects repeated same-size same-mtime rewrites through bytes' do
    path = write('app/services/pay.rb', 'version1')
    first = scan
    timestamp = File.mtime(path)
    File.binwrite(path, 'version2')
    File.utime(timestamp, timestamp, path)
    expect(scan['files']).not_to eq(first['files'])
  end

  it 'reuses a known identity when every stamp field matches, and re-hashes when one moves' do
    path = write('app/services/pay.rb', 'version1')
    write('app/services/ship.rb', 'ship')
    first = described_class.new(root: @root, output_dir: @output, key: @key)
    before = first.call
    known = first.stamps.to_h { |relative, stamp| [relative, [stamp, before['files'].fetch(relative)]] }

    unchanged = described_class.new(root: @root, output_dir: @output, key: @key, known: known).call
    expect(unchanged['files']).to eq(before['files'])
    expect(unchanged['metrics']).to include('reused_files' => 2, 'hashed_files' => 0, 'bytes' => 0)

    sleep 0.01
    File.binwrite(path, 'version2')
    changed = described_class.new(root: @root, output_dir: @output, key: @key, known: known).call
    expect(changed['files']['app/services/ship.rb']).to eq(before['files']['app/services/ship.rb'])
    expect(changed['files']['app/services/pay.rb']).not_to eq(before['files']['app/services/pay.rb'])
    expect(changed['metrics']).to include('reused_files' => 1, 'hashed_files' => 1)
  end

  it 'does not reuse an identity for a same-size rewrite that restores the mtime, because ctime still moves' do
    path = write('app/services/pay.rb', 'version1')
    first = described_class.new(root: @root, output_dir: @output, key: @key)
    before = first.call
    known = first.stamps.to_h { |relative, stamp| [relative, [stamp, before['files'].fetch(relative)]] }
    timestamp = File.mtime(path)
    sleep 0.01
    File.binwrite(path, 'version2')
    File.utime(timestamp, timestamp, path)

    after = described_class.new(root: @root, output_dir: @output, key: @key, known: known).call
    expect(after['files']).not_to eq(before['files'])
    expect(after['metrics']).to include('reused_files' => 0)
  end

  it 'prunes the index itself and normal generated directories before scanning contents' do
    write('tmp/deep/app/services/not_input.rb', 'generated')
    write('index/app/services/not_input.rb', 'generated')
    write('app/services/pay.rb', 'input')
    result = scan
    expect(result['files'].keys).to eq(['app/services/pay.rb'])
    expect(result['metrics']['visited_files']).to eq(1)
  end

  it 'captures contained directory aliases under their logical input paths' do
    write('app/services/pay.rb', 'input')
    File.symlink(File.join(@root, 'app/services'), File.join(@root, 'app/linked'))
    result = scan
    expect(result['complete']).to be(true)
    expect(result['files'].keys).to eq(%w[app/linked/pay.rb app/services/pay.rb])
    expect(result['files'].values.uniq.size).to eq(1)
    expect(result['scope_paths']['runtime']).to eq(%w[app/linked/pay.rb app/services/pay.rb])
  end

  it 'does not treat unconsumed static files in directory links as source inputs' do
    write('public/shared/logo.svg', '<svg/>')
    File.symlink('shared', File.join(@root, 'public/static'))
    Dir.mktmpdir('woods-public-static') do |outside|
      File.write(File.join(outside, 'photo.jpg'), 'not source')
      File.symlink(outside, File.join(@root, 'public/uploads'))
      allow(File).to receive(:open).and_call_original

      expect(scan).to include('complete' => true, 'files' => {}, 'errors' => [])
      expect(File).not_to have_received(:open).with(File.join(outside, 'photo.jpg'), any_args)
    end
  end

  it 'rejects consumed external files without reading their contents' do
    FileUtils.mkdir_p(File.join(@root, 'app/services'))
    Dir.mktmpdir('woods-external-source') do |outside|
      source = File.join(outside, 'pay.rb')
      File.write(source, 'external source')
      File.symlink(outside, File.join(@root, 'app/services/shared'))
      allow(File).to receive(:open).and_call_original

      result = scan
      expect(result).to include('complete' => false, 'files' => {})
      expect(result['errors']).to include('reason' => 'external_source_path', 'path' => 'app/services/shared/pay.rb')
      expect(File).not_to have_received(:open).with(source, any_args)
    end
  end

  it 'still scopes package files found through a static directory alias' do
    write('public/shared/package.yml', 'enforce_dependencies: true')
    File.symlink('shared', File.join(@root, 'public/static'))

    expect(scan['scope_paths']['whole:packages']).to eq(%w[public/shared/package.yml public/static/package.yml])
  end

  it 'bounds cycles without suppressing independent aliases of the same directory' do
    write('app/services/pay.rb', 'input')
    File.symlink(File.join(@root, 'app'), File.join(@root, 'app/services/loop'))
    File.symlink(File.join(@root, 'app/services'), File.join(@root, 'app/alias'))

    result = Timeout.timeout(2) { scan }
    expect(result['complete']).to be(false)
    expect(result['files'].keys).to eq(%w[app/alias/pay.rb app/services/pay.rb])
    expect(result['errors']).to include('reason' => 'source_directory_cycle', 'path' => 'app/services/loop')
  end

  it 'refuses a directory link that changes after its entries were enumerated' do
    write('public/first/logo.svg', 'first')
    write('public/second/logo.svg', 'second')
    link = File.join(@root, 'public/static')
    File.symlink('first', link)
    allow(Dir).to receive(:children).and_wrap_original do |method, path, **options|
      names = method.call(path, **options)
      if path == link
        File.unlink(link)
        File.symlink('second', link)
      end
      names
    end

    expect(scan['errors']).to include('reason' => 'source_changed_during_read', 'path' => 'public/static')
  end

  it 'keeps directory-link traversal under the existing file budget' do
    write('app/services/pay.rb', 'input')
    File.symlink(File.join(@root, 'app/services'), File.join(@root, 'app/alias'))

    expect(scan(max_files: 1)['errors']).to include('reason' => 'scan_file_budget')
  end

  it 'prunes aliases of the output directory before visiting generated contents' do
    write('index/app/services/generated.rb', 'not input')
    FileUtils.mkdir_p(File.join(@root, 'app/services'))
    File.symlink(@output, File.join(@root, 'app/services/generated'))

    expect(scan).to include('complete' => true, 'files' => {}, 'errors' => [])
  end

  it 'does not accept an external target swapped in after containment was checked' do
    inside = write('app/services/z_inside.rb', 'inside')
    link = File.join(@root, 'app/services/a_link.rb')
    File.symlink(inside, link)
    Dir.mktmpdir('woods-external') do |outside|
      foreign = File.join(outside, 'foreign.rb')
      File.write(foreign, 'external')
      original = File.method(:open)
      allow(File).to receive(:open).and_wrap_original do |_method, path, *args, &block|
        if [inside, link].include?(path) && File.readlink(link) == inside
          File.unlink(link)
          File.symlink(foreign, link)
        end
        original.call(path, *args, &block)
      end
      result = scan
      expect(result['complete']).to be(false)
      expect(result['files']).not_to have_key('app/services/a_link.rb')
    end
  end

  it 'handles spaces, commas and newlines without path splitting' do
    path = "app/services/a b,c\nd.rb"
    write(path, 'input')
    expect(scan['files'].keys).to eq([path])
  end

  %w[app/services public/uploads].each do |directory|
    it "records incomplete evidence for a byte-invalid filename in #{directory}" do
      write("#{directory}/bad_".b + "\xFF.rb".b, 'input')
      write('app/services/good.rb', 'input')
      result = scan
      expect(result['complete']).to be(false)
      expect(result['files'].keys).to eq(['app/services/good.rb'])
      error = result['errors'].find { |item| item['reason'] == 'undecodable_source_path' }
      expect(error.fetch('path')).to include('bad_', '\\xFF')
      expect(JSON.parse(JSON.generate(result))['complete']).to be(false)
    end
  end

  it 'prunes undecodable directories and bounds path diagnostics and traversal' do
    directory = "app/services/#{'x' * 200}/".b + ('x' * 230).b + "\xFF".b
    write(File.join(directory, 'child.rb'), 'input')
    allow(File).to receive(:lstat).and_call_original
    result = scan
    expect(File).not_to have_received(:lstat).with(a_string_ending_with('/child.rb'))
    expect(result['complete']).to be(false)
    expect(result['errors'].first.fetch('path').bytesize).to be <= 1030
    expect(result['errors'].first.fetch('path')).to end_with('...')
    expect(JSON.parse(JSON.generate(result))['complete']).to be(false)
    expect(result['files']).to be_empty
  end

  it 'counts undecodable entries against the file budget and caps their diagnostics' do
    25.times { |index| write("public/uploads/#{index}_".b + "\xFF".b, 'input') }
    result = scan
    expect(result['complete']).to be(false)
    expect(result['errors'].size).to eq(20)
    expect(result['metrics']['visited_files']).to eq(25)
    expect(scan(max_files: 1)['errors']).to include('reason' => 'scan_file_budget')
  end

  it 'returns explicit file and byte budget errors' do
    write('app/services/pay.rb', 'a' * 100)
    write('app/services/order.rb', 'b' * 100)
    expect(scan(max_files: 1)['errors']).to include('reason' => 'scan_file_budget')
    expect(scan(max_bytes: 1)['errors']).to include('reason' => 'scan_byte_budget')
  end

  it 'refuses invalid budget values' do
    [0, -1, Float::INFINITY, Float::NAN, '1'].each do |value|
      expect { scan(max_seconds: value) }.to raise_error(ArgumentError)
    end
  end

  it 'does not acknowledge bytes that change while they are read' do
    path = write('app/services/pay.rb', 'a' * 40_000)
    original = File.method(:stat)
    rewritten = false
    # The only path stat of a regular file is the one that follows the hash.
    allow(File).to receive(:stat) do |target|
      if target == path && !rewritten
        rewritten = true
        File.binwrite(path, 'b' * 40_000)
      end
      original.call(target)
    end
    result = scan
    expect(rewritten).to be(true)
    expect(result['complete']).to be(false)
    expect(result['files']).to be_empty
    expect(result['errors']).to include('reason' => 'source_changed_during_read', 'path' => 'app/services/pay.rb')
  end

  describe 'path resolution' do
    it 'rechecks an unchanged regular file without resolving its path again' do
      write('app/models/user.rb', 'class User; end')
      write('app/services/deep/nested/pay.rb', 'class Pay; end')
      first = described_class.new(root: @root, output_dir: @output, key: @key)
      captured = first.call
      known = first.stamps.to_h { |path, stamp| [path, [stamp, captured['files'].fetch(path)]] }
      allow(File).to receive(:realpath).and_call_original

      recheck = described_class.new(root: @root, output_dir: @output, key: @key, known: known).call

      expect(recheck['files']).to eq(captured['files'])
      expect(recheck['metrics']).to include('reused_files' => 2, 'hashed_files' => 0)
      expect(File).not_to have_received(:realpath).with(a_string_ending_with('.rb'))
    end

    it 'gives a symlinked file the identity of the file it resolves to' do
      write('app/models/user.rb', 'class User; end')
      File.symlink(File.join(@root, 'app/models/user.rb'), File.join(@root, 'app/models/alias.rb'))
      first = scan

      expect(first['complete']).to be(true)
      expect(first['files']['app/models/alias.rb']).to eq(first['files']['app/models/user.rb'])
    end

    it 'still refuses a symlinked file that resolves outside the root' do
      outside = File.join(Dir.mktmpdir('woods-outside'), 'secret.rb')
      File.write(outside, 'SECRET = 1')
      FileUtils.mkdir_p(File.join(@root, 'app/models'))
      File.symlink(outside, File.join(@root, 'app/models/leak.rb'))

      result = scan

      expect(result['files']).to be_empty
      expect(result['errors']).to include('reason' => 'external_source_path', 'path' => 'app/models/leak.rb')
    ensure
      FileUtils.rm_rf(File.dirname(outside)) if outside
    end

    it 'resolves a file under a symlinked directory through the directory' do
      write('engines/core/app/models/thing.rb', 'class Thing; end')
      FileUtils.mkdir_p(File.join(@root, 'app'))
      File.symlink(File.join(@root, 'engines/core/app/models'), File.join(@root, 'app/models'))

      result = scan

      expect(result['complete']).to be(true)
      expect(result['files']).to include('app/models/thing.rb')
    end
  end

  describe 'priority_paths' do
    it 'hashes priority files before app/ and avoids double-visiting them on a complete walk' do
      5.times { |i| write("app/models/item_#{i}.rb", "class Item#{i}; end") }
      write('config/application.rb', 'module Shop; class Application; end; end')

      bounded = scan(priority_paths: ['config/application.rb'], max_files: 2)
      expect(bounded['files']).to include('config/application.rb')
      expect(bounded['checked_paths']).to eq(['config/application.rb'])

      full = scan(priority_paths: ['config/application.rb'])
      expect(full['complete']).to be(true)
      expect(full['metrics']['visited_files']).to eq(6)
      expect(full['scope_paths']['boot']).to eq(['config/application.rb'])
    end

    it 'still enforces root containment for a symlinked priority path escaping root' do
      outside = File.join(Dir.mktmpdir('woods-priority-outside'), 'application.rb')
      File.write(outside, 'module Outside; end')
      FileUtils.mkdir_p(File.join(@root, 'config'))
      File.symlink(outside, File.join(@root, 'config/application.rb'))

      result = scan(priority_paths: ['config/application.rb'])
      expect(result['files']).to be_empty
      expect(result['errors']).to eq([{ 'reason' => 'external_source_path', 'path' => 'config/application.rb' }])
      expect(result['checked_paths']).to eq(['config/application.rb'])
    ensure
      FileUtils.rm_rf(File.dirname(outside)) if outside
    end
  end
end

RSpec.describe Woods::SourceInputs::PrivateKey do
  it 'creates a private stable key outside generation payloads' do
    Dir.mktmpdir('woods-key') do |output|
      key = described_class.new(output_dir: output, create: true)
      again = described_class.new(output_dir: output, create: true)
      expect(again.bytes).to eq(key.bytes)
      expect(File.stat(File.join(output, described_class::FILE_NAME)).mode & 0o777).to eq(0o600)
    end
  end

  it 'refuses a FIFO key without blocking before validation' do
    Dir.mktmpdir('woods-key') do |output|
      path = File.join(output, described_class::FILE_NAME)
      File.mkfifo(path, 0o600)
      Timeout.timeout(1) do
        expect { described_class.new(output_dir: output) }.to raise_error(described_class::Unavailable)
      end
    end
  end

  it 'never repairs or trusts an insecure existing key' do
    Dir.mktmpdir('woods-key') do |output|
      path = File.join(output, described_class::FILE_NAME)
      File.binwrite(path, 'x' * 32)
      File.chmod(0o644, path)
      expect { described_class.new(output_dir: output, create: true) }
        .to raise_error(described_class::Unavailable, 'insecure_identity_key')
      expect(File.stat(path).mode & 0o777).to eq(0o644)
    end
  end

  it 'reports a missing key without creating one on the reader path' do
    Dir.mktmpdir('woods-key') do |output|
      expect { described_class.new(output_dir: output) }
        .to raise_error(described_class::Unavailable, 'identity_key_unavailable')
      expect(Dir.children(output)).to be_empty
    end
  end
end
