# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'tmpdir'

RSpec.describe FakeGh do
  around do |example|
    Dir.mktmpdir('woods-fake-gh') do |directory|
      @gh = File.join(described_class.write_env_shim(directory), 'gh')
      example.run
    end
  end

  def call_run_route(path)
    env = { 'GH_RUN_JSON' => '{"id":12345}', 'GH_JOBS_JSON' => '{"jobs":[]}',
            'GH_ARTIFACTS_JSON' => '{"artifacts":[]}', 'GH_API_LOG' => nil }
    endpoint = "/repos/lost-in-the/woods/actions/runs/#{path}"
    Open3.capture3(env, @gh, 'api', '--paginate', '--slurp', endpoint)
  end

  {
    '12345' => '{"id":12345}',
    '12345/jobs?per_page=100' => '[{"jobs":[]}]',
    '12345/artifacts?per_page=100' => '[{"artifacts":[]}]'
  }.each do |path, payload|
    it "serves the exact run route #{path}" do
      stdout, stderr, status = call_run_route(path)
      expect(status).to be_success, stderr
      expect(stdout).to eq(payload)
    end
  end

  %w[abc 12x 12+3 /jobs?per_page=100 12x/artifacts?per_page=100
     nested/123/jobs?per_page=100 123/jobsXper_page=100
     123/jobs 123/artifacts?per_page=1000 123/artifacts?per_page=100&extra=1 123/].each do |path|
    it "rejects the malformed run route #{path}" do
      stdout, stderr, status = call_run_route(path)
      expect(status.exitstatus).to eq(1)
      expect(stderr).to include("unexpected endpoint: /repos/lost-in-the/woods/actions/runs/#{path}")
      expect(stdout).to be_empty
    end
  end
end
