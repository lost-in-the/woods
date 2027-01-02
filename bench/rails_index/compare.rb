# frozen_string_literal: true

# Compare before/after pairs from rails_index.rb. Require the same outputs
# across all repetitions, including the baseline, before reporting medians.
require 'json'

module RailsIndexComparison
  module_function

  def median(values)
    ordered = values.sort
    middle = ordered.length / 2
    ((ordered[(ordered.length - 1) / 2] + ordered[middle]) / 2.0).round(6)
  end

  def load_run(path)
    run = JSON.parse(File.read(path))
    %w[original updated].each do |phase|
      %w[units content graph flows].each { |key| run.fetch(phase).fetch(key) }
    end
    %w[full edit].each do |phase|
      measures = run.fetch(phase)
      required = measures.key?('seconds') ? %w[seconds allocations] : %w[sql_events source_reads]
      (required + %w[payload_bytes post_json_bytes]).each { |key| measures.fetch(key) }
    end
    run
  end

  def compare(paths)
    abort 'Usage: ruby compare.rb BASE HEAD [BASE HEAD ...]' if paths.empty? || paths.size.odd?

    runs = paths.map { |path| load_run(path) }
    verify(runs, paths)
    before, after = runs.each_slice(2).to_a.transpose
    %w[full edit].to_h { |phase| [phase, metrics(before, after, phase)] }
  end

  def verify(runs, paths)
    %w[rails ruby count concurrent checkout relationships original updated].each do |key|
      runs.each_with_index do |run, index|
        abort "#{paths[index]} differs from #{paths.first} in #{key}" unless run.fetch(key) == runs.first.fetch(key)
      end
    end
    abort 'Separate profiles from timings' if runs.map { |run| run.fetch('full').key?('seconds') }.uniq.size > 1
  end

  def metrics(before, after, phase)
    keys = (before + after).flat_map { |run| run.fetch(phase).keys }.uniq
    keys.delete('process_peak_kib') unless (before + after).all? { |run| run.fetch(phase).key?('process_peak_kib') }
    keys.sort.to_h do |key|
      pair = [before, after].map { |group| median(group.map { |run| run.fetch(phase).fetch(key, 0) }) }
      [key, pair]
    end
  end
end

puts JSON.generate(RailsIndexComparison.compare(ARGV))
