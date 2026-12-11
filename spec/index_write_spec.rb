# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'pathname'
require 'woods/index_write'

RSpec.describe Woods::IndexWrite do
  let(:refused) { Woods::IndexFile::Refused }

  around do |example|
    Dir.mktmpdir do |dir|
      @base = dir
      @root = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([File.join(@root, 'models'), @outside])
      @target = File.join(@outside, 'target.json')
      File.write(@target, 'OUTSIDE')
      example.run
    end
  end

  def outside_listing
    Dir.glob('**/*', File::FNM_DOTMATCH, base: @outside).sort
  end

  def expect_outside_untouched(listing)
    expect(File.read(@target)).to eq('OUTSIDE')
    expect(outside_listing).to eq(listing)
  end

  def refusal
    yield
    raise 'expected a refusal'
  rescue refused => e
    e
  end

  describe '.write' do
    it 'writes a new file and replaces an existing one' do
      described_class.write(@root, 'models/Post.json', 'one')
      described_class.write(@root, 'models/Post.json', 'two')
      expect(File.read(File.join(@root, 'models', 'Post.json'))).to eq('two')
    end

    it 'creates missing directories below the root' do
      described_class.write(@root, 'flows/deep/doc.json', 'x')
      expect(File.read(File.join(@root, 'flows', 'deep', 'doc.json'))).to eq('x')
    end

    it 'creates the root when it is missing' do
      root = File.join(@base, 'fresh')
      described_class.write(root, 'manifest.json', '{}')
      expect(File.read(File.join(root, 'manifest.json'))).to eq('{}')
    end

    it 'writes the bytes as given, whatever their encoding' do
      described_class.write(@root, 'SUMMARY.md', 'café ─')
      expect(File.binread(File.join(@root, 'SUMMARY.md'))).to eq('café ─'.b)
    end

    it 'gives a new file the mode File.write would, unless a mode is given' do
      described_class.write(@root, 'a.json', 'x')
      described_class.write(@root, 'b.json', 'x', mode: 0o600)
      expect(File.stat(File.join(@root, 'a.json')).mode & 0o777).to eq(0o666 & ~File.umask)
      expect(File.stat(File.join(@root, 'b.json')).mode & 0o777).to eq(0o600)
    end

    it 'refuses to write through a final symlink, leaving the link and its target as they were' do
      listing = outside_listing
      File.symlink(@target, File.join(@root, 'models', 'Post.json'))
      error = refusal { described_class.write(@root, 'models/Post.json', 'INSIDE') }
      expect(error.message).to eq('symlink below the index root: models/Post.json')
      expect(File.symlink?(File.join(@root, 'models', 'Post.json'))).to be(true)
      expect_outside_untouched(listing)
    end

    it 'refuses a dangling final symlink without creating its target' do
      File.symlink(File.join(@outside, 'created.json'), File.join(@root, 'models', 'Post.json'))
      listing = outside_listing
      expect(refusal { described_class.write(@root, 'models/Post.json', 'x') }.reason).to eq(:symlink)
      expect_outside_untouched(listing)
    end

    it 'refuses a directory where the file belongs' do
      FileUtils.mkdir_p(File.join(@root, 'models', 'Post.json'))
      expect(refusal { described_class.write(@root, 'models/Post.json', 'x') }.reason).to eq(:non_regular)
    end

    it 'replaces a hard link with its own file, leaving the other name as it was' do
      File.link(@target, File.join(@root, 'models', 'Post.json'))
      listing = outside_listing
      described_class.write(@root, 'models/Post.json', 'INSIDE')
      expect(File.read(File.join(@root, 'models', 'Post.json'))).to eq('INSIDE')
      expect_outside_untouched(listing)
    end

    it 'refuses a directory component linked outside the root, writing nothing there' do
      FileUtils.mkdir_p(File.join(@outside, 'jobs'))
      File.symlink(File.join(@outside, 'jobs'), File.join(@root, 'jobs'))
      listing = outside_listing
      error = refusal { described_class.write(@root, 'jobs/Job.json', 'x') }
      expect(error.message).to eq('symlink below the index root: jobs')
      expect(error.cause).to be_nil
      expect_outside_untouched(listing)
    end

    it 'refuses a dangling directory link without creating its target' do
      File.symlink(File.join(@outside, 'gone'), File.join(@root, 'jobs'))
      listing = outside_listing
      expect(refusal { described_class.write(@root, 'jobs/Job.json', 'x') }.reason).to eq(:symlink)
      expect_outside_untouched(listing)
    end

    it 'refuses a regular file where a directory belongs' do
      File.write(File.join(@root, 'plain'), 'x')
      expect(refusal { described_class.write(@root, 'plain/Job.json', 'x') }.reason).to eq(:non_directory)
    end

    it 'refuses a directory link that resolves inside the root, as the read of the file refuses it' do
      FileUtils.mkdir_p(File.join(@root, 'kept'))
      File.symlink(File.join(@root, 'kept'), File.join(@root, 'jobs'))
      expect(refusal { described_class.write(@root, 'jobs/Job.json', 'x') }.reason).to eq(:symlink)
      expect(Dir.children(File.join(@root, 'kept'))).to be_empty
    end

    it 'writes through a directory link resolving inside the root only when asked (contained:)' do
      FileUtils.mkdir_p(File.join(@root, 'kept'))
      File.symlink(File.join(@root, 'kept'), File.join(@root, 'dumps'))
      described_class.write(@root, 'dumps/latest', 'x', contained: true)
      expect(File.read(File.join(@root, 'kept', 'latest'))).to eq('x')
      File.unlink(File.join(@root, 'dumps'))
      File.symlink(@outside, File.join(@root, 'dumps'))
      expect(refusal { described_class.write(@root, 'dumps/latest', 'x', contained: true) }.reason)
        .to eq(:escapes)
    end

    it 'writes through a symlinked root' do
      link = "#{@root}-link"
      File.symlink(@root, link)
      described_class.write(link, 'models/Post.json', 'x')
      expect(File.read(File.join(@root, 'models', 'Post.json'))).to eq('x')
    end

    it 'refuses an escaping or absolute relative path' do
      expect(refusal { described_class.write(@root, '../outside/target.json', 'x') }.reason).to eq(:escapes)
      expect(refusal { described_class.write(@root, @target, 'x') }.reason).to eq(:absolute)
      expect(File.read(@target)).to eq('OUTSIDE')
    end

    it 'leaves the existing file as it was when the write fails, with no temp file left behind' do
      File.write(File.join(@root, 'models', 'Post.json'), 'old')
      allow(File).to receive(:rename).and_raise(Errno::EACCES)
      expect { described_class.write(@root, 'models/Post.json', 'new') }.to raise_error(Errno::EACCES)
      expect(File.read(File.join(@root, 'models', 'Post.json'))).to eq('old')
      expect(Dir.children(File.join(@root, 'models'))).to eq(['Post.json'])
    end
  end
