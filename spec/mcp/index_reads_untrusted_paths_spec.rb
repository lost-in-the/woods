# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'woods'
require 'woods/mcp/server'

# Every Index Server read of a file inside the index directory refuses a
# symlink below the root, a non-regular file, and a unit body that names
# another identifier. The outside file's content must never reach a result,
# a resource or an error message.
RSpec.describe 'Index Server reads of untrusted index paths' do
  let(:fixture_dir) { File.expand_path('../fixtures/woods', __dir__) }
  let(:secret) { 'OUTSIDE-SECRET-CONTENT' }
  let(:post_file) { 'models/Post_a5554622.json' }
  let(:comment_file) { 'models/Comment_44f5e3fb.json' }

  around do |example|
    Dir.mktmpdir do |dir|
      @index = File.join(dir, 'index')
      @outside = File.join(dir, 'outside')
      FileUtils.cp_r(fixture_dir, @index)
      FileUtils.mkdir_p(@outside)
      # A non-JSON file leaks through a parse error's message; a unit-shaped
      # JSON file leaks through a result.
      File.write(File.join(@outside, 'secret.txt'), "#{secret}\n")
      File.write(File.join(@outside, 'unit.json'),
                 JSON.generate('type' => 'model', 'identifier' => 'Post', 'file_path' => 'app/models/post.rb',
                               'source_code' => secret,
                               'metadata' => { 'git' => { 'last_modified' => '2030-01-01T00:00:00Z' } }))
      File.write(File.join(@outside, 'graph.json'),
                 JSON.generate('nodes' => { secret => { 'type' => 'model' } }, 'edges' => {}, 'reverse' => {},
                               'pagerank' => {}, 'type_index' => {}))
      example.run
    end
  end

  let(:reader) { Woods::MCP::IndexReader.new(@index) }
  let(:server) { Woods::MCP::Server.build(index_dir: @index, response_format: :json, warmup: false) }

  def index_path(relative)
    File.join(@index, relative)
  end

  def link(relative, target)
    path = index_path(relative)
    FileUtils.rm_rf(path)
    File.symlink(target, path)
  end

  def call_tool(name, **args)
    server.instance_variable_get(:@tools).fetch(name).call(**args, server_context: {})
  end

  # The real SDK JSON-RPC dispatch, so the SDK's own error wrapping is covered.
  def dispatch(method, params)
    JSON.parse(server.handle_json(JSON.generate(jsonrpc: '2.0', id: 1, method: method, params: params)))
  end

  def expect_clean(text)
    expect(text).not_to include(secret)
    expect(text).not_to include(@outside)
    expect(text).not_to include(File.dirname(@index))
  end

  shared_examples 'a refused unit read' do |pattern|
    it 'raises IOError from find_unit' do
      expect { reader.find_unit('Post') }.to raise_error(IOError, pattern)
    end

    it 'never carries the outside content in the message' do
      expect { reader.find_unit('Post') }.to raise_error(IOError) { |error| expect_clean(error.message) }
    end

    it 'answers lookup with a tool error through the real SDK dispatch, without the outside content' do
      response = dispatch('tools/call', name: 'lookup', arguments: { identifier: 'Post' })
      expect(response.dig('result', 'isError')).to be(true)
      expect(response.dig('result', '_meta')).to include('error_code' => 'internal_error', 'tool' => 'lookup')
      expect(response.dig('result', 'content', 0, 'text')).to match(/\Alookup failed: /).and match(pattern)
      expect_clean(JSON.generate(response))
    end

    it 'answers search with a tool error' do
      response = dispatch('tools/call', name: 'search', arguments: { query: 'zzz', fields: ['source_code'] })
      expect(response.dig('result', 'isError')).to be(true)
      expect(response.dig('result', 'content', 0, 'text')).to match(pattern)
      expect_clean(JSON.generate(response))
    end

    it 'refuses the codebase://unit resource without the outside content' do
      response = dispatch('resources/read', uri: 'codebase://unit/Post')
      expect(response).to have_key('error')
      expect_clean(JSON.generate(response))
    end

    it 'refuses a source_code search instead of skipping the unit' do
      expect { reader.search('zzz-no-match', fields: %w[source_code]) }.to raise_error(IOError, pattern)
    end

    it 'refuses recent_changes instead of skipping the unit' do
      expect { reader.recent_changes(types: ['model']) }.to raise_error(IOError, pattern)
      response = dispatch('tools/call', name: 'recent_changes', arguments: { types: ['model'] })
      expect(response.dig('result', 'isError')).to be(true)
      expect_clean(JSON.generate(response))
    end
  end

  describe 'a unit file that is a symlink to a non-JSON file outside the index' do
    before { link(post_file, File.join(@outside, 'secret.txt')) }

    it_behaves_like 'a refused unit read', %r{symlink below the index root: models/Post_a5554622\.json}
  end

  describe 'a unit file that is a symlink to a unit-shaped file outside the index' do
    before { link(post_file, File.join(@outside, 'unit.json')) }

    it_behaves_like 'a refused unit read', %r{symlink below the index root: models/Post_a5554622\.json}
  end

  describe 'a unit file that is a dangling symlink' do
    before { link(post_file, File.join(@outside, 'nothing.json')) }

    it 'refuses rather than answering not found' do
      expect { reader.find_unit('Post') }.to raise_error(IOError, /symlink below the index root/)
    end
  end

  describe 'a type directory that is a symlink' do
    before do
      copy = File.join(@outside, 'models')
      FileUtils.cp_r(index_path('models'), copy)
      File.write(File.join(copy, 'Post_a5554622.json'), File.read(File.join(@outside, 'unit.json')))
      link('models', copy)
    end

    it_behaves_like 'a refused unit read', /symlink below the index root: models/

    it 'refuses listing the type' do
      expect { reader.list_units(type: 'model') }.to raise_error(IOError, /root: models\z/)
    end

    it 'refuses an identifier search, which reads every _index.json' do
      expect { reader.search('Post') }.to raise_error(IOError, /symlink below the index root: models/)
    end
  end

  describe 'a unit body that names another identifier' do
    before { File.write(index_path(post_file), File.read(index_path(comment_file))) }

    it_behaves_like 'a refused unit read', %r{unit identity mismatch: models/Post_a5554622\.json}
  end

  describe 'a unit body that is not an object' do
    before { File.write(index_path(post_file), '[]') }

    it 'refuses it as an identity mismatch' do
      expect { reader.find_unit('Post') }.to raise_error(IOError, /unit identity mismatch/)
    end
  end

  describe 'a unit file that is not a regular file' do
    it 'refuses a directory' do
      FileUtils.rm_f(index_path(post_file))
      FileUtils.mkdir_p(index_path(post_file))
      expect { reader.find_unit('Post') }.to raise_error(IOError, /not a regular file in the index/)
    end

    it 'refuses a FIFO without blocking' do
      FileUtils.rm_f(index_path(post_file))
      File.mkfifo(index_path(post_file))
      expect { reader.find_unit('Post') }.to raise_error(IOError, /not a regular file in the index/)
    end
  end

  describe 'an _index.json that is a symlink' do
    before do
      File.write(File.join(@outside, '_index.json'), JSON.generate([{ 'identifier' => secret }]))
      link('models/_index.json', File.join(@outside, '_index.json'))
    end

    it 'refuses listing, search and lookup' do
      expect { reader.list_units(type: 'model') }.to raise_error(IOError, %r{models/_index\.json})
      expect { reader.search('Post') }.to raise_error(IOError, %r{models/_index\.json})
      expect { reader.find_unit('Post') }.to raise_error(IOError, %r{models/_index\.json})
    end

    it 'refuses the codebase://type resource without the outside content' do
      response = dispatch('resources/read', uri: 'codebase://type/model')
      expect(response).to have_key('error')
      expect_clean(JSON.generate(response))
    end
  end

  describe 'a framework unit that is a symlink' do
    before do
      link('rails_source/ActiveRecord__Base_902403fd.json', File.join(@outside, 'secret.txt'))
    end

    it 'refuses framework_sources instead of skipping the unit' do
      expect { reader.framework_sources('Base') }.to raise_error(IOError, /symlink below the index root/)
      response = dispatch('tools/call', name: 'framework', arguments: { keyword: 'Base' })
      expect(response.dig('result', 'content', 0, 'text')).to include('framework failed: symlink below')
      expect_clean(JSON.generate(response))
    end
  end

  describe 'an artifact at the index root that is a symlink' do
    it 'refuses manifest.json, and structure answers without the outside content' do
      link('manifest.json', File.join(@outside, 'secret.txt'))
      expect { reader.manifest }.to raise_error(IOError, /symlink below the index root: manifest\.json/)
      response = dispatch('tools/call', name: 'structure', arguments: {})
      expect(response.dig('result', 'isError')).to be(true)
      expect(response.dig('result', 'content', 0, 'text')).to include('structure failed: symlink below the index root')
      expect_clean(JSON.generate(response))
    end

    it 'refuses dependency_graph.json for the graph, traversal and the codebase://graph resource' do
      link('dependency_graph.json', File.join(@outside, 'graph.json'))
      expect { reader.dependency_graph }.to raise_error(IOError, /dependency_graph\.json/)
      expect { reader.traverse_dependencies('Post') }.to raise_error(IOError, /dependency_graph\.json/)
      expect_clean(JSON.generate(dispatch('resources/read', uri: 'codebase://graph')))
      %w[pagerank dependencies dependents domain_clusters].each do |tool|
        response = dispatch('tools/call', name: tool, arguments: tool.start_with?('dep') ? { identifier: 'Post' } : {})
        expect(response.dig('result', 'isError')).to be(true), tool
        expect(response.dig('result', 'content', 0, 'text')).to include("#{tool} failed: symlink below")
        expect_clean(JSON.generate(response))
      end
    end

    it 'refuses graph_analysis.json' do
      link('graph_analysis.json', File.join(@outside, 'secret.txt'))
      expect { reader.graph_analysis }.to raise_error(IOError, /graph_analysis\.json/)
      response = dispatch('tools/call', name: 'graph_analysis', arguments: {})
      expect(response.dig('result', 'isError')).to be(true)
      expect_clean(JSON.generate(response))
    end

    it 'refuses SUMMARY.md rather than answering no summary' do
      link('SUMMARY.md', File.join(@outside, 'secret.txt'))
      expect { reader.summary }.to raise_error(IOError, /SUMMARY\.md/)
      response = dispatch('tools/call', name: 'structure', arguments: { detail: 'full' })
      expect(response.dig('result', 'isError')).to be(true)
      expect_clean(JSON.generate(response))
    end

    it 'answers reload with a tool error for a refused manifest' do
      link('manifest.json', File.join(@outside, 'secret.txt'))
      response = dispatch('tools/call', name: 'reload', arguments: {})
      expect(response.dig('result', 'content', 0, 'text')).to include('reload failed: symlink below')
      expect_clean(JSON.generate(response))
    end

    it 'records a refused artifact as a failed warmup step' do
      link('graph_analysis.json', File.join(@outside, 'secret.txt'))
      expect(reader.warmup![:graph_analysis]).to be_a(IOError)
    end
  end

  describe 'a cached unit replaced by a symlink' do
    it 'keeps answering what it read from the regular file, never the outside content, until reload' do
      expect(reader.find_unit('Post')['source_code']).to include('has_many')
      link(post_file, File.join(@outside, 'unit.json'))

      expect(reader.find_unit('Post')['source_code']).to include('has_many')
      reader.reload!
      expect { reader.find_unit('Post') }.to raise_error(IOError, /symlink below the index root/)
    end
  end

  describe 'healthy reads (must keep)' do
    it 'reads units, listings and root artifacts' do
      expect(reader.find_unit('Post')['identifier']).to eq('Post')
      expect(reader.list_units(type: 'model').map { |e| e['identifier'] }).to include('Post', 'Comment')
      expect(reader.manifest).to include('total_units')
      expect(reader.summary).to include('Codebase Index Summary')
      expect(reader.graph_analysis).to be_a(Hash)
      expect(reader.search('class', fields: %w[source_code])[:results]).not_to be_empty
    end

    it 'reads a hard-linked unit file, as an index backed up with hard links has' do
      FileUtils.mkdir_p(File.join(@outside, 'backup'))
      File.link(index_path(post_file), File.join(@outside, 'backup', 'Post.json'))
      expect(reader.find_unit('Post')['identifier']).to eq('Post')
    end

    it 'answers nil for an identifier not in the index' do
      expect(reader.find_unit('NotIndexed')).to be_nil
    end

    it 'answers nil for an indexed identifier whose file is absent, as before' do
      FileUtils.rm_f(index_path(post_file))
      expect(reader.find_unit('Post')).to be_nil
    end

    it 'answers an empty listing for a type directory that is absent' do
      expect(reader.list_units(type: 'job')).to eq([])
      FileUtils.rm_rf(index_path('jobs'))
      reader.reload!
      expect(reader.list_units(type: 'job')).to eq([])
    end

    it 'answers nil for an absent SUMMARY.md' do
      FileUtils.rm_f(index_path('SUMMARY.md'))
      expect(reader.summary).to be_nil
    end

    it 'raises Errno::ENOENT for an absent graph_analysis.json, as before' do
      FileUtils.rm_f(index_path('graph_analysis.json'))
      expect { reader.graph_analysis }.to raise_error(Errno::ENOENT)
    end

    it 'reads through a symlinked index root' do
      root_link = "#{@index}-link"
      File.symlink(@index, root_link)
      linked = Woods::MCP::IndexReader.new(root_link)
      expect(linked.find_unit('Post')['identifier']).to eq('Post')
      expect(linked.manifest).to include('total_units')
      expect(linked.list_units(type: 'model')).not_to be_empty
    end

    it 'answers lookup through the real SDK dispatch' do
      response = dispatch('tools/call', name: 'lookup', arguments: { identifier: 'Post' })
      expect(response.dig('result', 'content', 0, 'text')).to include('has_many')
    end
  end
end
