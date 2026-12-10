# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/index_file'
require 'woods/index_write'
require 'woods/coordination/pipeline_lock'
require 'woods/operator/pipeline_guard'
require 'woods/session_tracer/file_store'

# The review's findings on the 1.6 write rules: a rewritten file keeps its
# mode and a read-only one is not replaced; an unwritable directory is
# named relative to the index; and the files Woods places itself (pipeline
# guard state, pipeline lock, sessions) judge their own directory wherever
# it is, never the configured output directory.
RSpec.describe 'Index write modes and own directories' do
  let(:refused) { Woods::IndexFile::Refused }

  around do |example|
    Dir.mktmpdir do |dir|
      @base = dir
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([File.join(@index, 'models'), @outside])
      original = Woods.configuration
      Woods.configuration = Woods::Configuration.new
      Woods.configuration.output_dir = File.join(dir, 'configured')
      example.run
    ensure
      Woods.configuration = original
    end
  end

  def outside_listing
    Dir.glob('**/*', File::FNM_DOTMATCH, base: @outside).sort
  end

  def mode_of(path)
    File.stat(path).mode & 0o7777
  end

  describe 'Woods::IndexWrite.write and file modes' do
    let(:path) { File.join(@index, 'models', 'Post.json') }

    %w[0640 0600 0664].each do |octal|
      it "keeps an existing #{octal} file at #{octal}" do
        File.write(path, 'old')
        File.chmod(octal.to_i(8), path)
        Woods::IndexWrite.write(@index, 'models/Post.json', 'new')
        expect(File.read(path)).to eq('new')
        expect(mode_of(path)).to eq(octal.to_i(8))
      end
    end

    it 'refuses a file without owner write permission with EACCES, leaving its bytes' do
      File.write(path, 'old')
      File.chmod(0o444, path)
      expect { Woods::IndexWrite.write(@index, 'models/Post.json', 'new') }
        .to raise_error(Errno::EACCES) { |error| expect(error.message).not_to include(@base) }
      expect(File.read(path)).to eq('old')
      expect(mode_of(path)).to eq(0o444)
    end

    it 'gives a new file the umask mode' do
      Woods::IndexWrite.write(@index, 'models/New.json', 'x')
      expect(mode_of(File.join(@index, 'models', 'New.json'))).to eq(0o666 & ~File.umask)
    end

    it 'names an unwritable directory relative to the index, without an absolute path' do
      allow(Tempfile).to receive(:new).and_raise(Errno::EACCES, File.join(@index, 'models', '.woods-123'))
      expect { Woods::IndexWrite.write(@index, 'models/Post.json', 'x') }
        .to raise_error(Errno::EACCES) { |error|
          expect(error.message).to include('index directory must be writable by the user running Woods: models')
          expect(error.message).not_to include(@base)
        }
    end
  end

  describe Woods::Operator::PipelineGuard do
    it 'refuses a linked state directory, writing nothing outside, though it is not the configured index' do
      File.symlink(@outside, File.join(@index, 'state'))
      listing = outside_listing
      guard = described_class.new(state_dir: File.join(@index, 'state'))
      expect { guard.record!(:extract) }.to raise_error(refused, 'symlink below the index root: state')
      expect(outside_listing).to eq(listing)
    end

    it 'creates and records into a real state directory (must keep)' do
      guard = described_class.new(state_dir: File.join(@index, 'state'))
      guard.record!(:extract)
      expect(guard.allow?(:extract)).to be(false)
    end
  end

  describe Woods::Coordination::PipelineLock do
    it 'refuses a linked lock directory, creating nothing outside' do
      File.symlink(@outside, File.join(@index, 'locks'))
      listing = outside_listing
      lock = described_class.new(lock_dir: File.join(@index, 'locks'), name: 'extract')
      expect { lock.acquire }.to raise_error(refused, 'symlink below the index root: locks')
      expect(outside_listing).to eq(listing)
    end
  end

  describe Woods::SessionTracer::FileStore do
    let(:sessions) { File.join(@base, 'served', 'sessions') }

    it 'refuses a linked session directory outside the configured index' do
      FileUtils.mkdir_p(File.dirname(sessions))
      File.symlink(@outside, sessions)
      expect { described_class.new(base_dir: sessions) }
        .to raise_error(refused, 'symlink below the index root: sessions')
    end

    it 'refuses record, clear and clear_all once the directory is swapped for a link, deleting nothing outside' do
      store = described_class.new(base_dir: sessions)
      File.write(File.join(@outside, 'abc.jsonl'), "{}\n")
      FileUtils.rm_rf(sessions)
      File.symlink(@outside, sessions)
      listing = outside_listing
      expect { store.record('abc', 'p' => 1) }.to raise_error(refused, /sessions/)
      expect { store.clear('abc') }.to raise_error(refused, /sessions/)
      expect { store.clear_all }.to raise_error(refused, /sessions/)
      expect(outside_listing).to eq(listing)
      expect(File.read(File.join(@outside, 'abc.jsonl'))).to eq("{}\n")
    end

    it 'records, clears and clears all in a real directory (must keep)' do
      store = described_class.new(base_dir: sessions)
      store.record('abc', 'p' => 1)
      store.record('def', 'p' => 2)
      store.clear('abc')
      expect(store.read('abc')).to eq([])
      store.clear_all
      expect(Dir.children(sessions)).to be_empty
    end
  end
end
