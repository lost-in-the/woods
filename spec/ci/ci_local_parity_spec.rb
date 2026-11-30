# frozen_string_literal: true

require 'spec_helper'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require 'yaml'

# Loads script/ci-local without executing its CLI so parity contracts can
# inspect its workflow-derived step plans directly.
module CiLocalParitySpecHarness
  source = File.expand_path('../../script/ci-local', __dir__)
  module_eval(File.read(source), source)
end

RSpec.describe 'script/ci-local workflow parity' do
  let(:root) { File.expand_path('../..', __dir__) }
  let(:ci_workflow) { YAML.safe_load_file(File.join(root, '.github/workflows/ci.yml'), aliases: true) }
  let(:ci_jobs) { ci_workflow.fetch('jobs') }
  let(:runner) { Object.new.extend(CiLocalParitySpecHarness) }

  def ci_step_specs(job_name, step_name)
    step = ci_jobs.fetch(job_name).fetch('steps').find { |entry| entry['name'] == step_name }
    raise "missing #{job_name} step #{step_name.inspect}" unless step

    step.fetch('run').split.grep(%r{\Aspec/})
  end

  def with_fake_tool(name, exit_status:)
    Dir.mktmpdir("woods-ci-local-#{name}") do |dir|
      if exit_status
        tool = File.join(dir, name)
        File.write(tool, "#!/bin/sh\nexit #{exit_status}\n")
        FileUtils.chmod(0o755, tool)
      end
      old_path = ENV.fetch('PATH', nil)
      ENV['PATH'] = dir
      yield
    ensure
      ENV['PATH'] = old_path
    end
  end

  describe 'booted gate parity with .github/workflows/ci.yml' do
    it 'matches the exact booted and harness spec lists from ci.yml without drift' do
      expected_booted = ci_step_specs('rails-matrix', 'Run booted-app extraction')
      expected_harness = ci_step_specs('rails-matrix', 'Run incremental equivalence harness')

      expect(CiLocalParitySpecHarness::BOOTED_STEPS).to eq([expected_booted, :incremental_equivalence])

      steps = runner.send(:gates, { only: 'booted', skip_booted: false, full: false, match: nil,
                                    hosted_pr: true, rspec_seed: nil }).first.last
      expect(steps.size).to eq(2)
      expect(steps.map { |step| step.argv.first(4) }).to all(eq(%w[bundle exec ruby script/parallel-booted]))
      expect(steps[0].argv.drop(4)).to eq(expected_booted)
      expect(steps[1].argv.drop(4)).to eq(expected_harness)
    end

    it 'filters both regular booted specs and the harness when --match is given' do
      steps = runner.send(:gates, { only: 'booted', skip_booted: false, full: false, match: 'job_queue_determinism',
                                    hosted_pr: true, rspec_seed: 99 }).first.last
      expect(steps.size).to eq(1)
      expect(steps.first.argv).to eq(
        %w[bundle exec ruby script/parallel-booted spec/integration/job_queue_determinism_spec.rb --seed 99]
      )
    end
  end

  describe '--only lint' do
    it 'runs surface inventory, rubocop, check-line-length, self-map accuracy, and actionlint when runnable' do
      with_fake_tool('actionlint', exit_status: 0) do
        steps = runner.send(:gates, { only: 'lint' }).first.last
        expect(steps.map(&:label)).to eq(
          %w[release_v2:verify_surface_inventory rubocop check-line-length] + ['self-map accuracy', 'actionlint']
        )
        expect(steps[2].argv).to eq(%w[bundle exec ruby script/check-line-length origin/main])
        expect(steps[3].argv).to eq(%w[bundle exec ruby bin/rspec spec/self_map_accuracy_spec.rb])
        expect(steps[3].env['WOODS_RUN_SELF_MAP']).to eq('1')
        expect(steps[4].argv.first).to end_with('/actionlint')
      end
    end

    it 'resolves the candidate origin/main merge-base commit so reference profiles do not depend on local main' do
      Dir.mktmpdir('woods-ci-local-base') do |dir|
        env = { 'GIT_CONFIG_GLOBAL' => File::NULL, 'GIT_AUTHOR_NAME' => 'Test', 'GIT_AUTHOR_EMAIL' => 't@example.com',
                'GIT_COMMITTER_NAME' => 'Test', 'GIT_COMMITTER_EMAIL' => 't@example.com' }
        remote = File.join(dir, 'remote.git')
        candidate = File.join(dir, 'candidate')
        profile = File.join(dir, 'profile')

        expect(system(env, 'git', 'init', '--bare', '-b', 'main', remote, out: File::NULL, err: File::NULL)).to be(true)
        expect(system(env, 'git', 'clone', remote, candidate, out: File::NULL, err: File::NULL)).to be(true)
        File.write(File.join(candidate, 'README.md'), "base\n")
        expect(system(env, 'git', '-C', candidate, 'add', 'README.md', out: File::NULL, err: File::NULL)).to be(true)
        expect(system(env, 'git', '-C', candidate, 'commit', '-m', 'base',
                      out: File::NULL, err: File::NULL)).to be(true)
        expect(system(env, 'git', '-C', candidate, 'push', '-u', 'origin', 'main',
                      out: File::NULL, err: File::NULL)).to be(true)
        base_sha = Open3.capture2(env, 'git', '-C', candidate, 'rev-parse', 'origin/main').first.strip

        # Work on a feature branch with no local main branch (the reference-profile case).
        expect(system(env, 'git', '-C', candidate, 'checkout', '-b', 'feature',
                      out: File::NULL, err: File::NULL)).to be(true)
        expect(system(env, 'git', '-C', candidate, 'branch', '-D', 'main',
                      out: File::NULL, err: File::NULL)).to be(true)
        File.write(File.join(candidate, 'README.md'), "base\nfeature\n")
        expect(system(env, 'git', '-C', candidate, 'commit', '-am', 'feature',
                      out: File::NULL, err: File::NULL)).to be(true)
        head_sha = Open3.capture2(env, 'git', '-C', candidate, 'rev-parse', 'HEAD').first.strip

        resolved = runner.send(:line_length_base, candidate)
        expect(resolved).to eq(base_sha)

        # Cloned profile lacks origin/main, yet merge-base against the resolved SHA succeeds.
        expect(system(env, 'git', 'clone', '--local', '--no-hardlinks', '--no-checkout', '--', candidate, profile,
                      out: File::NULL, err: File::NULL)).to be(true)
        expect(system(env, 'git', '-C', profile, 'checkout', '--detach', head_sha,
                      out: File::NULL, err: File::NULL)).to be(true)
        merge_base, status = Open3.capture2(env, 'git', '-C', profile, 'merge-base', resolved, 'HEAD')
        expect(status).to be_success
        expect(merge_base.strip).to eq(base_sha)
      end
    end

    it 'omits actionlint when absent or non-runnable on PATH' do
      [nil, 1].each do |exit_status|
        with_fake_tool('actionlint', exit_status: exit_status) do
          steps = runner.send(:gates, { only: 'lint' }).first.last
          expect(steps.map(&:label)).not_to include('actionlint')
        end
      end
    end
  end

  describe '--only c-locale' do
    it 'runs CI exact POSIX artifact-reader specs under LC_ALL=C and LANG=C' do
      expected_specs = ci_step_specs('c-locale', 'Run artifact-reader specs under LC_ALL=C')
      steps = runner.send(:gates, { only: 'c-locale' }).first.last

      expect(steps.size).to eq(1)
      step = steps.first
      expect(step.env).to include('LC_ALL' => 'C', 'LANG' => 'C')
      expect(step.argv).to eq(%w[bundle exec ruby script/parallel-rspec] + expected_specs)
    end
  end

  describe '--only release' do
    it 'runs release_v2, packaged gem smoke, and release:preflight when gh is authenticated' do
      with_fake_tool('gh', exit_status: 0) do
        steps = runner.send(:gates, { only: 'release' }).first.last
        expect(steps.map(&:label)).to eq(['release_v2 specs', 'packaged gem smoke', 'release:preflight'])
        expect(steps[0].argv).to eq(%w[bundle exec ruby bin/rspec spec/release_v2])
        expect(steps[1].argv).to eq(%w[bundle exec ruby bin/rspec spec/integration/packaged_gem_spec.rb])
        expect(steps[1].env['WOODS_RUN_PACKAGE_INSTALL']).to eq('1')
        expect(steps[2].argv).to eq(%w[bundle exec ruby bin/rake release:preflight])
      end
    end

    it 'omits release:preflight when gh is absent or unauthenticated' do
      [nil, 1].each do |exit_status|
        with_fake_tool('gh', exit_status: exit_status) do
          steps = runner.send(:gates, { only: 'release' }).first.last
          expect(steps.map(&:label)).to eq(['release_v2 specs', 'packaged gem smoke'])
        end
      end
    end
  end

  describe 'CLI gate selection' do
    it 'advertises all supported --only gates and rejects unknown gate names' do
      help_out, help_err, help_status = Open3.capture3(RbConfig.ruby, File.join(root, 'script/ci-local'), '--help')
      expect(help_status).to be_success, help_err
      %w[lint unit booted c-locale release].each do |gate|
        expect(help_out).to include(gate)
      end

      _out, err, status = Open3.capture3(RbConfig.ruby, File.join(root, 'script/ci-local'), '--only', 'unknown')
      expect(status).not_to be_success
      expect(err).to include('invalid argument: --only unknown')
    end
  end
end
