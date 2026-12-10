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
    class FileStore < Store
      # @param base_dir [String] Directory for session JSONL files. A relative
      #   path is resolved once, here, so a later chdir does not move it.
      def initialize(base_dir:)
        super()
        @base_dir = File.expand_path(base_dir.to_s)
        # Woods' own directory, judged wherever it is: a real directory, not a
        # link, and never against the configured output directory.
        own_directory!
      end

      # Append a request record to a session's JSONL file.
      #
      # Uses file locking (LOCK_EX) for concurrency safety.
      #
      # @param session_id [String] The session identifier
      # @param request_data [Hash] Request metadata to store
      # @return [void]
      def record(session_id, request_data)
        own_directory!
        path = session_path(session_id)
        line = "#{JSON.generate(request_data)}\n"

        Woods::IndexFile.open_file(path, File::WRONLY | File::APPEND | File::CREAT) do |f|
          f.flock(File::LOCK_EX)
          f.write(line)
        end
      end

      # Read all request records for a session, ordered by file line order (timestamp).
      #
      # @param session_id [String] The session identifier
      # @return [Array<Hash>] Request records, oldest first
      # @raise [Woods::IndexFile::Refused] when the session file is a symlink
      #   or not a regular file
      def read(session_id)
        own_directory!(create: false)
        text = Woods::IndexFile.read_if_present(@base_dir, File.basename(session_path(session_id)))
        return [] unless text

        text.lines.filter_map do |line|
          stripped = line.strip
          next if stripped.empty?

          Woods::IndexFile.parse_json(stripped, File.basename(session_path(session_id)), expect: Hash)
        rescue JSON::ParserError
          nil
        end
      end

      # List recent session summaries, sorted by last modification time (newest first).
      #
      # @param limit [Integer] Maximum number of sessions to return
      # @return [Array<Hash>] Session summaries
      def sessions(limit: 20)
        own_directory!(create: false)
        pattern = File.join(@base_dir, '*.jsonl')
        files = Dir.glob(pattern).sort_by { |f| -File.mtime(f).to_f }

        files.first(limit).map do |file|
          session_id = File.basename(file, '.jsonl')
          session_summary(session_id, read(session_id))
        end
      end

      # Remove all data for a single session.
      #
      # @param session_id [String] The session identifier
      # @return [void]
      def clear(session_id)
        own_directory!(create: false)
        path = session_path(session_id)
        FileUtils.rm_f(path)
      end

      # Remove all session data.
      #
      # @return [void]
      def clear_all
        own_directory!(create: false)
        pattern = File.join(@base_dir, '*.jsonl')
        Dir.glob(pattern).each { |f| File.delete(f) }
      end

      private

      # @raise [Woods::IndexFile::Refused] when +base_dir+ is a link or not a directory
      def own_directory!(create: true)
        Woods::IndexFile.own_directory(@base_dir, create: create)
      end

      # @param session_id [String]
      # @return [String] Full path to the session's JSONL file
      def session_path(session_id)
        File.join(@base_dir, "#{sanitize_session_id(session_id)}.jsonl")
      end
    end
  end
end
