# frozen_string_literal: true

require 'spec_helper'
require_relative '../../script/release_profile'

RSpec.describe 'Pending security maintenance profiles' do
  {
    'v1.6.5' => ['v1.6.4', '11672856b09d30b9fb3ac40c17aa336e795b91e7'],
    'v2.1.1' => ['v2.1.0', 'cdd330f709cca9f47302390799641b986f08e213']
  }.each do |tag, (base_tag, base_sha)|
    it "keeps #{tag} disabled with its own immutable base and maintenance branch" do
      profile = ReleaseProfile.maintenance_profile(tag)
      expect(profile).to include(base_tag: base_tag, base: base_sha, approved_sha: nil,
                                 branch: "release/#{tag.delete_prefix('v')}")
      [base_sha, 'a' * 40, ReleaseProfile::MAINTENANCE_APPROVED_SHA].each do |candidate|
        expect { ReleaseProfile.validate_candidate!(tag, candidate) }
          .to raise_error(ReleaseProfile::Error, /disabled until/)
      end
    end
  end

  it 'retains the exact legacy jobs and SDK floor without applying them to v2' do
    expect(ReleaseProfile.exact_ci_jobs('v1.6.5')).to eq(ReleaseProfile::V1_PATCH_JOBS)
    expect(ReleaseProfile.package_mcp_floor('v1.6.5')).to eq('0.23.0')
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

  it 'does not authorize alternate versions, prerelease spellings, or v2.0.2' do
    %w[v1.6.5.alpha v1.6.5.rc1 v2.0.2 v2.1.1.alpha v2.1.1.rc1 v1.6.6 v2.1.2].each do |tag|
      expect(ReleaseProfile.maintenance?(tag)).to be(false)
    end
  end
end
