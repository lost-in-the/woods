# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'open3'
require 'tempfile'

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
      expect(stderr).to eq("Release review requires a full maintainer-reviewed SHA.\n")
    end
  end

  def validate_dispatch(event)
    Tempfile.create('woods-review-event') do |file|
      file.write(JSON.generate(event))
      file.flush
      env = { 'GITHUB_EVENT_PATH' => file.path, 'RELEASE_SHA' => sha, 'RELEASE_REVIEWED_SHA' => sha }
      Open3.capture3(env, script, '--dispatch')
    end
  end

  it 'uses only the dispatch field in workflow mode' do
    _stdout, stderr, status = validate_dispatch('client_payload' => { 'reviewed_sha' => sha })
    expect(status).to be_success, stderr

    [{}, { 'reviewed_sha' => 123 }, { 'reviewed_sha' => "private-detail\n#{sha}" }].each do |payload|
      stdout, stderr, status = validate_dispatch('client_payload' => payload)
      expect(status).not_to be_success
      expect(stdout).to be_empty
      expect(stderr).to eq("Release review requires a full maintainer-reviewed SHA.\n")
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
