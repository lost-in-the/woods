# frozen_string_literal: true

require 'spec_helper'
require 'open3'

RSpec.describe 'release review guard' do
  let(:script) { File.expand_path('../../script/validate-release-review', __dir__) }
  let(:sha) { 'a' * 40 }

  def validate(reviewed: sha, candidate: sha)
    Open3.capture3({ 'RELEASE_REVIEWED_SHA' => reviewed, 'RELEASE_SHA' => candidate }, script)
  end

  it 'accepts a full sign-off SHA for the exact candidate' do
    stdout, stderr, status = validate
    expect(status).to be_success
    expect(stdout).to include('matches the release candidate')
    expect(stderr).to be_empty
  end

  it 'requires a maintainer sign-off and does not echo malformed input' do
    [nil, '', 'a' * 39, "#{sha}\nprivate-detail", sha.upcase].each do |input|
      stdout, stderr, status = validate(reviewed: input)
      expect(status).not_to be_success
      expect(stdout).to be_empty
      expect(stderr).to eq("Release review requires a full maintainer-reviewed SHA in RELEASE_REVIEWED_SHA.\n")
    end
  end

  it 'refuses a stale sign-off when the candidate changes' do
    _stdout, stderr, status = validate(candidate: 'b' * 40)
    expect(status).not_to be_success
    expect(stderr).to include('does not match')
  end

  it 'refuses an unresolved release candidate' do
    _stdout, stderr, status = validate(candidate: nil)
    expect(status).not_to be_success
    expect(stderr).to include('full candidate SHA')
  end
end
