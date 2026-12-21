# frozen_string_literal: true

require 'spec_helper'
require 'woods/extractors/state_access_scanner'

RSpec.describe Woods::Extractors::StateAccessScanner do
  describe '.scan' do
    it 'returns nil for blank source or pure-Ruby classes with no state-access signals' do
      expect(described_class.scan(nil)).to be_nil
      expect(described_class.scan('')).to be_nil
      expect(described_class.scan("class Pure\n  def call(x)\n    x + 1\n  end\nend\n")).to be_nil
    end

    it 'distinguishes pre-transaction initialize reads, separate locks, and receiver locks/reloads' do
      source = <<~RUBY
        class FulfillmentService
          def initialize(request_id)
            @request = Request.find(request_id)
            @distribution ||= Distribution.new
          end

          def call
            ActiveRecord::Base.transaction do
              Request.find(@request.id).lock!
              @request.reload
              return if @request.fulfilled?

              @distribution.save!
            end
          end
        end
      RUBY

      result = described_class.scan(source)

      expect(result[:initialize_ivars]).to eq(%w[@distribution @request])
      expect(result[:initialize_read_candidates]).to eq(['Request.find'])
      expect(result[:transaction_candidates]).to eq(
        [{ receiver: 'ActiveRecord::Base', method: 'transaction', line: 8 }]
      )
      expect(result[:lock_candidates]).to eq([{ receiver: 'Request.find(@request.id)', method: 'lock!', line: 9 }])
      expect(result[:reload_candidates]).to eq([{ receiver: '@request', method: 'reload', line: 10 }])
      expect(result[:read_shape_candidates]).to eq(point_lookup: ['find'])
    end

    it 'records with_lock as both a transaction and a lock candidate on the exact receiver' do
      source = <<~RUBY
        class SafeFulfillmentService
          def initialize(request)
            @request = request
          end

          def call
            @request.with_lock do
              @request.update_column(:fulfilled, true)
            end
          end
        end
      RUBY

      result = described_class.scan(source)

      expect(result[:transaction_candidates]).to eq([{ receiver: '@request', method: 'with_lock', line: 7 }])
      expect(result[:lock_candidates]).to eq([{ receiver: '@request', method: 'with_lock', line: 7 }])
      expect(result[:callback_bypassing_write_candidates]).to eq(['update_column'])
    end

    it 'excludes update_attribute (which runs callbacks) while capturing update_column' do
      source = <<~RUBY
        class StatusUpdateService
          def call(record)
            record.update_attribute(:status, 'queued')
            record.update_column(:synced_at, Time.current)
          end
        end
      RUBY

      result = described_class.scan(source)

      expect(result[:callback_bypassing_write_candidates]).to eq(['update_column'])
    end

    it 'labels plain-Ruby name matches as read_shape_candidates rather than proven DB reads' do
      source = <<~RUBY
        class TallyService
          def call(items)
            items.count
          end
        end
      RUBY

      result = described_class.scan(source)

      expect(result).to eq(read_shape_candidates: { scan_or_aggregate: ['count'] })
      expect(result).not_to have_key(:database_read_shapes)
    end

    it 'separates point lookups from scans/aggregates and captures callback-bypassing SQL writes' do
      source = <<~RUBY
        class ModerationJob < ApplicationJob
          def perform(org_id)
            org = Organization.find_by!(id: org_id)
            total = Post.where(organization_id: org.id).count
            Post.where(organization_id: org.id).update_all(reviewed: true) if total.positive?
            AuditEntry.insert_all([{ org_id: org.id }], unique_by: :org_id)
          end
        end
      RUBY

      result = described_class.scan(source)

      expect(result[:read_shape_candidates]).to eq(
        point_lookup: ['find_by!'],
        scan_or_aggregate: %w[count where]
      )
      expect(result[:callback_bypassing_write_candidates]).to eq(%w[insert_all update_all])
    end

    it 'ignores comments, strings, deferred lambdas/procs, defined?, and nested defs inside initialize' do
      source = <<~RUBY
        class CarefulService
          def initialize
            # @commented = User.find(1)
            msg = "Order.where(active: true).delete_all"
            hook = -> { @later = Order.find(2); @later.lock! }
            blk = proc { @also_later = Order.count }
            defined?(Order.update_all(a: 1))
            def inner
              @nested = Order.find(3)
            end
          end

          def call(params)
            params.delete(:key)
          end
        end
      RUBY

      expect(described_class.scan(source)).to be_nil
    end
  end
end
