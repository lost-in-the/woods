# frozen_string_literal: true

require 'spec_helper'
require 'json'
require 'open3'
require 'tmpdir'
require_relative '../../script/parallel_rspec'

RSpec.describe ParallelRspec do
  describe '.split' do
    let(:timings) do
      { 'a_spec.rb' => 8.0, 'b_spec.rb' => 5.0, 'c_spec.rb' => 4.0, 'd_spec.rb' => 3.0, 'e_spec.rb' => 2.0 }
    end

    it 'balances the slowest files across groups' do
      groups = described_class.split(timings.keys, timings, 2)

      expect(groups.map { |group| group.sum { |file| timings.fetch(file) } }).to contain_exactly(11.0, 11.0)
    end

    it 'places every file exactly once' do
      groups = described_class.split(timings.keys, timings, 3)

      expect(groups.flatten).to match_array(timings.keys)
    end

    it 'treats files without a recorded timing as average cost' do
      groups = described_class.split(%w[known_spec.rb new_spec.rb], { 'known_spec.rb' => 30.0 }, 2)

      expect(groups).to contain_exactly(['known_spec.rb'], ['new_spec.rb'])
    end

    it 'never returns an empty group' do
      expect(described_class.split(%w[only_spec.rb], {}, 4)).to eq([['only_spec.rb']])
    end

    it 'balances zero-second files evenly without producing empty groups' do
      files = %w[a_spec.rb b_spec.rb c_spec.rb d_spec.rb e_spec.rb f_spec.rb]
      timings = files.to_h { |file| [file, 0.0] }

      groups = described_class.split(files, timings, 3)

      expect(groups.map(&:size)).to eq([2, 2, 2])
      expect(groups.flatten).to match_array(files)
    end

    it 'rejects nonpositive process counts' do
      expect { described_class.split(%w[a_spec.rb], {}, 0) }.to raise_error(ArgumentError, /positive/)
    end
  end

  describe '.timings_from' do
    it 'sums example seconds per file' do
      Dir.mktmpdir do |dir|
        report = File.join(dir, 'rspec.json')
        File.write(report, JSON.generate('examples' => [
                                           { 'file_path' => './spec/a_spec.rb', 'run_time' => 1.234 },
                                           { 'file_path' => './spec/a_spec.rb', 'run_time' => 2.0 },
                                           { 'file_path' => './spec/b_spec.rb', 'run_time' => 0.5 }
                                         ]))

        expect(described_class.timings_from(report)).to eq('spec/a_spec.rb' => 3.23, 'spec/b_spec.rb' => 0.5)
      end
    end

    it 'sums across the reports of several processes' do
      Dir.mktmpdir do |dir|
        reports = { 'rspec-1.json' => ['./spec/a_spec.rb', 1.0], 'rspec-2.json' => ['./spec/b_spec.rb', 2.0] }
        paths = reports.map do |name, (file, seconds)|
          File.join(dir, name).tap do |path|
            File.write(path, JSON.generate('examples' => [{ 'file_path' => file, 'run_time' => seconds }]))
          end
        end

        expect(described_class.timings_from(*paths)).to eq('spec/a_spec.rb' => 1.0, 'spec/b_spec.rb' => 2.0)
      end
    end

    it 'prefers group timing sidecars outside the rspec-*.json glob when present' do
      Dir.mktmpdir do |dir|
        report = File.join(dir, 'rspec-1.json')
        sidecar_dir = File.join(dir, 'timings')
        FileUtils.mkdir_p(sidecar_dir)
        File.write(report, JSON.generate('examples' => [{ 'file_path' => './spec/a_spec.rb', 'run_time' => 0.1 }]))
        File.write(File.join(sidecar_dir, 'rspec-1.json'),
                   JSON.generate('files' => { 'spec/a_spec.rb' => 18.42 }))

        expect(Dir[File.join(dir, 'rspec-*.json')]).to eq([report])
        expect(described_class.timings_from(report)).to eq('spec/a_spec.rb' => 18.42)
      end
    end
  end

  describe 'script/parallel-rspec' do
    let(:script) { File.expand_path('../../script/parallel-rspec', __dir__) }

    def write_spec(dir, name, body)
      File.write(File.join(dir, name), "require 'spec_helper'\nRSpec.describe('#{name}') { #{body} }\n")
    end

    def run_script(dir, *files, extra_env: {})
      env = { 'WOODS_PARALLEL_PROCESSES' => '2', 'WOODS_PARALLEL_REPORT_DIR' => File.join(dir, 'report'),
              'WOODS_PARALLEL_NODE_INDEX' => nil, 'WOODS_PARALLEL_NODE_TOTAL' => nil,
              'WOODS_COVERAGE_SKIP_COLLATE' => nil, 'COVERAGE' => nil, 'CI' => nil }.merge(extra_env)
      Open3.capture2e(env, RbConfig.ruby, script, *files.map { |file| File.join(dir, file) })
    end

    it 'gives each process its own TEST_ENV_NUMBER and TMPDIR' do
      Dir.mktmpdir do |dir|
        %w[one_spec.rb two_spec.rb].each do |name|
          write_spec(dir, name, <<~RUBY)
            it('records its scratch space') do
              File.write(File.join('#{dir}', "\#{ENV['TEST_ENV_NUMBER']}.txt"), Dir.tmpdir)
            end
          RUBY
        end

        output, status = run_script(dir, 'one_spec.rb', 'two_spec.rb')

        expect(status).to be_success, output
        recorded = Dir[File.join(dir, '[0-9].txt')].to_h { |path| [File.basename(path, '.txt'), File.read(path)] }
        expect(recorded.keys).to contain_exactly('1', '2')
        expect(recorded.values.uniq.size).to eq(2)
      end
    end

    it 'fails when any process fails and still reports the others' do
      Dir.mktmpdir do |dir|
        write_spec(dir, 'good_spec.rb', "it('passes') { expect(1).to eq(1) }")
        write_spec(dir, 'bad_spec.rb', "it('fails') { expect(1).to eq(2) }")

        output, status = run_script(dir, 'good_spec.rb', 'bad_spec.rb')

        expect(status).not_to be_success
        expect(output).to include('2 examples, 1 failures')
        summary = JSON.parse(File.read(File.join(dir, 'report', 'test_results.json')))
        expect(summary.fetch('failures').map { |example| example['full_description'] }).to eq(['bad_spec.rb fails'])
      end
    end

    # The c-locale CI job runs this script under LC_ALL=C; a report read with
    # the locale's encoding raised on the first non-ASCII description.
    it 'merges reports that hold non-ASCII text under a POSIX locale' do
      Dir.mktmpdir do |dir|
        write_spec(dir, 'accent_spec.rb', "it('caf\u00e9 \u2014 passes') { expect(1).to eq(1) }")
        write_spec(dir, 'plain_spec.rb', "it('passes') { expect(1).to eq(1) }")

        output, status = run_script(dir, 'accent_spec.rb', 'plain_spec.rb',
                                    extra_env: { 'LC_ALL' => 'C', 'LANG' => 'C' })

        expect(status).to be_success, output
        expect(output).to include('2 examples, 0 failures')
        timings = described_class.timings_from(*Dir[File.join(dir, 'report', 'rspec-*.json')])
        expect(timings.keys).to all(end_with('_spec.rb'))
      end
    end

    it 'records outermost group setup time in timing sidecars' do
      Dir.mktmpdir do |dir|
        write_spec(dir, 'setup_spec.rb', "before(:all) { sleep 0.15 }\nit('runs') { expect(1).to eq(1) }")

        output, status = run_script(dir, 'setup_spec.rb')

        expect(status).to be_success, output
        reports = Dir[File.join(dir, 'report', 'rspec-*.json')]
        expect(described_class.timings_from(*reports).values.first).to be >= 0.12
      end
    end
  end
