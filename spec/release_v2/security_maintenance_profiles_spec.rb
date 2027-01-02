# frozen_string_literal: true

require 'spec_helper'
require_relative '../../script/release_profile'

RSpec.describe 'Approved 1.6.5 and 2.1.1 security maintenance profiles' do
  {
    'v1.6.5' => [
      'v1.6.4',
      '11672856b09d30b9fb3ac40c17aa336e795b91e7',
      '72df35f87ec41f1706d564acacebbf1b8ed65118'
    ],
    'v2.1.1' => [
      'v2.1.0',
      'cdd330f709cca9f47302390799641b986f08e213',
      '8b576a70f463da18d441b8c09db3728cb06a535f'
    ]
  }.each do |tag, (base_tag, base_sha, approved_sha)|
    it "pins #{tag} to its reviewed candidate SHA with its own immutable base and maintenance branch" do
      profile = ReleaseProfile.maintenance_profile(tag)
      expect(profile).to include(base_tag: base_tag, base: base_sha, approved_sha: approved_sha,
                                 branch: "release/#{tag.delete_prefix('v')}")
      expect { ReleaseProfile.validate_candidate!(tag, approved_sha) }.not_to raise_error
      [base_sha, 'a' * 40, ReleaseProfile::MAINTENANCE_APPROVED_SHA].each do |candidate|
        expect { ReleaseProfile.validate_candidate!(tag, candidate) }
          .to raise_error(ReleaseProfile::Error, /differs from the approved maintenance SHA/)
      end
    end
  end

  it 'retains the exact legacy jobs and SDK floor without applying them to v2' do
    expect(ReleaseProfile.exact_ci_jobs('v1.6.5')).to eq(ReleaseProfile::V1_PATCH_JOBS)
    expect(ReleaseProfile.package_mcp_floor('v1.6.5')).to eq('1.2.0')
    expect(ReleaseProfile.package_spec('v1.6.5')).to eq('spec/integration/maintenance_packaged_gem_spec.rb')

    expect(ReleaseProfile.exact_ci_jobs('v2.1.1')).to be_nil
    expect(ReleaseProfile.package_mcp_floor('v2.1.1')).to eq('')
    expect(ReleaseProfile.package_spec('v2.1.1')).to eq('spec/integration/packaged_gem_spec.rb')
  end

  it 'keeps published maintenance pins unchanged' do
    expect(ReleaseProfile::MAINTENANCE_APPROVED_SHA).to eq('60d6b7c4a3ddc421073f1fb57a7249eccb77826e')
    expect(ReleaseProfile::V1_PATCH_APPROVED_SHA).to eq('11672856b09d30b9fb3ac40c17aa336e795b91e7')
    expect(ReleaseProfile::V2_MAINTENANCE_APPROVED_SHA).to eq('07442a730c3d8f305711d81b3242bcb136433bd3')
  end

  it 'pins v1.6.6 and v2.1.2 to their reviewed candidate SHAs on their own maintenance branches' do
    {
      'v1.6.6' => [
        'v1.6.5',
        '72df35f87ec41f1706d564acacebbf1b8ed65118',
        'f6e4cdd9f242f1fefa8d5c353b2e9275d2239e17'
      ],
      'v2.1.2' => [
        'v2.1.1',
        '8b576a70f463da18d441b8c09db3728cb06a535f',
        '98caed3b929672655db0962ecbca8acbe9813999'
      ]
    }.each do |tag, (base_tag, base_sha, approved_sha)|
      profile = ReleaseProfile.maintenance_profile(tag)
      expect(profile).to include(base_tag: base_tag, base: base_sha, approved_sha: approved_sha,
                                 branch: "release/#{tag.delete_prefix('v')}")
      expect { ReleaseProfile.validate_candidate!(tag, approved_sha) }.not_to raise_error
      [base_sha, 'a' * 40, ReleaseProfile::V1_SECURITY_APPROVED_SHA].each do |candidate|
        expect { ReleaseProfile.validate_candidate!(tag, candidate) }
          .to raise_error(ReleaseProfile::Error, /differs from the approved maintenance SHA/)
      end
    end
    expect(ReleaseProfile.exact_ci_jobs('v1.6.6')).to eq(ReleaseProfile::V1_PATCH_JOBS)
    expect(ReleaseProfile.package_mcp_floor('v1.6.6')).to eq('1.2.0')
    expect(ReleaseProfile.package_spec('v1.6.6')).to eq('spec/integration/maintenance_packaged_gem_spec.rb')
    expect(ReleaseProfile.exact_ci_jobs('v2.1.2')).to be_nil
    expect(ReleaseProfile.package_mcp_floor('v2.1.2')).to eq('')
    expect(ReleaseProfile.package_spec('v2.1.2')).to eq('spec/integration/packaged_gem_spec.rb')
  end

  it 'preserves frozen historical v2 CI prefix contracts without requiring newer jobs' do
    expect(ReleaseProfile.required_ci_jobs('v2.0.1')).to eq(ReleaseProfile::V2_MAINTENANCE_REQUIRED_CI_JOBS)
    expect(ReleaseProfile.required_ci_jobs('v2.0.1').keys)
      .not_to include('ci-gate', 'rails-fixtures', 'test-required-shard-1', 'test-required-shard-2')

    %w[v2.1.1 v2.1.2].each do |tag|
      expect(ReleaseProfile.required_ci_jobs(tag)).to eq(ReleaseProfile::V21_SECURITY_REQUIRED_CI_JOBS)
      expect(ReleaseProfile.required_ci_jobs(tag).keys).to include('ci-gate')
      expect(ReleaseProfile.required_ci_jobs(tag).keys)
        .not_to include('rails-fixtures', 'test-required-shard-1', 'test-required-shard-2')
    end

    %w[v2.2.0 v2.3.0 v1.6.5].each do |tag|
      expect(ReleaseProfile.required_ci_jobs(tag)).to be_nil
    end
  end

  it 'does not authorize alternate versions, prerelease spellings, or v2.0.2' do
    %w[v1.6.5.alpha v1.6.5.rc1 v1.6.6.alpha v2.0.2 v2.1.1.alpha v2.1.1.rc1 v2.1.2.alpha v1.6.7 v2.1.3].each do |tag|
      expect(ReleaseProfile.maintenance?(tag)).to be(false)
    end
  end
end
