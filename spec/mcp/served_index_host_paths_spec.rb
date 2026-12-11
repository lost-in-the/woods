# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/index_file'
require 'woods/feedback/store'
require 'woods/console/audit_logger'
require 'woods/mcp/server'

# A host-placed log is an index file when it lies below the index a server
# serves, or below the configured output directory as it is when the file
# is opened. An embedder serving an index that is not the configured one
# still gets the index rules for a feedback log inside it.
RSpec.describe 'Host-placed logs below the served index' do
  let(:refused) { Woods::IndexFile::Refused }

  around do |example|
    Dir.mktmpdir do |dir|
      @served = File.join(dir, 'served')
      @configured = File.join(dir, 'configured')
      @outside = File.join(dir, 'outside')
      FileUtils.cp_r(File.expand_path('../fixtures/woods', __dir__), @served)
      FileUtils.mkdir_p([@configured, @outside])
      @target = File.join(@outside, 'target.jsonl')
      File.write(@target, 'OUTSIDE')
      original = Woods.configuration
      Woods.configuration = Woods::Configuration.new
      Woods.configuration.output_dir = @configured
      example.run
    ensure
      Woods.configuration = original
    end
  end

  def report_gap(server)
    server.instance_variable_get(:@tools).fetch('retrieval_report_gap')
          .call(query: 'q', missing_unit: 'Post', unit_type: 'model', server_context: {})
  end

  it 'refuses a linked feedback log inside the served index through Server.build' do
    File.symlink(@target, File.join(@served, 'feedback.jsonl'))
    store = Woods::Feedback::Store.new(path: File.join(@served, 'feedback.jsonl'))
    server = Woods::MCP::Server.build(index_dir: @served, feedback_store: store, warmup: false)
    expect { report_gap(server) }.to raise_error(refused, 'symlink below the index root: feedback.jsonl')
    expect(File.read(@target)).to eq('OUTSIDE')
  end

  it 'refuses a linked feedback log inside an index_dir given to the store' do
    File.symlink(@target, File.join(@served, 'feedback.jsonl'))
    store = Woods::Feedback::Store.new(path: File.join(@served, 'feedback.jsonl'), index_dir: @served)
    expect { store.record_gap(query: 'q', missing_unit: 'Post', unit_type: 'model') }.to raise_error(refused)
    expect { store.all_entries }.to raise_error(refused)
    expect(File.read(@target)).to eq('OUTSIDE')
  end

  it 'still judges the configured index, read when the file is opened rather than at construction' do
    later = File.join(File.dirname(@configured), 'later')
    FileUtils.mkdir_p(later)
    File.symlink(@target, File.join(later, 'feedback.jsonl'))
    store = Woods::Feedback::Store.new(path: File.join(later, 'feedback.jsonl'))
    logger = Woods::Console::AuditLogger.new(path: File.join(later, 'feedback.jsonl'), scanner: nil)
    Woods.configuration.output_dir = later
    expect { store.record_gap(query: 'q', missing_unit: 'Post', unit_type: 'model') }.to raise_error(refused)
    expect { logger.log(tool: 't', params: {}, confirmed: true, result_summary: 'ok') }.to raise_error(refused)
    expect(File.read(@target)).to eq('OUTSIDE')
  end

  it 'refuses a linked audit log inside an index_dir given to the logger' do
    File.symlink(@target, File.join(@served, 'audit.jsonl'))
    logger = Woods::Console::AuditLogger.new(path: File.join(@served, 'audit.jsonl'), scanner: nil, index_dir: @served)
    expect { logger.log(tool: 't', params: {}, confirmed: true, result_summary: 'ok') }.to raise_error(refused)
    expect(File.read(@target)).to eq('OUTSIDE')
  end

  it 'appends to a feedback log outside every index, through a link, as configured (must keep)' do
    log = File.join(@outside, 'feedback.jsonl')
    File.symlink(@target, log)
    store = Woods::Feedback::Store.new(path: log)
    Woods::MCP::Server.build(index_dir: @served, feedback_store: store, warmup: false)
    store.record_gap(query: 'q', missing_unit: 'Post', unit_type: 'model')
    expect(File.read(@target)).to start_with('OUTSIDE{')
  end

  it 'appends to a plain feedback log inside the served index (must keep)' do
    store = Woods::Feedback::Store.new(path: File.join(@served, 'feedback.jsonl'))
    server = Woods::MCP::Server.build(index_dir: @served, feedback_store: store, warmup: false)
    report_gap(server)
    expect(store.gaps.size).to eq(1)
  end
end
