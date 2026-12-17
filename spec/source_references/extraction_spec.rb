# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'
require 'woods/extractor'
require 'woods/source_references/cache'

RSpec.describe 'Source-reference extraction integration' do
  around do |example|
    Dir.mktmpdir('woods-reference-extraction') do |root|
      @root = root
      @output = File.join(root, 'index')
      example.run
    end
  end

  before do
    stub_const('Rails', double('Rails', root: Pathname.new(@root), logger: double('Logger').as_null_object))
    stub_const('RefIntegrationCaller', Class.new)
    stub_const('RefIntegrationTarget', Class.new)
    write_source('caller', 'class RefIntegrationCaller; def call; RefIntegrationTarget.new; end; end')
    write_source('target', 'class RefIntegrationTarget; end')
    allow(Woods::SourceInputs::Handoff).to receive(:read).and_return(nil)
  end

  def write_source(name, source)
    path = File.join(@root, "app/models/#{name}.rb")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, source)
    path
  end

  def unit(identifier, name, proven: false)
    unit = Woods::ExtractedUnit.new(type: :poro, identifier: identifier,
                                    file_path: File.join(@root, "app/models/#{name}.rb"))
    unit.source_code = proven ? File.binread(unit.file_path) : '# formatted summary is not original source'
    unit.metadata = { git: { commit_count: 7, change_frequency: 'active' }, custom: ['keep'] }
    unit.chunks = [{ id: 'kept-chunk', content: 'keep' }]
    unit
  end

  # rubocop:disable Metrics/AbcSize, Metrics/MethodLength -- complete synthetic publication fixture
  def full(target: true, oversized: false, proven: false, existing_edge: false)
    extractor = Woods::Extractor.new(output_dir: @output)
    extractor.send(:begin_source_inputs, 'full')
    extractor.send(:begin_payload!)
    units = [unit('RefIntegrationCaller', 'caller', proven: proven)]
    units.first.dependencies = [expected_edge.merge('through' => 'call')] if existing_edge
    units << unit('RefIntegrationTarget', 'target') if target
    yield units if block_given?
    extractor.instance_variable_set(:@results, { poros: units })
    extractor.send(:enrich_source_references_full)
    graph = Woods::DependencyGraph.new
    units.each { |value| graph.register(value) }
    extractor.instance_variable_set(:@dependency_graph, graph)
    extractor.send(:resolve_dependents)
    extractor.send(:normalize_file_paths)
    extractor.send(:project_source_references_full)
    units.each { |value| extractor.send(:write_unit_file, unit_path(extractor, value.identifier), value) }
    extractor.send(:write_dependency_graph)
    extractor.instance_variable_get(:@source_inputs).consume_extractor(:poros, units)
    extractor.instance_variable_set(:@eager_load_complete, true)
    pad_manifest(extractor) if oversized
    extractor.send(:publish_generation, 'full')
    extractor.raise_on_publication_failure!
    extractor
  end

  # rubocop:enable Metrics/AbcSize, Metrics/MethodLength

  def pad_manifest(extractor)
    session = extractor.instance_variable_get(:@source_inputs)
    session.instance_variable_get(:@snapshot)['metrics']['padding'] = 'x' * 6000
  end

  def incremental
    extractor = Woods::Extractor.new(output_dir: @output)
    allow(extractor).to receive(:safe_eager_load!)
    extractor.send(:prepare_incremental_run)
    extractor
  end

  def unit_path(extractor, identifier)
    extractor.payload_dir.join('poros', extractor.send(:collision_safe_filename, identifier))
  end

  def read_unit(extractor, identifier)
    JSON.parse(File.read(unit_path(extractor, identifier)))
  end

  def expected_edge
    { 'type' => 'poro', 'target' => 'RefIntegrationTarget', 'via' => 'code_reference' }
  end

  it 'uses original full-extraction source and publishes matching forward/reverse graph edges with its cache' do
    extractor = full
    data = read_unit(extractor, 'RefIntegrationCaller')
    expect(data['dependencies']).to eq([expected_edge])
    expect(extractor.dependency_graph.dependents_of('RefIntegrationTarget')).to eq(['RefIntegrationCaller'])
    cache = Woods::SourceReferences::Cache.read(extractor.payload_dir.join(Woods::SourceReferences::Cache::FILE_NAME))
    owner = cache['owners'].find { |record| record['identifier'] == 'RefIntegrationCaller' }
    expect(owner).to include('added' => [expected_edge])
    expect(extractor.dependency_graph.to_h[:reverse_via]['RefIntegrationTarget']).to include(
      source: 'RefIntegrationCaller', source_type: :poro, via: :code_reference
    )
  end

  it 'publishes registry candidates in both graph directions and reconciles a previously absent target' do
    write_source('caller', <<~RUBY)
      class RefIntegrationCaller
        ITEMS = %i[ref_integration_target absent string]
        def self.handlers
          ITEMS.map { |item| Object.const_get(item.to_s.camelize) }
        end
      end
    RUBY
    previous = full(target: false)
    caller = 'RefIntegrationCaller'
    target = 'RefIntegrationTarget'
    expect(read_unit(previous, caller).dig('metadata', 'dynamic_dispatch')).to eq('roles' => ['registry'])
    expect(read_unit(previous, caller)['dependencies']).to be_empty

    extractor = incremental
    allow(extractor).to receive(:annotate_package)
    allow(extractor).to receive(:source_consumer_failed?).and_return(false)
    affected = Set.new
    extractor.send(:register_and_write, :poros, [unit(target, 'target')], affected)
    extractor.send(:enrich_source_references_incremental, affected)
    clean = full
    [extractor, clean].each do |writer|
      expect(read_unit(writer, caller)['dependencies']).to eq([expected_edge.merge('via' => 'constant_registry')])
      expect(writer.dependency_graph.dependencies_of(caller, via: :constant_registry)).to eq([target])
      expect(writer.dependency_graph.dependents_of(target, via: :constant_registry)).to eq([caller])
    end
  end

  def expected_span
    { 'line' => 1, 'file_line' => 1, 'column' => 38, 'length' => 20, 'target' => 'RefIntegrationTarget',
      'target_type' => 'poro', 'kind' => 'constant', 'confidence' => 'verified', 'method' => 'new' }
  end

  describe 'the record a unit enters the reference pass as' do
    let(:extractor) { Woods::Extractor.new(output_dir: @output) }
    let(:record_unit) do
      unit('RefIntegrationCaller', 'caller').tap do |value|
        value.metadata.merge!(callbacks: [{ type: :before_save, filter: :stamp }], scopes: [{ name: :recent }],
                              associations: [{ name: :target, class_name: 'RefIntegrationTarget' }],
                              filters: [], source_line_map: [[2, 1, 3]], source_contributors_version: 1)
      end
    end

    def record_of(value)
      extractor.send(:reference_record, value)
    end

    it 'carries, in JSON form, only the metadata the pass reads' do
      expect(record_of(record_unit)['metadata']).to eq(
        'callbacks' => [{ 'type' => 'before_save', 'filter' => 'stamp' }], 'scopes' => [{ 'name' => 'recent' }],
        'associations' => [{ 'name' => 'target', 'class_name' => 'RefIntegrationTarget' }], 'filters' => [],
        'source_line_map' => [[2, 1, 3]], 'source_contributors_version' => 1
      )
    end

    it 'is not changed by a later mutation of the unit' do
      record = record_of(record_unit)
      before = JSON.generate(record)

      record_unit.metadata[:callbacks].first[:filter] = :other
      record_unit.metadata[:scopes] << { name: :late }
      record_unit.dependencies << expected_edge

      expect(JSON.generate(record)).to eq(before)
    end
  end

  it 'projects full references after source mapping and keeps unproven summaries empty' do
    proven = full(proven: true)
    expect(read_unit(proven, 'RefIntegrationCaller').dig('metadata', 'references')).to eq([expected_span])
    summary = full
    expect(read_unit(summary, 'RefIntegrationCaller').dig('metadata', 'references')).to eq([])
  end

  it 'rewrites only reference metadata for an existing scanner edge on target arrival and deletion' do
    previous = full(target: false, proven: true, existing_edge: true)
    before = read_unit(previous, 'RefIntegrationCaller')
    original_bytes = File.binread(unit_path(previous, 'RefIntegrationCaller'))
    extractor = incremental
    allow(extractor).to receive(:annotate_package)
    allow(extractor).to receive(:source_consumer_failed?).and_return(false)
    affected = Set.new
    extractor.send(:register_and_write, :poros, [unit('RefIntegrationTarget', 'target', proven: true)], affected)
    touched = extractor.send(:enrich_source_references_incremental, affected)
    after = read_unit(extractor, 'RefIntegrationCaller')
    expect(touched).to include('RefIntegrationCaller')
    expect(after.dig('metadata', 'references')).to eq([expected_span])
    expect(after.except('metadata')).to eq(before.except('metadata'))
    expect(after['metadata'].except('references')).to eq(before['metadata'].except('references'))
    expect(File.binread(unit_path(previous, 'RefIntegrationCaller'))).to eq(original_bytes)
    extractor.send(:publish_generation, 'incremental')
    extractor.raise_on_publication_failure!

    File.unlink(File.join(@root, 'app/models/target.rb'))
    deletion = incremental
    deletion.send(:remove_unit, 'RefIntegrationTarget', Set.new, type: :poro)
    deletion.send(:enrich_source_references_incremental, Set.new)
    expect(read_unit(deletion, 'RefIntegrationCaller')).to eq(before)
  end

  it 'does not rewrite generated typed units outside the source-reference input boundary' do
    previous = full do |units|
      generated = Woods::ExtractedUnit.new(type: :poro, identifier: 'RefGenerated', file_path: 'config/generated.rb')
      generated.source_code = '# generated'
      units << generated
    end
    bytes = File.binread(unit_path(previous, 'RefGenerated'))
    extractor = incremental
    expect(extractor.send(:enrich_source_references_incremental, Set.new)).to be_empty
    expect(File.binread(unit_path(extractor, 'RefGenerated'))).to eq(bytes)
  end

  it 'replaces verified reference metadata with an ambiguous span when a target becomes type-ambiguous' do
    previous = full(proven: true, existing_edge: true)
    before = read_unit(previous, 'RefIntegrationCaller')
    extractor = incremental
    allow(extractor).to receive(:annotate_package)
    allow(extractor).to receive(:source_consumer_failed?).and_return(false)
    target = unit('RefIntegrationTarget', 'target', proven: true)
    target.type = :model
    affected = Set.new
    extractor.send(:register_and_write, :models, [target], affected)
    expect(extractor.send(:enrich_source_references_incremental, affected)).to include('RefIntegrationCaller')
    after = read_unit(extractor, 'RefIntegrationCaller')
    expect(after.dig('metadata', 'references').map { |span| span.values_at('confidence', 'candidates') })
      .to eq([['ambiguous', [{ 'target' => 'RefIntegrationTarget', 'target_type' => 'model' },
                             { 'target' => 'RefIntegrationTarget', 'target_type' => 'poro' }]]])
    expect(after.except('metadata')).to eq(before.except('metadata'))
    expect(after['metadata'].except('references')).to eq(before['metadata'].except('references'))
    expect(read_unit(previous, 'RefIntegrationCaller')).to eq(before)
  end

  it 'preserves a proven caller byte for byte and keeps its timestamp on a no-op run' do
    previous = full(proven: true)
    bytes = File.binread(unit_path(previous, 'RefIntegrationCaller'))
    extractor = incremental
    expect(extractor.send(:enrich_source_references_incremental, Set.new)).to be_empty
    expect(File.binread(unit_path(extractor, 'RefIntegrationCaller'))).to eq(bytes)
  end

  it 'keeps repeated incrementals usable with hash-bound overflow provenance and retained source references' do
    stub_const('Woods::SourceInputs::Manifest::MAX_BYTES', 4000)
    previous = full(oversized: true)
    evidence_path = previous.payload_dir.join('source_inputs.json')
    evidence = JSON.parse(File.read(evidence_path))
    expect(evidence).to include('state' => 'unavailable', 'scopes' => {})
    expect(evidence['reference_cache_sha256']).to match(/\A[0-9a-f]{64}\z/)

    2.times do
      extractor = incremental
      expect(extractor.send(:enrich_source_references_incremental, Set.new)).to be_empty
      expect(read_unit(extractor, 'RefIntegrationCaller')['dependencies']).to eq([expected_edge])
      extractor.send(:publish_generation, 'incremental')
      expect { extractor.raise_on_publication_failure! }.not_to raise_error
      expect(JSON.parse(File.read(extractor.payload_dir.join('source_inputs.json')))['state']).to eq('unavailable')
    end
  end

  %w[missing corrupt hash_mismatch owner_mismatch source_changed].each do |failure|
    it "refuses retained reference reuse for an unavailable baseline with #{failure}" do
      stub_const('Woods::SourceInputs::Manifest::MAX_BYTES', 4000)
      previous = full(oversized: true)
      token = Woods::Generation.new(output_dir: @output).current.token
      path = previous.payload_dir.join(Woods::SourceReferences::Cache::FILE_NAME)
      cache = Woods::SourceReferences::Cache.read(path)
      case failure
      when 'missing' then File.unlink(path)
      when 'corrupt' then File.write(path, 'not json')
      when 'hash_mismatch'
        cache['files'].values.first['analysis']['references'] = []
        Woods::SourceReferences::Cache.write(path, cache)
      when 'owner_mismatch'
        cache['owners'].first['identifier'] = 'DifferentOwner'
        Woods::SourceReferences::Cache.write(path, cache)
        evidence_path = previous.payload_dir.join('source_inputs.json')
        evidence = JSON.parse(File.read(evidence_path))
        evidence['reference_cache_sha256'] = Digest::SHA256.hexdigest(JSON.generate(cache))
        File.write(evidence_path, JSON.generate(evidence))
      when 'source_changed' then write_source('caller', 'class RefIntegrationCaller; end')
      end

      expect { incremental.send(:enrich_source_references_incremental, Set.new) }
        .to raise_error(Woods::SourceReferences::RebuildRequired)
      expect(Woods::Generation.new(output_dir: @output).current.token).to eq(token)
    end
  end

  it 'still refuses unstable source when the candidate freshness manifest is oversized' do
    previous = full
    token = Woods::Generation.new(output_dir: @output).current.token
    extractor = incremental
    extractor.send(:enrich_source_references_incremental, Set.new)
    pad_manifest(extractor)
    stub_const('Woods::SourceInputs::Manifest::MAX_BYTES', 4000)
    write_source('caller', 'class RefIntegrationCaller; def changed; end; end')

    expect(extractor.send(:publish_generation, 'incremental')).to be_nil
    expect { extractor.raise_on_publication_failure! }.to raise_error(Woods::ExtractionError, /source.*changed/i)
    expect(Woods::Generation.new(output_dir: @output).current.token).to eq(token)
    expect(read_unit(previous, 'RefIntegrationCaller')['dependencies']).to eq([expected_edge])
  end

  it 'connects an unchanged caller when a target arrives while preserving metadata and git graph facts' do
    previous = full(target: false)
    before = read_unit(previous, 'RefIntegrationCaller')
    extractor = incremental
    graph = extractor.dependency_graph
    attributes = { commit_count: 7, change_frequency: 'active', package: 'payments', database: 'primary',
                   table: 'payments', foreign_key_tables: ['accounts'], enforce_dependencies: true, kind: 'custom' }
    graph.annotate('RefIntegrationCaller', type: :poro, **attributes)
    allow(extractor).to receive(:annotate_package)
    allow(extractor).to receive(:source_consumer_failed?).and_return(false)
    affected = Set.new
    extractor.send(:register_and_write, :poros, [unit('RefIntegrationTarget', 'target')], affected)
    touched = extractor.send(:enrich_source_references_incremental, affected)
    extractor.send(:rewrite_unit_json, 'RefIntegrationTarget', affected, refresh_dependents: true, git_data: nil)
    after = read_unit(extractor, 'RefIntegrationCaller')
    expect(touched).to include('RefIntegrationCaller')
    expect(after.except('dependencies')).to eq(before.except('dependencies'))
    expect(after['dependencies']).to eq([expected_edge])
    expect(graph.node('RefIntegrationCaller', type: :poro)).to include(attributes)
    expect(graph.node('RefIntegrationCaller', type: :poro)[:file_path]).to eq(File.join(@root, 'app/models/caller.rb'))
    expect(extractor.instance_variable_get(:@incremental_written).keys).to eq(['RefIntegrationTarget'])
    expected_dependents = [{ 'type' => 'poro', 'identifier' => 'RefIntegrationCaller', 'via' => 'code_reference' }]
    expect(read_unit(extractor, 'RefIntegrationTarget')['dependents']).to eq(expected_dependents)
    expect(read_unit(previous, 'RefIntegrationCaller')).to eq(before)
  end

  it 'withdraws an edge and reverse entry when its target is deleted' do
    full
    File.unlink(File.join(@root, 'app/models/target.rb'))
    extractor = incremental
    affected = Set.new
    extractor.send(:remove_unit, 'RefIntegrationTarget', affected, type: :poro)
    extractor.send(:enrich_source_references_incremental, affected)
    expect(read_unit(extractor, 'RefIntegrationCaller')['dependencies']).to eq([])
    expect(extractor.dependency_graph.dependents_of('RefIntegrationTarget')).to eq([])
    expect(extractor.dependency_graph.to_h[:reverse_via]).not_to have_key('RefIntegrationTarget')
  end

  describe 'a refused incremental run' do
    def payload_names
      Dir.children(File.join(@output, 'payloads')).sort
    end

    it 'is reported as not ready beforehand, and ready again once the cache is restored' do
      previous = full
      cache_path = previous.payload_dir.join(Woods::SourceReferences::Cache::FILE_NAME)
      good = File.binread(cache_path)
      previous.payload_dir.join('manifest.json').write(JSON.generate('woods_version' => Woods::VERSION))
      expect(Woods::Resilience::IncrementalReadiness.new(index_dir: @output).call).to be_ready

      File.write(cache_path, 'not json')
      token = Woods::Generation.new(output_dir: @output).current.token

      expect(Woods::Resilience::IncrementalReadiness.new(index_dir: @output).call.to_s)
        .to match(/\Aneeds full extraction \(.*source reference cache/)
      expect { incremental }.to raise_error(Woods::SourceReferences::RebuildRequired, /woods:validate/)
      expect(Woods::Generation.new(output_dir: @output).current.token).to eq(token)

      File.binwrite(cache_path, good)
      expect(Woods::Resilience::IncrementalReadiness.new(index_dir: @output).call).to be_ready
    end

    it 'removes the seeded payload when the baseline cache is an older format' do
      previous = full
      active = payload_names
      cache_path = previous.payload_dir.join(Woods::SourceReferences::Cache::FILE_NAME)
      File.write(cache_path, JSON.generate(JSON.parse(File.read(cache_path)).merge('version' => 4)))
      expect { incremental }.to raise_error(Woods::SourceReferences::RebuildRequired)
      expect(payload_names).to eq(active)
      expect(Dir.exist?(previous.payload_dir)).to be(true)
    end

    it 'removes the seeded payload when the caller policy changed since the baseline' do
      previous = full
      active = payload_names
      original = Woods.configuration
      Woods.configuration = Woods::Configuration.new
      Woods.configuration.source_reference_callers = { poro: false }
      extractor = incremental
      expect { extractor.send(:enrich_source_references_incremental, Set.new) }
        .to raise_error(Woods::SourceReferences::RebuildRequired, /source_reference_callers changed/)
      expect(payload_names).to eq(active)
      expect(Dir.exist?(previous.payload_dir)).to be(true)
    ensure
      Woods.configuration = original
    end

    it 'never removes the output root when no payload was opened for the run' do
      FileUtils.mkdir_p(@output)
      File.write(File.join(@output, 'manifest.json'), '{}')
      extractor = Woods::Extractor.new(output_dir: @output)

      expect do
        extractor.send(:discarding_seed_on_refusal) { raise Woods::SourceReferences::RebuildRequired, 'refused' }
      end.to raise_error(Woods::SourceReferences::RebuildRequired)
      expect(File.exist?(File.join(@output, 'manifest.json'))).to be(true)
    end
  end

  it 'requires a full rebuild before mutating old or corrupt source-reference baselines' do
    previous = full
    cache_path = previous.payload_dir.join(Woods::SourceReferences::Cache::FILE_NAME)
    File.unlink(cache_path)
    token = Woods::Generation.new(output_dir: @output).current.token
    expect { incremental }.to raise_error(Woods::SourceReferences::RebuildRequired, /full extraction/)
    expect(Woods::Generation.new(output_dir: @output).current.token).to eq(token)
    File.write(cache_path, '[]')
    expect { incremental }.to raise_error(Woods::SourceReferences::RebuildRequired, /full extraction/)
  end

  it 'applies the configured caller policy and records it in the cache' do
    original = Woods.configuration
    Woods.configuration = Woods::Configuration.new
    Woods.configuration.source_reference_callers = { poro: false }
    extractor = full
    cache = Woods::SourceReferences::Cache.read(extractor.payload_dir.join(Woods::SourceReferences::Cache::FILE_NAME))
    expect(cache.fetch('callers')).not_to have_key('poro')
    expect(cache.fetch('owners')).to all(include('added' => []))
  ensure
    Woods.configuration = original
  end

  it 'allows empty indexes to initialize a reference cache' do
    extractor = Woods::Extractor.new(output_dir: @output)
    extractor.send(:begin_source_inputs, 'incremental')
    extractor.send(:begin_payload!)
    extractor.send(:prepare_source_reference_baseline)
    extractor.send(:enrich_source_references_incremental, Set.new)
    cache = Woods::SourceReferences::Cache.read(extractor.payload_dir.join(Woods::SourceReferences::Cache::FILE_NAME))
    expect(cache).to eq('version' => Woods::SourceReferences::Cache::VERSION,
                        'callers' => Woods::SourceReferences::CallerPolicy.new.to_h, 'files' => {}, 'owners' => [])
  end

  it 'fails a capped final scan even when the listed changed paths are unrelated to references' do
    extractor = full
    manifest = double('Manifest', data: { 'errors' => [
                        { 'reason' => 'source_changed_during_extraction', 'path' => 'config/locales/other.yml' }
                      ] })
    expect { extractor.send(:verify_source_reference_publication!, manifest) }
      .to raise_error(Woods::ExtractionError, /source changed/)
  end

  it 'allows legacy provenance unknown markers without mistaking them for current scan failures' do
    extractor = full
    manifest = double('Manifest', data: { 'errors' => [
                        { 'reason' => 'missing_or_incompatible_source_baseline' }
                      ] })
    expect { extractor.send(:verify_source_reference_publication!, manifest) }.not_to raise_error
  end

  it 'refuses a source change after analysis and preserves the published graph/cache generation' do
    previous = full
    token = Woods::Generation.new(output_dir: @output).current.token
    old_cache = File.binread(previous.payload_dir.join(Woods::SourceReferences::Cache::FILE_NAME))
    extractor = incremental
    extractor.send(:enrich_source_references_incremental, Set.new)
    write_source('caller', 'class RefIntegrationCaller; def changed; end; end')
    expect(extractor.send(:publish_generation, 'incremental')).to be_nil
    expect { extractor.raise_on_publication_failure! }.to raise_error(Woods::ExtractionError, /source.*changed/i)
    expect(Woods::Generation.new(output_dir: @output).current.token).to eq(token)
    expect(File.binread(previous.payload_dir.join(Woods::SourceReferences::Cache::FILE_NAME))).to eq(old_cache)
  end

  it 'skips rewriting source_references.json on an unchanged incremental run while keeping path verification' do
    full
    extractor = incremental
    expect(Woods::SourceReferences::Cache).not_to receive(:write_payload)
    expect(extractor.send(:enrich_source_references_incremental, Set.new)).to be_empty
    expect(extractor.instance_variable_get(:@source_reference_paths)).to include('app/models/caller.rb')
  end

  it 'passes payload_writes_durable? to Cache.write_payload when the cache changes' do
    full(target: false)
    extractor = incremental
    allow(extractor).to receive(:annotate_package)
    allow(extractor).to receive(:source_consumer_failed?).and_return(false)
    affected = Set.new
    extractor.send(:register_and_write, :poros, [unit('RefIntegrationTarget', 'target')], affected)
    expect(Woods::SourceReferences::Cache)
      .to receive(:write_payload)
      .with(extractor.payload_dir.join(Woods::SourceReferences::Cache::FILE_NAME), kind_of(Hash), durable: false)
      .and_call_original
    extractor.send(:enrich_source_references_incremental, affected)
  end

  it 'rewrites a malformed cache file on an empty-reference incremental run instead of skipping' do
    extractor = Woods::Extractor.new(output_dir: @output)
    extractor.send(:begin_source_inputs, 'incremental')
    extractor.send(:begin_payload!)
    cache_path = extractor.payload_dir.join(Woods::SourceReferences::Cache::FILE_NAME)
    File.write(cache_path, 'not valid json')
    extractor.send(:prepare_source_reference_baseline)
    extractor.send(:enrich_source_references_incremental, Set.new)
    expect(Woods::SourceReferences::Cache.read(cache_path))
      .to include('version' => Woods::SourceReferences::Cache::VERSION, 'files' => {}, 'owners' => [])
  end
end