end

RSpec.describe Woods::IndexFile, '.writable_directory' do
  let(:refused) { Woods::IndexFile::Refused }

  around do |example|
    Dir.mktmpdir do |dir|
      @root = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@root, @outside])
      example.run
    end
  end

  def refusal
    yield
    raise 'expected a refusal'
  rescue refused => e
    e
  end

  it 'creates missing directories, accepts existing ones and returns the path' do
    expect(described_class.writable_directory(@root, 'flows/deep')).to eq(Pathname.new(File.join(@root, 'flows/deep')))
    described_class.writable_directory(@root, 'flows/deep')
    expect(File.directory?(File.join(@root, 'flows', 'deep'))).to be(true)
  end

  it 'creates nothing with create: false' do
    described_class.writable_directory(@root, 'flows', create: false)
    expect(File.exist?(File.join(@root, 'flows'))).to be(false)
  end

  it 'refuses any link below the root by default, creating nothing through it' do
    File.symlink(@outside, File.join(@root, 'dumps'))
    FileUtils.mkdir_p(File.join(@root, 'kept'))
    File.symlink(File.join(@root, 'kept'), File.join(@root, 'snapshots'))
    expect(refusal { described_class.writable_directory(@root, 'dumps/2026') }.message)
      .to eq('symlink below the index root: dumps')
    expect(refusal { described_class.writable_directory(@root, 'snapshots') }.reason).to eq(:symlink)
    expect(Dir.children(@outside)).to be_empty
    expect(Dir.children(File.join(@root, 'kept'))).to be_empty
  end

  it 'accepts a link resolving inside the root with contained: true, and refuses one resolving outside' do
    FileUtils.mkdir_p(File.join(@root, 'kept'))
    File.symlink(File.join(@root, 'kept'), File.join(@root, 'dumps'))
    expect(described_class.writable_directory(@root, 'dumps/2026', contained: true))
      .to eq(Pathname.new(File.join(@root, 'dumps/2026')))
    expect(File.directory?(File.join(@root, 'kept', '2026'))).to be(true)
    File.symlink(@outside, File.join(@root, 'away'))
    error = refusal { described_class.writable_directory(@root, 'away', contained: true) }
    expect(error.message).to eq('index path leaves the index root: away')
    expect(error.cause).to be_nil
  end

  it 'refuses a dangling link in either form, and a link to the root itself with contained: true' do
    File.symlink(File.join(@outside, 'gone'), File.join(@root, 'dangling'))
    File.symlink(@root, File.join(@root, 'self'))
    expect(refusal { described_class.writable_directory(@root, 'dangling') }.reason).to eq(:symlink)
    expect(refusal { described_class.writable_directory(@root, 'dangling', contained: true) }.reason).to eq(:symlink)
    expect(refusal { described_class.writable_directory(@root, 'self', contained: true) }.reason).to eq(:escapes)
    expect(File.exist?(File.join(@outside, 'gone'))).to be(false)
  end

  it 'refuses a file where a directory belongs, an absolute path and an escaping one' do
    File.write(File.join(@root, 'plain'), 'x')
    expect(refusal { described_class.writable_directory(@root, 'plain/x') }.reason).to eq(:non_directory)
    expect(refusal { described_class.writable_directory(@root, @outside) }.reason).to eq(:absolute)
    expect(refusal { described_class.writable_directory(@root, '../outside') }.reason).to eq(:escapes)
  end

  it 'accepts a symlinked root' do
    link = "#{@root}-link"
    File.symlink(@root, link)
    described_class.writable_directory(link, 'models')
    expect(File.directory?(File.join(@root, 'models'))).to be(true)
  end
