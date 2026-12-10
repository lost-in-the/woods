# frozen_string_literal: true

require 'json'
require_relative '../index_file'
require 'fileutils'
require 'time'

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
      SUPPORTED_OPERATIONS = %w[extraction embedding].freeze

      # @param state_dir [String] Directory for persisting state: a real
      #   directory, never a link, created when it is missing
      # @param cooldown [Integer] Minimum seconds between runs
      def initialize(state_dir:, cooldown: 300)
        # Resolved once: a later chdir must not move the state.
        @state_dir = File.expand_path(state_dir.to_s)
        @cooldown = cooldown
        @state_path = File.join(@state_dir, 'pipeline_guard.json')
      end

      # Check if an operation is allowed (cooldown elapsed).
      #
      # Fails closed on state this process cannot trust: :missing is the
      # legitimate "never run" case and allows, but :corrupt and
      # :permission_denied used to be indistinguishable from :missing —
      # both parsed to `{}` (or crashed uncaught) and let the operation
      # through, silently defeating the cooldown on exactly the state that
      # means it can no longer be verified.
      #
      # @param operation [Symbol, String] Operation name
      # @return [Boolean]
      def allow?(operation)
        case state_status
        when :corrupt, :permission_denied, :state_dir_refused
          false
        else
          last = last_run(operation)
          return true if last.nil?

          (Time.now - last) >= @cooldown
        end
      end

      # Diagnose the on-disk cooldown state without side effects, distinguishing
      # the three states {#allow?} used to collapse into one silent outcome —
      # public callers (the MCP pipeline tools) need to tell a fresh install
      # apart from a state file that needs operator attention.
      #
      # A state directory that is a link or not a directory is `:state_dir_refused`:
      # Woods never reads or writes through it, so no repair of the file helps.
      #
      # @return [Symbol] `:ok`, `:missing`, `:corrupt`, `:permission_denied` or `:state_dir_refused`
      def state_status
        state_directory_status || state_file_status
      end

      # Record that an operation has just run.
      #
      # @param operation [Symbol, String] Operation name
      # @return [void]
      def record!(operation)
        with_locked_state do |state|
          state[operation.to_s] = Time.now.iso8601
          true
        end
        nil
      end

      # Reset one supported operation or all supported operations atomically.
      #
      # An explicit :all reset also repairs corrupt state; scoped resets leave it
      # untouched so unknown cooldowns are not silently discarded.
      #
      # @param operation [Symbol, String] `:extraction`, `:embedding`, or `:all`
      # @return [Boolean] true when a cooldown was removed or corrupt state repaired
      # @raise [ArgumentError] when the operation is unsupported
      def reset!(operation)
        operations = reset_operations(operation)
        repair_corrupt = operation.to_s == 'all'
        return false unless requested_state_present?(operations, repair_corrupt: repair_corrupt)

        with_existing_locked_state(repair_corrupt: repair_corrupt) do |state|
          changed = false
          operations.each do |key|
            next unless state.key?(key)

            state.delete(key)
            changed = true
          end
          changed
        end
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

      # The state file's path, once +state_dir+ itself is judged: like a
      # session store's directory, it must be a real directory, so the state
      # is never read or written through a link to another directory.
      #
      # @param create [Boolean] create +state_dir+ when it is missing
      # @return [String]
      # @raise [IndexFile::Refused] when +state_dir+ is a link or not a directory
      def state_file(create: false)
        IndexFile.writable_directory(File.dirname(@state_dir), File.basename(@state_dir), create: create)
        @state_path
      end

      # @return [Symbol, nil] :state_dir_refused for a linked or non-directory state
      #   directory, :permission_denied when it cannot be examined, nil when usable
      def state_directory_status
        state_file
        nil
      rescue IndexFile::Refused => e
        %i[symlink non_directory].include?(e.reason) ? :state_dir_refused : :permission_denied
      end

      # @return [Symbol] `:ok`, `:missing`, `:corrupt` or `:permission_denied`
      def state_file_status
        text = IndexFile.read_file_if_present(@state_path)
        return :missing unless text

        parsed = JSON.parse(text)
        parsed.is_a?(Hash) ? :ok : :corrupt
      rescue Errno::EACCES
        :permission_denied
      rescue IndexFile::Refused => e
        # A link at the state file's name is never followed: it needs an operator, as a corrupt file does.
        # A file this process may not read is a permissions problem, not corrupt state.
        e.reason == :unreadable && !File.readable?(@state_path) ? :permission_denied : :corrupt
      rescue JSON::ParserError
        :corrupt
      rescue Errno::ENOENT
        :missing
      end

      def with_locked_state
        IndexFile.open_file(state_file(create: true), File::RDWR | File::CREAT) do |file|
          file.flock(File::LOCK_EX)
          state = parse_state(file.read)
          changed = yield(state)
          if changed
            file.rewind
            file.write(JSON.generate(state))
            file.truncate(file.pos)
          end
          changed
        end
      end

      def parse_state(content, fallback: {})
        state = JSON.parse(content)
        state.is_a?(Hash) ? state : fallback
      rescue JSON::ParserError
        fallback
      end

      def requested_state_present?(operations, repair_corrupt:)
        IndexFile.open_file(state_file, File::RDONLY) do |file|
          file.flock(File::LOCK_SH)
          state = parse_state(file.read, fallback: nil)
          state ? operations.any? { |key| state.key?(key) } : repair_corrupt
        end
      rescue Errno::ENOENT
        false
      rescue IndexFile::Refused
        repair_corrupt
      end

      def with_existing_locked_state(repair_corrupt:)
        IndexFile.open_file(state_file, File::RDWR) do |file|
          file.flock(File::LOCK_EX)
          parsed = parse_state(file.read, fallback: nil)
          state = parsed || {}
          changed = yield(state) || (repair_corrupt && parsed.nil?)
          if changed
            file.rewind
            file.write(JSON.generate(state))
            file.truncate(file.pos)
          end
          changed
        end
      rescue Errno::ENOENT
        false
      end

      def reset_operations(operation)
        key = operation.to_s
        return SUPPORTED_OPERATIONS if key == 'all'
        return [key] if SUPPORTED_OPERATIONS.include?(key)

        raise ArgumentError, "Unsupported pipeline operation: #{operation}"
      end

      # @return [Hash]
      def read_state
        text = IndexFile.read_file_if_present(state_file)
        text ? parse_state(text) : {}
      rescue Errno::ENOENT, Errno::EACCES, IndexFile::Refused
        {}
      end
    end
  end
end
