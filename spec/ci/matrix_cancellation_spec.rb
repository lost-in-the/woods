# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'yaml'

RSpec.describe 'CI matrix cancellation' do
  let(:jobs) do
    YAML.safe_load_file(File.expand_path('../../.github/workflows/ci.yml', __dir__), aliases: true).fetch('jobs')
  end

  %w[test rails-matrix].each do |id|
    it "cancels siblings only on pull requests in #{id}" do
      expect(jobs.fetch(id).dig('strategy', 'fail-fast')).to eq("${{ github.event_name == 'pull_request' }}")
    end
  end

  it 'protects rails-required from failures in the other Rails matrix rows' do
    job = jobs.fetch('rails-required')
    expect(job).not_to have_key('needs')
    expect(job.dig('strategy', 'fail-fast')).to be(false)
    expect(job.dig('strategy', 'matrix', 'include')).to contain_exactly(a_hash_including('rails' => '7.2'))
    expect(jobs.fetch('rails-matrix').dig('strategy', 'matrix', 'include')).not_to include(
      a_hash_including('rails' => '7.2')
    )
    expect(job.fetch('steps')).to eq(jobs.fetch('rails-matrix').fetch('steps'))
    expect(job.fetch('name')).to eq(jobs.fetch('rails-matrix').fetch('name'))
    expect(job.fetch('env')).to eq(jobs.fetch('rails-matrix').fetch('env'))
    expect(job.fetch('runs-on')).to eq(jobs.fetch('rails-matrix').fetch('runs-on'))
  end

  it 'protects Ruby 3.3 coverage shards and test-required from failures in other Ruby rows' do
    shard_ids = %w[test-required-shard-1 test-required-shard-2]
    shard_ids.each_with_index do |id, idx|
      shard = jobs.fetch(id)
      expect(shard).not_to have_key('needs')
      expect(shard.fetch('name')).to eq("Unit specs (Ruby 3.3, shard #{idx + 1}/2)")
      expect(shard.fetch('runs-on')).to eq(jobs.fetch('test').fetch('runs-on'))
      expect(shard.fetch('env')).to include('WOODS_PUMA_REQ' => '~> 8.0, != 8.1.0',
                                            'WOODS_PARALLEL_NODE_INDEX' => (idx + 1).to_s,
                                            'WOODS_PARALLEL_NODE_TOTAL' => '2')
      expect(shard.fetch('outputs')).to have_key('artifact-name')
    end

    required = jobs.fetch('test-required')
    expect(required.fetch('needs')).to contain_exactly(*shard_ids)
    expect(required.fetch('if')).to eq('${{ !cancelled() }}')
    expect(required.dig('strategy', 'fail-fast')).to be(false)
    expect(required.dig('strategy', 'matrix', 'include')).to contain_exactly(a_hash_including('ruby-version' => '3.3'))
    expect(jobs.fetch('test').dig('strategy', 'matrix', 'include')).not_to include(
      a_hash_including('ruby-version' => '3.3')
    )
    expect(required.fetch('name')).to eq(jobs.fetch('test').fetch('name'))
    expect(required.fetch('env')).to eq(jobs.fetch('test').fetch('env'))
    expect(required.fetch('runs-on')).to eq(jobs.fetch('test').fetch('runs-on'))
  end

  it 'schedules each supported unit row exactly once' do
    rows = %w[test test-required].flat_map { |id| jobs.fetch(id).dig('strategy', 'matrix', 'include') }
    expect(rows.map { |row| row.fetch('ruby-version') }).to contain_exactly('3.0', '3.1', '3.2', '3.3', '3.4', '4.0')
  end

  it 'retains the required retrieval, coverage upload, and optional Rails fixture steps' do
    unit_steps = jobs.fetch('test-required').fetch('steps')
    expect(unit_steps).to include(a_hash_including('name' => 'Gate captured real-model retrieval quality'))
    expect(unit_steps).to include(a_hash_including('name' => 'Run tests with coverage'))
    expect(unit_steps).to include(a_hash_including('name' => 'Publish SimpleCov report',
                                                   'if' => "${{ env.WOODS_CI_ROW_ACTIVE == 'true' && !cancelled() && " \
                                                           "steps.collate.outcome != 'skipped' }}"))
    verify_step = unit_steps.find { |step| step['name'] == 'Require coverage shards to succeed' }
    expect(verify_step).not_to be_nil
    expect(verify_step.fetch('env')).to eq('SHARD_1_RESULT' => '${{ needs.test-required-shard-1.result }}',
                                           'SHARD_2_RESULT' => '${{ needs.test-required-shard-2.result }}',
                                           'COLLATE_OUTCOME' => '${{ steps.collate.outcome }}')
    %w[success failure cancelled skipped].repeated_permutation(3) do |s1, s2, collate|
      _, status = Open3.capture2e(
        { 'SHARD_1_RESULT' => s1, 'SHARD_2_RESULT' => s2, 'COLLATE_OUTCOME' => collate },
        'bash', '-c', verify_step.fetch('run')
      )
      expect(status.success?).to eq(s1 == 'success' && s2 == 'success' && collate == 'success')
    end
    rails_required_commands = jobs.fetch('rails-required').fetch('steps').filter_map { |step| step['run'] }.join("\n")
    expect(rails_required_commands).to include('spec/integration/library_contributors_spec.rb')

    fixtures_job = jobs.fetch('rails-fixtures')
    expect(fixtures_job).not_to have_key('needs')
    fixture_commands = fixtures_job.fetch('steps').filter_map { |step| step['run'] }.join("\n")
    expect(fixture_commands).to include('spec/integration/incremental_runtime_spec.rb',
                                        'spec/integration/state_machine_forms_spec.rb',
                                        'spec/integration/transition_callback_forms_spec.rb',
                                        'spec/integration/component_ownership_spec.rb')
  end

  it 'fails the coverage check unless both unit jobs succeed' do
    coverage = jobs.fetch('coverage')
    expect(coverage.fetch('needs')).to contain_exactly('test', 'test-required')
    expect(coverage.fetch('if')).to eq('${{ !cancelled() }}')
    step = coverage.fetch('steps').fetch(0)
    expect(step.fetch('env')).to eq('TEST_RESULT' => '${{ needs.test.result }}',
                                    'REQUIRED_RESULT' => '${{ needs.test-required.result }}')
    %w[success failure cancelled skipped].repeated_permutation(2) do |matrix_result, required_result|
      _, status = Open3.capture2e({ 'TEST_RESULT' => matrix_result, 'REQUIRED_RESULT' => required_result },
                                  'bash', '-c', step.fetch('run'))
      expect(status.success?).to eq(matrix_result == 'success' && required_result == 'success')
    end
  end
end
