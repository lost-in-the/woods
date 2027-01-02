# frozen_string_literal: true

module PendingPolicy
  COVERAGE_COLLATION = [
    'merges one resultset per process into a single report',
    'applies the coverage floor once, after merging, instead of once per process',
    'fails instead of reporting a merge that is missing a process',
    'clears only the coverage directory it was given'
  ].map do |description|
    ['spec/ci/parallel_rspec_spec.rb', "script/parallel-rspec coverage collation #{description}",
     'SimpleCov >= 1.3.3 requires Ruby >= 3.3', -> { Gem::Version.new(RUBY_VERSION) < Gem::Version.new('3.3') }]
  end.freeze
end
