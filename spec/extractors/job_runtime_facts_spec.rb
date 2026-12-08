# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'woods/extractors/job_extractor'

RSpec.describe Woods::Extractors::JobRuntimeFacts do
  let(:tmpdir) { Dir.mktmpdir('woods_job_runtime_facts') }
  let(:root) { Pathname.new(tmpdir) }
  let(:extractor) { Woods::Extractors::JobExtractor.new }

  before do
    stub_const('Rails', double('Rails', root: root, logger: double('Logger').as_null_object))
    allow(Woods::ModelNameCache).to receive(:model_names).and_return(['User'])
  end

  after do
    FileUtils.rm_rf(tmpdir)
  end

  def build_job_class(name:, queue: 'default', sidekiq_options: nil, rescue_handlers: [], superclass_class: Object)
    klass = Class.new(superclass_class)
    klass.define_singleton_method(:name) { name }
    klass.define_singleton_method(:queue_name) { queue }
    klass.define_singleton_method(:sidekiq_options_hash) { sidekiq_options } if sidekiq_options
    klass.define_singleton_method(:rescue_handlers) { rescue_handlers }
    klass
  end

  it 'produces a stable digest across repeated calls and sidekiq option key ordering' do
    job_a = build_job_class(name: 'OrderJob', sidekiq_options: { 'retry' => 3, 'queue' => 'mailers' })
    job_b = build_job_class(name: 'OrderJob', sidekiq_options: { queue: 'mailers', retry: 3 })
    allow(extractor).to receive(:source_file_for).and_return(root.join('app/jobs/order_job.rb').to_s)

    allow(extractor).to receive(:discoverable_classes).and_return([job_a])
    digest_a = described_class.digest(extractor: extractor, app_root: root.to_s)

    allow(extractor).to receive(:discoverable_classes).and_return([job_b])
    digest_b = described_class.digest(extractor: extractor, app_root: root.to_s)

    expect(digest_a).to match(/\A[0-9a-f]{64}\z/)
    expect(digest_b).to eq(digest_a)
  end

  it 'changes when a job queue changes at runtime' do
    job_default = build_job_class(name: 'OrderJob', queue: 'default')
    job_urgent = build_job_class(name: 'OrderJob', queue: 'urgent')
    allow(extractor).to receive(:source_file_for).and_return(root.join('app/jobs/order_job.rb').to_s)

    allow(extractor).to receive(:discoverable_classes).and_return([job_default])
    before_digest = described_class.digest(extractor: extractor, app_root: root.to_s)

    allow(extractor).to receive(:discoverable_classes).and_return([job_urgent])
    after_digest = described_class.digest(extractor: extractor, app_root: root.to_s)

    expect(after_digest).not_to eq(before_digest)
  end

  it 'changes when rescue_handlers change at runtime' do
    job_plain = build_job_class(name: 'OrderJob', rescue_handlers: [])
    job_rescued = build_job_class(name: 'OrderJob', rescue_handlers: [['Timeout::Error', :handle_timeout]])
    allow(extractor).to receive(:source_file_for).and_return(root.join('app/jobs/order_job.rb').to_s)

    allow(extractor).to receive(:discoverable_classes).and_return([job_plain])
    before_digest = described_class.digest(extractor: extractor, app_root: root.to_s)

    allow(extractor).to receive(:discoverable_classes).and_return([job_rescued])
    after_digest = described_class.digest(extractor: extractor, app_root: root.to_s)

    expect(after_digest).not_to eq(before_digest)
  end

  it 'changes when a runtime-discovered job class is added or removed' do
    job_one = build_job_class(name: 'FirstJob')
    job_two = build_job_class(name: 'SecondJob')
    allow(extractor).to receive(:source_file_for).and_return(root.join('app/jobs/first_job.rb').to_s)

    allow(extractor).to receive(:discoverable_classes).and_return([job_one])
    one_digest = described_class.digest(extractor: extractor, app_root: root.to_s)

    allow(extractor).to receive(:discoverable_classes).and_return([job_one, job_two])
    two_digest = described_class.digest(extractor: extractor, app_root: root.to_s)

    expect(two_digest).not_to eq(one_digest)
  end

  it 'changes when the Active Record model name cache changes' do
    allow(extractor).to receive(:discoverable_classes).and_return([])
    before_digest = described_class.digest(extractor: extractor, app_root: root.to_s)

    allow(Woods::ModelNameCache).to receive(:model_names).and_return(%w[User Widget])
    after_digest = described_class.digest(extractor: extractor, app_root: root.to_s)

    expect(after_digest).not_to eq(before_digest)
  end

  it 'propagates ModelNameCache failures so the caller fails closed' do
    allow(extractor).to receive(:discoverable_classes).and_return([])
    allow(Woods::ModelNameCache).to receive(:model_names).and_raise(RuntimeError, 'cache unavailable')

    expect { described_class.digest(extractor: extractor, app_root: root.to_s) }
      .to raise_error(RuntimeError, 'cache unavailable')
  end

  it 'includes live classes from extra_identifiers outside discoverable_classes' do
    extra_job = build_job_class(name: 'CustomRescuableJob', rescue_handlers: [['StandardError', :recover]])
    allow(extractor).to receive(:discoverable_classes).and_return([])
    allow(extractor).to receive(:live_job_class).with('CustomRescuableJob').and_return(extra_job)
    allow(extractor).to receive(:source_file_for).and_return(root.join('app/jobs/custom_rescuable_job.rb').to_s)

    without_extra = described_class.digest(extractor: extractor, extra_identifiers: [], app_root: root.to_s)
    with_extra = described_class.digest(extractor: extractor, extra_identifiers: ['CustomRescuableJob'],
                                        app_root: root.to_s)

    expect(with_extra).not_to eq(without_extra)
  end

  it 'normalizes file paths relative to app_root for portability across checkouts' do
    job = build_job_class(name: 'PortableJob')
    other_root = File.join(tmpdir, 'other_checkout')
    allow(extractor).to receive(:discoverable_classes).and_return([job])

    allow(extractor).to receive(:source_file_for).and_return(File.join(tmpdir, 'app/jobs/portable_job.rb'))
    first_digest = described_class.digest(extractor: extractor, app_root: tmpdir)

    allow(extractor).to receive(:source_file_for).and_return(File.join(other_root, 'app/jobs/portable_job.rb'))
    second_digest = described_class.digest(extractor: extractor, app_root: other_root)

    expect(second_digest).to eq(first_digest)
  end
end
