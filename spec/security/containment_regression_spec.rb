# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'woods/mcp/index_reader'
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
