# frozen_string_literal: true

require 'spec_helper'
require 'set'
require 'woods/extraction/early_cutoff'

RSpec.describe Woods::Extraction::EarlyCutoff do
  def unit_json(loc: 10, deps: [{ 'type' => 'model', 'target' => 'Account', 'via' => 'belongs_to' }],
                callbacks: [{ 'type' => 'before', 'event' => 'save', 'filter' => 'sync' }])
    {
      'type' => 'model',
      'identifier' => 'User',
      'file_path' => 'app/models/user.rb',
      'namespace' => nil,
      'dependencies' => deps,
      'metadata' => {
        'table_name' => 'users',
        'loc' => loc,
        'source_line_map' => { '1' => 1 },
        'method_table' => [{ 'name' => 'greet', 'line' => 5 }],
        'callbacks' => callbacks
      }
    }
  end

  it 'ignores internal body-only metadata fields in contract_digest' do
    expect(described_class.contract_digest(unit_json(loc: 10)))
      .to eq(described_class.contract_digest(unit_json(loc: 42)))
  end

  it 'changes contract_digest when dependencies or external metadata change' do
    base = described_class.contract_digest(unit_json)
    with_new_dep = described_class.contract_digest(
      unit_json(deps: [{ 'type' => 'service', 'target' => 'NotifyService', 'via' => 'code_reference' }])
    )
    with_new_cb = described_class.contract_digest(
      unit_json(callbacks: [{ 'type' => 'after', 'event' => 'commit', 'filter' => 'sync' }])
    )

    expect(with_new_dep).not_to eq(base)
    expect(with_new_cb).not_to eq(base)
  end

  it 'cuts off propagation only when declarations, owners, eligibility, vias, and contracts match' do
    contract = described_class.contract_digest(unit_json)
    snapshot = {
      before_decl: 'decl-sha',
      before_owners: [['User', :model]],
      single_type: { 'User' => true },
      blocked: { 'User' => false },
      contracts: { 'User' => contract }
    }

    expect(
      described_class.cut_off?(
        snapshot,
        after_owners: [['User', :model]],
        after_contracts: { 'User' => contract },
        after_decl: 'decl-sha',
        processed_ids: Set['User']
      )
    ).to be(true)

    expect(
      described_class.cut_off?(
        snapshot,
        after_owners: [['User', :model]],
        after_contracts: { 'User' => contract },
        after_decl: 'decl-sha-changed',
        processed_ids: Set['User']
      )
    ).to be(false)

    expect(
      described_class.cut_off?(
        snapshot.merge(blocked: { 'User' => true }),
        after_owners: [['User', :model]],
        after_contracts: { 'User' => contract },
        after_decl: 'decl-sha',
        processed_ids: Set['User']
      )
    ).to be(false)

    expect(
      described_class.cut_off?(
        snapshot,
        after_owners: [['User', :model]],
        after_contracts: { 'User' => contract },
        after_decl: 'decl-sha',
        processed_ids: Set.new
      )
    ).to be(false)
  end
end
