# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'

# woods-mcp reads woods.json from the index directory at boot. When that read
# is refused (a symlink, a non-regular file) or the file does not parse, the
# server exits 2 with one operator line naming the index-relative file: no
# backtrace, no absolute path, no file bytes.
RSpec.describe 'woods-mcp boot output for an unreadable woods.json' do
  let(:gem_root) { File.expand_path('../..', __dir__) }
  let(:ruby_bin) { File.join(gem_root, 'exe/woods-mcp') }
  let(:secret) { 'OUTSIDE-SECRET-CONTENT' }

  around do |example|
    Dir.mktmpdir do |dir|
      @base = dir
      @index = File.join(dir, 'index')
      FileUtils.mkdir_p([@index, File.join(dir, 'outside')])
      File.write(File.join(@index, 'manifest.json'), '{}')
      File.write(File.join(dir, 'outside', 'secret.txt'), "#{secret}\n")
      example.run
    end
  end

  def boot
    env = { 'BUNDLE_GEMFILE' => File.join(gem_root, 'Gemfile'), 'OPENAI_API_KEY' => nil,
            'OLLAMA_BASE_URL' => 'http://127.0.0.1:19999' }
    _out, err, status = Open3.capture3(env, 'bundle', 'exec', 'ruby', ruby_bin, @index, stdin_data: '')
    [err.force_encoding(Encoding::UTF_8).scrub, status]
  end

  def expect_one_clean_line(err, pattern)
    expect(err.lines.size).to eq(1), err
    expect(err).to match(pattern)
    expect(err).not_to include(secret)
    expect(err).not_to include(@base)
    expect(err).not_to match(/\.rb:\d+:in /)
  end

  it 'raises the boot errors without a cause, from build_retriever and build_retriever_compat' do
    require 'woods'
    require 'woods/mcp/bootstrapper'
    original_config = Woods.configuration
    Woods.configuration = Woods::Configuration.new
    File.symlink(File.join(@base, 'outside', 'secret.txt'), File.join(@index, 'woods.json'))
    %i[build_retriever build_retriever_compat].each do |entry|
      expect { Woods::MCP::Bootstrapper.public_send(entry, index_dir: @index) }
        .to raise_error(Woods::MCP::UnsupportedArtifact, /symlink below the index root: woods\.json/) { |error|
          expect(error.cause).to be_nil
        }
    end
    File.unlink(File.join(@index, 'woods.json'))
    File.write(File.join(@index, 'woods.json'), "{#{secret}")
    expect { Woods::MCP::Bootstrapper.build_retriever(index_dir: @index) }
      .to raise_error(Woods::MCP::UnsupportedArtifact, /does not parse/) { |error| expect(error.cause).to be_nil }
  ensure
    Woods.configuration = original_config
  end

  it 'refuses a symlinked woods.json in one line' do
    File.symlink(File.join(@base, 'outside', 'secret.txt'), File.join(@index, 'woods.json'))
    err, status = boot
    expect(status.exitstatus).to eq(2)
    expect_one_clean_line(err, /\A\[woods-mcp\] UnsupportedArtifact: symlink below the index root: woods\.json/)
  end

  it 'refuses a woods.json that is a directory in one line' do
    FileUtils.mkdir_p(File.join(@index, 'woods.json'))
    err, status = boot
    expect(status.exitstatus).to eq(2)
    expect_one_clean_line(err, /UnsupportedArtifact: not a regular file in the index: woods\.json/)
  end

  it 'reports a woods.json that does not parse in one line, without its bytes' do
    File.write(File.join(@index, 'woods.json'), "{#{secret}")
    err, status = boot
    expect(status.exitstatus).to eq(2)
    expect_one_clean_line(err, /UnsupportedArtifact: woods\.json does not parse \(JSON::ParserError\)/)
  end
end
