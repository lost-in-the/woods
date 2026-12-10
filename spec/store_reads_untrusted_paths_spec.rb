# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods/index_file'
require 'woods/temporal/json_snapshot_store'
require 'woods/session_tracer/file_store'

# The JSON snapshot store (snapshots/ in the index directory) and the session
# tracer's file store read through Woods::IndexFile: a symlink or a
# non-regular file is refused, and its target's content never reaches a
# result or a warning.
RSpec.describe 'Store reads of untrusted index paths' do
  let(:secret) { 'OUTSIDE-SECRET-CONTENT' }
  let(:refused) { Woods::IndexFile::Refused }

  around do |example|
    Dir.mktmpdir do |dir|
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([@index, @outside])
      File.write(File.join(@outside, 'secret.txt'), "#{secret}\n")
      File.write(File.join(@outside, 'snapshot.json'),
                 JSON.generate('git_sha' => 'bbb2222', 'git_branch' => secret, 'extracted_at' => '2030-01-01',
                               'units' => {}))
      File.write(File.join(@outside, 'session.jsonl'), "#{JSON.generate('path' => secret)}\n")
      example.run
    end
  end

  def link(path, target)
    FileUtils.rm_rf(path)
    File.symlink(target, path)
  end

  describe Woods::Temporal::JsonSnapshotStore do
    subject(:store) { described_class.new(dir: @index) }

    let(:manifest) do
      { 'git_sha' => 'aaa1111', 'git_branch' => 'main', 'extracted_at' => '2026-01-01T10:00:00Z' }
    end
    let(:units) { [{ identifier: 'Post', type: 'model', source_hash: 'h1' }] }
    let(:snapshots) { File.join(@index, 'snapshots') }

    before { store.capture(manifest, units) }

    it 'refuses find on a snapshot that is a symlink' do
      link(File.join(snapshots, 'bbb2222.json'), File.join(@outside, 'snapshot.json'))
      expect { store.find('bbb2222') }.to raise_error(refused, %r{symlink below the index root: snapshots/bbb2222})
    end

    it 'skips a symlinked snapshot in a listing with a warning, as a corrupt one, without the outside content' do
      link(File.join(snapshots, 'bbb2222.json'), File.join(@outside, 'snapshot.json'))
      listed = nil
      expect { listed = store.list }
        .to output(satisfy { |text| text.include?('Skipping') && !text.include?(secret) }).to_stderr
      expect(listed.map { |s| s[:git_sha] }).to eq(['aaa1111'])
      expect(listed.to_s).not_to include(secret)
    end

    it 'skips every snapshot of a symlinked snapshots directory' do
      FileUtils.cp_r(snapshots, File.join(@outside, 'snapshots'))
      FileUtils.cp(File.join(@outside, 'snapshot.json'), File.join(@outside, 'snapshots', 'bbb2222.json'))
      link(snapshots, File.join(@outside, 'snapshots'))
      listed = nil
      expect { listed = store.list }.to output(/symlink below the index root: snapshots/).to_stderr
      expect(listed).to eq([])
    end

    it 'refuses find on a dangling symlinked snapshot rather than answering not found' do
      link(File.join(snapshots, 'bbb2222.json'), File.join(@outside, 'gone.json'))
      expect { store.find('bbb2222') }.to raise_error(refused, /symlink below the index root/)
    end

    it 'refuses a snapshot that is a FIFO without blocking' do
      File.mkfifo(File.join(snapshots, 'bbb2222.json'))
      expect { store.find('bbb2222') }.to raise_error(refused, /not a regular file/)
    end

    it 'reads healthy snapshots (must keep)' do
      expect(store.find('aaa1111')).to include(git_sha: 'aaa1111')
      expect(store.list.size).to eq(1)
      expect(store.find('ccc3333')).to be_nil
    end
  end

  describe Woods::SessionTracer::FileStore do
    subject(:store) { described_class.new(base_dir: File.join(@index, 'sessions')) }

    before { store }

    it 'refuses a session file that is a symlink' do
      link(File.join(@index, 'sessions', 'abc.jsonl'), File.join(@outside, 'session.jsonl'))
      expect { store.read('abc') }.to raise_error(refused, /symlink below the index root: abc\.jsonl/)
    end

    it 'refuses a session file that is a FIFO without blocking' do
      File.mkfifo(File.join(@index, 'sessions', 'abc.jsonl'))
      expect { store.read('abc') }.to raise_error(refused, /not a regular file/)
    end

    it 'reads a healthy session and answers [] for an absent one (must keep)' do
      store.record('abc', 'path' => '/posts')
      expect(store.read('abc')).to eq([{ 'path' => '/posts' }])
      expect(store.read('none')).to eq([])
    end
  end
end
