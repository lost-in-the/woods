# frozen_string_literal: true

require 'json'
require 'rspec/core/formatters/base_formatter'

# Records wall-clock seconds per spec file at outermost example-group
# boundaries, capturing `before(:all)` / `after(:all)` setup and attributing
# shared examples to the spec file executing them.
class ParallelRspecTimingFormatter < RSpec::Core::Formatters::BaseFormatter
  RSpec::Core::Formatters.register self, :example_group_started, :example_group_finished, :dump_summary

  def initialize(output)
    super
    @depth = 0
    @started_at = nil
    @current_file = nil
    @files = Hash.new(0.0)
  end

  def example_group_started(notification)
    if @depth.zero?
      @started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @current_file = normalize_path(notification.group.metadata[:file_path])
    end
    @depth += 1
  end

  def example_group_finished(_notification)
    @depth -= 1
    return unless @depth.zero? && @started_at

    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - @started_at
    @files[@current_file] += elapsed if @current_file
    @started_at = nil
    @current_file = nil
  end

  def dump_summary(_notification)
    rounded = @files.transform_values { |seconds| seconds.round(2) }.sort.to_h
    payload = "#{JSON.pretty_generate('files' => rounded)}\n"
    output.set_encoding(Encoding::UTF_8) if output.respond_to?(:set_encoding)
    output.write(payload)
  end

  private

  def normalize_path(path)
    return nil if path.nil? || path.empty?

    path.to_s.delete_prefix('./')
  end
end
