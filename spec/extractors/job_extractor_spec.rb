# frozen_string_literal: true

require 'spec_helper'
require 'set'
require 'tmpdir'
require 'fileutils'
require 'active_support/core_ext/object/blank'
require 'active_support/core_ext/class/subclasses'
require 'woods'
require 'woods/extractors/job_extractor'

RSpec.describe Woods::Extractors::JobExtractor do
  include_context 'extractor setup'

  it_behaves_like 'extracts multibyte source under a POSIX locale',
                  path: 'app/jobs/shipment_job.rb',
                  source: <<~SOURCE,
                    # Shipment — dispatch
                    class ShipmentJob < ApplicationJob
                      queue_as :default

                      def perform(id)
                        id
                      end
                    end
                  SOURCE
                  identifier: 'ShipmentJob'

  # ── Initialization ───────────────────────────────────────────────────

  describe '#initialize' do
    it_behaves_like 'handles missing directories'
  end

  # ── extract_all ──────────────────────────────────────────────────────

  describe '#extract_all' do
    it 'discovers job files in app/jobs/' do
      create_file('app/jobs/process_order_job.rb', <<~RUBY)
        class ProcessOrderJob < ApplicationJob
          queue_as :default

          def perform(order_id)
            Order.find(order_id).process!
          end
        end
      RUBY

      units = described_class.new.extract_all
      expect(units.size).to eq(1)
      expect(units.first.identifier).to eq('ProcessOrderJob')
      expect(units.first.type).to eq(:job)
    end

    it 'discovers worker files in app/workers/' do
      create_file('app/workers/sync_worker.rb', <<~RUBY)
        class SyncWorker
          include Sidekiq::Worker

          def perform(user_id)
            User.find(user_id).sync!
          end
        end
      RUBY

      units = described_class.new.extract_all
      expect(units.size).to eq(1)
      expect(units.first.identifier).to eq('SyncWorker')
    end

    it 'discovers files in app/sidekiq/' do
      create_file('app/sidekiq/cleanup_job.rb', <<~RUBY)
        class CleanupJob
          include Sidekiq::Job

          def perform
            TempFile.expired.delete_all
          end
        end
      RUBY

      units = described_class.new.extract_all
      expect(units.size).to eq(1)
      expect(units.first.identifier).to eq('CleanupJob')
    end

    it 'skips non-job files' do
      create_file('app/jobs/job_helpers.rb', <<~RUBY)
        module JobHelpers
          def retry_with_backoff
            sleep(1)
          end
        end
      RUBY

      units = described_class.new.extract_all
      expect(units).to be_empty
    end
  end

  # ── job_file? detection ──────────────────────────────────────────────

  describe 'job_file? detection' do
    it 'recognizes ApplicationJob subclass' do
      path = create_file('app/jobs/notify_job.rb', <<~RUBY)
        class NotifyJob < ApplicationJob
          def perform(user_id)
            UserMailer.welcome(user_id).deliver_now
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit).not_to be_nil
      expect(unit.metadata[:job_type]).to eq(:active_job)
    end

    it 'recognizes ActiveJob::Base subclass' do
      path = create_file('app/jobs/base_job.rb', <<~RUBY)
        class BaseJob < ActiveJob::Base
          def perform
            true
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit).not_to be_nil
      expect(unit.metadata[:job_type]).to eq(:active_job)
    end

    it 'recognizes Sidekiq::Worker include' do
      path = create_file('app/workers/legacy_worker.rb', <<~RUBY)
        class LegacyWorker
          include Sidekiq::Worker

          def perform(id)
            process(id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit).not_to be_nil
      expect(unit.metadata[:job_type]).to eq(:sidekiq)
    end

    it 'recognizes Sidekiq::Job include' do
      path = create_file('app/workers/modern_worker.rb', <<~RUBY)
        class ModernWorker
          include Sidekiq::Job

          def perform(id)
            process(id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit).not_to be_nil
      expect(unit.metadata[:job_type]).to eq(:sidekiq)
    end

    it 'recognizes plain def perform' do
      path = create_file('app/jobs/simple_job.rb', <<~RUBY)
        class SimpleJob
          def perform(data)
            process(data)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit).not_to be_nil
    end

    it 'rejects non-job files' do
      path = create_file('app/jobs/helpers.rb', <<~RUBY)
        class JobHelper
          def format_data(data)
            data.to_json
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit).to be_nil
    end
  end

  # ── extract_job_file ─────────────────────────────────────────────────

  describe '#extract_job_file' do
    it 'extracts ActiveJob metadata' do
      path = create_file('app/jobs/process_order_job.rb', <<~RUBY)
        class ProcessOrderJob < ApplicationJob
          queue_as :critical

          retry_on ActiveRecord::Deadlocked, wait: 5.seconds, attempts: 3
          discard_on ActiveJob::DeserializationError

          before_perform :log_start
          after_perform :log_end

          def perform(order_id, notify: true)
            order = Order.find(order_id)
            order.process!
            OrderMailer.confirmation(order).deliver_later if notify
          end

          private

          def log_start
            Rails.logger.info("Starting order processing")
          end

          def log_end
            Rails.logger.info("Finished order processing")
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)

      expect(unit).not_to be_nil
      expect(unit.type).to eq(:job)
      expect(unit.identifier).to eq('ProcessOrderJob')
      expect(unit.metadata[:job_type]).to eq(:active_job)
      expect(unit.metadata[:queue]).to eq('critical')
      expect(unit.metadata[:discard_on]).to include('ActiveJob::DeserializationError')
      expect(unit.metadata[:retry_on]).to include('ActiveRecord::Deadlocked')
      expect(unit.metadata[:callbacks]).not_to be_empty
    end

    it 'extracts Sidekiq metadata' do
      path = create_file('app/workers/data_sync_worker.rb', <<~RUBY)
        class DataSyncWorker
          include Sidekiq::Worker
          sidekiq_options queue: :low, retry: 5

          def perform(user_id, options = {})
            User.find(user_id).sync!(options)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)

      expect(unit).not_to be_nil
      expect(unit.type).to eq(:job)
      expect(unit.identifier).to eq('DataSyncWorker')
      expect(unit.metadata[:job_type]).to eq(:sidekiq)
      expect(unit.metadata[:queue]).to eq('low')
      expect(unit.metadata[:sidekiq_options]).to include(queue: ':low')
    end

    it 'annotates source with header' do
      path = create_file('app/jobs/notify_job.rb', <<~RUBY)
        class NotifyJob < ApplicationJob
          queue_as :default

          def perform(user_id)
            true
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit.source_code).to include('Job: NotifyJob')
      expect(unit.source_code).to include('Type:')
      expect(unit.source_code).to include('Queue:')
    end

    it 'handles read errors gracefully' do
      unit = described_class.new.extract_job_file('/nonexistent/path.rb')
      expect(unit).to be_nil
    end
  end

  # ── Queue Extraction ─────────────────────────────────────────────────

  describe 'queue extraction' do
    it 'extracts ActiveJob queue_as' do
      path = create_file('app/jobs/mailer_job.rb', <<~RUBY)
        class MailerJob < ApplicationJob
          queue_as :mailers

          def perform(email_id)
            Email.find(email_id).deliver
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit.metadata[:queue]).to eq('mailers')
    end

    it 'extracts Sidekiq queue from sidekiq_options' do
      path = create_file('app/workers/bulk_worker.rb', <<~RUBY)
        class BulkWorker
          include Sidekiq::Worker
          sidekiq_options queue: :bulk

          def perform(ids)
            ids.each { |id| process(id) }
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit.metadata[:queue]).to eq('bulk')
    end

    it 'defaults to nil when no queue specified' do
      path = create_file('app/jobs/simple_job.rb', <<~RUBY)
        class SimpleJob < ApplicationJob
          def perform
            true
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit.metadata[:queue]).to be_nil
    end

    context 'when the queue comes from the loaded class' do
      def job_class_with_queue(&queue)
        Class.new do
          define_singleton_method(:name) { 'DeliveryJob' }
          define_singleton_method(:queue_name, &queue)
        end
      end

      def extracted_queue(job_class)
        described_class.new.send(:extract_job_class, job_class).metadata[:queue]
      end

      def published_json(job_class)
        JSON.generate(described_class.new.send(:extract_job_class, job_class).to_h.except(:extracted_at))
      end

      it 'leaves out a queue computed by a block, the same in every extraction' do
        job_class = job_class_with_queue { -> { 'mailers' } }

        first = published_json(job_class)

        expect(first).not_to include('#<Proc')
        expect(published_json(job_class)).to eq(first)
        expect(extracted_queue(job_class)).to be_nil
      end

      it 'keeps a queue the class states as a string' do
        expect(extracted_queue(job_class_with_queue { 'critical' })).to eq('critical')
      end

      it 'keeps a queue the class states as a symbol, by name' do
        expect(extracted_queue(job_class_with_queue { :low })).to eq('low')
      end
    end
  end

  describe 'queue adapter override (W-9)' do
    let(:extractor) { described_class.new }

    before do
      base = Class.new { def self.queue_adapter_name = 'solid_queue' }
      stub_const('ActiveJob::Base', base)
    end

    it 'records the adapter of a class that overrides the application adapter' do
      job = Class.new(ActiveJob::Base) { def self.queue_adapter_name = 'async' }
      expect(extractor.send(:queue_adapter_override, job)).to eq('async')
    end

    it 'records nothing for a class on the application adapter or outside Active Job' do
      expect(extractor.send(:queue_adapter_override, Class.new(ActiveJob::Base))).to be_nil
      expect(extractor.send(:queue_adapter_override, Class.new)).to be_nil
    end
  end

  # ── Retry Config ─────────────────────────────────────────────────────

  describe 'retry config extraction' do
    it 'extracts ActiveJob retry_on configuration' do
      path = create_file('app/jobs/flaky_job.rb', <<~RUBY)
        class FlakyJob < ApplicationJob
          retry_on Net::OpenTimeout, wait: 10, attempts: 3

          def perform(url)
            Net::HTTP.get(URI(url))
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      retry_config = unit.metadata[:retry_config]
      expect(retry_config[:retry_on]).not_to be_empty
      # `retry_on\s+(\w+)` stopped at the `::`, recording `Net` and — because
      # the wait/attempts tail is matched off the same token run — losing both
      # of them for every namespaced error class (EXTA-10).
      expect(retry_config[:retry_on].first[:error]).to eq('Net::OpenTimeout')
      expect(retry_config[:retry_on].first[:wait]).to eq('10')
      expect(retry_config[:retry_on].first[:attempts]).to eq(3)
    end

    it 'extracts Sidekiq retry count' do
      path = create_file('app/workers/retry_worker.rb', <<~RUBY)
        class RetryWorker
          include Sidekiq::Worker
          sidekiq_options retry: 10

          def perform(id)
            process(id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit.metadata[:retry_config][:sidekiq_retries]).to eq('10')
    end

    it 'extracts discard_on errors' do
      path = create_file('app/jobs/safe_job.rb', <<~RUBY)
        class SafeJob < ApplicationJob
          discard_on ActiveJob::DeserializationError
          discard_on CustomError

          def perform(id)
            Record.find(id).process!
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit.metadata[:discard_on]).to include('ActiveJob::DeserializationError', 'CustomError')
    end
  end

  # ── Perform Params ───────────────────────────────────────────────────

  describe 'extract_perform_params' do
    it 'does not fabricate parameters from keyword and nested positional defaults' do
      path = create_file('app/jobs/precise_job.rb', <<~RUBY)
        class PreciseJob < ApplicationJob
          def perform(user_id, values = [1, 2], *rest, required:, notify: true, client: Client.new(1, 2), **options, &block)
          end
        end
      RUBY
      params = described_class.new.extract_job_file(path).metadata[:perform_params]
      expect(params).to eq([
                             { name: 'user_id', splat: nil, has_default: false },
                             { name: 'values', splat: nil, has_default: true },
                             { name: 'rest', splat: :single, has_default: false },
                             { name: 'required', splat: nil, has_default: false },
                             { name: 'notify', splat: nil, has_default: true },
                             { name: 'client', splat: nil, has_default: true },
                             { name: 'options', splat: :double, has_default: false },
                             { name: 'block', splat: nil, has_default: false }
                           ])
    end

    it 'accepts unparenthesized parameters and does not invent names for anonymous forwarding' do
      path = create_file('app/jobs/forward_job.rb', <<~RUBY)
        class ForwardJob < ApplicationJob
          def perform user_id, ...
          end
        end
      RUBY
      expect(described_class.new.extract_job_file(path).metadata[:perform_params])
        .to eq([{ name: 'user_id', splat: nil, has_default: false }])
    end

    it 'extracts regular parameters' do
      path = create_file('app/jobs/basic_job.rb', <<~RUBY)
        class BasicJob < ApplicationJob
          def perform(user_id, action)
            User.find(user_id).send(action)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      params = unit.metadata[:perform_params]
      expect(params.size).to eq(2)
      expect(params[0][:name]).to eq('user_id')
      expect(params[0][:splat]).to be_nil
      expect(params[1][:name]).to eq('action')
    end

    it 'extracts splat parameters' do
      path = create_file('app/jobs/varargs_job.rb', <<~RUBY)
        class VarargsJob < ApplicationJob
          def perform(*args)
            args.each { |a| process(a) }
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      params = unit.metadata[:perform_params]
      expect(params.first[:name]).to eq('args')
      expect(params.first[:splat]).to eq(:single)
    end

    it 'extracts double splat parameters' do
      path = create_file('app/jobs/kwargs_job.rb', <<~RUBY)
        class KwargsJob < ApplicationJob
          def perform(**options)
            process(options)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      params = unit.metadata[:perform_params]
      expect(params.first[:name]).to eq('options')
      expect(params.first[:splat]).to eq(:double)
    end

    it 'extracts parameters with defaults' do
      path = create_file('app/jobs/default_job.rb', <<~RUBY)
        class DefaultJob < ApplicationJob
          def perform(user_id, notify = true)
            User.find(user_id).process!
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      params = unit.metadata[:perform_params]
      expect(params[0][:has_default]).to be false
      expect(params[1][:has_default]).to be true
    end

    it 'returns empty for parameterless perform' do
      path = create_file('app/jobs/noop_job.rb', <<~RUBY)
        class NoopJob < ApplicationJob
          def perform
            cleanup!
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit.metadata[:perform_params]).to eq([])
    end
  end

  # ── Callbacks ────────────────────────────────────────────────────────

  describe 'callback extraction' do
    it 'extracts before_perform callbacks' do
      path = create_file('app/jobs/guarded_job.rb', <<~RUBY)
        class GuardedJob < ApplicationJob
          before_perform :validate_input

          def perform(data)
            process(data)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      callbacks = unit.metadata[:callbacks]
      expect(callbacks).to include(hash_including(type: 'before_perform', method: 'validate_input'))
    end

    it 'extracts after_perform callbacks' do
      path = create_file('app/jobs/logging_job.rb', <<~RUBY)
        class LoggingJob < ApplicationJob
          after_perform :notify_complete

          def perform(id)
            process(id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      callbacks = unit.metadata[:callbacks]
      expect(callbacks).to include(hash_including(type: 'after_perform', method: 'notify_complete'))
    end

    it 'extracts around_perform callbacks' do
      path = create_file('app/jobs/timed_job.rb', <<~RUBY)
        class TimedJob < ApplicationJob
          around_perform :measure_time

          def perform(id)
            process(id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      callbacks = unit.metadata[:callbacks]
      expect(callbacks).to include(hash_including(type: 'around_perform', method: 'measure_time'))
    end

    it 'extracts enqueue callbacks' do
      path = create_file('app/jobs/tracked_job.rb', <<~RUBY)
        class TrackedJob < ApplicationJob
          before_enqueue :check_quota
          after_enqueue :log_enqueue

          def perform(id)
            process(id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      callbacks = unit.metadata[:callbacks]
      types = callbacks.map { |c| c[:type] }
      expect(types).to include('before_enqueue', 'after_enqueue')
    end
  end

  # ── Dependencies ─────────────────────────────────────────────────────

  describe 'dependency extraction' do
    it_behaves_like 'all dependencies have :via key',
                    :extract_job_file,
                    'app/jobs/order_job.rb',
                    <<~RUBY
                      class OrderJob < ApplicationJob
                        def perform(order_id)
                          order = Order.find(order_id)
                          PaymentService.charge(order)
                          ReceiptMailer.send_receipt(order).deliver_later
                        end
                      end
                    RUBY

    it 'records no edge for a library named only in a comment' do
      path = create_file('app/jobs/widget_sync_job.rb', <<~RUBY)
        class WidgetSyncJob < ApplicationJob
          # Was Faraday.post, cached in Redis.current
          def perform
            true
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit.dependencies).to eq([])
    end

    it 'detects HTTP dependencies' do
      path = create_file('app/jobs/webhook_job.rb', <<~RUBY)
        class WebhookJob < ApplicationJob
          def perform(url, payload)
            Faraday.post(url, payload)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit.dependencies).to include({ type: :external, target: :http_api, via: :external_call })
    end

    it 'detects Redis dependencies' do
      path = create_file('app/jobs/cache_job.rb', <<~RUBY)
        class CacheJob < ApplicationJob
          def perform(key)
            Redis.current.del(key)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      redis_deps = unit.dependencies.select { |d| d[:target] == :redis }
      expect(redis_deps).not_to be_empty
    end

    it 'detects service dependencies via shared scanner' do
      path = create_file('app/jobs/flow_job.rb', <<~RUBY)
        class FlowJob < ApplicationJob
          def perform(order_id)
            CheckoutService.call(order_id)
            ShippingService.new.execute(order_id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      service_deps = unit.dependencies.select { |d| d[:type] == :service }
      targets = service_deps.map { |d| d[:target] }
      expect(targets).to include('CheckoutService', 'ShippingService')
    end
  end

  # ── Job-to-Job Dependencies ──────────────────────────────────────────

  describe 'job-to-job dependency chain' do
    it 'detects perform_later enqueue as a :job dependency' do
      path = create_file('app/jobs/orchestrator_job.rb', <<~RUBY)
        class OrchestratorJob < ApplicationJob
          def perform(order_id)
            NotificationJob.perform_later(order_id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      job_deps = unit.dependencies.select { |d| d[:type] == :job }
      expect(job_deps.map { |d| d[:target] }).to include('NotificationJob')
      expect(job_deps.first[:via]).to eq(:job_enqueue)
    end

    it 'targets the job nested in the enclosing class for a bare enqueue' do
      stub_const('Shipment', Class.new)
      stub_const('Shipment::PingJob', Class.new)
      stub_const('Shipment::SweepJob', Class.new)
      path = create_file('app/jobs/shipment/sweep_job.rb', <<~RUBY)
        class Shipment
          class SweepJob < ApplicationJob
            def perform(id)
              PingJob.perform_in(5, id)
              SweepJob.perform_in(60, id)
            end
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)

      expect(unit.dependencies.select { |d| d[:type] == :job })
        .to eq([{ type: :job, target: 'Shipment::PingJob', via: :job_enqueue, through: 'perform' }])
    end

    it 'detects perform_async enqueue as a :job dependency' do
      path = create_file('app/jobs/dispatch_job.rb', <<~RUBY)
        class DispatchJob < ApplicationJob
          def perform(user_id)
            WelcomeEmailJob.perform_async(user_id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      job_deps = unit.dependencies.select { |d| d[:type] == :job }
      expect(job_deps.map { |d| d[:target] }).to include('WelcomeEmailJob')
    end

    it 'detects .set().perform_later enqueue as a :job dependency' do
      path = create_file('app/jobs/delayed_job.rb', <<~RUBY)
        class DelayedJob < ApplicationJob
          def perform(report_id)
            ReportCleanupJob.set(wait: 1.hour).perform_later(report_id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      job_deps = unit.dependencies.select { |d| d[:type] == :job }
      expect(job_deps.map { |d| d[:target] }).to include('ReportCleanupJob')
      expect(job_deps.first[:via]).to eq(:job_enqueue)
    end

    it 'detects a Sidekiq *Worker enqueue as a :job dependency (EXTA-4)' do
      path = create_file('app/jobs/dispatch_worker_job.rb', <<~RUBY)
        class DispatchWorkerJob < ApplicationJob
          def perform(user_id)
            HardWorker.perform_async(user_id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      job_deps = unit.dependencies.select { |d| d[:type] == :job }
      expect(job_deps.map { |d| d[:target] }).to include('HardWorker')
    end

    it 'keeps the namespace of an enqueued job (EXTA-2)' do
      path = create_file('app/jobs/namespaced_dispatch_job.rb', <<~RUBY)
        class NamespacedDispatchJob < ApplicationJob
          def perform(id)
            Billing::SyncJob.perform_later(id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      job_deps = unit.dependencies.select { |d| d[:type] == :job }
      expect(job_deps.map { |d| d[:target] }).to include('Billing::SyncJob')
    end

    it 'detects multiple enqueued jobs' do
      path = create_file('app/jobs/pipeline_job.rb', <<~RUBY)
        class PipelineJob < ApplicationJob
          def perform(record_id)
            ValidateJob.perform_later(record_id)
            TransformJob.perform_later(record_id)
            LoadJob.perform_later(record_id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      job_deps = unit.dependencies.select { |d| d[:type] == :job }
      targets = job_deps.map { |d| d[:target] }
      expect(targets).to include('ValidateJob', 'TransformJob', 'LoadJob')
    end

    it 'excludes self-references from job dependencies' do
      path = create_file('app/jobs/retry_chain_job.rb', <<~RUBY)
        class RetryChainJob < ApplicationJob
          def perform(id, attempt = 0)
            RetryChainJob.perform_later(id, attempt + 1) if attempt < 3
            NotifyJob.perform_later(id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      job_deps = unit.dependencies.select { |d| d[:type] == :job }
      targets = job_deps.map { |d| d[:target] }
      expect(targets).not_to include('RetryChainJob')
      expect(targets).to include('NotifyJob')
    end

    it 'populates enqueues_jobs metadata field' do
      path = create_file('app/jobs/chain_job.rb', <<~RUBY)
        class ChainJob < ApplicationJob
          def perform(id)
            StepOneJob.perform_later(id)
            StepTwoJob.perform_later(id)
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit.metadata[:enqueues_jobs]).to include('StepOneJob', 'StepTwoJob')
    end

    it 'returns empty enqueues_jobs when no jobs are enqueued' do
      path = create_file('app/jobs/standalone_job.rb', <<~RUBY)
        class StandaloneJob < ApplicationJob
          def perform(id)
            Record.find(id).process!
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit.metadata[:enqueues_jobs]).to eq([])
    end
  end

  # ── Namespaced Jobs ──────────────────────────────────────────────────

  describe 'namespaced jobs' do
    it 'extracts namespace' do
      path = create_file('app/jobs/billing/invoice_job.rb', <<~RUBY)
        class Billing::InvoiceJob < ApplicationJob
          def perform(invoice_id)
            Invoice.find(invoice_id).send!
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit.identifier).to eq('Billing::InvoiceJob')
      expect(unit.namespace).to eq('Billing')
    end
  end

  describe 'block-namespaced jobs (#174)' do
    it 'qualifies a class declared inside a module block' do
      path = create_file('app/jobs/billing/charge_job.rb', <<~RUBY)
        module Billing
          class ChargeJob < ApplicationJob
            def perform(id); end
          end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit.identifier).to eq('Billing::ChargeJob')
      expect(unit.namespace).to eq('Billing')
    end

    it 'ignores a helper module nested inside the class' do
      path = create_file('app/jobs/charge_job.rb', <<~RUBY)
        class ChargeJob < ApplicationJob
          module Helpers
          end

          def perform(id); end
        end
      RUBY

      unit = described_class.new.extract_job_file(path)
      expect(unit.identifier).to eq('ChargeJob')
    end
  end

  # ── Class-based discovery source paths (EXTA-3) ──────────────────────

  describe '#source_file_for' do
    # The class-discovery pass walks ApplicationJob.descendants, which
    # includes classes defined by gems and engines. Handing those a
    # fabricated `app/jobs/<name>.rb` puts a nonexistent, rule-claimed path
    # in the graph's file_map, and the next incremental run's safety-net
    # sweep deletes the unit — the B-070/#171 GraphQL shape, reproduced for
    # jobs. Returning nil keeps the unit out of file_map entirely.
    let(:external_job_class) do
      Class.new do
        def self.name
          'Gems::ExternalJob'
        end
      end
    end

    it 'returns nil when no source resolves and the convention path does not exist' do
      expect(described_class.new.send(:source_file_for, external_job_class)).to be_nil
    end

    it 'still returns the convention path when the file exists' do
      path = create_file('app/jobs/real_job.rb', <<~RUBY)
        class RealJob < ApplicationJob
          def perform(id); end
        end
      RUBY
      job_class = Class.new do
        def self.name
          'RealJob'
        end
      end

      expect(described_class.new.send(:source_file_for, job_class)).to eq(path)
    end

    it 'reads a multibyte job file under a US-ASCII default external encoding' do
      create_file('app/jobs/shipment_job.rb',
                  "# Shipment — dispatch\nclass ShipmentJob < ApplicationJob\n  def perform(id); end\nend\n")
      job_class = Class.new do
        def self.name
          'ShipmentJob'
        end
      end

      unit = with_posix_default_external { described_class.new.send(:extract_job_class, job_class) }

      expect(unit.source_code).to be_valid_encoding
      expect(unit.source_code).to include('Shipment — dispatch')
    end

    it 'builds a unit with a nil file_path for an unresolvable job class' do
      unit = described_class.new.send(:extract_job_class, external_job_class)

      expect(unit.identifier).to eq('Gems::ExternalJob')
      expect(unit.file_path).to be_nil
    end
  end

  # ── Runtime ancestry admission ───────────────────────────────────────

  describe 'runtime ancestry admission' do
    let(:gem_root) { Dir.mktmpdir('job-fixture-gem') }

    before do
      stub_const('JobFixture', Module.new)
      stub_const('Sidekiq', Module.new)
      gem_file = File.join(gem_root, 'sidekiq_stand_in.rb')
      File.write(gem_file, <<~RUBY)
        module Sidekiq
          module Job
            def self.included(base) = base.extend(ClassMethods)

            module ClassMethods
              def sidekiq_options(options = {}) = (@sidekiq_options_hash = options)
              def sidekiq_options_hash = @sidekiq_options_hash || {}
            end
          end
          Worker = Job

          module IterableJob
            def self.included(base) = base.include(Sidekiq::Job)
          end
        end

        module JobFixture
          class GemDefinedWorker
            include Sidekiq::Job
            def perform = nil
          end
        end
      RUBY
      load gem_file
    end

    after { FileUtils.rm_rf(gem_root) }

    def declare(relative, body)
      path = create_file(relative, "module JobFixture\n#{body}\nend\n")
      load path
      path
    end

    def declare_probe_workers
      declare('app/workers/job_fixture/media_probe_worker.rb', <<~RUBY)
        class MediaProbeWorker
          include Sidekiq::Worker
        end
      RUBY
      declare('app/workers/job_fixture/attachable_probe_worker.rb', <<~RUBY)
        class AttachableProbeWorker < MediaProbeWorker
          def perform(id) = self.class.media_class.find_by(id: id)
          def self.media_class = raise(NotImplementedError)
        end
      RUBY
      declare('app/workers/job_fixture/tile_icon_probe_worker.rb', <<~RUBY)
        class TileIconProbeWorker < AttachableProbeWorker
          def self.media_class = TileIcon
        end
      RUBY
    end

    def units_by_id
      described_class.new.extract_all.to_h { |unit| [unit.identifier, unit] }
    end

    it 'admits a markerless leaf of a Sidekiq worker chain from its own file' do
      paths = declare_probe_workers
      leaf_path = File.join(tmp_dir, 'app/workers/job_fixture/tile_icon_probe_worker.rb')

      leaf = units_by_id.fetch('JobFixture::TileIconProbeWorker')

      expect(paths).to eq(leaf_path)
      expect(leaf).to have_attributes(type: :job, file_path: leaf_path)
      expect(leaf.metadata).to include(parent_class: 'AttachableProbeWorker', job_type: :sidekiq)
    end

    it 'admits an iterable Sidekiq job with no perform method' do
      path = declare('app/jobs/job_fixture/maintenance/backfill_totals_job.rb', <<~RUBY)
        module Maintenance
          class BackfillTotalsJob
            include Sidekiq::IterableJob
            sidekiq_options queue: "bulk"
            def build_enumerator(start_id, end_id, cursor:) = nil
            def each_iteration(rows, *) = nil
          end
        end
      RUBY

      unit = units_by_id.fetch('JobFixture::Maintenance::BackfillTotalsJob')
      expect(unit).to have_attributes(file_path: path)
      expect(unit.metadata).to include(job_type: :sidekiq, queue: 'bulk')
    end

    it 'admits an ApplicationJob descendant by its descent, without reading its file' do
      stub_const('ActiveJob::Base', Class.new)
      stub_const('ApplicationJob', Class.new(ActiveJob::Base))
      declare('app/jobs/job_fixture/report_job.rb', <<~RUBY)
        class ReportJob < ApplicationJob
          def perform = nil
        end
      RUBY
      allow(Woods::Extractors::JobAncestry).to receive(:admitted?).and_call_original
      expect(Woods::Extractors::JobAncestry).not_to receive(:admitted?).with(JobFixture::ReportJob, anything)

      expect(described_class.new.discoverable_classes).to include(JobFixture::ReportJob)
      expect(units_by_id.fetch('JobFixture::ReportJob').metadata).to include(job_type: :active_job)
    end

    it 'admits a markerless leaf of an application ActiveJob base' do
      stub_const('ActiveJob::Base', Class.new)
      declare('app/jobs/job_fixture/ledger_base_job.rb', <<~RUBY)
        class LedgerBaseJob < ActiveJob::Base
          def perform(id) = self.class.ledger_class.find(id)
        end
      RUBY
      path = declare('app/jobs/job_fixture/cash_ledger_job.rb', <<~RUBY)
        class CashLedgerJob < LedgerBaseJob
          def self.ledger_class = CashLedger
        end
      RUBY

      unit = units_by_id.fetch('JobFixture::CashLedgerJob')
      expect(unit).to have_attributes(file_path: path)
      expect(unit.metadata).to include(parent_class: 'LedgerBaseJob', job_type: :active_job)
    end

    it 'keeps classes defined outside the application root out' do
      declare_probe_workers

      expect(described_class.new.discoverable_classes).not_to include(JobFixture::GemDefinedWorker)
      expect(units_by_id).not_to have_key('JobFixture::GemDefinedWorker')
    end

    it 'emits each admitted job once' do
      declare_probe_workers

      identifiers = described_class.new.extract_all.map(&:identifier)
      expect(identifiers.tally.values).to all(eq(1))
    end

    context 'with a job class defined in an app/models file' do
      before do
        require 'woods/extractors/poro_extractor'
        stub_const('ActiveRecord::Base', double('ActiveRecord::Base', descendants: []))
        stub_const('ActiveJob::Base', Class.new)
      end

      def units_across_families
        described_class.new.extract_all + Woods::Extractors::PoroExtractor.new.extract_all
      end

      it 'makes a worker that is the primary class of an app/models file a job, not a poro' do
        declare('app/models/job_fixture/import_manager.rb', <<~RUBY)
          class ImportManager
            include Sidekiq::Worker
            def perform(id) = id
          end
        RUBY

        owners = units_across_families.select { |unit| unit.identifier == 'JobFixture::ImportManager' }
        expect(owners.map(&:type)).to eq([:job])
      end

      it 'makes an ActiveJob base that is the primary class of an app/models file a job, not a poro' do
        declare('app/models/job_fixture/application_job.rb', 'class ApplicationJob < ActiveJob::Base; end')

        owners = units_across_families.select { |unit| unit.identifier == 'JobFixture::ApplicationJob' }
        expect(owners.map(&:type)).to eq([:job])
      end

      it 'still admits a job nested inside an app/models class' do
        path = declare('app/models/job_fixture/session.rb', <<~RUBY)
          class Session
            class PingJob
              include Sidekiq::Job
              def perform = nil
            end
          end
        RUBY

        units = units_across_families
        expect(units.select { |unit| unit.identifier == 'JobFixture::Session::PingJob' }.map(&:type)).to eq([:job])
        expect(units.find { |unit| unit.identifier == 'JobFixture::Session::PingJob' }.file_path).to eq(path)
      end
    end

    context 'with a job nested in another class\'s file' do
      def units_across_families
        described_class.new.extract_all
      end

      before do
        declare('app/models/job_fixture/account_update.rb', <<~RUBY)
          class AccountUpdate
            def finish
              ClearMetadataJob.perform_async(1)
              SendReceiptJob.perform_async(1)
            end

            class ClearMetadataJob
              include Sidekiq::Job
              def perform(id) = id
            end
          end

          class SendReceiptJob
            include Sidekiq::Job
          end
        RUBY
      end

      it 'takes its source and edges from its own lexical range' do
        unit = units_across_families.find { |candidate| candidate.identifier == 'JobFixture::AccountUpdate::ClearMetadataJob' }

        expect(unit.source_code).not_to include('def finish')
        expect(unit.source_code).to include('def perform')
        expect(unit.dependencies.select { |dep| dep[:via] == :job_enqueue }).to be_empty
        expect(unit.metadata[:enqueues_jobs]).to be_empty
      end
    end

    context 'with a worker a class macro generates' do
      def declare_generator(root = 'lib')
        declare("#{root}/job_fixture/async_dispatch.rb", <<~RUBY)
          module AsyncDispatch
            def async_method(name)
              klass = Class.new do
                include Sidekiq::Worker
                def self.sidekiq_options_hash = { 'queue' => 'restocks' }
                def perform(id, force = false, *rest, audit:, **options); end
              end
              const_set("\#{name.to_s.split('_').map(&:capitalize).join}Worker", klass)
            end
          end
        RUBY
      end

      def declare_widget
        declare('app/models/job_fixture/widget.rb', <<~RUBY)
          class Widget
            extend AsyncDispatch
            def restock = RestockNowWorker.perform_async(1)
            async_method :restock_now
          end
        RUBY
      end

      it 'emits a job unit at the line that calls the generator' do
        declare_generator
        path = declare_widget

        unit = units_by_id.fetch('JobFixture::Widget::RestockNowWorker')

        expect(described_class.new.discoverable_classes).to include(JobFixture::Widget::RestockNowWorker)
        expect(unit).to have_attributes(type: :job, file_path: path, namespace: 'JobFixture::Widget')
        expect(unit.source_code.lines.grep_v(/\A#|\A\s*\z/)).to eq(["  async_method :restock_now\n"])
        expect(unit.metadata).to include(generated: true, generated_by: 'async_method', job_type: :sidekiq,
                                         queue: 'restocks', sidekiq_options: { 'queue' => 'restocks' }, loc: 1)
      end

      it 'reads the perform signature from the runtime method' do
        declare_generator
        declare_widget

        expect(units_by_id.fetch('JobFixture::Widget::RestockNowWorker').metadata[:perform_params]).to eq(
          [{ name: 'id', splat: nil, has_default: false }, { name: 'force', splat: nil, has_default: true },
           { name: 'rest', splat: :single, has_default: false }, { name: 'audit', splat: nil, has_default: false },
           { name: 'options', splat: :double, has_default: false }]
        )
      end

      it 'keeps the owner out of the job family and emits the worker once' do
        declare_generator
        declare_widget

        identifiers = described_class.new.extract_all.map(&:identifier)

        expect(identifiers).not_to include('JobFixture::Widget')
        expect(identifiers.count('JobFixture::Widget::RestockNowWorker')).to eq(1)
      end

      it 'extracts the same unit by class as the full pass does' do
        declare_generator
        declare_widget
        extractor = described_class.new

        by_class = extractor.extract_job_class(JobFixture::Widget::RestockNowWorker)

        expect(by_class.to_h.except(:extracted_at))
          .to eq(units_by_id.fetch('JobFixture::Widget::RestockNowWorker').to_h.except(:extracted_at))
      end

      it 'emits nothing for a worker a generator outside the application built' do
        Dir.mktmpdir('job-fixture-gem') do |gem_root|
          generator = File.join(gem_root, 'async_dispatch.rb')
          File.write(generator, <<~RUBY)
            module JobFixture
              module AsyncDispatch
                def async_method(name) = const_set("\#{name.to_s.capitalize}Worker", Class.new { include Sidekiq::Worker })
              end
            end
          RUBY
          load generator
        end
        declare('app/models/job_fixture/widget.rb',
                "class Widget\n  extend AsyncDispatch\n  async_method :restock\nend")

        expect(described_class.new.discoverable_classes).not_to include(JobFixture::Widget::RestockWorker)
        expect(units_by_id).not_to have_key('JobFixture::Widget::RestockWorker')
      end
    end

    it 'gives an enqueue call site a job_enqueue edge that the leaf unit answers' do
      declare_probe_workers
      declare('app/jobs/job_fixture/tile_refresh_job.rb', <<~RUBY)
        class TileRefreshJob
          include Sidekiq::Job
          def perform(id) = JobFixture::TileIconProbeWorker.perform_async(id)
        end
      RUBY

      units = units_by_id
      edge = { type: :job, target: 'JobFixture::TileIconProbeWorker', via: :job_enqueue, through: 'perform' }

      expect(units.fetch('JobFixture::TileRefreshJob').dependencies).to include(edge)
      expect(units).to have_key(edge[:target])
    end
  end

  describe '#source_file_for in worker directories' do
    it 'resolves the convention path under app/workers' do
      path = create_file('app/workers/job_fixture/tile_icon_probe_worker.rb', "class TileIconProbeWorker; end\n")
      worker = Class.new do
        def self.name
          'JobFixture::TileIconProbeWorker'
        end
      end

      expect(described_class.new.send(:source_file_for, worker)).to eq(path)
    end
  end

  # ── Error Handling ───────────────────────────────────────────────────

  describe 'error handling' do
    it 'handles read errors gracefully' do
      unit = described_class.new.extract_job_file('/nonexistent/path.rb')
      expect(unit).to be_nil
    end
  end
  # ── Inheritance edges ────────────────────────────────────────────────

  describe 'inheritance edges' do
    before do
      stub_const('ActiveJob::Base', Class.new)
      stub_const('InheritanceFixture', Module.new)
    end

    it 'links a job to its application-defined parent job and never to the framework base' do
      parent = create_file('app/jobs/inheritance_fixture/application_job.rb',
                           "class InheritanceFixture::ApplicationJob < ActiveJob::Base\nend\n")
      child = create_file('app/jobs/inheritance_fixture/notify_job.rb', <<~SOURCE)
        class InheritanceFixture::NotifyJob < InheritanceFixture::ApplicationJob
          def perform(id)
            id
          end
        end
      SOURCE
      load parent
      load child
      extractor = described_class.new

      expect(extractor.extract_job_file(child).dependencies)
        .to include(type: :job, target: 'InheritanceFixture::ApplicationJob', via: :inheritance)
      expect(extractor.extract_job_file(parent).dependencies.map { |dep| dep[:via] }).not_to include(:inheritance)
    end
  end

  describe 'state_access metadata' do
    it 'captures locks, reloads, query shapes, and callback-bypassing writes on job units' do
      path = create_file('app/jobs/reconcile_job.rb', <<~RUBY)
        class ReconcileJob < ApplicationJob
          queue_as :default

          def perform(account_id)
            account = Account.lock.find(account_id)
            account.reload
            LedgerEntry.where(account_id: account.id).count
            LedgerEntry.where(account_id: account.id).delete_all
          end
        end
      RUBY

      state = described_class.new.extract_job_file(path).metadata[:state_access]

      expect(state).to include(
        lock_candidates: [{ receiver: 'Account', method: 'lock', line: 5 }],
        reload_candidates: [{ receiver: 'account', method: 'reload', line: 6 }],
        read_shape_candidates: { point_lookup: ['find'], scan_or_aggregate: %w[count where] },
        callback_bypassing_write_candidates: ['delete_all']
      )
    end
  end
end
