# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'set'
require 'tmpdir'
require 'woods/extractor'

# An incremental run reads the previous generation's unit files back out of
# its payload and republishes what it reads. Those reads go through
# Woods::IndexFile: a symlinked unit file or type directory is refused (or
# treated as unreadable where the caller already degrades), and no byte of
# the file it points at is read back into the index.
RSpec.describe 'Extractor reads of the prior payload' do
  let(:marker) { 'OUTSIDE-INDEX-MARKER' }
  let(:extractor) { Woods::Extractor.new(output_dir: File.join(@root, 'index')) }
  let(:payload) { extractor.payload_dir }

  around do |example|
    Dir.mktmpdir('woods-prior-payload') do |root|
      @root = root
      @outside = File.join(root, 'outside')
      FileUtils.mkdir_p(@outside)
      example.run
    end
  end

  before do
    stub_const('Rails', double('Rails', root: Pathname.new(@root), logger: double('Logger').as_null_object))
  end

  def unit_path(key, identifier)
    payload.join(key, extractor.send(:collision_safe_filename, identifier))
  end

  def write_unit(key, identifier, type, metadata = {})
    path = unit_path(key, identifier)
    FileUtils.mkdir_p(path.dirname)
    File.write(path, JSON.generate('identifier' => identifier, 'type' => type, 'file_path' => "app/#{key}/x.rb",
                                   'metadata' => metadata, 'source_code' => ''))
    path
  end

  def outside_body(identifier, type)
    JSON.generate('identifier' => identifier, 'type' => type, 'file_path' => marker, 'metadata' => { 'n' => marker })
  end

  def link_file(path, body)
    File.unlink(path)
    File.write(File.join(@outside, File.basename(path)), body)
    File.symlink(File.join(@outside, File.basename(path)), path)
  end

  def link_directory(key)
    FileUtils.mv(payload.join(key), File.join(@outside, key))
    File.symlink(File.join(@outside, key), payload.join(key))
  end

  def expect_refused(&block)
    expect(&block).to raise_error(IOError) { |error| expect(error.message).not_to include(marker, @root) }
  end

  describe 'published units of a type' do
    before { write_unit('models', 'Post', 'model') }

    it 'reads healthy units' do
      expect(extractor.send(:published_units_of, :model).map { |u| u['identifier'] }).to eq(['Post'])
      expect(extractor.send(:read_published_unit, 'Post', :model)).to include('identifier' => 'Post')
    end

    it 'refuses a symlinked unit file, and treats it as unreadable where the caller degrades' do
      link_file(unit_path('models', 'Post'), outside_body('Post', 'model'))
      expect_refused { extractor.send(:published_units_of, :model) }
      expect(extractor.send(:read_published_unit, 'Post', :model)).to be_nil
    end

    it 'refuses a symlinked type directory' do
      link_directory('models')
      expect_refused { extractor.send(:published_units_of, :model) }
      expect(extractor.send(:read_published_unit, 'Post', :model)).to be_nil
    end
  end

  describe 'rehydrating a controller for the flow refresh' do
    it 'reads a healthy unit and refuses a symlinked one' do
      path = write_unit('controllers', 'PostsController', 'controller', 'actions' => ['index'])
      expect(extractor.send(:unit_from_payload, :controllers, 'PostsController').metadata)
        .to eq('actions' => ['index'])
      link_file(path, outside_body('PostsController', 'controller'))
      expect { extractor.send(:unit_from_payload, :controllers, 'PostsController') }
        .to raise_error(Woods::ExtractionError, /symlink below the index root/) { |e| expect(e.message).not_to include(marker) }
    end
  end

  describe 'the previous flow family' do
    before { FileUtils.mkdir_p(payload.join('flows')) }

    it 'reads healthy verdicts and flow index, and refuses symlinked ones' do
      File.write(payload.join('flows/top_level_constants.json'), JSON.generate('top_level_constants' => ['I18n']))
      File.write(payload.join('flows/flow_index.json'), JSON.generate('A#b' => 'flows/A_b.json'))
      expect(extractor.send(:previous_top_level_constants)).to eq(Set['I18n'])
      expect(extractor.send(:previous_flow_index_entries)).to eq('A#b' => 'flows/A_b.json')

      link_file(payload.join('flows/top_level_constants.json'), JSON.generate('top_level_constants' => [marker]))
      link_file(payload.join('flows/flow_index.json'), JSON.generate("#{marker}#b" => 'flows/x.json'))
      fresh = Woods::Extractor.new(output_dir: File.join(@root, 'index'))
      expect { fresh.send(:previous_top_level_constants) }
        .to raise_error(Woods::ExtractionError, /cannot be read/) { |e| expect(e.cause).to be_nil }
      expect { fresh.send(:previous_flow_index_entries) }
        .to raise_error(Woods::ExtractionError, /cannot be read/) { |e| expect(e.cause).to be_nil }
    end
  end

  describe 'rewriting a unit in place' do
    it 'refuses a symlinked unit file instead of republishing its content' do
      path = write_unit('services', 'Billing', 'service')
      link_file(path, outside_body('Billing', 'service'))
      expect_refused do
        extractor.send(:rewrite_unit_json_of_type, 'Billing', :service, Set.new,
                       refresh_dependents: true, git_data: nil)
      end
      expect(File.read(File.join(@outside, path.basename.to_s))).to include(marker)
    end
  end

  describe 'the other rewrites of a prior unit file' do
    it 'reads healthy units and refuses symlinked ones' do
      graph = extractor.dependency_graph
      graph.register(Woods::ExtractedUnit.new(type: :poro, identifier: 'Helpers', file_path: 'app/models/helpers.rb'))
      poro = write_unit('poros', 'Helpers', 'poro', 'ruby_kind' => 'module')
      caller_file = write_unit('services', 'Billing', 'service')
      doc = write_unit('docs', 'docs/guide.md', 'doc')
      controller = write_unit('controllers', 'PostsController', 'controller')
      expect(extractor.send(:standalone_module_identity?, 'Helpers')).to be(true)
      expect(extractor.send(:source_reference_caller_record, :service, 'Billing')[:data])
        .to include('type' => 'service')

      link_file(poro, outside_body('Helpers', 'poro'))
      link_file(caller_file, outside_body('Billing', 'service'))
      link_file(doc, outside_body('docs/guide.md', 'doc'))
      link_file(controller, outside_body('PostsController', 'controller'))
      expect_refused { extractor.send(:standalone_module_identity?, 'Helpers') }
      expect_refused { extractor.send(:source_reference_caller_record, :service, 'Billing') }
      expect_refused { extractor.send(:refresh_doc_references, nil, 'docs/guide.md', Set.new) }
      expect_refused { extractor.send(:patch_flow_annotations, 'PostsController' => {}) }
      expect_refused { extractor.send(:regenerate_type_index, :controllers) }
      expect_refused { extractor.send(:withdraw_disabled_flows) }
    end
  end

  describe 'manifest counts from the type indexes' do
    it 'skips a symlinked _index.json with a warning, as an unparseable one' do
      FileUtils.mkdir_p(payload.join('models'))
      File.write(payload.join('models/_index.json'), JSON.generate([{ 'identifier' => 'Post' }]))
      FileUtils.mkdir_p(payload.join('jobs'))
      File.write(File.join(@outside, '_index.json'), JSON.generate([{ 'identifier' => marker, 'namespace' => marker }]))
      File.symlink(File.join(@outside, '_index.json'), payload.join('jobs/_index.json'))

      stats = extractor.send(:persisted_index_stats)
      expect(stats.keys).to eq([:models])
      expect(stats.to_s).not_to include(marker)
    end
  end
end
