# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'woods/mcp/index_reader'
require 'woods/mcp/server'
require 'woods/flow_assembler'
require 'woods/filename_utils'
require 'woods/extractors/configuration_extractor'
require 'woods/extractors/rake_task_extractor'

RSpec.describe 'Output-directory and source-root symlink containment' do
  include Woods::FilenameUtils

  describe Woods::MCP::IndexReader do
    let(:index_dir) { Dir.mktmpdir('woods-containment-index') }
    let(:outside_dir) { Dir.mktmpdir('woods-containment-outside') }
    let(:reader) { described_class.new(index_dir) }

    before do
      File.write(File.join(index_dir, 'manifest.json'), '{}')
      FileUtils.mkdir_p(File.join(index_dir, 'models'))
      File.write(File.join(outside_dir, 'secret.json'), JSON.generate(identifier: 'Post', type: 'model',
                                                                      source_code: 'SECRET_OUTSIDE'))
    end

    after do
      FileUtils.remove_entry(index_dir)
      FileUtils.remove_entry(outside_dir)
    end

    it 'allows reading a flat index when the configured index_dir root itself is a symlink' do
      link_root_parent = Dir.mktmpdir('woods-symlink-root')
      link_root = File.join(link_root_parent, 'current_index')
      File.symlink(index_dir, link_root)
      File.write(File.join(index_dir, 'SUMMARY.md'), "# Summary\n")
      File.write(File.join(index_dir, 'dependency_graph.json'), JSON.generate(nodes: {}, reverse: {}))
      File.write(File.join(index_dir, 'models', '_index.json'),
                 JSON.generate([{ identifier: 'Post', type: 'model' }]))
      File.write(File.join(index_dir, 'models', collision_safe_filename('Post')),
                 JSON.generate(identifier: 'Post', type: 'model', source_code: 'class Post; end'))

      linked_reader = described_class.new(link_root)
      expect(linked_reader.manifest).to eq({})
      expect(linked_reader.summary).to eq("# Summary\n")
      expect(linked_reader.raw_graph_data).to eq('nodes' => {}, 'reverse' => {})
      expect(linked_reader.find_unit('Post')['identifier']).to eq('Post')
    ensure
      FileUtils.remove_entry(link_root_parent) if link_root_parent && Dir.exist?(link_root_parent)
    end

    it 'refuses a symlinked unit file on untyped find_unit' do
      File.write(File.join(index_dir, 'models', '_index.json'),
                 JSON.generate([{ identifier: 'Post', type: 'model' }]))
      File.symlink(File.join(outside_dir, 'secret.json'),
                   File.join(index_dir, 'models', collision_safe_filename('Post')))

      expect { reader.find_unit('Post') }.to raise_error(IOError, /symlink unit file/)
    end

    it 'refuses a symlinked _index.json on untyped find_unit' do
      File.write(File.join(outside_dir, 'outside_index.json'),
                 JSON.generate([{ identifier: 'Post', type: 'model' }]))
      File.symlink(File.join(outside_dir, 'outside_index.json'),
                   File.join(index_dir, 'models', '_index.json'))

      expect { reader.find_unit('Post') }.to raise_error(IOError, /symlink unit index/)
    end

    it 'refuses a symlinked type directory on untyped find_unit' do
      FileUtils.rm_rf(File.join(index_dir, 'models'))
      File.symlink(outside_dir, File.join(index_dir, 'models'))

      expect { reader.find_unit('Post') }.to raise_error(IOError, /symlink unit directory/)
    end

    it 'refuses a symlinked SUMMARY.md escaping the index root' do
      secret = File.join(outside_dir, 'secret_summary.md')
      File.write(secret, 'TOP_SECRET_SUMMARY')
      File.symlink(secret, File.join(index_dir, 'SUMMARY.md'))

      expect { reader.summary }.to raise_error(IOError, /symlink index artifact/)
    end

    it 'refuses a symlinked dependency_graph.json escaping the index root' do
      secret = File.join(outside_dir, 'secret_graph.json')
      File.write(secret, JSON.generate(nodes: { 'Secret' => {} }, reverse: {}))
      File.symlink(secret, File.join(index_dir, 'dependency_graph.json'))

      expect { reader.raw_graph_data }.to raise_error(IOError, /symlink index artifact/)
    end

    it 'refuses a FIFO at payload manifest.json during retention pin without blocking' do
      payload_dir = File.join(index_dir, 'payloads', 'gen-1')
      FileUtils.mkdir_p(payload_dir)
      File.write(File.join(payload_dir, 'manifest.json'), '{}')
      Woods::Generation.new(output_dir: index_dir).bump!(reason: 'full', payload: 'payloads/gen-1')

      pinned_reader = described_class.new(index_dir)
      expect(pinned_reader.manifest).to eq({})
      FileUtils.rm(File.join(payload_dir, 'manifest.json'))
      File.mkfifo(File.join(payload_dir, 'manifest.json'))

      expect { pinned_reader.with_pinned_generation { pinned_reader.manifest } }.to raise_error(IOError, /non-regular/)
    end

    it 'refuses symlinked precomputed flow files in MCP Server' do
      flows_dir = File.join(index_dir, 'flows')
      FileUtils.mkdir_p(flows_dir)
      secret_flow = File.join(outside_dir, 'secret_flow.json')
      File.write(secret_flow, JSON.generate(entry_point: 'PostsController#create', steps: []))
      File.symlink(secret_flow, File.join(flows_dir, Woods::FilenameUtils.flow_filename('PostsController', 'create')))

      expect do
        Woods::MCP::Server.send(:load_precomputed_flow, index_dir, 'PostsController#create')
      end.to raise_error(IOError, /symlink index artifact/)
    end

    it 'refuses symlinked artifacts in FlowAssembler' do
      flows_dir = File.join(index_dir, 'flows')
      FileUtils.mkdir_p(flows_dir)
      outside_constants = File.join(outside_dir, 'constants.json')
      File.write(outside_constants, JSON.generate(constants: ['Secret']))
      File.symlink(outside_constants, File.join(flows_dir, 'top_level_constants.json'))

      assembler = Woods::FlowAssembler.new(graph: Woods::DependencyGraph.new, extracted_dir: index_dir)
      expect { assembler.send(:published_top_level_constants) }.to raise_error(IOError, /symlink index artifact/)

      File.symlink(File.join(outside_dir, 'secret.json'),
                   File.join(index_dir, 'models', collision_safe_filename('Post')))
      expect { assembler.send(:read_unit, 'Post') }.to raise_error(IOError, /symlink index artifact/)
    end

    it 'degrades cleanly when dependency_graph.json is valid non-Hash JSON during search' do
      File.write(File.join(index_dir, 'models', '_index.json'),
                 JSON.generate([{ identifier: 'Post', type: 'model' }]))
      File.write(File.join(index_dir, 'dependency_graph.json'), '[]')

      result = reader.search('Post', limit: 10)
      expect(result[:results].map { |r| r[:identifier] }).to eq(['Post'])
    end
  end

  describe 'extractor source-root containment' do
    include_context 'extractor setup'

    let(:outside_dir) { Dir.mktmpdir('woods-outside-source') }

    after { FileUtils.remove_entry(outside_dir) }

    it 'refuses a symlinked initializer escaping Rails.root in ConfigurationExtractor' do
      outside_file = File.join(outside_dir, 'secret_init.rb')
      File.write(outside_file, "SECRET_TOKEN = 'outside'\n")
      init_dir = File.join(tmp_dir, 'config', 'initializers')
      FileUtils.mkdir_p(init_dir)
      link_path = File.join(init_dir, 'linked.rb')
      File.symlink(outside_file, link_path)

      extractor = Woods::Extractors::ConfigurationExtractor.new
      expect(extractor.extract_configuration_file(link_path)).to be_nil
    end

    it 'refuses a symlinked rake file escaping Rails.root in RakeTaskExtractor' do
      outside_file = File.join(outside_dir, 'secret.rake')
      File.write(outside_file, "task :leak do\n  puts 'outside'\nend\n")
      tasks_dir = File.join(tmp_dir, 'lib', 'tasks')
      FileUtils.mkdir_p(tasks_dir)
      link_path = File.join(tasks_dir, 'linked.rake')
      File.symlink(outside_file, link_path)

      extractor = Woods::Extractors::RakeTaskExtractor.new
      expect(extractor.extract_rake_file(link_path)).to eq([])
    end
  end
end
