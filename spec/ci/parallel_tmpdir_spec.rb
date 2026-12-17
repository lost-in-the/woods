# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require_relative '../../script/parallel_tmpdir'

RSpec.describe ParallelTmpdir do
  describe '.create_base' do
    it 'falls back to ordinary Dir.mktmpdir when WOODS_PARALLEL_TMPDIR=disk' do
      allow(Dir).to receive(:tmpdir).and_return('/tmp')
      base = described_class.create_base(prefix: 'w-test-', env: { 'WOODS_PARALLEL_TMPDIR' => 'disk' })
      expect(File.directory?(base)).to be(true)
      expect(base).not_to start_with("#{described_class::SHM_PATH}/")
    ensure
      FileUtils.rm_rf(base) if base
    end

    it 'uses an explicit writable WOODS_PARALLEL_TMPDIR directory' do
      Dir.mktmpdir('woods-override-parent') do |parent|
        base = described_class.create_base(prefix: 'w-test-', env: { 'WOODS_PARALLEL_TMPDIR' => parent })
        expect(File.dirname(base)).to eq(parent)
      ensure
        FileUtils.rm_rf(base) if base
      end
    end

    it 'rejects a nonexistent WOODS_PARALLEL_TMPDIR override' do
      expect { described_class.create_base(env: { 'WOODS_PARALLEL_TMPDIR' => '/nonexistent/woods-tmp' }) }
        .to raise_error(ArgumentError, /not a writable directory/)
    end

    it 'falls back to ordinary Dir.mktmpdir when /dev/shm fails the executable probe' do
      allow(Dir).to receive(:tmpdir).and_return('/tmp')
      allow(described_class).to receive_messages(shm_viable?: true, executable_directory?: false)
      base = described_class.create_base(prefix: 'w-test-', env: {})
      expect(File.directory?(base)).to be(true)
      expect(base).not_to start_with("#{described_class::SHM_PATH}/")
    ensure
      FileUtils.rm_rf(base) if base
    end
  end

  describe '.shm_viable?' do
    it 'returns false off Linux' do
      expect(described_class.shm_viable?(platform: 'arm64-darwin24')).to be(false)
    end

    it 'returns false when free space or inodes fall below thresholds' do
      allow(described_class).to receive_messages(available_kib: 1_000, available_inodes: 500_000)
      expect(described_class.shm_viable?(Dir.tmpdir, platform: 'x86_64-linux')).to be(false)

      allow(described_class).to receive_messages(available_kib: 5_000_000, available_inodes: 1_000)
      expect(described_class.shm_viable?(Dir.tmpdir, platform: 'x86_64-linux')).to be(false)
    end
  end

  describe '.yjit_flags' do
    it 'returns empty when disabled or opted out via WOODS_PARALLEL_YJIT=0' do
      expect(described_class.yjit_flags(enabled: false, env: {})).to eq([])
      expect(described_class.yjit_flags(enabled: true, env: { 'WOODS_PARALLEL_YJIT' => '0' })).to eq([])
    end
  end
end