end

RSpec.describe Woods::IndexFile, '.open_file' do
  let(:append) { File::WRONLY | File::APPEND | File::CREAT }

  around do |example|
    Dir.mktmpdir do |dir|
      @root = dir
      @target = File.join(dir, 'target.log')
      File.write(@target, 'OUTSIDE')
      example.run
    end
  end

  it 'appends to a regular file and creates a missing one' do
    path = File.join(@root, 'a.jsonl')
    described_class.open_file(path, append) { |f| f.write("1\n") }
    described_class.open_file(path, append) { |f| f.write("2\n") }
    expect(File.read(path)).to eq("1\n2\n")
  end

  it 'refuses a final symlink and a dangling one, writing nothing' do
    File.symlink(@target, File.join(@root, 'linked.jsonl'))
    File.symlink(File.join(@root, 'created.jsonl'), File.join(@root, 'dangling.jsonl'))
    expect { described_class.open_file(File.join(@root, 'linked.jsonl'), append) { |f| f.write('x') } }
      .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: linked.jsonl')
    expect { described_class.open_file(File.join(@root, 'dangling.jsonl'), append) { |f| f.write('x') } }
      .to raise_error(Woods::IndexFile::Refused, /symlink/)
    expect(File.read(@target)).to eq('OUTSIDE')
    expect(File.exist?(File.join(@root, 'created.jsonl'))).to be(false)
  end

  it 'refuses a hard-linked file opened for writing, and opens it read-only' do
    File.link(@target, File.join(@root, 'hard.jsonl'))
    [File::WRONLY | File::APPEND, File::RDWR].each do |flags|
      expect { described_class.open_file(File.join(@root, 'hard.jsonl'), flags) { |f| f.write('x') } }
        .to raise_error(Woods::IndexFile::Refused, 'hard-linked file in the index: hard.jsonl')
    end
    expect(described_class.open_file(File.join(@root, 'hard.jsonl'), File::RDONLY, &:read)).to eq('OUTSIDE')
    expect(File.read(@target)).to eq('OUTSIDE')
  end

  it 'refuses a FIFO without blocking' do
    File.mkfifo(File.join(@root, 'fifo.jsonl'))
    expect { described_class.open_file(File.join(@root, 'fifo.jsonl'), append) { |f| f.write('x') } }
      .to raise_error(Woods::IndexFile::Refused, /not a regular file/)
  end
end
