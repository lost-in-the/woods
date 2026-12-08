# frozen_string_literal: true

require 'spec_helper'
require 'woods/extracted_unit'
require 'woods/extraction/fork_pool'

module ForkPoolSpecFixtures
  class AlphaExtractor
    attr_reader :warnings

    def initialize
      @warnings = ['alpha notice']
    end

    def extract_all
      unit = Woods::ExtractedUnit.new(type: :service, identifier: 'AlphaService', file_path: 'app/services/alpha.rb')
      unit.source_code = 'class AlphaService; end'
      [unit]
    end
  end

  class BetaExtractor
    def extract_all
      unit = Woods::ExtractedUnit.new(type: :poro, identifier: 'BetaPoro', file_path: 'app/models/beta.rb')
      unit.source_code = 'class BetaPoro; end'
      [unit]
    end
  end

  class UnmarshalableExtractor
    def extract_all
      unit = Woods::ExtractedUnit.new(type: :poro, identifier: 'ProcPoro', file_path: 'app/models/proc_poro.rb')
      unit.metadata = { callback: -> { :hi } }
      [unit]
    end
  end

  class FailingExtractor
    def extract_all
      raise 'boom in child'
    end
  end
end

RSpec.describe Woods::Extraction::ForkPool do
  describe '.partition' do
    it 'balances heavier families across buckets via LPT bin packing' do
      families = [
        [:models, ForkPoolSpecFixtures::AlphaExtractor],
        [:controllers, ForkPoolSpecFixtures::BetaExtractor],
        [:views, ForkPoolSpecFixtures::AlphaExtractor],
        [:services, ForkPoolSpecFixtures::BetaExtractor]
      ]

      buckets = described_class.partition(families, 2)
      expect(buckets.size).to eq(2)
      expect(buckets.flatten(1).map(&:first)).to contain_exactly(:models, :controllers, :views, :services)
      # models (100) lands separately from controllers (60) + views (50)
      models_bucket = buckets.find { |b| b.any? { |type, _| type == :models } }
      expect(models_bucket.map(&:first)).not_to include(:controllers)
    end
  end

  describe '.eligible?' do
    let(:families) do
      [
        [:services, ForkPoolSpecFixtures::AlphaExtractor],
        [:poros, ForkPoolSpecFixtures::BetaExtractor]
      ]
    end

    it 'returns false when WOODS_FORK_EXTRACTION=0' do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with('WOODS_FORK_EXTRACTION', nil).and_return('0')
      expect(described_class.eligible?(families)).to be(false)
    end

    it 'returns false when arbitrary background Ruby threads are alive' do
      allow(Thread).to receive(:list).and_return([Thread.current, double('BackgroundThread', name: 'puma srv')])
      expect(described_class.eligible?(families)).to be(false)
    end

    it 'allows the idle AR Pool Reaper thread present in Rails CLI processes' do
      allow(Thread).to receive(:list).and_return([Thread.current, double('Reaper', name: 'AR Pool Reaper')])
      allow(described_class).to receive(:worker_count).and_return(2)
      expect(described_class.eligible?(families)).to be(true) if Process.respond_to?(:fork)
    end

    it 'returns false when any extractor class is anonymous' do
      anon = Class.new
      expect(described_class.eligible?([[:services, anon], [:poros, ForkPoolSpecFixtures::BetaExtractor]])).to be(false)
    end
  end

  describe '.run', if: Process.respond_to?(:fork) do
    it 'executes families in forked workers and merges units, warnings, timings, rerun fallbacks, and errors' do
      families = [
        [:services, ForkPoolSpecFixtures::AlphaExtractor],
        [:poros, ForkPoolSpecFixtures::BetaExtractor],
        [:mailers, ForkPoolSpecFixtures::UnmarshalableExtractor],
        [:jobs, ForkPoolSpecFixtures::FailingExtractor]
      ]

      outcome = described_class.run(families)

      expect(outcome[:results][:services].map(&:identifier)).to eq(['AlphaService'])
      expect(outcome[:results][:poros].map(&:identifier)).to eq(['BetaPoro'])
      expect(outcome[:consumers][:services].warnings).to eq(['alpha notice'])
      expect(outcome[:timings][:services]).to be >= 0.0
      expect(outcome[:rerun]).to eq([:mailers])
      expect(outcome[:failures].map(&:first)).to eq([:jobs])
    end
  end
end
