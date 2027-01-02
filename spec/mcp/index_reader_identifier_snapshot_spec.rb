# frozen_string_literal: true

require 'spec_helper'
require 'digest'
require 'fileutils'
require 'json'
require 'set'
require 'timeout'
require 'tmpdir'
require 'woods/mcp/index_reader'

RSpec.describe Woods::MCP::IndexReader, 'identifier set snapshot binding' do
  def write_unit_file(models_dir, identifier)
    filename = "#{identifier}_#{Digest::SHA256.hexdigest(identifier)[0, 8]}.json"
    payload = {
      'identifier' => identifier,
      'type' => 'model',
      'file_path' => "app/models/#{identifier.downcase}.rb",
      'metadata' => {}
    }
    File.write(File.join(models_dir, filename), JSON.generate(payload))
  end

  def write_index_entries(models_dir, entries)
    File.write(File.join(models_dir, '_index.json'), JSON.generate(entries))
  end

  def write_flat_index(root, identifiers:, active:)
    models = File.join(root, 'models')
    FileUtils.mkdir_p(models)
    File.write(File.join(root, 'manifest.json'), JSON.generate('counts' => { 'models' => active.size }))
    identifiers.each { |id| write_unit_file(models, id) }
    write_index_entries(models, active.map { |id| { 'identifier' => id, 'type' => 'model' } })
    models
  end

  def write_generation_payload(root, number:, token:, identifier:)
    payload_rel = "payloads/gen-#{number}"
    payload_dir = File.join(root, payload_rel)
    write_flat_index(payload_dir, identifiers: [identifier], active: [identifier])
    marker = { 'number' => number, 'token' => token, 'payload' => payload_rel }
    Woods::AtomicFile.write(File.join(root, 'generation.json'), JSON.generate(marker))
  end

  it 'finds the reloaded typed unit after a concurrent search validates retained old entries' do
    Dir.mktmpdir('woods-membership-snapshot-') do |root|
      models = write_flat_index(root, identifiers: %w[Alpha Beta], active: %w[Alpha])
      reader = described_class.new(root)
      held = Queue.new
      release = Queue.new
      hook = Module.new do
        define_method(:index_identifier_set) do |dir, entries = published_unit_entries(dir)|
          if Thread.current[:woods_membership_pause]
            Thread.current[:woods_membership_pause] = false
            held << entries.map { |entry| entry.fetch('identifier') }
            Timeout.timeout(5) { release.pop }
          end
          super(dir, entries)
        end
        private :index_identifier_set
      end
      reader.singleton_class.prepend(hook)

      searcher = Thread.new do
        Thread.current[:woods_membership_pause] = true
        reader.search('Alpha', types: %w[model])
      end

      begin
        expect(Timeout.timeout(5) { held.pop }).to eq(%w[Alpha])
        write_index_entries(models, [{ 'identifier' => 'Beta', 'type' => 'model' }])
        reader.reload!
        release << true
        Timeout.timeout(5) { searcher.value }

        expect(described_class.new(root).find_unit('Beta', type: 'model')).to include('identifier' => 'Beta')
        expect(reader.find_unit('Beta', type: 'model')).to include('identifier' => 'Beta')
      ensure
        release << true
        searcher.kill unless searcher.join(2)
        searcher.join(1)
      end
    end
  end

  it 'does not reuse an older generation snapshot identifier set after adopting a newer generation' do
    Dir.mktmpdir('woods-membership-generation-') do |root|
      write_generation_payload(root, number: 1, token: 'tok-1', identifier: 'Alpha')
      reader = described_class.new(root)
      gen1_entries = reader.with_pinned_generation { reader.send(:published_unit_entries, 'models') }

      write_generation_payload(root, number: 2, token: 'tok-2', identifier: 'Beta')
      reader.ensure_fresh!

      expect(reader.send(:index_identifier_set, 'models', gen1_entries)).to eq(Set['Alpha'])
      expect(described_class.new(root).find_unit('Beta', type: 'model')).to include('identifier' => 'Beta')
      expect(reader.find_unit('Beta', type: 'model')).to include('identifier' => 'Beta')
      expect(reader.find_unit('Alpha', type: 'model')).to be_nil
    end
  end

  it 'reuses the memoized frozen identifier set in O(1) for the same cached entries snapshot' do
    Dir.mktmpdir('woods-membership-reuse-') do |root|
      write_flat_index(root, identifiers: %w[Alpha], active: %w[Alpha])
      reader = described_class.new(root)

      expect(reader.find_unit('Alpha', type: 'model')).to include('identifier' => 'Alpha')
      entries = reader.with_pinned_generation { reader.send(:published_unit_entries, 'models') }
      first_set = reader.with_pinned_generation { reader.send(:index_identifier_set, 'models', entries) }

      expect(first_set).to be_frozen
      expect(first_set).to eq(Set['Alpha'])

      expect(entries).not_to receive(:each)
      expect(entries).not_to receive(:==)
      expect(entries).not_to receive(:hash)

      second_set = reader.with_pinned_generation { reader.send(:index_identifier_set, 'models', entries) }
      expect(second_set).to equal(first_set)
      expect(reader.find_unit('Alpha', type: 'model')).to include('identifier' => 'Alpha')
    end
  end

  it 'rejects invalid or duplicate identifiers in a different snapshot even after caching a valid set' do
    Dir.mktmpdir('woods-membership-invalid-') do |root|
      models = write_flat_index(root, identifiers: %w[Alpha], active: %w[Alpha])
      reader = described_class.new(root)

      expect(reader.find_unit('Alpha', type: 'model')).to include('identifier' => 'Alpha')

      duplicate_entries = [
        { 'identifier' => 'Alpha', 'type' => 'model' },
        { 'identifier' => 'Alpha', 'type' => 'model' }
      ]
      invalid_entries = [{ 'identifier' => '', 'type' => 'model' }]

      expect { reader.send(:index_identifier_set, 'models', duplicate_entries) }
        .to raise_error(IOError, /invalid or duplicate unit identifier/)
      expect { reader.send(:index_identifier_set, 'models', invalid_entries) }
        .to raise_error(IOError, /invalid or duplicate unit identifier/)

      expect(reader.find_unit('Alpha', type: 'model')).to include('identifier' => 'Alpha')

      File.write(File.join(root, 'manifest.json'), JSON.generate('counts' => { 'models' => 2 }))
      write_index_entries(models, duplicate_entries)
      reader.reload!

      expect { reader.find_unit('Alpha', type: 'model') }
        .to raise_error(IOError, /invalid or duplicate unit identifier/)
    end
  end
end
