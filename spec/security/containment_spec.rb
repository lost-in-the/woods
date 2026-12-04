# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'tmpdir'
require 'woods/filename_utils'
require 'woods/published_index'
require 'woods/extractors/configuration_extractor'
require 'woods/extractors/rake_task_extractor'

RSpec.describe 'Index and source containment' do
  include Woods::FilenameUtils

  describe Woods::PublishedIndex do
    around do |example|
      Dir.mktmpdir do |dir|
        @root = Pathname(dir)
        @root.join('manifest.json').write('{}')
        example.run
      end
    end

    let(:models) { @root.join('models') }
    let(:unit_file) { models.join(collision_safe_filename('Post')) }

    %i[directory index unit].each do |kind|
      it "rejects a symlinked #{kind} for both typed and untyped reads" do
        if kind == :directory
          File.symlink(@root.join('absent'), models)
        else
          models.mkdir
          index_path = models.join('_index.json')
          if kind == :index
            File.symlink(@root.join('absent'), index_path)
          else
            index_path.write(JSON.generate([{ identifier: 'Post' }]))
            File.symlink(@root.join('absent'), unit_file)
          end
        end

        described_class.open(@root) do |index|
          expect { index.unit('Post', type: 'model') }.to raise_error(IOError, /symlink/)
          expect { index.unit('Post') }.to raise_error(IOError, /symlink/)
        end
      end
    end

    it 'rechecks the backing paths on a cache hit' do
      models.mkdir
      index_path = models.join('_index.json')
      index_path.write(JSON.generate([{ identifier: 'Post' }]))
      unit_file.write(JSON.generate(identifier: 'Post', type: 'model'))

      described_class.open(@root) do |index|
        expect(index.unit('Post')).to include('type' => 'model')
        index_path.rename(models.join('saved.json'))
        File.symlink('saved.json', index_path)
        expect { index.unit('Post') }.to raise_error(IOError, /symlink unit index/)
      end
    end

    it 'validates the body identity on a typed read' do
      models.mkdir
      models.join('_index.json').write(JSON.generate([{ identifier: 'Post' }]))
      unit_file.write(JSON.generate(identifier: 'Author', type: 'model'))
      described_class.open(@root) do |index|
        expect { index.unit('Post', type: 'model') }.to raise_error(IOError, /identity mismatch/)
      end
    end

    it 'refuses symlinked SUMMARY.md and top-level JSON artifacts in IndexReader' do
      Dir.mktmpdir do |outside|
        File.write(File.join(outside, 'secret.md'), 'TOP_SECRET')
        File.write(File.join(outside, 'graph.json'), JSON.generate(nodes: {}, reverse: {}))
        File.symlink(File.join(outside, 'secret.md'), @root.join('SUMMARY.md'))
        File.symlink(File.join(outside, 'graph.json'), @root.join('dependency_graph.json'))

        reader = Woods::MCP::IndexReader.new(@root)
        expect { reader.summary }.to raise_error(IOError, /symlink index artifact/)
        expect { reader.raw_graph_data }.to raise_error(IOError, /symlink index artifact/)
      end
    end

    it 'allows reading a flat index when the configured index_dir root itself is a symlink' do
      Dir.mktmpdir do |link_parent|
        @root.join('SUMMARY.md').write("# Summary\n")
        @root.join('dependency_graph.json').write(JSON.generate(nodes: {}, reverse: {}))
        link_root = File.join(link_parent, 'current_index')
        File.symlink(@root.to_s, link_root)

        reader = Woods::MCP::IndexReader.new(link_root)
        expect(reader.manifest).to eq({})
        expect(reader.summary).to eq("# Summary\n")
        expect(reader.raw_graph_data).to eq('nodes' => {}, 'reverse' => {})
      end
    end

    it 'refuses symlinked precomputed flows in MCP Server' do
      require 'woods/flow_document'
      require 'woods/mcp/server'
      Dir.mktmpdir do |outside|
        flows_dir = @root.join('flows')
        flows_dir.mkdir
        secret = File.join(outside, 'secret_flow.json')
        File.write(secret, JSON.generate(entry_point: 'PostsController#create', steps: []))
        File.symlink(secret, flows_dir.join(Woods::FilenameUtils.flow_filename('PostsController', 'create')))

        expect do
          Woods::MCP::Server.send(:load_precomputed_flow, @root.to_s, 'PostsController#create')
        end.to raise_error(IOError, /symlink index artifact/)
      end
    end

    it 'refuses a FIFO at payload manifest.json during retention pin without blocking' do
      payload_dir = @root.join('payloads', 'gen-1')
      payload_dir.mkpath
      payload_dir.join('manifest.json').write('{}')
      Woods::Generation.new(output_dir: @root).bump!(reason: 'full', payload: 'payloads/gen-1')

      reader = Woods::MCP::IndexReader.new(@root)
      expect(reader.manifest).to eq({})
      payload_dir.join('manifest.json').delete
      File.mkfifo(payload_dir.join('manifest.json').to_s)

      expect { reader.with_pinned_generation { reader.manifest } }.to raise_error(IOError, /non-regular/)
    end
  end

  describe 'source extractors' do
    include_context 'extractor setup'

    it 'keeps files linked within the root and skips files reached outside it' do
      Dir.mktmpdir do |other|
        %w[config/environments/local.rb lib/tasks/local.rake].each do |name|
          inside = create_file(name, 'task :sample')
          outside = File.join(other, File.basename(name))
          File.write(outside, 'task :other')
          %w[inside outside].zip([inside, outside]).each do |label, target|
            File.symlink(target, File.join(File.dirname(inside), "#{label}#{File.extname(name)}"))
          end
        end

        config = Woods::Extractors::ConfigurationExtractor.new
        rake = Woods::Extractors::RakeTaskExtractor.new
        expect(config.extract_configuration_file(File.join(tmp_dir, 'config/environments/inside.rb'))).to be_truthy
        expect(config.extract_configuration_file(File.join(tmp_dir, 'config/environments/outside.rb'))).to be_nil
        expect(rake.extract_rake_file(File.join(tmp_dir, 'lib/tasks/inside.rake')).map(&:identifier)).to eq(['sample'])
        expect(rake.extract_all.map(&:identifier)).to eq(['sample'])
      end
    end

    it 'refuses symlinked generation.json, escaping seed_payload, and i18n escapes or alias bombs' do
      require 'woods/extractors/i18n_extractor'
      require 'woods/extractor'
      Dir.mktmpdir do |other|
        outside_gen = File.join(other, 'gen.json')
        File.write(outside_gen, JSON.generate(number: 5, token: 'abc', updated_at: '2026-01-01T00:00:00Z'))
        File.symlink(outside_gen, File.join(tmp_dir, 'generation.json'))
        gen = Woods::Generation.new(output_dir: tmp_dir)
        expect(gen.current).to eq(Woods::Generation::UNPUBLISHED)
        expect { gen.current! }.to raise_error(Woods::Generation::InvalidMarker)

        outside_payload = File.join(other, 'payload')
        FileUtils.mkdir_p(outside_payload)
        File.write(File.join(outside_payload, 'leak.json'), '{}')
        stage = Pathname.new(File.join(tmp_dir, 'stage'))
        FileUtils.mkdir_p(stage)
        extractor = Woods::Extractor.allocate
        extractor.instance_variable_set(:@output_dir, Pathname.new(tmp_dir))
        extractor.instance_variable_set(:@payload_dir, stage)
        extractor.instance_variable_set(:@payload_store, Woods::PayloadStore.new(output_dir: tmp_dir))
        rel = Pathname.new(outside_payload).relative_path_from(Pathname.new(tmp_dir)).to_s
        marker = Woods::Generation::Marker.new(number: 1, token: 't', updated_at: nil, payload: rel)
        extractor.send(:seed_payload, marker)
        expect(File.exist?(stage.join('leak.json'))).to be(false)

        outside_yml = File.join(other, 'escape.yml')
        File.write(outside_yml, "en:\n  secret: leaked\n")
        locales = File.join(tmp_dir, 'config/locales')
        FileUtils.mkdir_p(locales)
        link = File.join(locales, 'escape.yml')
        File.symlink(outside_yml, link)
        bomb = create_file('config/locales/bomb.yml', <<~YAML)
          en:
            a: &a ["x", "x", "x", "x", "x", "x", "x", "x", "x", "x"]
            b: &b [*a, *a, *a, *a, *a, *a, *a, *a, *a, *a]
            c: &c [*b, *b, *b, *b, *b, *b, *b, *b, *b, *b]
            d: &d [*c, *c, *c, *c, *c, *c, *c, *c, *c, *c]
            e: &e [*d, *d, *d, *d, *d, *d, *d, *d, *d, *d]
        YAML
        i18n = Woods::Extractors::I18nExtractor.new
        expect(i18n.extract_i18n_file(link)).to be_nil
        expect(i18n.extract_i18n_file(bomb)).to be_nil
      end
    end
  end
end
