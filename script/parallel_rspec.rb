# frozen_string_literal: true

require 'json'

# Splitting and timing rules for script/parallel-rspec, kept free of process
# handling so they can be tested directly.
module ParallelRspec
  ROOT = File.expand_path('..', __dir__)
  TIMINGS_PATH = File.join(ROOT, 'script', 'parallel_rspec_timings.json')
  DEFAULT_SECONDS = 1.0
  MIN_SECONDS = 0.05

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

  def validate_count!(count)
    return if count.is_a?(Integer) && count.positive?

    raise ArgumentError, "process count must be positive (got #{count.inspect})"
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
