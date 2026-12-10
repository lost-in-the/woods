# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'pathname'
require 'tmpdir'
require 'woods'
require 'woods/extractor'
require 'woods/temporal/json_snapshot_store'

# A warning for an index file that does not parse names the file and the
# parser's class, never the parser's message, which quotes the file's bytes.
RSpec.describe 'Warnings for index files that do not parse' do
  let(:secret) { 'IN-INDEX-SECRET-BYTES' }

  around do |example|
    Dir.mktmpdir do |dir|
      @index = File.join(dir, 'index')
      FileUtils.mkdir_p(@index)
      example.run
    end
  end

  it 'names a corrupt snapshot by file and parser class only' do
    store = Woods::Temporal::JsonSnapshotStore.new(dir: @index)
    File.write(File.join(@index, 'snapshots', 'abc1234.json'), "{#{secret}")
    expect { store.list }
      .to output("[Woods] Skipping corrupt snapshot abc1234.json: JSON::ParserError\n").to_stderr
  end

  it 'keeps the refusal text for a linked snapshot (must keep)' do
    store = Woods::Temporal::JsonSnapshotStore.new(dir: @index)
    File.symlink(File.join(@index, 'nowhere'), File.join(@index, 'snapshots', 'abc1234.json'))
    expect { store.list }.to output(%r{symlink below the index root: snapshots/abc1234\.json}).to_stderr
  end

  it 'names a corrupt type listing in the manifest-count warning by parser class only' do
    logger = double('Logger').as_null_object
    stub_const('Rails', double('Rails', root: Pathname.new(@index), logger: logger))
    FileUtils.mkdir_p(File.join(@index, 'jobs'))
    File.write(File.join(@index, 'jobs', '_index.json'), "[#{secret}")
    Woods::Extractor.new(output_dir: @index).send(:persisted_counts)
    expect(logger).to have_received(:warn)
      .with('[Woods] Skipping unreadable jobs/_index.json in manifest counts: JSON::ParserError')
  end
end
