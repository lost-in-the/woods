# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'pathname'
require 'tmpdir'
require 'woods'
require 'woods/generation'
require 'woods/temporal/json_snapshot_store'
require 'woods/mcp/index_reader'

# A value read from an index-side file, or a path built from one, is never
# repeated in an error, a warning or a status line: the line names the field,
# the fixed part of the path and the error class.
RSpec.describe 'Values read from index-side files in messages' do
  let(:marker) { 'OUTSIDE-INDEX-MARKER' }
  let(:long_name) { "#{'a' * 300}.json" }

  around do |example|
    Dir.mktmpdir('woods-echo') do |dir|
      @index = dir
      example.run
    end
  end

  def write(relative, content)
    path = File.join(@index, relative)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
  end

  describe 'system errors' do
    it 'are summarized by class, with no cause, since their path can hold an index-side name' do
      error = Errno::ENOENT.new(File.join(@index, 'models', marker))
      expect(Woods::IndexFile.failure_summary(error)).to eq('Errno::ENOENT')
      expect(Woods::IndexFile.failure_detail(error)).to eq('Errno::ENOENT')
      expect(Woods::IndexFile.reported_failure(error)).to eq('Errno::ENOENT')
      expect(Woods::IndexFile.failure_cause(error)).to be_nil
    end

    it 'name the Woods-fixed file a caller was working on, never a built one' do
      error = Errno::EACCES.new(File.join(@index, 'generation.json'))
      expect(Woods::IndexFile.failure_summary(error, on: 'generation.json')).to eq('Errno::EACCES on generation.json')
      expect(Woods::IndexFile.failure_detail(error, on: 'payloads/')).to eq('Errno::EACCES on payloads/')
      expect(Woods::IndexFile.failure_summary(JSON::ParserError.new('x'), on: 'manifest.json')).to eq('JSON::ParserError')
    end

    it 'name only the directory of an index file whose name is too long to open' do
      FileUtils.mkdir_p(File.join(@index, 'models'))
      expect { Woods::IndexFile.read(@index, File.join('models', long_name)) }
        .to raise_error(IOError, 'index file name too long below models (Errno::ENAMETOOLONG)')
    end

    it 'name only the type directory of a unit file whose name is too long to open' do
      FileUtils.mkdir_p(File.join(@index, 'models'))
      reader = Woods::MCP::IndexReader.allocate
      read = -> { reader.send(:open_unit, File.join(@index, 'models', long_name)) { nil } }
      expect(&read).to raise_error(IOError) { |e|
        expect(e.message).to eq('unreadable unit file: models/ (Errno::ENAMETOOLONG)')
        expect(e.cause).to be_nil
      }
    end
  end

  it 'refuses a snapshot name that is not a git SHA without repeating it' do
    store = Woods::Temporal::JsonSnapshotStore.new(dir: @index)
    expect { store.find("../#{marker}") }
      .to raise_error(ArgumentError, 'Invalid git SHA (expected hexadecimal)')
  end

  it 'raises TypeError for a generation marker that is a JSON string, as for an array' do
    [%("x"), %(["x"])].each do |content|
      write('generation.json', content)
      expect { Woods::Generation.new(output_dir: @index).current }
        .to raise_error(TypeError, 'generation.json is not a JSON object')
    end
  end

  RSpec::Matchers.define_negated_matcher :excluding, :include
end
