# frozen_string_literal: true

require 'json'
require 'fileutils'
require 'time'
require_relative '../index_file'

module Woods
  module Feedback
    # Append-only JSONL file for retrieval feedback: ratings and gap reports.
    #
    # Each line is a JSON object with a `type` field ("rating" or "gap")
    # plus type-specific fields.
    #
    # @example
    #   store = Store.new(path: '/tmp/feedback.jsonl')
    #   store.record_rating(query: "How does User work?", score: 4)
    #   store.record_gap(query: "payments", missing_unit: "PaymentService", unit_type: "service")
    #   store.average_score  # => 4.0
    #
    class Store
      # @param path [String] Path to the JSONL file
      # @param index_dir [String, Pathname, nil] an index directory to judge
      #   +path+ against, as well as the configured output directory
      def initialize(path:, index_dir: nil)
        @path = path
        @index_dirs = [index_dir&.to_s].compact
      end

      # Judge the log against +index_dir+ as well: a server hands over the
      # index it serves ({Woods::MCP::Server.build}). A +path+ below any index
      # directory, or the configured output directory as it is when the file
      # is opened, is read and appended as an index file ({IndexFile}); one
      # anywhere else, a link or a device included, as given.
      #
      # @param index_dir [String, Pathname]
      # @return [void]
      def add_index_dir(index_dir)
        @index_dirs |= [index_dir.to_s]
      end

      # Record a retrieval quality rating.
      #
      # @param query [String] The original query
      # @param score [Integer] Rating 1-5
      # @param comment [String, nil] Optional comment
      # @return [void]
      def record_rating(query:, score:, comment: nil)
        unless score.is_a?(Integer) && (1..5).cover?(score)
          raise ArgumentError, "score must be an Integer between 1 and 5, got: #{score.inspect}"
        end

        entry = {
          type: 'rating',
          query: query,
          score: score,
          comment: comment,
          timestamp: Time.now.iso8601
        }
        append(entry)
      end

      # Record a missing unit gap report.
      #
      # @param query [String] The query that had poor results
      # @param missing_unit [String] Identifier of the expected but missing unit
      # @param unit_type [String] Expected type of the missing unit
      # @return [void]
      def record_gap(query:, missing_unit:, unit_type:)
        entry = {
          type: 'gap',
          query: query,
          missing_unit: missing_unit,
          unit_type: unit_type,
          timestamp: Time.now.iso8601
        }
        append(entry)
      end

      # Read all feedback entries.
      #
      # @param limit [Integer, nil] Maximum number of entries to return. Returns all if nil.
      # @return [Array<Hash>]
      def all_entries(limit: nil)
        lines = entry_lines
        return [] unless lines

        entries = []
        # Explicit UTF-8: `record_*` appends raw UTF-8 bytes, so a bare read
        # would tag every line with the process default external encoding and
        # the first non-ASCII entry would raise under LANG=C — permanently,
        # since the poison line stays in the file (INF-3). Same contract as
        # AtomicFile.read.
        lines.each do |line|
          entry = IndexFile.parse_json(line.strip, File.basename(@path.to_s), expect: Hash)
          entries << entry
          break if limit && entries.size >= limit
        rescue JSON::ParserError
          next
        end
        entries
      end

      # Filter to rating entries only.
      #
      # @return [Array<Hash>]
      def ratings
        all_entries.select { |e| e['type'] == 'rating' }
      end

      # Filter to gap report entries only.
      #
      # @return [Array<Hash>]
      def gaps
        all_entries.select { |e| e['type'] == 'gap' }
      end

      # Average score across all ratings.
      #
      # @return [Float, nil] Average score, or nil if no ratings
      def average_score
        scores = ratings.map { |r| r['score'] }
        return nil if scores.empty?

        scores.sum.to_f / scores.size
      end

      private

      # Append a JSON entry as a new line.
      #
      # @param entry [Hash]
      # @return [void]
      def append(entry)
        index_dirs = judged_index_dirs
        FileUtils.mkdir_p(File.dirname(@path)) unless IndexFile.host_index_path(index_dirs, @path)
        IndexFile.open_host_file(index_dirs, @path, File::WRONLY | File::APPEND | File::CREAT) do |f|
          f.puts(JSON.generate(entry))
        end
      end

      # @return [Enumerable<String>, nil] the file's lines, nil when it is absent
      # @raise [IndexFile::Refused] below the index, for a link or a file that is not regular
      def entry_lines
        if (inside = IndexFile.host_index_path(judged_index_dirs, @path))
          IndexFile.read_if_present(*inside)&.each_line
        elsif File.exist?(@path)
          File.foreach(@path, encoding: Encoding::UTF_8)
        end
      end

      # @return [Array<String>]
      def judged_index_dirs
        @index_dirs + [IndexFile.configured_index_dir].compact
      end
    end
  end
end
