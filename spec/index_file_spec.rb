# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'pathname'
require 'woods/index_file'

RSpec.describe Woods::IndexFile do
  around do |example|
    Dir.mktmpdir do |dir|
      @root = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([File.join(@root, 'models'), @outside])
      File.write(File.join(@root, 'models', 'Post.json'), '{"identifier":"Post"}')
      File.write(File.join(@outside, 'secret.json'), 'OUTSIDE-SECRET-CONTENT')
      example.run
    end
  end

  def refusal(relative)
    described_class.read(@root, relative)
    raise 'expected a refusal'
  rescue described_class::Refused => e
    e
  end

  describe '.read' do
    it 'reads a regular file below the root' do
      expect(described_class.read(@root, 'models/Post.json')).to eq('{"identifier":"Post"}')
    end

    it 'tags the content with the default external encoding, as Pathname#read does' do
      path = Pathname.new(@root).join('models', 'Post.json')
      expect(described_class.read(@root, 'models/Post.json').encoding).to eq(path.read.encoding)
    end

    it 'tags the content with a requested encoding' do
      expect(described_class.read(@root, 'models/Post.json', encoding: 'UTF-8').encoding).to eq(Encoding::UTF_8)
    end

    it 'reads through a symlinked root' do
      link = "#{@root}-link"
      File.symlink(@root, link)
      expect(described_class.read(link, 'models/Post.json')).to eq('{"identifier":"Post"}')
    end

    it 'raises Errno::ENOENT for a missing file, as File.read does' do
      expect { described_class.read(@root, 'models/Missing.json') }.to raise_error(Errno::ENOENT)
    end

    it 'raises Errno::ENOENT for a missing directory, as File.read does' do
      expect { described_class.read(@root, 'jobs/Missing.json') }.to raise_error(Errno::ENOENT)
    end

    it 'refuses a final file that is a symlink to a file outside the root' do
      File.symlink(File.join(@outside, 'secret.json'), File.join(@root, 'models', 'Linked.json'))
      error = refusal('models/Linked.json')
      expect(error).to be_a(IOError)
      expect(error.reason).to eq(:symlink)
      expect(error.message).to eq('symlink below the index root: models/Linked.json')
    end

    it 'refuses a dangling symlink' do
      File.symlink(File.join(@outside, 'nothing.json'), File.join(@root, 'models', 'Dangling.json'))
      expect(refusal('models/Dangling.json').reason).to eq(:symlink)
    end

    it 'refuses a directory component that is a symlink' do
      File.symlink(@outside, File.join(@root, 'jobs'))
      error = refusal('jobs/secret.json')
      expect(error.reason).to eq(:symlink)
      expect(error.relative).to eq('jobs')
    end

    it 'refuses a directory component that is a regular file' do
      File.write(File.join(@root, 'plain'), 'x')
      expect(refusal('plain/secret.json').reason).to eq(:non_directory)
    end

    it 'refuses a directory in place of a file' do
      FileUtils.mkdir_p(File.join(@root, 'models', 'Dir.json'))
      expect(refusal('models/Dir.json').reason).to eq(:non_regular)
    end

    it 'refuses a FIFO without blocking on it' do
      fifo = File.join(@root, 'models', 'Fifo.json')
      File.mkfifo(fifo)
      expect(refusal('models/Fifo.json').reason).to eq(:non_regular)
    end

    it 'refuses an absolute path' do
      expect(refusal(File.join(@outside, 'secret.json')).reason).to eq(:absolute)
    end

    it 'refuses a path that leaves the root once normalised' do
      expect(refusal('models/../../outside/secret.json').reason).to eq(:escapes)
      expect(refusal('..').reason).to eq(:escapes)
    end

    it 'refuses an empty path, the root itself and a NUL byte' do
      expect(refusal('').reason).to eq(:invalid)
      expect(refusal('models/..').reason).to eq(:invalid)
      expect(refusal("models/Post.json\0").reason).to eq(:invalid)
    end

    it 'refuses a path that is not valid in its encoding, as a refusal rather than ArgumentError' do
      expect(refusal("models/\xFF.json".dup.force_encoding(Encoding::UTF_8)).reason).to eq(:invalid)
    end

    it 'refuses a trailing slash on a file path' do
      expect(refusal('models/Post.json/').reason).to eq(:invalid)
    end

    it 'carries no cause, whose message would name the absolute path' do
      File.symlink(File.join(@outside, 'secret.json'), File.join(@root, 'models', 'Linked.json'))
      allow(File).to receive(:lstat).and_call_original
      allow(File).to receive(:lstat).with(File.join(@root, 'models', 'Linked.json'))
                                    .and_return(File.lstat(File.join(@root, 'models', 'Post.json')))
      expect(refusal('models/Linked.json').cause).to be_nil
      expect(refusal("models/\xFF.json".dup.force_encoding(Encoding::UTF_8)).cause).to be_nil
    end

    it 'never carries the content or an absolute host path in a refusal' do
      File.symlink(File.join(@outside, 'secret.json'), File.join(@root, 'models', 'Linked.json'))
      File.symlink(@outside, File.join(@root, 'jobs'))
      messages = [refusal('models/Linked.json'), refusal('jobs/secret.json'),
                  refusal(File.join(@outside, 'secret.json'))].map(&:message)
      messages.each do |message|
        expect(message).not_to include('OUTSIDE-SECRET-CONTENT')
        expect(message).not_to include(File.dirname(@root))
      end
    end
  end

  describe '.binread' do
    it 'reads the bytes as binary' do
      expect(described_class.binread(@root, 'models/Post.json').encoding).to eq(Encoding::BINARY)
    end

    it 'refuses a symlink' do
      File.symlink(File.join(@outside, 'secret.json'), File.join(@root, 'models', 'Linked.json'))
      expect { described_class.binread(@root, 'models/Linked.json') }.to raise_error(described_class::Refused)
    end
  end

  describe '.read_if_present' do
    it 'returns nil when nothing is at the path' do
      expect(described_class.read_if_present(@root, 'models/Missing.json')).to be_nil
      expect(described_class.read_if_present(@root, 'jobs/_index.json')).to be_nil
    end

    it 'refuses a symlink rather than treating it as absent' do
      File.symlink(File.join(@outside, 'nothing.json'), File.join(@root, 'models', 'Dangling.json'))
      expect { described_class.read_if_present(@root, 'models/Dangling.json') }
        .to raise_error(described_class::Refused)
    end
  end

  describe '.present?' do
    it 'judges by lstat: a regular file and a dangling link are present, nothing is not' do
      expect(described_class.present?(@root, 'models/Post.json')).to be(true)
      File.symlink(File.join(@outside, 'nothing.json'), File.join(@root, 'models', 'Dangling.json'))
      expect(described_class.present?(@root, 'models/Dangling.json')).to be(true)
      expect(described_class.present?(@root, 'models/Missing.json')).to be(false)
      expect(described_class.present?(@root, 'jobs/Missing.json')).to be(false)
    end

    it 'refuses a symlinked directory component' do
      File.symlink(@outside, File.join(@root, 'jobs'))
      expect { described_class.present?(@root, 'jobs/secret.json') }.to raise_error(described_class::Refused)
    end
  end

  describe '.regular_file?' do
    it 'answers true for a regular file and false for nothing' do
      expect(described_class.regular_file?(@root, 'models/Post.json')).to be(true)
      expect(described_class.regular_file?(@root, 'woods.sqlite3')).to be(false)
    end

    it 'refuses a symlink, a dangling symlink and a directory' do
      File.symlink(File.join(@outside, 'secret.json'), File.join(@root, 'linked.sqlite3'))
      File.symlink(File.join(@outside, 'gone'), File.join(@root, 'dangling.sqlite3'))
      FileUtils.mkdir_p(File.join(@root, 'dir.sqlite3'))
      expect { described_class.regular_file?(@root, 'linked.sqlite3') }
        .to raise_error(described_class::Refused, /symlink/)
      expect { described_class.regular_file?(@root, 'dangling.sqlite3') }.to raise_error(described_class::Refused)
      expect { described_class.regular_file?(@root, 'dir.sqlite3') }.to raise_error(described_class::Refused, /regular/)
    end
  end

  describe '.open' do
    it 'yields the opened regular file' do
      expect(described_class.open(@root, 'models/Post.json') { |file| file.stat.file? }).to be(true)
    end
  end

  describe '.contained_directory' do
    it 'returns the path of a real directory below the root' do
      expect(described_class.contained_directory(@root, 'models')).to eq(Pathname.new(File.join(@root, 'models')))
    end

    it 'accepts a symlinked directory that resolves inside the root, returning the path as written' do
      File.symlink(File.join(@root, 'models'), File.join(@root, 'kept'))
      expect(described_class.contained_directory(@root, 'kept')).to eq(Pathname.new(File.join(@root, 'kept')))
    end

    it 'returns nil when nothing, or a dangling link, is there' do
      expect(described_class.contained_directory(@root, 'jobs')).to be_nil
      File.symlink(File.join(@outside, 'gone'), File.join(@root, 'dangling'))
      expect(described_class.contained_directory(@root, 'dangling')).to be_nil
    end

    it 'refuses a symlinked directory that resolves outside the root, and a regular file' do
      File.symlink(@outside, File.join(@root, 'jobs'))
      expect { described_class.contained_directory(@root, 'jobs') }
        .to raise_error(described_class::Refused, 'index path leaves the index root: jobs')
      expect { described_class.contained_directory(@root, 'models/Post.json') }
        .to raise_error(described_class::Refused, /not a directory below the index root/)
    end

    it 'refuses a link to the root itself' do
      File.symlink(@root, File.join(@root, 'self'))
      expect { described_class.contained_directory(@root, 'self') }.to raise_error(described_class::Refused)
    end
  end
end
