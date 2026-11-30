# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'

# Companion to release_validator_spec.rb's CI-run-validation coverage: this
# file owns the artifact-identity resolution (Task 10) added on top of that
# contract. Kept separate, with its own fake `gh` and env builders, because
# release_validator_spec.rb is off-limits for this change.
RSpec.describe 'release artifact identity resolution' do
  let(:run_validator) { File.expand_path('../../script/validate-release-run', __dir__) }
  let(:release_sha) { 'a' * 40 }
  let(:artifact_name) { "woods-release-#{release_sha}" }

  def ci_run(overrides = {})
    {
      'id' => 12_345,
      'workflow_id' => 678,
      'path' => '.github/workflows/ci.yml',
      'conclusion' => 'success',
      'event' => 'push',
      'head_branch' => 'v2.0.0',
      'head_sha' => release_sha,
      'repository' => { 'full_name' => 'lost-in-the/woods' },
      'head_repository' => { 'full_name' => 'lost-in-the/woods' }
    }.merge(overrides)
  end

  # Trusted-CI-contract job set (Task 10 workflow/job contract) and a
  # protected release environment. Additive defaults so artifact-resolution
  # scenarios below, which never mention these two checks, keep exercising
  # only artifact overrides.
  def default_jobs_json
    JSON.generate(
      'jobs' => [
        { 'name' => 'Unit specs (Ruby 4.0)', 'conclusion' => 'success' },
        { 'name' => 'Booted extraction (Ruby 4.0 / Rails 8.1)', 'conclusion' => 'success' },
        { 'name' => 'Live backends (pgvector + Qdrant + Solid Cache + Redis)', 'conclusion' => 'success' },
        { 'name' => 'MCP transports (official clients)', 'conclusion' => 'success' },
        { 'name' => 'Minimum runtime dependencies (Ruby 3.0)', 'conclusion' => 'success' },
        { 'name' => 'Artifact readers under a POSIX locale', 'conclusion' => 'success' },
        { 'name' => 'Packaged gem smoke', 'conclusion' => 'success' },
        { 'name' => 'CI gate', 'conclusion' => 'success' },
        { 'name' => 'coverage', 'conclusion' => 'success' },
        { 'name' => 'security', 'conclusion' => 'success' },
        { 'name' => 'lint', 'conclusion' => 'success' },
        { 'name' => 'build', 'conclusion' => 'success' }
      ]
    )
  end

  def default_environment_json
    JSON.generate('protection_rules' => [{ 'type' => 'required_reviewers' }], 'can_admins_bypass' => false)
  end

  def artifact(overrides = {})
    {
      'id' => 987_654,
      'name' => artifact_name,
      'digest' => "sha256:#{'b' * 64}"
    }.merge(overrides)
  end

  def fake_gh_script
    <<~'RUBY'
      #!/usr/bin/env ruby
      require 'json'
      endpoint = ARGV.fetch(-1)
      File.open(ENV.fetch('GH_API_LOG'), 'a') { |file| file.puts(endpoint) }
      slurp = lambda do |raw|
        abort("expected --paginate --slurp for #{endpoint}") unless ARGV.include?('--paginate') && ARGV.include?('--slurp')
        parsed = JSON.parse(raw)
        JSON.generate(parsed.is_a?(Array) ? parsed : [parsed])
      end
      case endpoint
      when %r{/actions/runs/\d+/artifacts\?per_page=100\z} then print slurp.call(ENV.fetch('GH_ARTIFACTS_JSON'))
      when %r{/actions/runs/\d+/jobs\?per_page=100\z} then print slurp.call(ENV.fetch('GH_JOBS_JSON'))
      when %r{/actions/runs/\d+\z} then print ENV.fetch('GH_RUN_JSON')
      when %r{/actions/workflows/ci\.yml\z} then print ENV.fetch('GH_WORKFLOW_JSON')
      when %r{/environments/release\z} then print ENV.fetch('GH_ENVIRONMENT_JSON')
      else abort("unexpected endpoint: #{endpoint}")
      end
    RUBY
  end

  def write_fake_gh(directory)
    fake_bin = File.join(directory, 'bin')
    FileUtils.mkdir_p(fake_bin)
    gh = File.join(fake_bin, 'gh')
    File.write(gh, fake_gh_script)
    FileUtils.chmod(0o755, gh)
    fake_bin
  end

  def artifacts_payload(artifacts, artifact_pages)
    artifact_pages ? artifact_pages.map { |page| { 'artifacts' => page } } : { 'artifacts' => artifacts }
  end

  def validate_ci_run(run: ci_run,
                      workflow: { 'id' => 678, 'path' => '.github/workflows/ci.yml', 'name' => 'CI' },
                      artifacts: [artifact],
                      artifact_pages: nil)
    Dir.mktmpdir('woods-artifact-resolution') do |directory|
      env = {
        'PATH' => "#{write_fake_gh(directory)}:#{ENV.fetch('PATH')}", 'CI_RUN_ID' => '12345',
        'RELEASE_TAG' => 'v2.0.0', 'GITHUB_REPOSITORY' => 'lost-in-the/woods',
        'GITHUB_OUTPUT' => File.join(directory, 'github-output'), 'GH_API_LOG' => File.join(directory, 'gh-api.log'),
        'GH_RUN_JSON' => JSON.generate(run), 'GH_WORKFLOW_JSON' => JSON.generate(workflow),
        'GH_JOBS_JSON' => default_jobs_json, 'GH_ENVIRONMENT_JSON' => default_environment_json,
        'GH_ARTIFACTS_JSON' => JSON.generate(artifacts_payload(artifacts, artifact_pages))
      }

      stdout, stderr, status = Open3.capture3(env, 'ruby', run_validator)
      outputs = File.exist?(env['GITHUB_OUTPUT']) ? File.read(env['GITHUB_OUTPUT']) : ''
      calls = File.exist?(env['GH_API_LOG']) ? File.readlines(env['GH_API_LOG'], chomp: true) : []
      return stdout, stderr, status, outputs, calls
    end
  end

  it 'resolves the run-scoped artifact by name to an immutable id and digest' do
    _stdout, stderr, status, outputs, calls = validate_ci_run

    expect(status).to be_success, stderr
    expect(calls).to include('/repos/lost-in-the/woods/actions/runs/12345/artifacts?per_page=100')
    lines = outputs.lines(chomp: true)
    expect(lines).to include(
      "artifact-name=#{artifact_name}",
      'artifact-id=987654',
      "artifact-digest=sha256:#{'b' * 64}"
    )
  end

  it 'fails closed when no artifact in the run matches the expected name' do
    _stdout, stderr, status, _outputs, _calls = validate_ci_run(artifacts: [artifact('name' => 'unrelated-artifact')])

    expect(status).not_to be_success
    expect(stderr).to include("no artifact named #{artifact_name} exists in CI run 12345")
  end

  it 'fails closed when more than one artifact in the run matches the expected name' do
    _stdout, stderr, status, _outputs, _calls = validate_ci_run(
      artifacts: [artifact, artifact('id' => 987_655)]
    )

    expect(status).not_to be_success
    expect(stderr).to include("2 artifacts named #{artifact_name} exist in CI run 12345, expected exactly one")
  end

  it 'fails closed when the resolved artifact is expired' do
    _stdout, stderr, status, outputs, _calls = validate_ci_run(artifacts: [artifact('expired' => true)])

    expect(status).not_to be_success
    expect(stderr).to include("artifact #{artifact_name} (id 987654) in CI run 12345 is expired")
    expect(outputs).to be_empty
  end

  it 'resolves the expected artifact from a later page of paginated artifact responses' do
    page_one = Array.new(30) { |index| artifact('id' => 1000 + index, 'name' => "other-artifact-#{index}") }
    page_two = [artifact('id' => 987_654, 'expired' => false)]

    _stdout, stderr, status, outputs, _calls = validate_ci_run(artifact_pages: [page_one, page_two])

    expect(status).to be_success, stderr
    expect(outputs.lines(chomp: true)).to include('artifact-id=987654')
  end

  it 'fails closed when duplicate matching artifacts span multiple pages' do
    page_one = [artifact('id' => 987_654)]
    page_two = [artifact('id' => 987_655)]

    _stdout, stderr, status, outputs, _calls = validate_ci_run(artifact_pages: [page_one, page_two])

    expect(status).not_to be_success
    expect(stderr).to include("2 artifacts named #{artifact_name} exist in CI run 12345, expected exactly one")
    expect(outputs).to be_empty
  end

  it 'fails closed rather than trusting the co-shipped .sha256 when the API omits a digest' do
    _stdout, stderr, status, _outputs, _calls = validate_ci_run(artifacts: [artifact('digest' => nil)])

    expect(status).not_to be_success
    expect(stderr).to include("artifact #{artifact_name} (id 987654) in CI run 12345 has no digest")
    expect(stderr).to include('refusing to fall back to the artifact-internal .sha256 file')
  end
end
