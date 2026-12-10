# frozen_string_literal: true

require 'json'
require 'time'
require 'digest'
require_relative '../index_file'
require_relative '../index_write'

module Woods
  module Temporal
    # JSON-file-based snapshot store for temporal tracking without SQLite.
    #
    # Stores snapshots as individual JSON files in a `snapshots/` subdirectory
    # of the index output directory. Each file is named by git SHA and contains
    # manifest metadata plus per-unit content hashes.
    #
    # Implements the same public interface as SnapshotStore so the MCP server
    # tools work identically.
    #
    # @example
    #   store = JsonSnapshotStore.new(dir: '/app/tmp/woods')
    #   store.capture(manifest, unit_hashes)
    #   store.list                    # => [{ git_sha: "abc123", ... }]
    #   store.diff("abc123", "def456") # => { added: [...], modified: [...], deleted: [...] }
    #
    class JsonSnapshotStore # rubocop:disable Metrics/ClassLength
      def initialize(dir:)
        @dir = File.join(dir, 'snapshots')
        Woods::IndexFile.writable_directory(dir, 'snapshots')
      end

      def capture(manifest, unit_hashes)
        git_sha = mget(manifest, 'git_sha')
        # Snapshots are keyed by commit SHA — skip a missing or non-SHA value
        # (e.g. the "unknown" provenance sentinel, #137) rather than letting it
        # reach snapshot_path, which raises ArgumentError on a non-hex SHA.
        return nil unless git_sha.is_a?(String) && git_sha.match?(/\A[0-9a-f]+\z/i)

        previous = find_latest
        snapshot = build_snapshot(manifest, git_sha, unit_hashes)

        if previous
          diff_result = compute_diff(previous[:units], index_units(unit_hashes))
          snapshot[:units_added] = diff_result[:added].size
          snapshot[:units_modified] = diff_result[:modified].size
          snapshot[:units_deleted] = diff_result[:deleted].size
        end

        write_snapshot(git_sha, snapshot)
        snapshot.except(:units)
      end

      def list(limit: 20, branch: nil)
        snapshots = load_all_summaries
        snapshots.select! { |s| s[:git_branch] == branch } if branch
        snapshots.sort_by { |s| s[:extracted_at] || '' }.reverse.first(limit)
      end

      def find(git_sha)
        path = snapshot_path(git_sha)
        return nil unless snapshot_present?(path)

        data = Woods::IndexFile.parse_json(read_snapshot(path), snapshot_relative(path), expect: Hash)
        symbolize_snapshot(data).except(:units)
      end

      def diff(sha_a, sha_b)
        snap_a = load_snapshot_with_units(sha_a)
        snap_b = load_snapshot_with_units(sha_b)

        return { added: [], modified: [], deleted: [] } unless snap_a && snap_b

        compute_diff(snap_a[:units], snap_b[:units])
      end

      def unit_history(identifier, limit: 20)
        snapshots = load_all_with_units
                    .sort_by { |s| s[:extracted_at] || '' }
                    .reverse
                    .first(limit)

        entries = snapshots.filter_map do |snap|
          unit = snap[:units]&.[](identifier)
          next unless unit

          {
            git_sha: snap[:git_sha],
            extracted_at: snap[:extracted_at],
            git_branch: snap[:git_branch],
            unit_type: unit[:unit_type],
            source_hash: unit[:source_hash],
            metadata_hash: unit[:metadata_hash],
            dependencies_hash: unit[:dependencies_hash]
          }
        end

        mark_changed_entries(entries)
      end

      private

      def mget(hash, key)
        hash[key] || hash[key.to_sym]
      end

      def build_snapshot(manifest, git_sha, unit_hashes)
        {
          git_sha: git_sha,
          git_branch: mget(manifest, 'git_branch'),
          extracted_at: mget(manifest, 'extracted_at') || Time.now.iso8601,
          rails_version: mget(manifest, 'rails_version'),
          ruby_version: mget(manifest, 'ruby_version'),
          total_units: mget(manifest, 'total_units') || unit_hashes.size,
          unit_counts: mget(manifest, 'counts') || {},
          gemfile_lock_sha: mget(manifest, 'gemfile_lock_sha'),
          schema_sha: mget(manifest, 'schema_sha'),
          units_added: 0,
          units_modified: 0,
          units_deleted: 0,
          units: index_units(unit_hashes)
        }
      end

      def index_units(unit_hashes)
        unit_hashes.filter_map do |uh|
          id = mget(uh, 'identifier')
          next if id.nil?

          [id, {
            unit_type: mget(uh, 'type').to_s,
            source_hash: mget(uh, 'source_hash'),
            metadata_hash: mget(uh, 'metadata_hash'),
            dependencies_hash: mget(uh, 'dependencies_hash')
          }]
        end.to_h
      end

      def compute_diff(units_a, units_b) # rubocop:disable Metrics/CyclomaticComplexity,Metrics/PerceivedComplexity
        added = []
        modified = []
        deleted = []

        units_b.each do |identifier, data_b|
          if units_a.key?(identifier)
            data_a = units_a[identifier]
            if data_a[:source_hash] != data_b[:source_hash] ||
               data_a[:metadata_hash] != data_b[:metadata_hash] ||
               data_a[:dependencies_hash] != data_b[:dependencies_hash]
              modified << { identifier: identifier, unit_type: data_b[:unit_type] }
            end
          else
            added << { identifier: identifier, unit_type: data_b[:unit_type] }
          end
        end

        units_a.each do |identifier, data_a|
          deleted << { identifier: identifier, unit_type: data_a[:unit_type] } unless units_b.key?(identifier)
        end

        { added: added, modified: modified, deleted: deleted }
      end

      def mark_changed_entries(entries)
        entries.each_with_index do |entry, i|
          entry[:changed] = if i == entries.size - 1
                              true
                            else
                              entry[:source_hash] != entries[i + 1][:source_hash]
                            end
        end
        entries
      end

      def snapshot_path(git_sha)
        raise ArgumentError, 'Invalid git SHA (expected hexadecimal)' unless git_sha.match?(/\A[0-9a-f]+\z/i)

        File.join(@dir, "#{git_sha}.json")
      end

      def write_snapshot(git_sha, data)
        path = snapshot_path(git_sha)
        Woods::IndexWrite.write(File.dirname(@dir), File.join(File.basename(@dir), File.basename(path)),
                                JSON.pretty_generate(data))
      end

      def load_snapshot_with_units(git_sha)
        path = snapshot_path(git_sha)
        return nil unless snapshot_present?(path)

        symbolize_snapshot(Woods::IndexFile.parse_json(read_snapshot(path), snapshot_relative(path), expect: Hash))
      end

      # A listing skips a snapshot the index read refuses (a symlink or a
      # non-regular file, see {Woods::IndexFile}) with a warning, as it skips
      # a corrupt one.
      def load_all_summaries
        Dir.glob(File.join(@dir, '*.json')).filter_map do |path|
          data = Woods::IndexFile.parse_json(read_snapshot(path), snapshot_relative(path), expect: Hash)
          symbolize_snapshot(data).except(:units)
        rescue JSON::ParserError, Woods::IndexFile::Refused => e
          warn "[Woods] Skipping corrupt snapshot #{File.basename(path)}: #{skip_reason(e)}"
          nil
        end
      end

      def load_all_with_units
        Dir.glob(File.join(@dir, '*.json')).filter_map do |path|
          symbolize_snapshot(Woods::IndexFile.parse_json(read_snapshot(path), snapshot_relative(path), expect: Hash))
        rescue JSON::ParserError, Woods::IndexFile::Refused => e
          warn "[Woods] Skipping corrupt snapshot #{File.basename(path)}: #{skip_reason(e)}"
          nil
        end
      end

      # @return [String] why a listing skips a snapshot: the refusal's text,
      #   or only the parser's class, as its message quotes the file's bytes
      def skip_reason(error)
        error.is_a?(JSON::ParserError) ? error.class.name : error.message
      end

      # @param path [String] a snapshot file in the snapshots directory
      # @return [String] its content, read relative to the index directory
      # @raise [Woods::IndexFile::Refused] when it or the snapshots directory
      #   is a symlink, or it is not a regular file
      def read_snapshot(path)
        Woods::IndexFile.read(File.dirname(@dir), snapshot_relative(path))
      end

      # @return [String] a snapshot file's path relative to the index directory
      def snapshot_relative(path)
        File.join(File.basename(@dir), File.basename(path))
      end

      # Whether anything, even a dangling link, is at a snapshot's path, so a
      # link is refused by the read instead of being taken for absence.
      def snapshot_present?(path)
        Woods::IndexFile.present?(File.dirname(@dir), File.join(File.basename(@dir), File.basename(path)))
      end

      def find_latest
        snapshots = load_all_summaries
        return nil if snapshots.empty?

        latest = snapshots.max_by { |s| s[:extracted_at] || '' }
        load_snapshot_with_units(latest[:git_sha])
      end

      def symbolize_snapshot(data)
        {
          git_sha: data['git_sha'],
          git_branch: data['git_branch'],
          extracted_at: data['extracted_at'],
          rails_version: data['rails_version'],
          ruby_version: data['ruby_version'],
          total_units: data['total_units'],
          unit_counts: data['unit_counts'] || {},
          gemfile_lock_sha: data['gemfile_lock_sha'],
          schema_sha: data['schema_sha'],
          units_added: data['units_added'],
          units_modified: data['units_modified'],
          units_deleted: data['units_deleted'],
          units: symbolize_units(data['units'])
        }
      end

      def symbolize_units(units)
        return {} unless units

        units.transform_values do |v|
          {
            unit_type: v['unit_type'],
            source_hash: v['source_hash'],
            metadata_hash: v['metadata_hash'],
            dependencies_hash: v['dependencies_hash']
          }
        end
      end
    end
  end
end
