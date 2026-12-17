# frozen_string_literal: true

require 'spec_helper'
require 'woods/impact/range_diff'

RSpec.describe Woods::Impact::RangeDiff, 'direct relationship changes' do
  let(:identity) { %w[Post model] }

  def unit(dependencies)
    { 'source_code' => '', 'type' => 'model', 'metadata' => {}, 'dependencies' => dependencies }
  end

  def edge(target, type: 'job', via: 'enqueue')
    { 'target' => target, 'type' => type, 'via' => via }
  end

  def changes(before, after)
    described_class.new({ identity => unit(before) }, { identity => unit(after) }).changes.first
                   .fetch('relationship_changes')
  end

  it 'reports a replacement even when the relationship count stays the same' do
    old = edge('OldJob')
    added = edge('NewJob')

    expect(changes([old], [added])).to eq('coverage' => 'complete',
                                          'removed' => [old], 'added' => [added],
                                          'removed_count' => 1, 'added_count' => 1)
  end

  it 'does not collapse named mechanisms or typed destinations that share a name' do
    previous = edge('Shared', type: 'service', via: 'call')
    current = edge('Shared', type: 'job', via: 'enqueue')
    expect(changes([previous], [current])).to include('removed' => [previous], 'added' => [current])
  end

  it 'ignores ordering and duplicate identities' do
    old = edge('OldJob')
    new_edge = edge('NewJob')
    expect(changes([old, new_edge], [new_edge, old, old])).to include('removed_count' => 0, 'added_count' => 0)
  end

  it 'does not claim a change when either endpoint contains unsupported records' do
    expect(changes(['OldJob'], [edge('NewJob')])).to eq('coverage' => 'unavailable')
  end

  it 'bounds the output without hiding the total' do
    after = (1..30).map { |n| edge(format('Job%02d', n)) }
    result = changes([], after.reverse)
    expect(result).to include('coverage' => 'truncated', 'added_count' => 30)
    expect(result['added']).to eq(after.first(20))
  end
end
