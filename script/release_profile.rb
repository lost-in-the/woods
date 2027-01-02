# frozen_string_literal: true

# Loaded from the trusted default-branch checkout, never from the candidate.
# Adding a maintenance release requires a reviewed main change. The final SHA
# pin binds the complete candidate tree, including its CI and package tests.
module ReleaseProfile # rubocop:disable Metrics/ModuleLength
  class Error < StandardError; end

  MAINTENANCE_TAG = 'v1.6.3'
  MAINTENANCE_BRANCH = 'release/1.6.3'
  MAINTENANCE_BASE = '4b40e17fd68122a70ccf00d9d2ffb8af42171d3d'
  # Reviewed protected-branch candidate; all 18 required CI jobs passed in run 35675785349.
  # Any candidate change requires a new reviewed pin and fresh tag-push CI.
  MAINTENANCE_APPROVED_SHA = '60d6b7c4a3ddc421073f1fb57a7249eccb77826e'
  MAINTENANCE_JOBS = [
    'Unit specs (Ruby 3.0)',
    'Unit specs (Ruby 3.1)',
    'Unit specs (Ruby 3.2)',
    'Unit specs (Ruby 3.3)',
    'Unit specs (Ruby 4.0)',
    'Booted extraction (Ruby 3.0 / Rails 6.0)',
    'Booted extraction (Ruby 3.0 / Rails 6.1)',
    'Booted extraction (Ruby 3.1 / Rails 7.0)',
    'Booted extraction (Ruby 3.2 / Rails 7.1)',
    'Booted extraction (Ruby 3.3 / Rails 7.2)',
    'Booted extraction (Ruby 3.3 / Rails 8.0)',
    'Booted extraction (Ruby 4.0 / Rails 8.0)',
    'Installed maintenance package (Ruby 3.0 / Rails 6.0)',
    'Installed maintenance package (Ruby 4.0 / Rails 8.1)',
    'lint', 'coverage', 'security', 'build'
  ].freeze

  V1_PATCH_TAG = 'v1.6.4'
  V1_PATCH_BRANCH = 'release/1.6.4'
  V1_PATCH_BASE = '60d6b7c4a3ddc421073f1fb57a7249eccb77826e'
  # Protected-branch CI run 36205164768 passed all 19 required jobs.
  V1_PATCH_APPROVED_SHA = '11672856b09d30b9fb3ac40c17aa336e795b91e7'
  V1_PATCH_JOBS = (MAINTENANCE_JOBS + ['Maintenance security backends']).freeze

  V2_MAINTENANCE_TAG = 'v2.0.1'
  V2_MAINTENANCE_BRANCH = 'release/2.0.1'
  V2_MAINTENANCE_BASE = '838252a79b89846937be6dbd21e283fa7cad897f'
  # Protected-branch CI run 36205538304 passed all 24 required jobs.
  V2_MAINTENANCE_APPROVED_SHA = '07442a730c3d8f305711d81b3242bcb136433bd3'
  # Frozen CI job-prefix snapshot at the v2.0.1 candidate SHA (predates ci-gate
  # and the standalone rails-fixtures job).
  V2_MAINTENANCE_REQUIRED_CI_JOBS = {
    'test' => 'Unit specs (Ruby ',
    'rails-matrix' => 'Booted extraction (Ruby ',
    'live-backends' => 'Live backends (pgvector + Qdrant + Solid Cache + Redis)',
    'http-transport' => 'MCP transports (official clients)',
    'minimum-dependencies' => 'Minimum runtime dependencies (Ruby 3.0)',
    'c-locale' => 'Artifact readers under a POSIX locale',
    'package-smoke' => 'Packaged gem smoke',
    'coverage' => 'coverage',
    'security' => 'security',
    'lint' => 'lint',
    'build' => 'build'
  }.freeze

  # Frozen CI job-prefix snapshot at the v2.1.1 / v2.1.2 candidate SHAs
  # (includes ci-gate, predates the standalone rails-fixtures job).
  V21_SECURITY_REQUIRED_CI_JOBS = {
    'test' => 'Unit specs (Ruby ',
    'rails-matrix' => 'Booted extraction (Ruby ',
    'live-backends' => 'Live backends (pgvector + Qdrant + Solid Cache + Redis)',
    'http-transport' => 'MCP transports (official clients)',
    'minimum-dependencies' => 'Minimum runtime dependencies (Ruby 3.0)',
    'c-locale' => 'Artifact readers under a POSIX locale',
    'package-smoke' => 'Packaged gem smoke',
    'ci-gate' => 'CI gate',
    'coverage' => 'coverage',
    'security' => 'security',
    'lint' => 'lint',
    'build' => 'build'
  }.freeze

  # Reviewed protected-branch candidates; exact SHA pins retain fresh tag-push
  # CI, artifact-identity, and protected-environment publication gates.
  V1_SECURITY_TAG = 'v1.6.5'
  V1_SECURITY_BRANCH = 'release/1.6.5'
  V1_SECURITY_BASE = '11672856b09d30b9fb3ac40c17aa336e795b91e7'
  # Protected-branch CI run 47970752348 passed all 19 required jobs.
  V1_SECURITY_APPROVED_SHA = '72df35f87ec41f1706d564acacebbf1b8ed65118'

  V21_SECURITY_TAG = 'v2.1.1'
  V21_SECURITY_BRANCH = 'release/2.1.1'
  V21_SECURITY_BASE = 'cdd330f709cca9f47302390799641b986f08e213'
  # Protected-branch CI run 47970707222 passed all 25 required jobs.
  V21_SECURITY_APPROVED_SHA = '8b576a70f463da18d441b8c09db3728cb06a535f'

  # Reviewed Wave 2 security maintenance candidates; exact SHA pins retain fresh
  # tag-push CI, artifact-identity, and protected-environment publication gates.
  V1_WAVE2_TAG = 'v1.6.6'
  V1_WAVE2_BRANCH = 'release/1.6.6'
  V1_WAVE2_BASE = '72df35f87ec41f1706d564acacebbf1b8ed65118'
  # Protected-branch CI run 48874410792 passed all 19 required jobs.
  V1_WAVE2_APPROVED_SHA = 'f6e4cdd9f242f1fefa8d5c353b2e9275d2239e17'

  V21_WAVE2_TAG = 'v2.1.2'
  V21_WAVE2_BRANCH = 'release/2.1.2'
  V21_WAVE2_BASE = '8b576a70f463da18d441b8c09db3728cb06a535f'
  # Reviewed PR #1197 passed all 25 required jobs (merged to release/2.1.2).
  V21_WAVE2_APPROVED_SHA = '98caed3b929672655db0962ecbca8acbe9813999'

  module_function

  def maintenance?(tag)
    !maintenance_profile(tag).nil?
  end

  def maintenance_profile(tag)
    case tag
    when MAINTENANCE_TAG
      { branch: MAINTENANCE_BRANCH, base: MAINTENANCE_BASE, base_tag: 'v1.6.2',
        approved_sha: MAINTENANCE_APPROVED_SHA, exact_ci_jobs: MAINTENANCE_JOBS,
        package_spec: 'spec/integration/maintenance_packaged_gem_spec.rb', package_mcp_floor: '0.23.0' }
    when V1_PATCH_TAG
      { branch: V1_PATCH_BRANCH, base: V1_PATCH_BASE, base_tag: 'v1.6.3',
        approved_sha: V1_PATCH_APPROVED_SHA, exact_ci_jobs: V1_PATCH_JOBS,
        package_spec: 'spec/integration/maintenance_packaged_gem_spec.rb', package_mcp_floor: '0.23.0' }
    when V2_MAINTENANCE_TAG
      { branch: V2_MAINTENANCE_BRANCH, base: V2_MAINTENANCE_BASE, base_tag: 'v2.0.0',
        approved_sha: V2_MAINTENANCE_APPROVED_SHA, required_ci_jobs: V2_MAINTENANCE_REQUIRED_CI_JOBS }
    else
      pending_security_profile(tag)
    end
  end

  def pending_security_profile(tag)
    case tag
    when V1_SECURITY_TAG
      { branch: V1_SECURITY_BRANCH, base: V1_SECURITY_BASE, base_tag: 'v1.6.4',
        approved_sha: V1_SECURITY_APPROVED_SHA, exact_ci_jobs: V1_PATCH_JOBS,
        package_spec: 'spec/integration/maintenance_packaged_gem_spec.rb', package_mcp_floor: '1.2.0' }
    when V21_SECURITY_TAG
      { branch: V21_SECURITY_BRANCH, base: V21_SECURITY_BASE, base_tag: 'v2.1.0',
        approved_sha: V21_SECURITY_APPROVED_SHA, required_ci_jobs: V21_SECURITY_REQUIRED_CI_JOBS }
    when V1_WAVE2_TAG
      { branch: V1_WAVE2_BRANCH, base: V1_WAVE2_BASE, base_tag: 'v1.6.5',
        approved_sha: V1_WAVE2_APPROVED_SHA, exact_ci_jobs: V1_PATCH_JOBS,
        package_spec: 'spec/integration/maintenance_packaged_gem_spec.rb', package_mcp_floor: '1.2.0' }
    when V21_WAVE2_TAG
      { branch: V21_WAVE2_BRANCH, base: V21_WAVE2_BASE, base_tag: 'v2.1.1',
        approved_sha: V21_WAVE2_APPROVED_SHA, required_ci_jobs: V21_SECURITY_REQUIRED_CI_JOBS }
    end
  end

  def validate_candidate!(tag, sha)
    profile = maintenance_profile(tag)
    return unless profile

    approved_sha = profile.fetch(:approved_sha)
    unless approved_sha.to_s.match?(/\A[0-9a-f]{40}\z/)
      raise Error, "#{tag} maintenance release is disabled until its prepared SHA is approved in trusted main"
    end
    return if sha == approved_sha

    raise Error, "#{tag} candidate SHA #{sha} differs from the approved maintenance SHA #{approved_sha}"
  end

  def branch(tag)
    maintenance_profile(tag)&.fetch(:branch) || 'main'
  end

  def base(tag)
    maintenance_profile(tag)&.fetch(:base)
  end

  def base_tag(tag)
    maintenance_profile(tag)&.fetch(:base_tag)
  end

  def exact_ci_jobs(tag)
    maintenance_profile(tag)&.fetch(:exact_ci_jobs, nil)
  end

  def required_ci_jobs(tag)
    maintenance_profile(tag)&.fetch(:required_ci_jobs, nil)
  end

  def package_spec(tag)
    maintenance_profile(tag)&.fetch(:package_spec, nil) || 'spec/integration/packaged_gem_spec.rb'
  end

  def package_mcp_floor(tag)
    maintenance_profile(tag)&.fetch(:package_mcp_floor, '') || ''
  end
end
