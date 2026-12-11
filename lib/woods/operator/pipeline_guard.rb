# frozen_string_literal: true

require 'json'
require 'fileutils'
require 'time'
require_relative '../index_file'

module Woods
  module Operator
    # Rate limiter for pipeline operations using file-based state.
    #
    # Enforces a cooldown between consecutive runs of the same operation
    # to prevent accidental repeated extraction or embedding.
    #
    # @example
    #   guard = PipelineGuard.new(state_dir: 'tmp/woods', cooldown: 300)
    #   if guard.allow?(:extraction)
    #     run_extraction
    #     guard.record!(:extraction)
    #   end
    #
    class PipelineGuard
      # @param state_dir [String] Directory for persisting state: a real
      #   directory, never a link, created when it is missing. A relative
      #   path is resolved once, here, so a later chdir does not move it.
      # @param cooldown [Integer] Minimum seconds between runs
      def initialize(state_dir:, cooldown: 300)
        @state_dir = File.expand_path(state_dir.to_s)
        @cooldown = cooldown
        @state_path = File.join(@state_dir, 'pipeline_guard.json')
      end

      # Check if an operation is allowed (cooldown elapsed). Never while the
      # state directory is refused ({#state_dir_refused?}): the run could not
      # be recorded.
      #
      # @param operation [Symbol, String] Operation name
      # @return [Boolean]
      def allow?(operation)
        return false if state_dir_refused?

        last = last_run(operation)
        return true if last.nil?

        (Time.now - last) >= @cooldown
      end

      # Record that an operation has just run.
      #
      # @param operation [Symbol, String] Operation name
      # @return [void]
      def record!(operation)
        # Woods' own state file, judged with its directory wherever it is:
        # the directory is not a link ({IndexFile.own_directory}), and the
        # file is a regular file with one name. Updated in place under the
        # flock, which a rename would not serialize.
        IndexFile.own_directory(@state_dir)
        IndexFile.open_file(@state_path, File::RDWR | File::CREAT) do |f|
          f.flock(File::LOCK_EX)
          content = f.read
          state = if content.empty?
                    {}
                  else
                    begin
                      IndexFile.parse_json(content, File.basename(@state_path), expect: Hash)
                    rescue StandardError
                      {}
                    end
                  end
          state[operation.to_s] = Time.now.iso8601
          f.rewind
          f.write(JSON.generate(state))
          f.truncate(f.pos)
        end
      end

      # Whether the state directory is a link or not a directory. Woods
      # never reads or writes the state through it, so no run can be recorded
      # until it is a real directory.
      #
      # @return [Boolean]
      def state_dir_refused?
        IndexFile.own_directory(@state_dir, create: false)
        false
      rescue IndexFile::Refused => e
        %i[symlink non_directory].include?(e.reason)
      end

      # Get the last run time for an operation.
      #
      # @param operation [Symbol, String] Operation name
      # @return [Time, nil]
      def last_run(operation)
        state = read_state
        timestamp = state[operation.to_s]
        return nil if timestamp.nil?

        Time.parse(timestamp)
      rescue ArgumentError
        nil
      end

      private

      # @return [Hash]
      def read_state
        IndexFile.own_directory(@state_dir, create: false)
        text = IndexFile.read_if_present(@state_dir, File.basename(@state_path))
        text ? IndexFile.parse_json(text, File.basename(@state_path), expect: Hash) : {}
      rescue JSON::ParserError, IndexFile::Refused
        {}
      end
    end
  end
end
