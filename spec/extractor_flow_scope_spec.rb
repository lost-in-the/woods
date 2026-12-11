# frozen_string_literal: true

require 'spec_helper'
require 'pathname'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'woods'
require 'woods/extractor'

# Which controllers an incremental run reassembles flows for.
#
# `FlowAssembler` expands a controller to `FlowPrecomputer::DEFAULT_MAX_DEPTH`,
# so a controller further than that from everything the run changed cannot
# have a different flow document. It still loses `metadata[:flow_paths]` when
# it is re-extracted, so it carries its annotation forward from the previous
# generation's index instead of paying for the assembly.
RSpec.describe Woods::Extractor, 'incremental flow scope' do
  let(:tmpdir) { Dir.mktmpdir('woods_flow_scope') }
  let(:rails_root) { Pathname.new(tmpdir) }
  let(:logger) do
    instance_double(Logger, info: nil, warn: nil, error: nil, debug: nil)
  end

  let(:extractor) { described_class.new(output_dir: File.join(tmpdir, 'output')) }
  let(:precomputer) { instance_double(Woods::FlowPrecomputer, failures: {}) }
  let(:recompute_calls) { [] }
  # The previous generation's flow inverse (flows/by_unit.json), its flow
  # documents' steps, and controllers it holds that this run never touches.
  let(:by_unit) { nil }
  let(:flow_steps) { {} }
  let(:untouched_controllers) { [] }
  let(:blast_radius_depth) { nil }

  # ModelLeaf is the file that changes. NearController reaches it in two
  # hops, FarController in five.
  let(:chain) do
    [
      %w[ServiceA ModelLeaf],
      %w[ServiceB ServiceA],
      %w[ServiceC ServiceB],
      %w[ServiceD ServiceC],
      %w[NearController ServiceA],
      %w[FarController ServiceD]
    ]
  end

  before do
    stub_const('Rails', double('Rails'))
    allow(Rails).to receive(:root).and_return(rails_root)
    allow(Rails).to receive(:logger).and_return(logger)
    allow(Rails).to receive(:version).and_return('8.0.0')
    @original_config = Woods.configuration
    Woods.configuration = Woods::Configuration.new
    Woods.configuration.precompute_flows = true
    # The examples below describe the unbounded radius, where every
    # controller reaching the change is re-extracted; the structural
    # context at the end overrides it.
    Woods.configuration.incremental_blast_radius_depth = blast_radius_depth

    register_graph
    stub_precomputer
    stub_incremental_run
  end

  after do
    Woods.configuration = @original_config
    FileUtils.rm_rf(tmpdir)
  end

  def register_graph
    graph = extractor.dependency_graph
    register_unit(graph, 'ModelLeaf', :model, nil)
    chain.each do |identifier, target|
      type = identifier.end_with?('Controller') ? :controller : :service
      register_unit(graph, identifier, type, target)
    end
  end

  def register_unit(graph, identifier, type, target)
    unit = Woods::ExtractedUnit.new(
      type: type,
      identifier: identifier,
      file_path: rails_root.join("app/#{type}s/#{identifier.downcase}.rb").to_s
    )
    unit.dependencies = target ? [{ type: :service, target: target, via: :code_reference }] : []
    graph.register(unit)
  end

  def stub_precomputer
    allow(precomputer).to receive(:recompute_delta) do |touched_units:, **rest|
      recompute_calls << { recomputed: touched_units.map(&:identifier).sort, rest: rest }
      {}
    end
    allow(Woods::FlowPrecomputer).to receive(:new).and_return(precomputer)
  end

  # The flow refresh is the subject, so it runs for real; everything else
  # around it is stubbed. The payload fixture is written from
  # `reconcile_changed_paths` because that is the first hook that runs after
  # the payload directory exists.
  def stub_incremental_run
    %i[safe_eager_load! prepare_source_reference_baseline finalize_incremental_unit_json regenerate_type_index
       write_dependency_graph write_incremental_graph_analysis patch_flow_annotations
       sweep_orphaned_flow_files write_manifest write_structural_summary
       publish_generation].each do |phase|
      allow(extractor).to receive(phase)
    end
    %i[reconcile_class_based_types enrich_source_references_incremental rerun_whole_app_extractors reannotate_packages
       prune_vanished_units].each do |phase|
      allow(extractor).to receive(phase).and_return(Set.new)
    end
    allow(extractor).to receive(:re_extract_unit) { |unit_id, **| unit_id }
    allow(extractor).to receive(:reconcile_changed_paths) do
      write_payload_fixture
      Set.new(['ModelLeaf'])
    end
  end

  # A previous generation holding both controllers and their flow documents.
  def write_payload_fixture
    payload = extractor.send(:payload_dir)
    controllers = payload.join('controllers')
    flows = payload.join('flows')
    FileUtils.mkdir_p(controllers)
    FileUtils.mkdir_p(flows)

    index = {}
    (%w[NearController FarController] + untouched_controllers).each do |identifier|
      write_controller_payload(controllers, identifier)
      index["#{identifier}#index"] = "flows/#{identifier}_index.json"
      write_flow_document(flows, identifier)
    end
    File.write(flows.join('flow_index.json'), JSON.generate(index))
    File.write(flows.join('by_unit.json'), JSON.generate(by_unit)) if by_unit
  end

  def write_controller_payload(controllers, identifier)
    payload_json = JSON.generate(
      'type' => 'controller',
      'identifier' => identifier,
      'file_path' => "app/controllers/#{identifier.downcase}.rb",
      'metadata' => { 'actions' => ['index'] }
    )
    File.write(controllers.join(extractor.send(:collision_safe_filename, identifier)), payload_json)
  end

  def write_flow_document(flows, identifier)
    steps = flow_steps[identifier]
    document = steps ? JSON.generate('entry_point' => "#{identifier}#index", 'steps' => steps) : '{}'
    File.write(flows.join("#{identifier}_index.json"), document)
  end

  def run
    extractor.extract_changed(['app/models/modelleaf.rb'])
    recompute_calls.first
  end

  it 'reassembles the controller inside the flow assembly radius' do
    expect(run[:recomputed]).to eq(['NearController'])
  end

  it 'carries the controller outside the radius forward instead' do
    expect(run[:rest][:carried_identifiers]).to eq(['FarController'])
  end

  # The flow assembler can step into a unit the graph holds no edge to (a lib
  # class instantiated inside an action). The graph radius then misses the
  # controller and its flow kept the old step lines (#945). When the previous
  # flow inverse is present, it names the exact stepping controllers so
  # graph-adjacent controllers that never step into the changed unit are
  # carried forward instead of reassembled (WDS-238).
  context 'when a controller outside the radius has a flow that steps into the changed unit' do
    let(:by_unit) { { 'ModelLeaf' => { 'model' => ['FarController#index'] } } }

    it 'reassembles only the stepping controller and carries non-stepping ones forward' do
      result = run
      expect(result[:recomputed]).to eq(['FarController'])
      expect(result[:rest][:carried_identifiers]).to eq(['NearController'])
    end
  end

  context 'when a controller the run did not re-extract steps into the changed unit' do
    let(:untouched_controllers) { ['DetachedController'] }
    let(:by_unit) { { 'ModelLeaf' => { 'model' => ['DetachedController#index'] } } }

    it 'reassembles it without reassembling non-stepping controllers' do
      result = run
      expect(result[:recomputed]).to eq(['DetachedController'])
      expect(result[:rest][:carried_identifiers].sort).to eq(%w[FarController NearController])
    end
  end

  context 'when the previous generation has no flow inverse' do
    let(:flow_steps) do
      { 'FarController' => [{ 'unit' => 'FarController#index', 'type' => 'controller' },
                            { 'unit' => 'ModelLeaf', 'type' => 'model' }] }
    end

    it 'reads the steps from the flow documents' do
      expect(run[:recomputed]).to eq(%w[FarController NearController])
    end
  end

  context 'when the flow inverse names an unrelated unit only' do
    let(:by_unit) { { 'ServiceD' => { 'service' => ['FarController#index'] } } }

    it 'carries controllers that do not step into the changed unit forward' do
      result = run
      expect(result[:recomputed]).to eq([])
      expect(result[:rest][:carried_identifiers].sort).to eq(%w[FarController NearController])
    end
  end

  context 'when the flow inverse is present under a structural blast radius' do
    let(:blast_radius_depth) { :structural }
    let(:by_unit) { { 'ServiceA' => { 'service' => ['NearController#index'] } } }

    it 'skips reassembling a graph-adjacent controller that does not step into the changed unit' do
      result = run
      expect(result).to be_nil
    end
  end

  context 'when a unit is added to the dependency graph during the run' do
    let(:by_unit) { {} }
    let(:flow_steps) do
      {
        'FarController' => [
          {
            'unit' => 'FarController#index',
            'type' => 'controller',
            'operations' => [{ 'type' => 'call', 'target' => '::NewHelper.run' }]
          }
        ]
      }
    end

    before do
      allow(extractor).to receive(:reconcile_changed_paths) do
        write_payload_fixture
        register_unit(extractor.dependency_graph, 'Billing::NewHelper', :service, nil)
        Set.new(['ModelLeaf'])
      end
    end

    it 'reassembles a controller whose previous flow calls the added unit by short name' do
      result = run
      expect(result[:recomputed]).to eq(['FarController'])
      expect(result[:rest][:carried_identifiers]).to eq(['NearController'])
    end
  end

  context 'when a structural or action-source holder of a controller changes' do
    let(:by_unit) { {} }

    def write_controller_payload(controllers, identifier)
      metadata = { 'actions' => ['index'] }
      if identifier == 'NearController'
        metadata['action_sources'] = {
          'index' => { 'defined_in' => 'ModelLeaf', 'file_path' => 'app/models/modelleaf.rb', 'line' => 2 }
        }
      end
      payload_json = JSON.generate(
        'type' => 'controller',
        'identifier' => identifier,
        'file_path' => "app/controllers/#{identifier.downcase}.rb",
        'metadata' => metadata
      )
      File.write(controllers.join(extractor.send(:collision_safe_filename, identifier)), payload_json)
    end

    it 'reassembles the controller even when by_unit.json does not list the holder' do
      result = run
      expect(result[:recomputed]).to eq(['NearController'])
      expect(result[:rest][:carried_identifiers]).to eq(['FarController'])
    end
  end

  # A bounded radius re-extracts only what reaches the change through
  # structural edges or one other hop, so NearController (two code
  # references away) is not re-extracted. Its flow document still expands
  # into ModelLeaf, so a full run would reassemble it: the flow refresh takes
  # every previously published controller inside the flow assembly radius,
  # not only the re-extracted ones (#961).
  context 'with a structural blast radius' do
    let(:blast_radius_depth) { :structural }

    it 'reassembles a controller inside the flow assembly radius the run did not re-extract' do
      expect(run[:recomputed]).to eq(['NearController'])
    end

    it 'leaves a controller outside both radii alone' do
      expect(run[:rest][:carried_identifiers]).to eq([])
    end
  end

  # The flow line counts every published flow the run keeps, not only the
  # re-extracted controllers it carries forward, so a bounded radius and
  # the unbounded one report the same kept count for the same output (#966).
  context 'when a controller the run never touches keeps its flow' do
    let(:untouched_controllers) { ['DetachedController'] }

    %i[unbounded structural].each do |radius|
      it "logs it as kept under the #{radius} radius" do
        Woods.configuration.incremental_blast_radius_depth = (radius == :structural ? :structural : nil)
        run

        expect(logger).to have_received(:info)
          .with('[Woods] Refreshing flows for 1 controller(s), 2 kept, 0 removed...')
      end
    end
  end

  # #994: the unchanged check now retains a controller without comparing its
  # flow annotation. It records the controller instead, and the refresh takes
  # it like a re-extracted one, so the flow decision does not depend on the
  # controller being rewritten.
  context 'when the unchanged check retained the controllers' do
    before do
      allow(extractor).to receive(:re_extract_unit) do |unit_id, **|
        next unit_id unless unit_id.end_with?('Controller')

        extractor.instance_variable_get(:@flow_retained_controllers).add(unit_id)
        nil
      end
    end

    it 'reassembles the retained controller inside the radius and carries the one outside' do
      result = run
      expect(result[:recomputed]).to eq(['NearController'])
      expect(result[:rest][:carried_identifiers]).to eq(['FarController'])
    end

    it 'reassembles every retained controller when the run drops its flow scope' do
      allow(extractor).to receive(:rerun_whole_app_extractors) do
        extractor.instance_variable_set(:@flow_scope, nil)
        Set.new
      end

      expect(run[:recomputed]).to eq(%w[FarController NearController])
    end

    it 'reports a retained controller as touched only when its annotation is rewritten' do
      allow(extractor).to receive(:patch_flow_annotations).and_return(Set['FarController'])

      touched = extractor.extract_changed(['app/models/modelleaf.rb'])

      expect(touched).to include('FarController')
      expect(touched).not_to include('NearController')
    end
  end
end
