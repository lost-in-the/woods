# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'woods/filename_utils'
require 'woods/mcp/index_reader'
require 'woods/extractors/configuration_extractor'
require 'woods/extractors/rake_task_extractor'

RSpec.describe 'Index and source containment' do
  include Woods::FilenameUtils

  describe Woods::MCP::IndexReader do
    around do |example|
      Dir.mktmpdir do |dir|
        Dir.mktmpdir do |outside|
          @root = Pathname(dir)
          @outside = Pathname(outside)
          @root.join('manifest.json').write('{}')
          example.run
        end
      end
    end

    let(:models) { @root.join('models') }
    let(:index_path) { models.join('_index.json') }
    let(:unit_file) { models.join(collision_safe_filename('Post')) }
    let(:post_index) { JSON.generate([{ identifier: 'Post', type: 'model' }]) }
    let(:outside_unit) { JSON.generate(identifier: 'Post', type: 'model', source_code: 'SECRET_OUTSIDE') }

    it 'rejects a symlinked type directory that escapes the index' do
      @outside.join('_index.json').write(post_index)
      @outside.join(collision_safe_filename('Post')).write(outside_unit)
      File.symlink(@outside, models)

      expect { described_class.new(@root).find_unit('Post') }.to raise_error(IOError, /symlink unit directory/)
    end

    it 'rejects a symlinked _index.json' do
      models.mkdir
      @outside.join('_index.json').write(post_index)
      File.symlink(@outside.join('_index.json'), index_path)

      expect { described_class.new(@root).find_unit('Post') }.to raise_error(IOError, /symlink unit index/)
    end

    it 'rejects a symlinked unit file' do
      models.mkdir
      index_path.write(post_index)
      @outside.join('secret.json').write(outside_unit)
      File.symlink(@outside.join('secret.json'), unit_file)

      expect { described_class.new(@root).find_unit('Post') }.to raise_error(IOError, /symlink unit file/)
    end

    it 'rejects a unit file replaced by a symlink after it was cached' do
      models.mkdir
      index_path.write(post_index)
      unit_file.write(JSON.generate(identifier: 'Post', type: 'model'))
      reader = described_class.new(@root)
      expect(reader.find_unit('Post')).to include('identifier' => 'Post')

      unit_file.delete
      @outside.join('secret.json').write(outside_unit)
      File.symlink(@outside.join('secret.json'), unit_file)

      expect { reader.find_unit('Post') }.to raise_error(IOError, /symlink unit file/)
    end

    it 'still reads regular units and returns nil for a listed unit with no file' do
      models.mkdir
      index_path.write(JSON.generate([{ identifier: 'Post', type: 'model' }, { identifier: 'Gone', type: 'model' }]))
      unit_file.write(JSON.generate(identifier: 'Post', type: 'model'))
      reader = described_class.new(@root)

      expect(reader.find_unit('Post')).to include('identifier' => 'Post')
      expect(reader.find_unit('Gone')).to be_nil
      expect(reader.list_units(type: 'model').map { |entry| entry['identifier'] }).to eq(%w[Post Gone])
    end

    it 'rejects symlinked SUMMARY.md and top-level JSON artifacts' do
      @outside.join('secret.md').write('TOP_SECRET')
      @outside.join('graph.json').write(JSON.generate(nodes: {}, reverse: {}))
      File.symlink(@outside.join('secret.md'), @root.join('SUMMARY.md'))
      File.symlink(@outside.join('graph.json'), @root.join('dependency_graph.json'))

      reader = described_class.new(@root)
      expect { reader.summary }.to raise_error(IOError, /symlink index artifact/)
      expect { reader.raw_graph_data }.to raise_error(IOError, /symlink index artifact/)
    end

    it 'allows reading an index when the configured index_dir root itself is a symlink' do
      Dir.mktmpdir do |link_parent|
        @root.join('SUMMARY.md').write("# Summary\n")
        @root.join('dependency_graph.json').write(JSON.generate(nodes: {}, reverse: {}))
        link_root = File.join(link_parent, 'current_index')
        File.symlink(@root.to_s, link_root)

        reader = described_class.new(link_root)
        expect(reader.manifest).to eq({})
        expect(reader.summary).to eq("# Summary\n")
        expect(reader.raw_graph_data).to eq('nodes' => {}, 'reverse' => {})
      end
    end

    it 'rejects symlinked precomputed flows in MCP Server' do
      require 'woods/flow_document'
      require 'woods/mcp/server'
      flows_dir = @root.join('flows')
      flows_dir.mkdir
      secret = @outside.join('secret_flow.json')
      secret.write(JSON.generate(entry_point: 'PostsController#create', steps: []))
      File.symlink(secret, flows_dir.join(Woods::FilenameUtils.flow_filename('PostsController', 'create')))

      expect do
        Woods::MCP::Server.send(:load_precomputed_flow, @root.to_s, 'PostsController#create')
      end.to raise_error(IOError, /symlink index artifact/)
    end

    it 'rejects a cached unit after _index.json is replaced by a symlink' do
      models.mkdir
      index_path.write(post_index)
      unit_file.write(JSON.generate(identifier: 'Post', type: 'model'))
      reader = described_class.new(@root)
      expect(reader.find_unit('Post')).to include('identifier' => 'Post')

      index_path.delete
      @outside.join('_index.json').write(post_index)
      File.symlink(@outside.join('_index.json'), index_path)

      expect { reader.find_unit('Post') }.to raise_error(IOError, /symlink unit index/)
    end
  end

  describe 'bounded form-action scanning' do
    it 'scans adversarial form_with inputs in linear time without backtracking' do
      require 'woods/extractors/form_action_scan'
      adversarial = "form_with #{'a' * 15_000} "
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect(Woods::Extractors::FormActionScan.route_helpers(adversarial, stop: /%/)).to eq([])
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.0
      expect(Woods::Extractors::FormActionScan.route_helpers('<%= form_with url: orders_path do %>', stop: /%/))
        .to eq([%w[orders path]])
    end
  end

  describe 'source extractors' do
    include_context 'extractor setup'

    it 'keeps files linked within Rails.root and skips files that resolve outside it' do
      Dir.mktmpdir do |other|
        %w[config/initializers/local.rb config/environments/local.rb lib/tasks/local.rake].each do |name|
          inside = create_file(name, "task :sample do\nend\n")
          outside = File.join(other, File.basename(name))
          File.write(outside, "task :other do\nend\n")
          %w[inside outside].zip([inside, outside]).each do |label, target|
            File.symlink(target, File.join(File.dirname(inside), "#{label}#{File.extname(name)}"))
          end
        end

        config = Woods::Extractors::ConfigurationExtractor.new
        %w[initializers environments].each do |dir|
          expect(config.extract_configuration_file(File.join(tmp_dir, "config/#{dir}/inside.rb"))).to be_truthy
          expect(config.extract_configuration_file(File.join(tmp_dir, "config/#{dir}/outside.rb"))).to be_nil
        end

        rake = Woods::Extractors::RakeTaskExtractor.new
        expect(rake.extract_rake_file(File.join(tmp_dir, 'lib/tasks/inside.rake')).map(&:identifier)).to eq(['sample'])
        expect(rake.extract_rake_file(File.join(tmp_dir, 'lib/tasks/outside.rake'))).to eq([])
        expect(rake.extract_all.map(&:identifier)).to eq(%w[sample sample])
      end
    end
  end
end
