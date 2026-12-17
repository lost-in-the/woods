# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'open3'
require 'tmpdir'
require 'woods/source_inputs/git_index'
require 'woods/source_inputs/scanner'
require 'woods/source_inputs/stable_reader'

RSpec.describe Woods::SourceInputs::GitIndex do
  around do |example|
    Dir.mktmpdir('woods-git-index') do |dir|
      @root = File.join(dir, 'repo')
      @output_dir = File.join(dir, 'index')
      FileUtils.mkdir_p([File.join(@root, 'app/models'), @output_dir])
      @key = Woods::SourceInputs::PrivateKey.new(output_dir: @output_dir, create: true)
      example.run
    end
  end

  def git!(*args)
    out, status = Open3.capture2e('git', '-C', @root, *args)
    raise "git #{args.join(' ')} failed: #{out}" unless status.success?
  end

  def init_repo_with_file(rel_path, content)
    git!('init', '-q')
    git!('config', 'user.email', 'test@example.com')
    git!('config', 'user.name', 'Test')
    full = File.join(@root, rel_path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
    git!('add', rel_path)
    # Age the file strictly before .git/index mtime to satisfy the racy-git guard
    past = Time.now - 10
    File.utime(past, past, full)
    git!('update-index', '--refresh', '-q')
    # Advance .git/index mtime slightly ahead of the file mtime
    idx_time = Time.now
    File.utime(idx_time, idx_time, File.join(@root, '.git/index'))
    full
  end

  it 'reuses clean tracked file identities from .git/index without reading file bytes' do
    init_repo_with_file('app/models/user.rb', "class User; end\n")

    scan = Woods::SourceInputs::Scanner.new(root: @root, output_dir: @output_dir, key: @key).call

    expect(scan['complete']).to be(true)
    expect(scan['metrics']['reused_files']).to eq(1)
    expect(scan['metrics']['hashed_files']).to eq(0)
    expect(scan['metrics']['bytes']).to eq(0)

    expected = described_class.keyed_identity(@key.bytes, described_class.blob_oid_for_bytes("class User; end\n"))
    expect(scan['files']['app/models/user.rb']).to eq(expected)

    # StableReader validates the git-index keyed identity seamlessly
    read = Woods::SourceInputs::StableReader.new(root: @root, key: @key)
                                            .read('app/models/user.rb', identity: expected)
    expect(read['source']).to eq("class User; end\n")
  end

  it 'produces the exact same identity before and after git add for a modified file' do
    full = init_repo_with_file('app/models/user.rb', "class User; end\n")
    File.write(full, "class User\n  def hi = 1\nend\n")

    dirty_scan = Woods::SourceInputs::Scanner.new(root: @root, output_dir: @output_dir, key: @key).call
    expect(dirty_scan['metrics']['hashed_files']).to eq(1)
    expect(dirty_scan['metrics']['reused_files']).to eq(0)

    git!('add', 'app/models/user.rb')
    past = Time.now - 5
    File.utime(past, past, full)
    git!('update-index', '--refresh', '-q')
    now = Time.now
    File.utime(now, now, File.join(@root, '.git/index'))

    clean_scan = Woods::SourceInputs::Scanner.new(root: @root, output_dir: @output_dir, key: @key).call
    expect(clean_scan['metrics']['reused_files']).to eq(1)
    expect(clean_scan['metrics']['hashed_files']).to eq(0)
    expect(clean_scan['files']['app/models/user.rb']).to eq(dirty_scan['files']['app/models/user.rb'])
  end

  it 'hashes racy files (mtime >= .git/index mtime) from disk instead of trusting .git/index' do
    full = init_repo_with_file('app/models/user.rb', "class User; end\n")
    future = File.stat(File.join(@root, '.git/index')).mtime + 2
    File.utime(future, future, full)

    scan = Woods::SourceInputs::Scanner.new(root: @root, output_dir: @output_dir, key: @key).call
    expect(scan['metrics']['hashed_files']).to eq(1)
    expect(scan['metrics']['reused_files']).to eq(0)
  end

  it 'still rejects external symlinks and hashes untracked files from disk' do
    init_repo_with_file('app/models/user.rb', "class User; end\n")
    File.write(File.join(@root, 'app/models/untracked.rb'), "class Untracked; end\n")

    outside = File.join(File.dirname(@root), 'outside.rb')
    File.write(outside, "class Secret; end\n")
    File.symlink(outside, File.join(@root, 'app/models/leak.rb'))

    scan = Woods::SourceInputs::Scanner.new(root: @root, output_dir: @output_dir, key: @key).call
    expect(scan['complete']).to be(false)
    expect(scan['errors']).to include(
      hash_including('reason' => 'external_source_path', 'path' => 'app/models/leak.rb')
    )
    expect(scan['files']).to have_key('app/models/untracked.rb')
    expect(scan['metrics']['reused_files']).to eq(1)
    expect(scan['metrics']['hashed_files']).to eq(1)
  end

  it 'falls back cleanly when .git/index checksum is corrupt or .gitattributes declares a filter' do
    init_repo_with_file('app/models/user.rb', "class User; end\n")
    File.write(File.join(@root, '.gitattributes'), "*.rb filter=custom\n")
    expect(described_class.load(@root)).to be_nil

    File.delete(File.join(@root, '.gitattributes'))
    expect(described_class.load(@root)).not_to be_nil

    index_file = File.join(@root, '.git/index')
    bytes = File.binread(index_file)
    bytes.setbyte(bytes.bytesize - 1, bytes.getbyte(bytes.bytesize - 1) ^ 0xff)
    File.binwrite(index_file, bytes)
    expect(described_class.load(@root)).to be_nil
  end

  it 'falls back when WOODS_GIT_INDEX_SCAN=0' do
    init_repo_with_file('app/models/user.rb', "class User; end\n")
    allow(ENV).to receive(:fetch).and_call_original
    allow(ENV).to receive(:fetch).with('WOODS_GIT_INDEX_SCAN', nil).and_return('0')
    expect(described_class.load(@root)).to be_nil
  end
end
