# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'woods/index_file'

# Woods::IndexFile reads one file inside an index directory and refuses a
# path that is absolute or leaves the root, a symlink below the root, and a
# final entry that is not a regular file. The root itself may be a symlink.
RSpec.describe Woods::IndexFile do
  let(:marker) { 'OUTSIDE-ROOT-MARKER' }

  around do |example|
    Dir.mktmpdir('woods-index-file') do |dir|
      @base = dir
      @root = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([File.join(@root, 'flows'), @outside])
      File.write(File.join(@root, 'flows', 'doc.json'), '{"name":"café"}')
      File.write(File.join(@outside, 'doc.json'), marker)
      example.run
    end
  end

  def expect_refused(reason, message)
    yield
    raise 'expected the read to be refused'
  rescue described_class::Refused => e
    expect(e).to be_a(IOError)
    expect([e.reason, e.message]).to match([reason, message])
    expect(e.message).not_to include(marker, @base)
  end

  it 'reads a regular file below the root as UTF-8, whatever the default external encoding' do
    previous = [Encoding.default_external, Encoding.default_internal]
    Encoding.default_external = Encoding::US_ASCII
    Encoding.default_internal = Encoding::UTF_8
    text = described_class.read(@root, 'flows/doc.json')
    expect([text, text.encoding, text.valid_encoding?]).to eq(['{"name":"café"}', Encoding::UTF_8, true])
    expect(text.b).to eq(File.binread(File.join(@root, 'flows', 'doc.json')))
  ensure
    Encoding.default_external, Encoding.default_internal = previous
  end

  it 'reads bytes with binread' do
    expect(described_class.binread(@root, 'flows/doc.json').encoding).to eq(Encoding::BINARY)
  end

  it 'reads through a root that is itself a symlink' do
    alias_root = File.join(@base, 'alias')
    File.symlink(@root, alias_root)
    expect(described_class.read(alias_root, 'flows/doc.json')).to include('café')
  end

  it 'accepts a Pathname root and a path that normalises inside the root' do
    expect(described_class.read(Pathname.new(@root), 'flows/./x/../doc.json')).to include('café')
  end

  it 'refuses an absolute path without naming it' do
    expect_refused(:absolute, 'index path is absolute') do
      described_class.read(@root, File.join(@outside, 'doc.json'))
    end
  end

  it 'refuses a path that leaves the root after normalisation' do
    expect_refused(:escapes, 'index path leaves the index root') do
      described_class.read(@root, 'flows/../../outside/doc.json')
    end
  end

  it 'refuses an empty path or one with a NUL byte' do
    expect_refused(:invalid, 'index path is not a relative file name') { described_class.read(@root, '') }
    expect_refused(:invalid, 'index path is not a relative file name') { described_class.read(@root, "a\0b") }
  end

  it 'refuses a path with invalid UTF-8 or a trailing slash' do
    bad = "flows/\xFF.json".dup.force_encoding(Encoding::UTF_8)
    expect_refused(:invalid, 'index path is not a relative file name') { described_class.read(@root, bad) }
    expect_refused(:invalid, 'index path is not a relative file name') { described_class.present?(@root, bad) }
    expect_refused(:invalid, 'index path is not a relative file name') do
      described_class.read(@root, 'flows/doc.json/')
    end
  end

  it 'never chains the system error, whose message names the absolute path' do
    File.symlink(File.join(@outside, 'doc.json'), File.join(@root, 'flows', 'out.json'))
    described_class.read(@root, 'flows/out.json')
  rescue described_class::Refused => e
    expect(e.cause).to be_nil
  end

  describe '.regular_file?' do
    it 'answers whether a regular file is there, and refuses anything else' do
      expect(described_class.regular_file?(@root, 'flows/doc.json')).to be(true)
      expect(described_class.regular_file?(@root, 'flows/none.json')).to be(false)
      File.symlink(File.join(@outside, 'doc.json'), File.join(@root, 'flows', 'out.json'))
      expect_refused(:symlink, 'symlink below the index root: flows/out.json') do
        described_class.regular_file?(@root, 'flows/out.json')
      end
      expect_refused(:non_regular, 'not a regular file in the index: flows') do
        described_class.regular_file?(@root, 'flows')
      end
    end
  end

  it 'refuses a final file that is a symlink, even to a file inside the root' do
    File.symlink(File.join(@outside, 'doc.json'), File.join(@root, 'flows', 'out.json'))
    File.symlink(File.join(@root, 'flows', 'doc.json'), File.join(@root, 'flows', 'in.json'))
    expect_refused(:symlink, 'symlink below the index root: flows/out.json') do
      described_class.read(@root, 'flows/out.json')
    end
    expect_refused(:symlink, 'symlink below the index root: flows/in.json') do
      described_class.read(@root, 'flows/in.json')
    end
  end

  it 'refuses a symlinked directory below the root, naming the component' do
    FileUtils.rm_rf(File.join(@root, 'flows'))
    File.symlink(@outside, File.join(@root, 'flows'))
    expect_refused(:symlink, 'symlink below the index root: flows') { described_class.read(@root, 'flows/doc.json') }
    expect_refused(:symlink, 'symlink below the index root: flows') do
      described_class.present?(@root, 'flows/doc.json')
    end
  end

  it 'refuses a final entry that is not a regular file' do
    FileUtils.mkdir_p(File.join(@root, 'flows', 'dir.json'))
    File.mkfifo(File.join(@root, 'flows', 'fifo.json'))
    expect_refused(:non_regular, 'not a regular file in the index: flows/dir.json') do
      described_class.read(@root, 'flows/dir.json')
    end
    expect_refused(:non_regular, 'not a regular file in the index: flows/fifo.json') do
      described_class.read(@root, 'flows/fifo.json')
    end
  end

  it 'refuses a component below the root that is not a directory' do
    expect_refused(:non_directory, 'not a directory below the index root: flows/doc.json') do
      described_class.read(@root, 'flows/doc.json/inner.json')
    end
  end

  it 'reports a missing file as missing, without its absolute path' do
    expect_refused(:missing, 'missing index file: flows/none.json') { described_class.read(@root, 'flows/none.json') }
    expect_refused(:missing, 'missing index file: nowhere/none.json') do
      described_class.read(@root, 'nowhere/none.json')
    end
  end

  it 'answers nil from read_if_present only when nothing, not even a link, is there' do
    expect(described_class.read_if_present(@root, 'flows/none.json')).to be_nil
    expect(described_class.read_if_present(@root, 'nowhere/none.json')).to be_nil
    expect(described_class.read_if_present(@root, 'flows/doc.json')).to include('café')
    File.symlink(File.join(@base, 'dangling'), File.join(@root, 'flows', 'dangling.json'))
    expect_refused(:symlink, 'symlink below the index root: flows/dangling.json') do
      described_class.read_if_present(@root, 'flows/dangling.json')
    end
  end

  it 'answers present? by the entry itself, not by what a link points at' do
    expect(described_class.present?(@root, 'flows/doc.json')).to be(true)
    expect(described_class.present?(@root, 'flows/none.json')).to be(false)
  end

  describe '.directory' do
    it 'returns a real directory below the root and nil for an absent one' do
      expect(described_class.directory(@root, 'flows')).to eq(Pathname.new(File.join(@root, 'flows')))
      expect(described_class.directory(@root, 'none')).to be_nil
    end

    it 'refuses a symlinked or non-directory entry' do
      File.symlink(@outside, File.join(@root, 'linked'))
      expect_refused(:symlink, 'symlink below the index root: linked') { described_class.directory(@root, 'linked') }
      expect_refused(:non_directory, 'not a directory below the index root: flows/doc.json') do
        described_class.directory(@root, 'flows/doc.json')
      end
    end
  end

  describe '.contained_directory' do
    it 'accepts a real directory or a link resolving inside the root, and nil for nothing or a dangling link' do
      FileUtils.mkdir_p(File.join(@root, 'kept'))
      File.symlink(File.join(@root, 'kept'), File.join(@root, 'inside'))
      File.symlink(File.join(@base, 'gone'), File.join(@root, 'dangling'))
      expect(described_class.contained_directory(@root, 'flows')).to eq(Pathname.new(File.join(@root, 'flows')))
      expect(described_class.contained_directory(@root, 'inside')).to eq(Pathname.new(File.join(@root, 'inside')))
      expect(described_class.contained_directory(@root, 'none')).to be_nil
      expect(described_class.contained_directory(@root, 'dangling')).to be_nil
    end

    it 'refuses a link resolving outside the root, and a file' do
      File.symlink(@outside, File.join(@root, 'away'))
      expect_refused(:escapes, 'index path leaves the index root: away') do
        described_class.contained_directory(@root, 'away')
      end
      expect_refused(:non_directory, 'not a directory below the index root: flows/doc.json') do
        described_class.contained_directory(@root, 'flows/doc.json')
      end
    end
  end

  it 'yields the opened descriptor to open' do
    expect(described_class.open(@root, 'flows/doc.json') { |file| file.stat.file? }).to be(true)
  end
end
