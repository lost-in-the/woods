# frozen_string_literal: true

require 'spec_helper'
require 'woods/extractor'

RSpec.describe 'incremental runtime inputs' do
  include_context 'isolated Woods runtime'

  around do |example|
    Dir.mktmpdir('woods-runtime-inputs') do |root|
      @root = Pathname.new(root)
      example.run
    end
  end

  before do
    stub_const('Rails', double('Rails', root: @root, logger: double('Logger').as_null_object))
  end

  let(:extractor) { Woods::Extractor.new(output_dir: @root.join('index')) }

  describe 'hybrid runtime refresh selection' do
    it 'refreshes hybrid and component families after changing a path outside app/' do
      changes = Woods::ChangeSet.new(paths: ['lib/runtime_settings.rb'], root: @root)
      expect(extractor.send(:hybrid_discovery_keys, changes, []))
        .to eq(Set[:jobs, :serializers, :components, :view_components])
    end

    it 'refreshes hybrid and component families for an unreadable app/ constant edit' do
      FileUtils.mkdir_p(@root.join('app/models'))
      File.write(@root.join('app/models/queue_settings.rb'), "Object.const_set(:QUEUE, 'critical')\n")
      changes = Woods::ChangeSet.new(paths: ['app/models/queue_settings.rb'], root: @root)
      expect(extractor.send(:hybrid_discovery_keys, changes, []))
        .to eq(Set[:jobs, :serializers, :components, :view_components])
    end

    it 'refreshes only the hybrid families after an app/ edit that touches no constant a render resolves' do
      FileUtils.mkdir_p(@root.join('app/models'))
      File.write(@root.join('app/models/queue_settings.rb'), "class QueueSettings\n  QUEUE = 'critical'\nend\n")
      changes = Woods::ChangeSet.new(paths: ['app/models/queue_settings.rb'], root: @root)
      expect(extractor.send(:hybrid_discovery_keys, changes, [])).to eq(Set[:jobs, :serializers])
    end

    it 'skips wholesale :jobs when the live jobs runtime digest matches the baseline (WDS-9)' do
      FileUtils.mkdir_p(@root.join('app/models'))
      File.write(@root.join('app/models/user.rb'), "class User\n  def greeting = 'hi'\nend\n")
      changes = Woods::ChangeSet.new(paths: ['app/models/user.rb'], root: @root)
      job_extractor = instance_double(Woods::Extractors::JobExtractor, runtime_facts_digest: 'digest-v1')
      extractor.instance_variable_set(:@incremental_extractors, { jobs: job_extractor })
      extractor.instance_variable_set(:@baseline_jobs_runtime_digest, 'digest-v1')
      extractor.instance_variable_set(:@eager_load_complete, true)

      expect(extractor.send(:hybrid_discovery_keys, changes, [])).to eq(Set[:serializers])
    end

    it 'keeps wholesale :jobs when the live jobs runtime digest changed (WDS-9)' do
      FileUtils.mkdir_p(@root.join('app/models'))
      File.write(@root.join('app/models/queue_settings.rb'), "class QueueSettings\n  QUEUE = 'urgent'\nend\n")
      changes = Woods::ChangeSet.new(paths: ['app/models/queue_settings.rb'], root: @root)
      job_extractor = instance_double(Woods::Extractors::JobExtractor, runtime_facts_digest: 'digest-v2')
      extractor.instance_variable_set(:@incremental_extractors, { jobs: job_extractor })
      extractor.instance_variable_set(:@baseline_jobs_runtime_digest, 'digest-v1')
      extractor.instance_variable_set(:@eager_load_complete, true)

      expect(extractor.send(:hybrid_discovery_keys, changes, [])).to eq(Set[:jobs, :serializers])
    end

    it 'keeps wholesale :jobs after incomplete eager loading even when digests match (WDS-9)' do
      FileUtils.mkdir_p(@root.join('app/models'))
      File.write(@root.join('app/models/user.rb'), "class User\nend\n")
      changes = Woods::ChangeSet.new(paths: ['app/models/user.rb'], root: @root)
      job_extractor = instance_double(Woods::Extractors::JobExtractor, runtime_facts_digest: 'digest-v1')
      extractor.instance_variable_set(:@incremental_extractors, { jobs: job_extractor })
      extractor.instance_variable_set(:@baseline_jobs_runtime_digest, 'digest-v1')
      extractor.instance_variable_set(:@eager_load_complete, false)

      expect(extractor.send(:hybrid_discovery_keys, changes, [])).to eq(Set[:jobs, :serializers])
    end

    it 'keeps wholesale :jobs when a job file or job unit is affected even if runtime facts match (WDS-9)' do
      allow(extractor).to receive(:jobs_runtime_unchanged?).and_return(true)

      job_path_changes = Woods::ChangeSet.new(paths: ['app/jobs/report_digest_job.rb'], root: @root)
      expect(extractor.send(:hybrid_discovery_keys, job_path_changes, [])).to eq(Set[:jobs, :serializers])

      other_changes = Woods::ChangeSet.new(paths: ['app/models/order.rb'], root: @root)
      job = Woods::ExtractedUnit.new(
        type: :job, identifier: 'OrderSyncJob', file_path: 'packs/orders/app/jobs/order_sync_job.rb'
      )
      extractor.dependency_graph.register(job)
      expect(extractor.send(:hybrid_discovery_keys, other_changes, ['OrderSyncJob'])).to eq(Set[:jobs, :serializers])
    end

    %w[
      app/components/shelf_component.html.erb
      app/components/shelf_component/shelf_component.html.haml
      app/components/shelf_component.html.slim
    ].each do |path|
      it "refreshes view components after changing the sidecar template #{path}" do
        FileUtils.mkdir_p(@root.join('app/components'))
        File.write(@root.join('app/components/shelf_component.rb'), "class ShelfComponent\nend\n")
        changes = Woods::ChangeSet.new(paths: [path], root: @root)

        expect(extractor.send(:hybrid_discovery_keys, changes, [])).to eq(Set[:view_components])
      end
    end

    %w[config/locales/en.yml app/views/posts/index.html.erb config/queue.yml].each do |path|
      it "keeps #{path} scoped to hybrid units already in its blast radius" do
        changes = Woods::ChangeSet.new(paths: [path], root: @root)
        job = Woods::ExtractedUnit.new(type: :job, identifier: 'NestedJob', file_path: 'app/models/container.rb')
        extractor.dependency_graph.register(job)
        expect(extractor.send(:hybrid_discovery_keys, changes, [])).to be_empty
        expect(extractor.send(:hybrid_discovery_keys, changes, ['NestedJob'])).to eq(Set[:jobs])
      end
    end
  end

  %w[db/schema.rb db/structure.sql config/application.rb config/initializers/runtime.rb].each do |path|
    it "refuses #{path} before preparing an incremental payload in an unverified runtime" do
      expect(extractor).not_to receive(:prepare_incremental_run)
      expect { extractor.extract_changed([@root.join(path).to_s, 'app/models/post.rb']) }
        .to raise_error(Woods::ExtractionError, /fresh.*woods:extract/)
    end
  end

  it 'refreshes BehavioralProfile through resolved configuration rather than the nominal source filename' do
    require 'woods/extractors/configuration_extractor'
    profiler = instance_double(Woods::Extractors::BehavioralProfile)
    profile = Woods::ExtractedUnit.new(type: :configuration, identifier: 'BehavioralProfile', file_path: nil)
    allow(Woods::Extractors::BehavioralProfile).to receive(:new).and_return(profiler)
    expect(profiler).to receive(:extract).and_return(profile)
    path = @root.join('config/application.rb')
    path.dirname.mkpath
    path.write('# resolved configuration lives in Rails.application.config')

    consumer = Woods::Extractors::ConfigurationExtractor.new
    result = extractor.send(:re_extracted_units, consumer, :configuration, 'BehavioralProfile', path.to_s,
                            :configurations)
    expect(Array(result).map(&:identifier)).to eq(['BehavioralProfile'])
  end

  it 're-extracts a pack job outside app/jobs via extract_job_class to match extract_all' do
    pack_job_path = @root.join('packs/billing/app/jobs/billing/charge_job.rb')
    pack_job_path.dirname.mkpath
    pack_job_path.write("module Billing\n  class ChargeJob\n    def perform; end\n  end\nend\n")
    job_class = Class.new
    stub_const('Billing::ChargeJob', job_class)
    class_unit = Woods::ExtractedUnit.new(type: :job, identifier: 'Billing::ChargeJob', file_path: pack_job_path.to_s)
    consumer = instance_double(Woods::Extractors::JobExtractor, discoverable_classes: [job_class])
    expect(consumer).not_to receive(:extract_job_file)
    expect(consumer).to receive(:extract_job_class).with(job_class).and_return(class_unit)

    result = extractor.send(:re_extracted_units, consumer, :job, 'Billing::ChargeJob', pack_job_path.to_s, :jobs)
    expect(result).to eq(class_unit)
  end

  %i[jobs serializers].each do |key|
    it "refuses ownership transfer for #{key} after incomplete eager loading" do
      type = key == :jobs ? :job : :serializer
      first = @root.join('first.rb')
      second = @root.join('second.rb')
      [first, second].each { |path| path.write('# source remains present') }
      old = Woods::ExtractedUnit.new(type: type, identifier: 'Outer::Nested', file_path: first.to_s)
      fresh = Woods::ExtractedUnit.new(type: type, identifier: 'Outer::Nested', file_path: second.to_s)
      extractor.dependency_graph.register(old)
      extractor.instance_variable_set(:@eager_load_complete, false)
      extractor.instance_variable_set(:@incremental_extractors, { key => double('Consumer', extract_all: [fresh]) })

      expect { extractor.send(:replace_type_wholesale, key, Set.new) }
        .to raise_error(Woods::ExtractionError, /same-type identifier collision/)
      expect(extractor.dependency_graph.node('Outer::Nested', type: type)[:file_path]).to eq(first.to_s)
    end

    it "does not remove #{key} missing from an incomplete runtime inventory" do
      type = key == :jobs ? :job : :serializer
      old = Woods::ExtractedUnit.new(type: type, identifier: 'Outer::Nested', file_path: 'app/models/outer.rb')
      extractor.dependency_graph.register(old)
      extractor.instance_variable_set(:@eager_load_complete, false)
      extractor.instance_variable_set(:@incremental_extractors, { key => double('Consumer', extract_all: []) })

      expect(extractor.send(:replace_type_wholesale, key, Set.new)).to be_empty
      expect(extractor.dependency_graph.node('Outer::Nested', type: type)).not_to be_nil
    end

    it "refuses partial #{key} output without replacing the old units" do
      type = key == :jobs ? :job : :serializer
      old = Woods::ExtractedUnit.new(type: type, identifier: 'Outer::Nested', file_path: 'app/models/outer.rb')
      consumer = double('PartialConsumer')
      allow(consumer).to receive(:extract_all) do
        Woods::SourceInputs::ConsumerErrors.record(consumer)
        []
      end
      extractor.dependency_graph.register(old)
      extractor.instance_variable_set(:@eager_load_complete, true)
      extractor.instance_variable_set(:@incremental_extractors, { key => consumer })
      expect(extractor.send(:replace_type_wholesale, key, Set.new)).to be_empty
      expect(extractor.dependency_graph.node('Outer::Nested', type: type)).not_to be_nil
      expect { extractor.send(:raise_on_handled_extraction_failure!) }.to raise_error(Woods::ExtractionError, /#{key}/)
    end
  end
end