end

RSpec.describe 'script/parallel-rspec coverage collation' do
  before do
    skip 'SimpleCov >= 1.3.3 requires Ruby >= 3.3' if Gem::Version.new(RUBY_VERSION) < Gem::Version.new('3.3')
  end

  let(:script) { File.expand_path('../../script/parallel-rspec', __dir__) }

  def run_covered(dir, ci_value:)
    %w[one_spec.rb two_spec.rb].each do |name|
      File.write(File.join(dir, name), "require 'spec_helper'\nRSpec.describe('#{name}') { it('runs') {} }\n")
    end
    env = { 'WOODS_PARALLEL_PROCESSES' => '2', 'WOODS_PARALLEL_REPORT_DIR' => File.join(dir, 'report'),
            'WOODS_PARALLEL_NODE_INDEX' => nil, 'WOODS_PARALLEL_NODE_TOTAL' => nil,
            'WOODS_COVERAGE_SKIP_COLLATE' => nil,
            'WOODS_COVERAGE_DIR' => File.join(dir, 'coverage'), 'COVERAGE' => '1', 'CI' => ci_value }
    Open3.capture2e(env, RbConfig.ruby, script, File.join(dir, 'one_spec.rb'), File.join(dir, 'two_spec.rb'))
  end

  it 'merges one resultset per process into a single report and clears only the coverage directory it was given' do
    sentinel = File.join(File.expand_path('../..', __dir__), 'coverage', ".sentinel-#{Process.pid}")
    FileUtils.mkdir_p(File.dirname(sentinel))
    File.write(sentinel, '')
    Dir.mktmpdir do |dir|
      stale = File.join(dir, 'coverage', 'stale.txt')
      FileUtils.mkdir_p(File.dirname(stale))
      File.write(stale, 'stale')
      output, status = run_covered(dir, ci_value: nil)

      expect(status).to be_success, output
      resultset = JSON.parse(File.read(File.join(dir, 'coverage', '.resultset.json')))
      expect(resultset.keys.join(' ')).to include('rspec-1').and include('rspec-2')
      expect(File).to exist(File.join(dir, 'coverage', 'index.html'))
      expect(File).not_to exist(stale)
    end
    expect(File).to exist(sentinel)
  ensure
    FileUtils.rm_f(sentinel)
  end

  it 'applies the coverage floor once, after merging, instead of once per process' do
    Dir.mktmpdir do |dir|
      output, status = run_covered(dir, ci_value: 'true')

      expect(status).not_to be_success
      expect(output.scan('is below the expected minimum coverage').size).to eq(1)
    end
  end

  it 'fails instead of reporting a merge that is missing a process' do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'one_spec.rb'), <<~RUBY)
        require 'spec_helper'
        RSpec.describe('one_spec.rb') { it('never stores its result') { SimpleCov.at_exit {} } }
      RUBY
      File.write(File.join(dir, 'two_spec.rb'), "require 'spec_helper'\nRSpec.describe('two') { it('runs') {} }\n")
      env = { 'WOODS_PARALLEL_PROCESSES' => '2', 'WOODS_PARALLEL_REPORT_DIR' => File.join(dir, 'report'),
              'WOODS_PARALLEL_NODE_INDEX' => nil, 'WOODS_PARALLEL_NODE_TOTAL' => nil,
              'WOODS_COVERAGE_SKIP_COLLATE' => nil,
              'WOODS_COVERAGE_DIR' => File.join(dir, 'coverage'), 'COVERAGE' => '1', 'CI' => nil }

      output, status = Open3.capture2e(env, RbConfig.ruby, script, File.join(dir, 'one_spec.rb'),
                                       File.join(dir, 'two_spec.rb'))

      expect(status).not_to be_success
      expect(output).to include('coverage resultset is missing rspec-1')
    end
  end

  it 'partitions specs across distributed nodes, isolates child env, and collates visible shard artifacts' do
    Dir.mktmpdir do |dir|
      specs = %w[a_spec.rb b_spec.rb c_spec.rb d_spec.rb].map do |name|
        path = File.join(dir, name)
        File.write(path, <<~RUBY)
          require 'spec_helper'
          RSpec.describe('#{name}') do
            it('clears outer sharding vars') do
              expect(ENV.values_at('WOODS_PARALLEL_NODE_INDEX', 'WOODS_PARALLEL_NODE_TOTAL',
                                   'WOODS_COVERAGE_SKIP_COLLATE')).to eq([nil, nil, nil])
            end
          end
        RUBY
        path
      end

      shard_dirs = [1, 2].map do |node|
        cov_dir = File.join(dir, "cov-#{node}")
        env = {
          'WOODS_PARALLEL_PROCESSES' => '2',
          'WOODS_PARALLEL_NODE_INDEX' => node.to_s,
          'WOODS_PARALLEL_NODE_TOTAL' => '2',
          'WOODS_COVERAGE_SKIP_COLLATE' => '1',
          'WOODS_PARALLEL_REPORT_DIR' => File.join(dir, "report-#{node}"),
          'WOODS_COVERAGE_DIR' => cov_dir,
          'COVERAGE' => '1',
          'CI' => nil
        }
        output, status = Open3.capture2e(env, RbConfig.ruby, script, *specs)
        expect(status).to be_success, output
        expect(File).to exist(File.join(cov_dir, 'resultset.json'))
        expect(File).to exist(File.join(cov_dir, 'coverage_shard_manifest.json'))
        expect(File).not_to exist(File.join(cov_dir, 'index.html'))
        cov_dir
      end

      merged_dir = File.join(dir, 'merged')
      collate_env = { 'WOODS_COVERAGE_DIR' => merged_dir, 'CI' => nil,
                      'WOODS_PARALLEL_NODE_INDEX' => nil, 'WOODS_PARALLEL_NODE_TOTAL' => nil,
                      'WOODS_COVERAGE_SKIP_COLLATE' => nil }
      output, status = Open3.capture2e(collate_env, RbConfig.ruby, script, '--collate-coverage',
                                       '--expected-shards', '4', *shard_dirs)
      expect(status).to be_success, output
      resultset = JSON.parse(File.read(File.join(merged_dir, '.resultset.json')))
      expect(resultset.keys.join(' ')).to include('rspec-1', 'rspec-2', 'rspec-3', 'rspec-4')
      expect(File).to exist(File.join(merged_dir, 'index.html'))

      # Refuse a partial merge missing node 2.
      partial_out, partial_status = Open3.capture2e(collate_env, RbConfig.ruby, script, '--collate-coverage',
                                                    '--expected-shards', '4', shard_dirs.first)
      expect(partial_status).not_to be_success
      expect(partial_out).to include('missing coverage shard nodes: 2')
    end
  end
end
