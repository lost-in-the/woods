# frozen_string_literal: true

require 'spec_helper'
require 'pathname'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'active_support'
require 'active_support/core_ext/time'
require 'woods'
require 'woods/extractor'
require 'woods/index_file'

# Extraction reads parts of the prior index back and republishes what it
# reads (the graph, the type listings, unit summaries, the manifest for a
# snapshot). Those reads refuse a symlink below the index root, so a linked
# file's content is never republished into the index.
RSpec.describe Woods::Extractor, 'reads of the prior index' do
  let(:secret) { 'OUTSIDE-SECRET-CONTENT' }
  let(:refused) { Woods::IndexFile::Refused }
  let(:logger) { double('Logger').as_null_object }

  around do |example|
    Dir.mktmpdir do |dir|
      @output = File.join(dir, 'output')
      @outside = File.join(dir, 'outside')
      FileUtils.mkdir_p([File.join(@output, 'models'), @outside])
      File.write(File.join(@outside, 'secret.txt'), "#{secret}\n")
      File.write(File.join(@outside, 'unit.json'),
                 JSON.generate('identifier' => secret, 'file_path' => secret, 'chunks' => []))
      @rails_root = Pathname.new(dir)
      example.run
    end
  end

  before do
    stub_const('Rails', double('Rails'))
    allow(Rails).to receive(:root).and_return(@rails_root)
    allow(Rails).to receive(:logger).and_return(logger)
    Woods.configuration = Woods::Configuration.new
  end

  after { Woods.configuration = Woods::Configuration.new }

  let(:extractor) { described_class.new(output_dir: @output) }

  def link(relative, target)
    path = File.join(@output, relative)
    FileUtils.rm_rf(path)
    File.symlink(target, path)
  end

  def write_unit(name, identifier)
    File.write(File.join(@output, 'models', name),
               JSON.generate('identifier' => identifier, 'file_path' => "app/models/#{name}", 'chunks' => []))
  end

  describe 'dependency_graph.json' do
    it 'refuses a symlinked graph when an incremental run loads it' do
      link('dependency_graph.json', File.join(@outside, 'secret.txt'))
      expect { extractor.extract_changed([]) }.to raise_error(refused, /dependency_graph\.json/)
    end

    it 'refuses a dangling symlinked graph rather than starting from an empty one' do
      link('dependency_graph.json', File.join(@outside, 'gone.json'))
      expect { extractor.extract_changed([]) }.to raise_error(refused, /dependency_graph\.json/)
    end

    it 'refuses a symlinked graph when the analysis records its digest' do
      link('dependency_graph.json', File.join(@outside, 'secret.txt'))
      extractor.instance_variable_set(:@graph_analysis, { hubs: [] })
      expect { extractor.send(:write_graph_analysis) }.to raise_error(refused, /dependency_graph\.json/)
    end
  end

  describe 'the type listings counted into the manifest' do
    it 'refuses a symlinked _index.json instead of dropping the type' do
      File.write(File.join(@outside, '_index.json'), JSON.generate([{ 'identifier' => secret }]))
      link('models/_index.json', File.join(@outside, '_index.json'))
      expect { extractor.send(:persisted_counts) }.to raise_error(refused, %r{models/_index\.json})
    end

    it 'refuses a symlinked type directory' do
      FileUtils.mkdir_p(File.join(@outside, 'jobs'))
      File.write(File.join(@outside, 'jobs', '_index.json'), '[]')
      link('jobs', File.join(@outside, 'jobs'))
      expect { extractor.send(:persisted_counts) }.to raise_error(refused, /symlink below the index root: jobs/)
    end

    it 'still skips a corrupt listing with a warning and counts the rest (must keep)' do
      File.write(File.join(@output, 'models', '_index.json'), JSON.generate([{ 'identifier' => 'Post' }]))
      FileUtils.mkdir_p(File.join(@output, 'jobs'))
      File.write(File.join(@output, 'jobs', '_index.json'), 'not json')
      counts, = extractor.send(:persisted_counts)
      expect(counts).to eq(models: 1)
      expect(logger).to have_received(:warn).with(%r{Skipping unreadable jobs/_index\.json})
    end
  end

  describe 'unit files republished into _index.json' do
    it 'refuses a symlinked unit file and leaves the listing unwritten' do
      write_unit('Post.json', 'Post')
      link('models/Leak.json', File.join(@outside, 'unit.json'))
      expect { extractor.send(:regenerate_type_index, :models) }.to raise_error(refused, %r{models/Leak\.json})
      expect(File.exist?(File.join(@output, 'models', '_index.json'))).to be(false)
    end

    it 'refuses a symlinked type directory' do
      FileUtils.mkdir_p(File.join(@outside, 'jobs'))
      FileUtils.cp(File.join(@outside, 'unit.json'), File.join(@outside, 'jobs', 'Leak.json'))
      link('jobs', File.join(@outside, 'jobs'))
      expect { extractor.send(:regenerate_type_index, :jobs) }.to raise_error(refused, /root: jobs\z/)
    end

    it 'lists healthy unit files (must keep)' do
      write_unit('Post.json', 'Post')
      extractor.send(:regenerate_type_index, :models)
      index = JSON.parse(File.read(File.join(@output, 'models', '_index.json')))
      expect(index.map { |entry| entry['identifier'] }).to eq(['Post'])
    end
  end

  describe 'manifest.json read for a snapshot' do
    it 'refuses a symlinked manifest: no snapshot, and the logged error carries no outside content' do
      Woods.configuration.enable_snapshots = true
      File.write(File.join(@outside, 'manifest.json'), JSON.generate('git_sha' => 'abc123', 'note' => secret))
      link('manifest.json', File.join(@outside, 'manifest.json'))
      expect(extractor).not_to receive(:build_snapshot_store)

      extractor.send(:capture_snapshot)
      expect(logger).to have_received(:error)
        .with(satisfy { |message| message.include?('symlink below the index root') && !message.include?(secret) })
    end
  end

  describe 'a dangling manifest.json at snapshot time' do
    it 'logs the refusal instead of skipping the snapshot silently' do
      Woods.configuration.enable_snapshots = true
      link('manifest.json', File.join(@outside, 'gone.json'))
      extractor.send(:capture_snapshot)
      expect(logger).to have_received(:error).with(/symlink below the index root: manifest\.json/)
    end
  end

  it 'reads the prior index through a symlinked output root (must keep)' do
    write_unit('Post.json', 'Post')
    root_link = "#{@output}-link"
    File.symlink(@output, root_link)
    described_class.new(output_dir: root_link).send(:regenerate_type_index, :models)
    expect(JSON.parse(File.read(File.join(@output, 'models', '_index.json'))).size).to eq(1)
  end
end
