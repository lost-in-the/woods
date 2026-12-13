# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'open3'
require 'rbconfig'
require 'woods/atomic_file'
require 'woods/temporal/json_snapshot_store'

RSpec.describe Woods::Temporal::JsonSnapshotStore do
  let(:tmpdir) { Dir.mktmpdir }

  # The index-relative path the store reads a snapshot file through.
  def snapshot_relative(path)
    File.join('snapshots', File.basename(path))
  end

  after { FileUtils.remove_entry(tmpdir) }

  subject(:store) { described_class.new(dir: tmpdir) }

  let(:manifest_v1) do
    {
      'git_sha' => 'aaa1111',
      'git_branch' => 'main',
      'extracted_at' => '2026-01-01T10:00:00Z',
      'rails_version' => '8.1.0',
      'ruby_version' => '3.3.0',
      'total_units' => 3,
      'counts' => { 'models' => 2, 'services' => 1 },
      'gemfile_lock_sha' => 'lock_hash_1',
      'schema_sha' => 'schema_hash_1'
    }
  end

  let(:units_v1) do
    [
      { identifier: 'User', type: 'model', source_hash: 'h1', metadata_hash: 'm1', dependencies_hash: 'd1' },
      { identifier: 'Post', type: 'model', source_hash: 'h2', metadata_hash: 'm2', dependencies_hash: 'd2' },
      { identifier: 'AuthService', type: 'service', source_hash: 'h3', metadata_hash: 'm3', dependencies_hash: 'd3' }
    ]
  end

  let(:manifest_v2) do
    {
      'git_sha' => 'bbb2222',
      'git_branch' => 'main',
      'extracted_at' => '2026-01-02T10:00:00Z',
      'rails_version' => '8.1.0',
      'ruby_version' => '3.3.0',
      'total_units' => 3,
      'counts' => { 'models' => 2, 'services' => 1 },
      'gemfile_lock_sha' => 'lock_hash_1',
      'schema_sha' => 'schema_hash_1'
    }
  end

  let(:units_v2) do
    [
      { identifier: 'User', type: 'model', source_hash: 'h1_changed', metadata_hash: 'm1', dependencies_hash: 'd1' },
      { identifier: 'Comment', type: 'model', source_hash: 'h4', metadata_hash: 'm4', dependencies_hash: 'd4' },
      { identifier: 'AuthService', type: 'service', source_hash: 'h3', metadata_hash: 'm3', dependencies_hash: 'd3' }
    ]
  end

  # units_v2 plus one more unit — used for the re-capture diff spec below.
  let(:units_v3) do
    units_v2 + [{ identifier: 'Extra', type: 'model', source_hash: 'h5',
                  metadata_hash: 'm5', dependencies_hash: 'd5' }]
  end

  # ── snapshot_path validation ──────────────────────────────────────

  describe 'path traversal validation' do
    it 'rejects git SHAs containing path traversal characters' do
      expect { store.find('../../../etc/passwd') }.to raise_error(ArgumentError, /Invalid git SHA/)
    end

    it 'rejects git SHAs with spaces' do
      expect { store.find('abc 123') }.to raise_error(ArgumentError, /Invalid git SHA/)
    end

    it 'accepts valid hex git SHAs' do
      expect(store.find('aaa1111')).to be_nil # not found, but no error
    end

    it 'accepts uppercase hex git SHAs' do
      expect(store.find('AAA1111')).to be_nil
    end
  end

  # ── corrupt file handling ───────────────────────────────────────

  describe 'corrupt file handling' do
    it 'skips corrupt JSON files in list without raising' do
      store.capture(manifest_v1, units_v1)
      # Write a corrupt file into the snapshots directory
      File.write(File.join(tmpdir, 'snapshots', 'corrupt.json'), 'not valid json{{{')

      result = store.list
      expect(result.size).to eq(1)
      expect(result.first[:git_sha]).to eq('aaa1111')
    end

    it 'skips corrupt JSON files in unit_history without raising' do
      store.capture(manifest_v1, units_v1)
      File.write(File.join(tmpdir, 'snapshots', 'corrupt.json'), '{broken')

      result = store.unit_history('User')
      expect(result.size).to eq(1)
    end

    it 'warns and returns nil when find targets a truncated snapshot' do
      store
      File.write(File.join(tmpdir, 'snapshots', 'aaa1111.json'), '{"git_sha":"aaa1111"')

      expect { expect(store.find('aaa1111')).to be_nil }
        .to output(/Skipping corrupt snapshot aaa1111\.json/).to_stderr
    end

    it 'warns and returns an empty diff when either requested snapshot is truncated' do
      store.capture(manifest_v2, units_v2)
      File.write(File.join(tmpdir, 'snapshots', 'aaa1111.json'), '{"git_sha":"aaa1111"')

      expect { expect(store.diff('aaa1111', 'bbb2222')).to eq(added: [], modified: [], deleted: []) }
        .to output(/Skipping corrupt snapshot aaa1111\.json/).to_stderr
    end
  end

  describe 'unavailable snapshot reads' do
    let(:unavailable_path) { File.join(tmpdir, 'snapshots', 'aaa1111.json') }

    shared_examples 'an absent snapshot' do
      it 'warns and returns nil from find' do
        expect { expect(store.find('aaa1111')).to be_nil }
          .to output(/Skipping .* snapshot aaa1111\.json/).to_stderr
      end

      it 'warns and omits the snapshot from list while retaining readable snapshots' do
        expect { expect(store.list.map { |entry| entry[:git_sha] }).to eq(['bbb2222']) }
          .to output(/Skipping .* snapshot aaa1111\.json/).to_stderr
      end

      it 'warns and returns an empty diff' do
        expect { expect(store.diff('aaa1111', 'bbb2222')).to eq(added: [], modified: [], deleted: []) }
          .to output(/Skipping .* snapshot aaa1111\.json/).to_stderr
      end

      it 'warns and omits the snapshot from unit_history while retaining readable snapshots' do
        expect { expect(store.unit_history('User').map { |entry| entry[:git_sha] }).to eq(['bbb2222']) }
          .to output(/Skipping .* snapshot aaa1111\.json/).to_stderr
      end
    end

    before do
      store.capture(manifest_v1, units_v1)
      store.capture(manifest_v2, units_v2)
    end

    ['[]', '"text"', '42', 'true', 'false', 'null'].each do |json|
      context "when a snapshot contains #{json}" do
        before { File.write(unavailable_path, json) }

        include_examples 'an absent snapshot'
      end
    end

    context 'when retention removes the file after discovery but before the read' do
      before do
        allow(Woods::IndexFile).to receive(:read).and_call_original
        allow(Woods::IndexFile).to receive(:read).with(tmpdir, snapshot_relative(unavailable_path))
                                                 .and_wrap_original do |method, *args|
          File.unlink(unavailable_path)
          method.call(*args)
        end
      end

      include_examples 'an absent snapshot'
    end

    context 'when reading a snapshot is denied' do
      before do
        allow(Woods::IndexFile).to receive(:read).and_call_original
        allow(Woods::IndexFile).to receive(:read).with(tmpdir, snapshot_relative(unavailable_path))
                                                 .and_raise(Errno::EACCES)
      end

      include_examples 'an absent snapshot'
    end
  end

  # ── capture ────────────────────────────────────────────────────────

  describe '#capture' do
    it 'stores a snapshot record keyed by git SHA' do
      result = store.capture(manifest_v1, units_v1)
      expect(result[:git_sha]).to eq('aaa1111')
      expect(result[:total_units]).to eq(3)
    end

    it 'writes a JSON file to the snapshots directory' do
      store.capture(manifest_v1, units_v1)
      expect(File.exist?(File.join(tmpdir, 'snapshots', 'aaa1111.json'))).to be true
    end

    it 'writes snapshots through AtomicFile' do
      allow(Woods::AtomicFile).to receive(:write).and_call_original

      store.capture(manifest_v1, units_v1)

      expect(Woods::AtomicFile).to have_received(:write)
        .with(File.join(tmpdir, 'snapshots', 'aaa1111.json'), kind_of(String))
    end

    it 'leaves the previous valid snapshot intact when an atomic write is interrupted' do
      store.capture(manifest_v1, units_v1)
      allow(Woods::AtomicFile).to receive(:write).and_raise(IOError, 'simulated interruption')

      expect { store.capture(manifest_v1, units_v2) }
        .to raise_error(IOError, 'simulated interruption')

      expect(store.diff(manifest_v1.fetch('git_sha'), manifest_v1.fetch('git_sha')))
        .to eq(added: [], modified: [], deleted: [])
      expect(store.unit_history('Post').first[:source_hash]).to eq('h2')
    end

    it 'reopens a Unicode snapshot from a clean Ruby process' do
      unicode_units = units_v1.map(&:dup)
      unicode_units.first[:identifier] = 'CaféOrder'
      store.capture(manifest_v1, unicode_units)
      # The identifier is spelled with a \u escape so the -e script stays pure
      # ASCII: a child Ruby parses -e source in the locale encoding, and this
      # suite must stay green under a US-ASCII locale (LANG=C).
      script = <<~RUBY
        require 'json'
        require 'woods/temporal/json_snapshot_store'
        store = Woods::Temporal::JsonSnapshotStore.new(dir: ARGV.fetch(0))
        print JSON.generate(store.unit_history("Caf\\u00e9Order"))
      RUBY

      stdout, stderr, status = Open3.capture3(
        RbConfig.ruby,
        '-I', File.expand_path('../../lib', __dir__),
        '-e', script,
        tmpdir
      )

      expect(status).to be_success, stderr
      expect(JSON.parse(stdout).first.fetch('source_hash')).to eq('h1')
    end

    it 'is idempotent — same git SHA overwrites cleanly' do
      store.capture(manifest_v1, units_v1)
      store.capture(manifest_v1, units_v1)
      files = Dir.glob(File.join(tmpdir, 'snapshots', '*.json'))
      expect(files.size).to eq(1)
    end

    it 'computes diff stats vs previous snapshot' do
      store.capture(manifest_v1, units_v1)
      result = store.capture(manifest_v2, units_v2)

      # User modified (source_hash changed), Post deleted, Comment added
      expect(result[:units_added]).to eq(1)     # Comment
      expect(result[:units_modified]).to eq(1)  # User
      expect(result[:units_deleted]).to eq(1)   # Post
    end

    it 'handles first-ever snapshot gracefully (no previous)' do
      result = store.capture(manifest_v1, units_v1)
      expect(result[:units_added]).to eq(0)
      expect(result[:units_modified]).to eq(0)
      expect(result[:units_deleted]).to eq(0)
    end

    # L20 twin of the SQLite store — find_latest must resolve "previous" to
    # the latest snapshot that is NOT the SHA being captured, so a
    # re-capture at an unchanged HEAD diffs against real history instead of
    # whatever the same SHA's file happened to hold.
    it 'computes re-capture diff stats against the latest distinct SHA, not itself' do
      store.capture(manifest_v1, units_v1)
      store.capture(manifest_v2, units_v2)
      result = store.capture(manifest_v2, units_v3)

      expect(result[:units_added]).to eq(2)    # Comment + Extra vs aaa1111
      expect(result[:units_modified]).to eq(1) # User
      expect(result[:units_deleted]).to eq(1)  # Post
    end

    it 'returns nil when git_sha is nil' do
      result = store.capture({ 'git_sha' => nil }, units_v1)
      expect(result).to be_nil
    end

    it 'stores manifest metadata correctly' do
      store.capture(manifest_v1, units_v1)
      snapshot = store.find('aaa1111')

      expect(snapshot[:git_branch]).to eq('main')
      expect(snapshot[:rails_version]).to eq('8.1.0')
      expect(snapshot[:ruby_version]).to eq('3.3.0')
      expect(snapshot[:unit_counts]).to eq({ 'models' => 2, 'services' => 1 })
      expect(snapshot[:gemfile_lock_sha]).to eq('lock_hash_1')
      expect(snapshot[:schema_sha]).to eq('schema_hash_1')
    end
  end

  # ── list ───────────────────────────────────────────────────────────

  describe '#list' do
    before do
      store.capture(manifest_v1, units_v1)
      store.capture(manifest_v2, units_v2)
    end

    it 'returns snapshots sorted by extracted_at descending' do
      result = store.list
      expect(result.size).to eq(2)
      expect(result.first[:git_sha]).to eq('bbb2222')
      expect(result.last[:git_sha]).to eq('aaa1111')
    end

    it 'respects limit' do
      result = store.list(limit: 1)
      expect(result.size).to eq(1)
      expect(result.first[:git_sha]).to eq('bbb2222')
    end

    it 'filters by branch' do
      feature_manifest = manifest_v1.merge('git_sha' => 'ccc3333', 'git_branch' => 'feature',
                                           'extracted_at' => '2026-01-03T10:00:00Z')
      store.capture(feature_manifest, units_v1)

      result = store.list(branch: 'feature')
      expect(result.size).to eq(1)
      expect(result.first[:git_branch]).to eq('feature')
    end

    it 'returns empty array when no snapshots exist' do
      empty_store = described_class.new(dir: Dir.mktmpdir)
      expect(empty_store.list).to eq([])
    end
  end

  # ── find ───────────────────────────────────────────────────────────

  describe '#find' do
    it 'returns snapshot metadata for valid git SHA' do
      store.capture(manifest_v1, units_v1)
      result = store.find('aaa1111')
      expect(result[:git_sha]).to eq('aaa1111')
      expect(result[:total_units]).to eq(3)
    end

    it 'returns nil for unknown git SHA' do
      expect(store.find('dead0000')).to be_nil
    end
  end

  # ── diff ───────────────────────────────────────────────────────────

  describe '#diff' do
    before do
      store.capture(manifest_v1, units_v1)
      store.capture(manifest_v2, units_v2)
    end

    it 'returns added units' do
      result = store.diff('aaa1111', 'bbb2222')
      added = result[:added].map { |u| u[:identifier] }
      expect(added).to contain_exactly('Comment')
    end

    it 'returns modified units' do
      result = store.diff('aaa1111', 'bbb2222')
      modified = result[:modified].map { |u| u[:identifier] }
      expect(modified).to contain_exactly('User')
    end

    it 'returns deleted units' do
      result = store.diff('aaa1111', 'bbb2222')
      deleted = result[:deleted].map { |u| u[:identifier] }
      expect(deleted).to contain_exactly('Post')
    end

    it 'returns empty diff when comparing same snapshot' do
      result = store.diff('aaa1111', 'aaa1111')
      expect(result[:added]).to eq([])
      expect(result[:modified]).to eq([])
      expect(result[:deleted]).to eq([])
    end

    it 'returns empty diff for unknown SHAs' do
      result = store.diff('dead0001', 'dead0002')
      expect(result[:added]).to eq([])
      expect(result[:modified]).to eq([])
      expect(result[:deleted]).to eq([])
    end
  end

  # ── unit_history ───────────────────────────────────────────────────

  describe '#unit_history' do
    before do
      store.capture(manifest_v1, units_v1)
      store.capture(manifest_v2, units_v2)
    end

    it 'returns all versions of a unit across snapshots' do
      result = store.unit_history('User')
      expect(result.size).to eq(2)
    end

    it 'includes git_sha, extracted_at, and source_hash' do
      result = store.unit_history('User')
      entry = result.first
      expect(entry).to have_key(:git_sha)
      expect(entry).to have_key(:extracted_at)
      expect(entry).to have_key(:source_hash)
    end

    it 'marks changed entries where source_hash differs' do
      result = store.unit_history('User')
      # Most recent (bbb2222) has different source_hash from previous → changed: true
      expect(result.first[:changed]).to be true
      # Oldest entry is always changed (first appearance)
      expect(result.last[:changed]).to be true
    end

    it 'marks unchanged entries where source_hash is the same' do
      result = store.unit_history('AuthService')
      # Both snapshots have same source_hash → newest is changed: false
      expect(result.first[:changed]).to be false
      # Oldest is always changed
      expect(result.last[:changed]).to be true
    end

    it 'returns empty array for unknown identifier' do
      expect(store.unit_history('NonExistent')).to eq([])
    end

    it 'respects limit' do
      result = store.unit_history('User', limit: 1)
      expect(result.size).to eq(1)
    end

    it 'returns results sorted by extracted_at descending' do
      result = store.unit_history('User')
      expect(result.first[:git_sha]).to eq('bbb2222')
      expect(result.last[:git_sha]).to eq('aaa1111')
    end
  end

  # ── retention (P8) ────────────────────────────────────────────────

  describe 'retention' do
    # P8. One snapshot file per SHA was never pruned, so a long-lived repo
    # grew snapshots/ unboundedly and every unit_history call materialized
    # all of them. Retention now matches the payload store: keep the newest
    # N by extracted_at. The file-count assertions below fail on the
    # pre-fix shape.
    let(:units) do
      [{ identifier: 'User', type: 'model', source_hash: 'h1', metadata_hash: 'm1', dependencies_hash: 'd1' }]
    end

    def manifest_for(sha, extracted_at)
      {
        'git_sha' => sha,
        'git_branch' => 'main',
        'extracted_at' => extracted_at,
        'rails_version' => '8.1.0',
        'ruby_version' => '3.3.0',
        'total_units' => 1,
        'counts' => { 'models' => 1 },
        'gemfile_lock_sha' => 'lock_hash_1',
        'schema_sha' => 'schema_hash_1'
      }
    end

    def capture_series(count, dir: tmpdir)
      count.times do |i|
        sha = format('%06x', i)
        captured_at = format('2026-01-%02dT10:00:00Z', i + 1)
        described_class.new(dir: dir).capture(manifest_for(sha, captured_at), units)
      end
    end

    it 'keeps only the newest snapshots by default' do
      capture_series(4)

      remaining = Dir.children(File.join(tmpdir, 'snapshots')).sort
      expect(remaining).to eq(%w[000001.json 000002.json 000003.json])
      expect(store.list.size).to eq(3)
    end

    it 'honors WOODS_PAYLOAD_RETENTION like the payload store' do
      ENV['WOODS_PAYLOAD_RETENTION'] = '2'
      capture_series(3)
    ensure
      ENV.delete('WOODS_PAYLOAD_RETENTION')

      remaining = Dir.children(File.join(tmpdir, 'snapshots')).sort
      expect(remaining).to eq(%w[000001.json 000002.json])
    end

    # Review finding: first(overflow) was applied before rejecting the
    # protected SHA, so a newly captured snapshot with an older or tied
    # extracted_at occupied the victim slice, got rejected as protected, and
    # no replacement victim was selected — three files remained at
    # retention 2.
    it 'holds the bound when the captured snapshot has an older extracted_at' do
      store = described_class.new(dir: tmpdir, retention: 2)
      store.capture(manifest_for('aaa111', '2026-02-01T10:00:00Z'), units)
      store.capture(manifest_for('bbb222', '2026-02-02T10:00:00Z'), units)
      store.capture(manifest_for('ccc333', '2026-01-15T10:00:00Z'), units)

      remaining = Dir.children(File.join(tmpdir, 'snapshots')).sort
      expect(remaining).to eq(%w[bbb222.json ccc333.json])
      expect(File.exist?(File.join(tmpdir, 'snapshots', 'ccc333.json'))).to be true
    end

    ['{broken', '[]', 'null'].each do |contents|
      it "counts #{contents.inspect} corrupt files toward retention and evicts them before readable snapshots" do
        store = described_class.new(dir: tmpdir, retention: 2)
        store.capture(manifest_for('aaa111', '2026-02-01T10:00:00Z'), units)
        File.write(File.join(tmpdir, 'snapshots', 'bad123.json'), contents)

        expect { store.capture(manifest_for('bbb222', '2026-01-01T10:00:00Z'), units) }
          .to output(/Skipping corrupt snapshot/).to_stderr

        expect(Dir.children(File.join(tmpdir, 'snapshots')).sort).to eq(%w[aaa111.json bbb222.json])
      end
    end

    it 'keeps corrupt eligible files until the retention bound is exceeded' do
      store = described_class.new(dir: tmpdir, retention: 3)
      corrupt = File.join(tmpdir, 'snapshots', 'bad123.json')
      File.write(corrupt, '{broken')

      expect { store.capture(manifest_for('bbb222', '2026-02-01'), units) }
        .to output(/Skipping corrupt snapshot/).to_stderr

      expect(File).to exist(corrupt)
      expect(store.find('bbb222')).to include(git_sha: 'bbb222')
    end

    it 'evicts unreadable snapshots while preserving the readable history' do
      store = described_class.new(dir: tmpdir, retention: 2)
      store.capture(manifest_for('aaa111', '2026-02-01T10:00:00Z'), units)
      unreadable = File.join(tmpdir, 'snapshots', 'bad123.json')
      File.write(unreadable, '{}')
      allow(Woods::IndexFile).to receive(:read).and_call_original
      allow(Woods::IndexFile).to receive(:read).with(tmpdir, snapshot_relative(unreadable)).and_raise(Errno::EACCES)

      expect { store.capture(manifest_for('bbb222', '2026-01-01T10:00:00Z'), units) }
        .to output(/Skipping unreadable snapshot/).to_stderr

      expect(Dir.children(File.join(tmpdir, 'snapshots')).sort).to eq(%w[aaa111.json bbb222.json])
    end

    it 'protects and removes files by their SHA filename, not their git_sha contents' do
      store = described_class.new(dir: tmpdir, retention: 1)
      snapshot_dir = File.join(tmpdir, 'snapshots')
      File.write(File.join(snapshot_dir, 'aaa111.json'), JSON.generate(manifest_for('bbb222', '2026-01-01')))

      store.capture(manifest_for('bbb222', '2026-02-01'), units)

      expect(Dir.children(snapshot_dir)).to eq(['bbb222.json'])
      expect(store.find('bbb222')).to include(git_sha: 'bbb222')
    end

    it 'leaves unrelated filenames and snapshot-shaped directories outside retention' do
      store = described_class.new(dir: tmpdir, retention: 1)
      snapshot_dir = File.join(tmpdir, 'snapshots')
      File.write(File.join(snapshot_dir, 'notes.json'), '{broken')
      File.write(File.join(snapshot_dir, '.aaa111.json'), '{broken')
      FileUtils.mkdir_p(File.join(snapshot_dir, 'ddd444.json'))
      File.write(File.join(snapshot_dir, 'bad123.json'), '{broken')

      expect { store.capture(manifest_for('bbb222', '2026-02-01'), units) }
        .to output(/Skipping/).to_stderr

      expect(Dir.children(snapshot_dir).sort).to eq(%w[.aaa111.json bbb222.json ddd444.json notes.json])
    end

    it 'answers history questions across pruned snapshots without error' do
      capture_series(4)

      expect(store.diff('000000', '000003')).to eq(added: [], modified: [], deleted: [])
      expect(store.unit_history('User').map { |entry| entry[:git_sha] }).to eq(%w[000003 000002 000001])
    end

    it 'keeps every snapshot when the explicit retention exceeds the count' do
      4.times do |i|
        sha = format('%06x', i)
        captured_at = format('2026-01-%02dT10:00:00Z', i + 1)
        described_class.new(dir: tmpdir, retention: 5).capture(manifest_for(sha, captured_at), units)
      end

      expect(Dir.children(File.join(tmpdir, 'snapshots')).size).to eq(4)
    end
  end
end
