# frozen_string_literal: true

require 'spec_helper'
require 'timeout'
require 'woods/retrieval/query_classifier'

# Ruby 3.2+ memoizes backtracking, which hides polynomial patterns; the
# timeout still catches them, and Ruby < 3.2 runs under a wall-clock budget.
RSpec.describe Woods::Retrieval::QueryClassifier do
  subject(:classifier) { described_class.new }

  def within_budget(&block)
    if Regexp.respond_to?(:timeout=)
      previous = Regexp.timeout
      Regexp.timeout = 1.0
      begin
        block.call
      ensure
        Regexp.timeout = previous
      end
    else
      Timeout.timeout(5, &block)
    end
  end

  # rubocop:disable Layout/LineLength
  legacy_framework = /\b(how does rails|what does rails|rails .+ work|work.+\brails\b|in rails\b|activerecord|actioncontroller|activejob|actionmailer|actioncable|actiontext|activestorage|solid_queue|solid_cache|solid_cable|kamal|propshaft|importmap|hotwire|turbo|stimulus|zeitwerk)\b/i
  legacy_schedule = /\b(schedule[dr]?|recurring|cron|periodic|every\s+\d|daily|hourly|weekly|solid.?queue.*recur|sidekiq.?cron|whenever)\b/i
  # rubocop:enable Layout/LineLength

  it 'recognizes framework phrasing exactly as the backtracking alternatives did' do
    pattern = described_class::INTENT_PATTERNS.fetch(:framework)
    queries = ['how do rails callbacks work', 'rails does work', 'rails  work', 'rails work', 'work in rails',
               'workrails', 'work rails', 'worker rails', 'rails x working', 'RAILS things WORK?',
               "rails things\nwork", "trails callbacks work\nrails callbacks work", 'work, then rails',
               'homework on rails', 'rails rails work work', 'work x railsy', 'x rails y work z',
               'how does rails boot', 'what is zeitwerk', 'in rails', 'turbo frames', 'a plain question', '']

    queries.each { |query| expect(query.match?(pattern)).to eq(query.match?(legacy_framework)), query.inspect }
  end

  it 'recognizes scheduled-job phrasing exactly as the backtracking alternative did' do
    pattern = described_class::TARGET_PATTERNS.fetch(:scheduled_job)
    queries = ['solid queue recurring', 'solidqueue recur', 'solid_queue tasks that recur', 'solid queue',
               'solid  queue recur', "solid queue\nrecur", 'unsolid queue recur', 'solid queue recurx',
               'SOLID-QUEUE now RECUR', 'solid queue solid queue recur', 'recur solid queue', 'solidqueuerecur',
               'every 5 minutes', 'the scheduler', 'sidekiq cron', 'a plain question', '']

    queries.each { |query| expect(query.match?(pattern)).to eq(query.match?(legacy_schedule)), query.inspect }
  end

  it 'keeps every framework and scheduled-job alternative eligible for linear-time matching' do
    unless Regexp.respond_to?(:linear_time?) && Regexp.linear_time?(/(?>[^\n]*?a)b/)
      skip 'Regexp.linear_time? needs Ruby 3.3+ for atomic groups'
    end

    patterns = [described_class::INTENT_PATTERNS.fetch(:framework),
                described_class::TARGET_PATTERNS.fetch(:scheduled_job)]
    patterns.each { |pattern| expect(Regexp.linear_time?(pattern)).to be(true), pattern.inspect }
  end

  it 'classifies repeated leads without a tail in linear time' do
    schedule = described_class::TARGET_PATTERNS.fetch(:scheduled_job)
    within_budget do
      expect(classifier.classify('rails ' * 50_000).intent).to eq(:understand)
      expect(classifier.classify('work ' * 50_000).intent).to eq(:understand)
      expect(classifier.classify("#{'rails x wor ' * 10_000}k").intent).to eq(:understand)
      expect(classifier.classify("rails \n" * 50_000).intent).to eq(:understand)
      expect(classifier.classify("#{'rails ' * 50_000}x work").intent).to eq(:framework)
      expect(classifier.classify('solidqueue ' * 50_000).target_type).to be_nil
      expect(schedule.match?('solid queue ' * 50_000)).to be(false)
      expect(schedule.match?("#{'solidqueue recu ' * 10_000}r")).to be(false)
      expect(schedule.match?("#{'solid queue ' * 50_000}recur")).to be(true)
    end
  end
end
