# frozen_string_literal: true

require 'digest'
require 'json'

# Splitting and timing rules for script/parallel-rspec, kept free of process
# handling so they can be tested directly.
module ParallelRspec # rubocop:disable Metrics/ModuleLength -- groups partitioning, timings, and distributed coverage verification
  ROOT = File.expand_path('..', __dir__)
  TIMINGS_PATH = File.join(ROOT, 'script', 'parallel_rspec_timings.json')
  DEFAULT_SECONDS = 1.0
  MIN_SECONDS = 0.05
  ORCHESTRATION_ENV_KEYS = %w[
    WOODS_PARALLEL_NODE_INDEX
    WOODS_PARALLEL_NODE_TOTAL
    WOODS_COVERAGE_SKIP_COLLATE
  ].freeze
  MANIFEST_FILENAME = 'coverage_shard_manifest.json'
  RESULTSET_FILENAME = 'resultset.json'

  module_function

  # @param paths [Array<String>] spec files or directories
  # @return [Array<String>] sorted spec files, relative to the repository root when inside it
  def spec_files(paths)
    paths = ['spec'] if paths.empty?
    files = paths.flat_map do |path|
      absolute = File.expand_path(path, ROOT)
      File.directory?(absolute) ? Dir[File.join(absolute, '**', '*_spec.rb')] : [absolute]
    end
    files.map { |file| file.delete_prefix("#{ROOT}/") }.uniq.sort
  end

  # Longest-processing-time-first greedy split.
  #
  # @param files [Array<String>]
  # @param timings [Hash{String=>Numeric}] seconds per file
  # @param count [Integer] number of groups
  # @return [Array<Array<String>>] non-empty groups of files
  def split(files, timings, count)
    validate_count!(count)
    return [] if files.empty?

    groups = Array.new([count, files.size].min) { |index| { index: index, files: [], seconds: 0.0 } }
    weighted_files(files, timings).each do |file, seconds|
      group = next_group(groups)
      group[:files] << file
      group[:seconds] += seconds
    end
    groups.map { |group| group[:files].sort }.reject(&:empty?)
  end

  # Partition +files+ across +node_total+ distributed runners of +processes+
  # workers each, returning only +node_index+'s slice and its global 0-based
  # shard offset so SimpleCov command names (`rspec-1..N`) stay unique.
  #
  # @return [Hash]
  def node_partition(files, timings, processes:, node_index: 1, node_total: 1)
    validate_count!(processes)
    validate_node_config!(node_index, node_total)
    total_shards = processes * node_total
    all_groups = split(files, timings, total_shards)
    if node_total > 1 && all_groups.size < total_shards
      raise ArgumentError,
            "distributed run needs at least #{total_shards} spec files (got #{files.size})"
    end

    offset = (node_index - 1) * processes
    assigned = all_groups.slice(offset, processes) || []
    raise ArgumentError, "node #{node_index}/#{node_total} received no spec groups" if node_total > 1 && assigned.empty?

    {
      all_files: files,
      total_shards: total_shards,
      shard_offset: offset,
      groups: assigned
    }
  end

  def validate_count!(count)
    return if count.is_a?(Integer) && count.positive?

    raise ArgumentError, "process count must be positive (got #{count.inspect})"
  end

  def validate_node_config!(node_index, node_total)
    unless node_total.is_a?(Integer) && node_total.positive?
      raise ArgumentError, "WOODS_PARALLEL_NODE_TOTAL must be positive (got #{node_total.inspect})"
    end
    return if node_index.is_a?(Integer) && node_index >= 1 && node_index <= node_total

    raise ArgumentError, "WOODS_PARALLEL_NODE_INDEX must be within 1..#{node_total} (got #{node_index.inspect})"
  end

  def weighted_files(files, timings)
    files.map { |file| [file, effective_seconds(timings, file)] }
         .sort_by { |file, seconds| [-seconds, file] }
  end

  def next_group(groups)
    groups.min_by { |candidate| [candidate[:seconds], candidate[:files].size, candidate[:index]] }
  end

  def effective_seconds(timings, file)
    value = timings.fetch(file, DEFAULT_SECONDS).to_f
    value.positive? ? [value, MIN_SECONDS].max : MIN_SECONDS
  end

  def files_digest(files)
    Digest::SHA256.hexdigest(Array(files).sort.join("\n"))
  end

  def lockfile_digest(root = ROOT)
    path = File.join(root, 'Gemfile.lock')
    File.file?(path) ? Digest::SHA256.file(path).hexdigest : nil
  end

  # Validate staged distributed coverage shard directories and return their
  # visible `resultset.json` paths for `SimpleCov.collate`.
  #
  # @return [Array<String>]
  def validate_shard_coverage_dirs(dirs, expected_shards:, expected_root: ROOT,
                                   expected_ruby_version: RUBY_VERSION, expected_ruby_revision: RUBY_REVISION,
                                   expected_simplecov_version: nil, expected_lock_sha256: nil) # rubocop:disable Metrics/ParameterLists, Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/MethodLength, Metrics/PerceivedComplexity -- single fail-closed contract check for distributed shard manifests
    validate_count!(expected_shards)
    raise ArgumentError, 'at least one coverage shard directory is required' if dirs.empty?

    env_expectations = {
      expected_root: expected_root,
      expected_ruby_version: expected_ruby_version,
      expected_ruby_revision: expected_ruby_revision,
      expected_simplecov_version: expected_simplecov_version,
      expected_lock_sha256: expected_lock_sha256
    }
    state = { nodes: {}, shards: {}, spec_digests: [], node_totals: [], resultsets: [] }
    dirs.each { |dir| verify_shard_dir!(dir, env_expectations, state) }

    unless state[:node_totals].uniq.one?
      raise ArgumentError, "inconsistent node_total across manifests: #{state[:node_totals].uniq.inspect}"
    end
    unless state[:spec_digests].uniq.one?
      raise ArgumentError, "inconsistent spec_files_sha256 across manifests: #{state[:spec_digests].uniq.inspect}"
    end

    expected_nodes = (1..state[:node_totals].first).to_a
    missing_nodes = expected_nodes - state[:nodes].keys
    raise ArgumentError, "missing coverage shard nodes: #{missing_nodes.join(', ')}" unless missing_nodes.empty?

    expected_all = (1..expected_shards).map { |index| "rspec-#{index}" }
    missing_shards = expected_all - state[:shards].keys
    unexpected_shards = state[:shards].keys - expected_all
    unless missing_shards.empty? && unexpected_shards.empty?
      raise ArgumentError,
            "coverage shard set mismatch (missing=#{missing_shards.inspect}, unexpected=#{unexpected_shards.inspect})"
    end

    state[:resultsets]
  end

  def verify_shard_dir!(dir, env_expectations, state) # rubocop:disable Metrics/AbcSize, Metrics/MethodLength -- validates one node manifest and its resultset atomically
    manifest_path = File.join(dir, MANIFEST_FILENAME)
    resultset_path = File.join(dir, RESULTSET_FILENAME)
    raise ArgumentError, "missing coverage shard manifest: #{manifest_path}" unless File.file?(manifest_path)
    raise ArgumentError, "missing coverage shard resultset: #{resultset_path}" unless File.file?(resultset_path)

    manifest = read_json(manifest_path)
    validate_manifest_environment!(manifest, dir: dir, **env_expectations)

    node_index = manifest.fetch('node_index')
    node_total = manifest.fetch('node_total')
    validate_node_config!(node_index, node_total)
    raise ArgumentError, "duplicate coverage shard node #{node_index}" if state[:nodes].key?(node_index)

    state[:nodes][node_index] = dir
    state[:node_totals] << node_total
    state[:spec_digests] << manifest.fetch('spec_files_sha256')

    resultset = read_json(resultset_path)
    expected_keys = manifest.fetch('shards')
    actual_keys = resultset.keys
    unless actual_keys.sort == expected_keys.sort
      raise ArgumentError,
            "coverage shard #{dir} keys #{actual_keys.sort.inspect} != manifest #{expected_keys.sort.inspect}"
    end

    expected_keys.each do |shard_name|
      raise ArgumentError, "duplicate coverage shard key #{shard_name}" if state[:shards].key?(shard_name)

      validate_shard_payload!(shard_name, resultset.fetch(shard_name))
      state[:shards][shard_name] = dir
    end
    state[:resultsets] << resultset_path
  end

  def validate_manifest_environment!(manifest, dir:, expected_root:, expected_ruby_version:, expected_ruby_revision:,
                                     expected_simplecov_version:, expected_lock_sha256:) # rubocop:disable Metrics/ParameterLists, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity -- checks each environment invariant explicitly
    unless manifest['root'] == expected_root
      raise ArgumentError, "coverage shard #{dir} root #{manifest['root'].inspect} != #{expected_root.inspect}"
    end
    unless manifest['ruby_version'] == expected_ruby_version
      raise ArgumentError,
            "coverage shard #{dir} ruby_version #{manifest['ruby_version'].inspect} != #{expected_ruby_version.inspect}"
    end
    unless manifest['ruby_revision'] == expected_ruby_revision
      raise ArgumentError, "coverage shard #{dir} ruby_revision mismatch"
    end
    if expected_simplecov_version && manifest['simplecov_version'] != expected_simplecov_version
      raise ArgumentError,
            "coverage shard #{dir} simplecov_version #{manifest['simplecov_version'].inspect} " \
            "!= #{expected_simplecov_version.inspect}"
    end
    return unless expected_lock_sha256 && manifest['lock_sha256'] && manifest['lock_sha256'] != expected_lock_sha256

    raise ArgumentError, "coverage shard #{dir} lock_sha256 mismatch"
  end

  def validate_shard_payload!(shard_name, payload)
    coverage = payload.is_a?(Hash) ? payload['coverage'] : nil
    unless coverage.is_a?(Hash) && !coverage.empty?
      raise ArgumentError, "coverage shard #{shard_name} has empty coverage payload"
    end
    return if coverage.values.any? { |entry| branch_entry?(entry) }

    raise ArgumentError, "coverage shard #{shard_name} is missing branch coverage payload"
  end

  def branch_entry?(entry)
    entry.is_a?(Hash) && entry.key?('lines') && entry.key?('branches')
  end

  # Reports, resultsets and timings are UTF-8 whatever the locale: a bare
  # File.read tags them US-ASCII under LC_ALL=C and JSON.parse then raises on
  # the first non-ASCII byte (an example description, a failure message).
  #
  # @param path [String]
  # @return [Object] the parsed document
  def read_json(path)
    JSON.parse(File.read(path, encoding: 'UTF-8'))
  end

  # @param report_paths [Array<String>] outputs of rspec --format json, one per process
  # @return [Hash{String=>Float}] per-file seconds (group timings sidecar when present, else summed examples)
  def timings_from(*report_paths)
    seconds = Hash.new(0.0)
    report_paths.each do |report_path|
      sidecar = timing_sidecar_for(report_path)
      if sidecar && File.file?(sidecar)
        read_json(sidecar).fetch('files').each do |file, elapsed|
          seconds[file.delete_prefix('./')] += elapsed.to_f
        end
      else
        read_json(report_path).fetch('examples').each do |example|
          seconds[example.fetch('file_path').delete_prefix('./')] += example.fetch('run_time')
        end
      end
    end
    seconds.transform_values { |value| value.round(2) }.sort.to_h
  end

  # @param report_path [String] path to a shard JSON report (e.g. `tmp/parallel/rspec-1.json`)
  # @return [String] path to the matching group-timing sidecar outside the `rspec-*.json` glob
  def timing_sidecar_for(report_path)
    File.join(File.dirname(report_path), 'timings', File.basename(report_path))
  end
end
