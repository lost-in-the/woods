# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/mcp/server'
require 'woods/published_index'

# An untyped unit read (by identifier alone) refuses a unit file it cannot
# trust exactly as a typed read does: a symlinked unit file or type
# directory, a body naming another identifier, and a file that is missing or
# will not parse all raise IOError, and no byte of a file outside the payload
# reaches the caller.
RSpec.describe 'Untyped unit reads refuse untrusted unit files' do
  let(:fixture_dir) { File.expand_path('../fixtures/woods', __dir__) }
  let(:marker) { 'OUTSIDE-PAYLOAD-MARKER' }

  around do |example|
    Dir.mktmpdir('woods-untyped-guards') do |dir|
      @root = dir
      @index_dir = File.join(dir, 'index')
      FileUtils.mkdir_p(@index_dir)
      FileUtils.cp_r(File.join(fixture_dir, '.'), @index_dir)
      example.run
    end
  end

  def unit_path(dir, file)
    File.join(@index_dir, dir, file)
  end

  def outside_unit(identifier, type)
    path = File.join(@root, "outside-#{identifier}.json")
    File.write(path, JSON.generate('identifier' => identifier, 'type' => type, 'source_code' => "class #{marker}",
                                   'metadata' => { 'note' => marker }, 'dependencies' => []))
    path
  end

  # Each damages one unit file (or its type directory) in the copied index.
  def damage(form, dir, file, identifier, type)
    path = unit_path(dir, file)
    case form
    when :symlinked_file
      File.unlink(path)
      File.symlink(outside_unit(identifier, type), path)
    when :symlinked_directory
      outside = File.join(@root, "outside-#{dir}")
      FileUtils.mv(File.join(@index_dir, dir), outside)
      File.write(File.join(outside, file), File.read(outside_unit(identifier, type)))
      File.symlink(outside, File.join(@index_dir, dir))
    when :other_identifier
      File.write(path, JSON.generate(JSON.parse(File.read(path)).merge('identifier' => 'Someone::Else')))
    when :missing
      File.unlink(path)
    when :unparseable
      File.write(path, "{#{marker}")
    end
  end

  forms = {
    symlinked_file: %r{symlink unit file: models/(?: |\z)},
    symlinked_directory: /symlink unit directory: models/,
    other_identifier: /unit identity mismatch/,
    missing: %r{missing unit file: models/(?: |\z)},
    unparseable: %r{malformed unit file: models/(?: |\z)}
  }.freeze

  def expect_refused(pattern)
    yield
    raise 'expected the read to be refused'
  rescue IOError => e
    expect(e.message).to match(pattern)
    expect(e.message).not_to include(marker)
  end

  forms.each do |form, pattern|
    context "when the unit file is #{form.to_s.tr('_', ' ')}" do
      before { damage(form, 'models', 'Post_a5554622.json', 'Post', 'model') }

      it 'is refused by IndexReader#find_unit without a type' do
        reader = Woods::MCP::IndexReader.new(@index_dir)
        expect_refused(pattern) { reader.find_unit('Post') }
      end

      it 'is refused by PublishedIndex#unit without a type' do
        Woods::PublishedIndex.open(@index_dir) do |index|
          expect_refused(pattern) { index.unit('Post') }
        end
      end

      it 'is refused by recent_changes' do
        reader = Woods::MCP::IndexReader.new(@index_dir)
        expect_refused(pattern) { reader.recent_changes(types: ['model']) }
      end

      # A symlinked type directory refuses the whole listing instead (below).
      unless form == :symlinked_directory
        it 'is skipped by a deep search, which reports the unreadable source' do
          reader = Woods::MCP::IndexReader.new(@index_dir)
          response = reader.search('class', types: ['model'], fields: %w[source_code])

          expect(response[:results].map { |result| result[:identifier] }).not_to include('Post')
          expect(JSON.generate(response)).not_to include(marker)
          expect(JSON.generate(response)).to include('unreadable_or_corrupt_source')
        end
      end
    end
  end

  it 'refuses a deep search over a symlinked type directory, whose whole listing is untrusted' do
    damage(:symlinked_directory, 'models', 'Post_a5554622.json', 'Post', 'model')
    reader = Woods::MCP::IndexReader.new(@index_dir)
    expect_refused(forms.fetch(:symlinked_directory)) do
      reader.search('class', types: ['model'], fields: %w[source_code])
    end
  end

  describe 'through the MCP server' do
    def call(server, method, params)
      meta = {
        'io.modelcontextprotocol/protocolVersion' => '2026-07-28',
        'io.modelcontextprotocol/clientInfo' => { 'name' => 'untyped-guards', 'version' => '1.0' },
        'io.modelcontextprotocol/clientCapabilities' => {}
      }
      raw = server.handle_json(JSON.generate(jsonrpc: '2.0', id: 1, method: method, params: params.merge(_meta: meta)))
      raw.then { |text| [JSON.parse(text), text] }
    end

    def server
      Woods::MCP::Server.build(index_dir: @index_dir, response_format: :json, warmup: false)
    end

    forms.each_key do |form|
      context "when the unit file is #{form.to_s.tr('_', ' ')}" do
        it 'answers corrupt_artifact from lookup without a type and leaks nothing' do
          damage(form, 'models', 'Post_a5554622.json', 'Post', 'model')
          body, text = call(server, 'tools/call', name: 'lookup', arguments: { identifier: 'Post' })

          expect(body.dig('result', 'isError')).to be(true)
          expect(body.dig('result', '_meta', 'error_code')).to eq('corrupt_artifact')
          expect(text).not_to include(marker)
        end

        it 'refuses the codebase://unit resource and leaks nothing' do
          damage(form, 'models', 'Post_a5554622.json', 'Post', 'model')
          body, text = call(server, 'resources/read', uri: 'codebase://unit/Post')

          expect(body['result']).to be_nil
          expect(body.dig('error', 'data', 'error_code')).to eq('corrupt_artifact')
          expect(text).not_to include(marker)
        end

        it 'answers corrupt_artifact from trace_flow when its entry unit is refused' do
          damage(form, 'controllers', 'PostsController_517acb6e.json', 'PostsController', 'controller')
          body, text = call(server, 'tools/call', name: 'trace_flow',
                                                  arguments: { entry_point: 'PostsController#create' })

          expect(body.dig('result', 'isError')).to be(true)
          expect(body.dig('result', '_meta', 'error_code')).to eq('corrupt_artifact')
          expect(text).not_to include(marker)
        end
      end
    end

    it 'still answers not_found from lookup for an identifier the index does not list' do
      body, = call(server, 'tools/call', name: 'lookup', arguments: { identifier: 'Nowhere' })

      expect(body.dig('result', '_meta', 'error_code')).to eq('not_found')
    end
  end

  it 'refuses a unit file replaced by a symlink after the reader cached it' do
    reader = Woods::MCP::IndexReader.new(@index_dir)
    expect(reader.find_unit('Post').fetch('identifier')).to eq('Post')

    damage(:symlinked_file, 'models', 'Post_a5554622.json', 'Post', 'model')

    expect_refused(forms.fetch(:symlinked_file)) { reader.find_unit('Post') }
  end

  it 'still answers nil for an identifier the index does not list' do
    expect(Woods::MCP::IndexReader.new(@index_dir).find_unit('Nowhere')).to be_nil
  end

  it 'reads no type index again for a second untyped lookup' do
    reader = Woods::MCP::IndexReader.new(@index_dir)
    reader.find_unit('Post')
    allow(reader).to receive(:read_index).and_call_original

    expect(reader.find_unit('Comment').fetch('identifier')).to eq('Comment')
    expect(reader).not_to have_received(:read_index)
  end
end
