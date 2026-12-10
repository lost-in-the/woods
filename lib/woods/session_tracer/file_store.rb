# frozen_string_literal: true

require 'json'
require 'fileutils'
require_relative 'store'
require_relative '../index_file'
require_relative '../index_write'

module Woods
  module SessionTracer
    # File-backed session store using JSONL (one JSON object per line).
    #
    # Sessions are stored as individual files in a configurable directory:
    #   {base_dir}/{session_id}.jsonl
    #
    # Append-only with file locking for concurrency safety. Zero external dependencies.
    #
    # @example
    #   store = FileStore.new(base_dir: "tmp/woods/sessions")
    #   store.record("abc123", { controller: "PostsController", action: "create" })
    #   store.read("abc123") # => [{ "controller" => "PostsController", ... }]
    #
    class FileStore < Store # rubocop:disable Metrics/ClassLength
      DEFAULT_MAX_SESSIONS = 1_000
      DEFAULT_MAX_REQUESTS = 1_000

      # @param base_dir [String] Directory for session JSONL files. A relative
      #   path is resolved once, here, so a later chdir does not move it.
      def initialize(base_dir:, ttl: nil, max_sessions: DEFAULT_MAX_SESSIONS,
                     max_requests_per_session: DEFAULT_MAX_REQUESTS, clock: -> { Time.now })
        super()
        validate_limit!(:max_sessions, max_sessions)
        validate_limit!(:max_requests_per_session, max_requests_per_session)
        @base_dir = File.expand_path(base_dir.to_s)
        @ttl = ttl
        @max_sessions = max_sessions
        @max_requests_per_session = max_requests_per_session
        @clock = clock
        @mutex = Mutex.new
        # Woods' own directory, judged wherever it is: a real directory, not a
        # link, and never against the configured output directory.
        own_directory!
      end

      # Append a request record to a bounded session JSONL file.
      #
      # Uses file locking (LOCK_EX) for concurrency safety and 0o600 permissions.
      #
      # @param session_id [String] The session identifier
      # @param request_data [Hash] Request metadata to store
      # @return [void]
      def record(session_id, request_data)
        line = "#{JSON.generate(request_data)}\n"

        with_store_lock(create: true) do
          path = session_path(session_id)
          basename = File.basename(path)
          refuse_hardlink!(path, basename)
          FileUtils.rm_f(path) if File.exist?(path) && expired?(path)
          text = Woods::IndexFile.read_if_present(@base_dir, basename)
          lines = text ? text.lines.last(@max_requests_per_session - 1) : []
          Woods::IndexWrite.write(@base_dir, basename, (lines << line).join, mode: 0o600, durable: true)
          prune_sessions!
        end
      end

      def refuse_hardlink!(path, basename)
        stat = File.lstat(path)
        raise Woods::IndexFile::Refused.new(:hard_link, basename) if stat.file? && stat.nlink > 1
      rescue Errno::ENOENT
        nil
      end
      private :refuse_hardlink!

      # Read all request records for a session, ordered by file line order (timestamp).
      #
      # @param session_id [String] The session identifier
      # @return [Array<Hash>] Request records, oldest first
      # @raise [Woods::IndexFile::Refused] when the session file is a symlink
      #   or not a regular file
      def read(session_id)
        basename = File.basename(session_path(session_id))
        text = read_active_session(basename)
        return [] unless text

        parse_session_lines(text, basename)
      end

      # List recent session summaries, sorted by last modification time (newest first).
      #
      # @param limit [Integer] Maximum number of sessions to return
      # @return [Array<Hash>] Session summaries
      def sessions(limit: 20)
        files = with_store_lock(create: false) do
          prune_expired!
          session_files.sort_by { |f| -File.lstat(f).mtime.to_f }.first(limit)
        end

        files.map do |file|
          session_id = restore_session_id(File.basename(file, '.jsonl'))
          session_summary(session_id, read(session_id))
        end
      end

      # Remove all data for a single session.
      #
      # @param session_id [String] The session identifier
      # @return [void]
      def clear(session_id)
        with_store_lock(create: false) do
          path = session_path(session_id)
          FileUtils.rm_f(path)
        end
      end

      # Remove all session data.
      #
      # @return [void]
      def clear_all
        with_store_lock(create: false) do
          session_files.each { |f| File.delete(f) }
          FileUtils.rm_f(File.join(@base_dir, '.woods-session-store.lock'))
        end
      end

      private

      # @raise [Woods::IndexFile::Refused] when +base_dir+ is a link or not a directory
      def own_directory!(create: true)
        Woods::IndexFile.own_directory(@base_dir, create: create)
      end

      def read_active_session(basename)
        with_store_lock(create: false) do
          path = File.join(@base_dir, basename)
          if File.exist?(path) && !File.symlink?(path) && expired?(path)
            FileUtils.rm_f(path)
            nil
          else
            Woods::IndexFile.read_if_present(@base_dir, basename)
          end
        end
      end

      def parse_session_lines(text, basename)
        text.lines.filter_map do |line|
          stripped = line.strip
          next if stripped.empty?

          Woods::IndexFile.parse_json(stripped, basename, expect: Hash)
        rescue JSON::ParserError
          nil
        end
      end

      def with_store_lock(create:)
        @mutex.synchronize do
          own_directory!(create: create)
          lock_path = File.join(@base_dir, '.woods-session-store.lock')
          Woods::IndexFile.open_file(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
            lock.flock(File::LOCK_EX)
            yield
          end
        end
      end

      def session_files
        Dir.glob(File.join(@base_dir, '*.jsonl'))
      end

      def expired?(path)
        @ttl && @clock.call >= File.lstat(path).mtime + @ttl
      rescue Errno::ENOENT
        false
      end

      def prune_expired!
        session_files.each { |file| FileUtils.rm_f(file) if expired?(file) }
      end

      def prune_sessions!
        prune_expired!
        stale = session_files.sort_by { |file| -File.lstat(file).mtime.to_f }.drop(@max_sessions)
        stale.each { |file| FileUtils.rm_f(file) }
      end

      def validate_limit!(name, value)
        return if value.is_a?(Integer) && value.positive?

        raise ArgumentError, "#{name} must be a positive Integer"
      end

      # @param session_id [String]
      # @return [String] Full path to the session's JSONL file
      def session_path(session_id)
        File.join(@base_dir, "#{sanitize_session_id(session_id)}.jsonl")
      end
    end
  end
end
