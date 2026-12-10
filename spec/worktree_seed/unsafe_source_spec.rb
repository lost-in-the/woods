# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods/worktree_seed'

# The seed copies the source index's payload whole and rewrites its manifest
# and source evidence. A symbolic link or special file below that payload
# would be copied (or rewritten) as a regular file holding what it points
# at, so the seed refuses and falls back to a full extraction instead.
RSpec.describe Woods::WorktreeSeed do
  let(:marker) { 'OUTSIDE-INDEX-MARKER' }
  let(:base) { Dir.mktmpdir('woods-seed-unsafe') }
  let(:source) { File.join(base, 'seed') }
  let(:payload) { File.join(source, 'payloads', 'gen-1') }
  let(:outside) { File.join(base, 'outside').tap { |dir| FileUtils.mkdir_p(dir) } }
  let(:extractions) { [] }
  let(:extractor) do
    record = extractions
    Class.new do
      define_method(:initialize) { |output_dir:| record << output_dir.to_s }
      define_method(:extract_all) { nil }
      define_method(:raise_on_publication_failure!) { nil }
    end
  end

  before do
    FileUtils.mkdir_p(File.join(payload, 'models'))
    File.write(File.join(payload, 'manifest.json'), JSON.generate('git_sha' => 'abc'))
    File.write(File.join(payload, 'source_inputs.json'), JSON.generate('root' => '/x'))
    File.write(File.join(source, 'generation.json'),
               JSON.generate('number' => 1, 'token' => 't', 'payload' => 'payloads/gen-1'))
  end

  after { FileUtils.rm_rf(base) }

  def seed
    described_class.new(source_dir: source, output_dir: File.join(base, 'worktree', 'tmp', 'woods'),
                        root: File.join(base, 'worktree'), extractor: extractor)
  end

  def link_outside(relative)
    path = File.join(payload, relative)
    File.write(File.join(outside, File.basename(relative)), JSON.generate('note' => marker))
    FileUtils.rm_f(path)
    File.symlink(File.join(outside, File.basename(relative)), path)
  end

  {
    'a linked manifest.json' => -> { link_outside('manifest.json') },
    'a linked source_inputs.json' => -> { link_outside('source_inputs.json') },
    'a linked unit file' => -> { link_outside('models/Post.json') },
    'a linked type directory' => lambda {
      FileUtils.rm_rf(File.join(payload, 'models'))
      File.symlink(outside, File.join(payload, 'models'))
    },
    'a FIFO' => -> { File.mkfifo(File.join(payload, 'models', 'Post.json')) }
  }.each do |form, damage|
    it "refuses #{form} in the source payload and extracts in full instead" do
      instance_exec(&damage)
      result = seed.call

      expect(result.mode).to eq(:full)
      expect(result.reason)
        .to match(%r{\A(symlink below the index root|not a regular file in the index): payloads/gen-1/})
      expect(result.reason).not_to include(base)
      expect(Dir.glob(File.join(outside, '*')).map { |path| File.read(path) if File.file?(path) }.compact)
        .to all(include(marker))
      expect(extractions.size).to eq(1)
    end
  end

  describe 'the payload the source pointer names' do
    let(:outside_payload) do
      File.join(outside, 'payload').tap do |dir|
        FileUtils.mkdir_p(dir)
        File.write(File.join(dir, 'manifest.json'), JSON.generate('note' => marker))
      end
    end

    def point_at(value)
      File.write(File.join(source, 'generation.json'), JSON.generate('number' => 1, 'token' => 't', 'payload' => value))
    end

    def expect_seed_refused(message)
      result = seed.call
      expect(result.mode).to eq(:full)
      expect(result.reason).to start_with(message)
      expect(result.reason).not_to include(base)
      expect(extractions.size).to eq(1)
    end

    it 'refuses a pointer naming a link to a directory outside the index' do
      File.symlink(outside_payload, File.join(source, 'payloads', 'outside'))
      point_at('payloads/outside')
      expect_seed_refused('index path leaves the index root: payloads/outside')
    end

    it 'refuses a pointer that climbs out of the index' do
      outside_payload
      point_at('../outside/payload')
      expect_seed_refused('index path leaves the index root')
    end

    it 'refuses an absolute pointer' do
      point_at(outside_payload)
      expect_seed_refused('index path is absolute')
    end

    it 'walks a payload link that resolves inside the index, judging its entries' do
      File.symlink(payload, File.join(source, 'payloads', 'current'))
      point_at('payloads/current')
      resolved = Woods::WorktreeSeed::Verification.refuse_unsafe_payload!(Pathname.new(source))
      expect(resolved.to_s).to eq(File.realpath(payload))

      link_outside('models/Post.json')
      expect { Woods::WorktreeSeed::Verification.refuse_unsafe_payload!(Pathname.new(source)) }
        .to raise_error(Woods::WorktreeSeed::Unverifiable,
                        'symlink below the index root: payloads/gen-1/models/Post.json')
    end
  end

  it 'reads the files it rewrites through the guarded index read' do
    link_outside('manifest.json')
    instance = seed
    expect { instance.send(:update_json, Pathname.new(payload).join('manifest.json')) { |data| data } }
      .to raise_error(Woods::IndexFile::Refused, 'symlink below the index root: manifest.json')
    expect(File.symlink?(File.join(payload, 'manifest.json'))).to be(true)
  end
end
