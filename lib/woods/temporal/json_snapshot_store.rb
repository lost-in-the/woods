# frozen_string_literal: true

require 'json'
require 'time'
require 'digest'
require 'fileutils'
require_relative '../atomic_file'
require_relative '../index_file'
require_relative '../payload_store'

module Woods
  module Temporal
    # JSON-file-based snapshot store for temporal tracking without SQLite.
    #
    # Stores snapshots as individual JSON files in a `snapshots/` subdirectory
    # of the index output directory. Each file is named by git SHA and contains
    # manifest metadata plus per-unit content hashes.
    #
    # Retention matches the payload store (audit P8): capture prunes the
    # oldest snapshots beyond the configured count, keyed off the same
    # WOODS_PAYLOAD_RETENTION env var. Old histories answering `diff` and
    # `unit_history` beyond the retention window degrade to empty.
    #
    # Implements the same public interface as SnapshotStore so the MCP server
    # tools work identically.
    # Malformed, invalidly shaped, or unreadable retained snapshots (including files
    # removed during retention) are warned about and treated as absent:
    # +find+ returns nil, +diff+ returns an empty result, and history/list scans
    # omit the corrupt file.
    #
    # @example
    #   store = JsonSnapshotStore.new(dir: '/app/tmp/woods')
    #   store.capture(manifest, unit_hashes)
    #   store.list                    # => [{ git_sha: "abc123", ... }]
    #   store.diff("abc123", "def456") # => { added: [...], modified: [...], deleted: [...] }
    #
    class JsonSnapshotStore # rubocop:disable Metrics/ClassLength
      # A snapshot that parses but has the wrong shape. Its message is ours,
      # never the file's bytes.
      class InvalidSnapshot < StandardError; end
      private_constant :InvalidSnapshot

      # Hash facets compared across snapshot versions, in stable order matching {#diff}.
      HASH_FACETS = %i[source metadata dependencies].freeze

      def initialize(dir:, retention: nil)
        @dir = File.join(dir, 'snapshots')
        @retention = resolve_retention(retention)
        IndexFile.writable_directory(dir, 'snapshots')
      end

      def capture(manifest, unit_hashes)
        git_sha = mget(manifest, 'git_sha')
        # Snapshots are keyed by commit SHA — skip a missing or non-SHA value
        # (e.g. the "unknown" provenance sentinel, #137) rather than letting it
        # reach snapshot_path, which raises ArgumentError on a non-hex SHA.
        return nil unless git_sha.is_a?(String) && git_sha.match?(/\A[0-9a-f]+\z/i)

        # Exclude the SHA being captured, mirroring the SQLite store: a
        # re-capture at an unchanged HEAD must diff against the latest
        # distinct snapshot, not whatever this SHA's own file used to hold
        # (L20).
        previous = find_latest(exclude_sha: git_sha)
        snapshot = build_snapshot(manifest, git_sha, unit_hashes)

        if previous
          diff_result = compute_diff(previous[:units], index_units(unit_hashes))
          snapshot[:units_added] = diff_result[:added].size
          snapshot[:units_modified] = diff_result[:modified].size
          snapshot[:units_deleted] = diff_result[:deleted].size
        end

        write_snapshot(git_sha, snapshot)
        prune_snapshots(protect: git_sha)
        snapshot.except(:units)
      end

      def list(limit: 20, branch: nil)
        snapshots = load_all_summaries
        snapshots.select! { |s| s[:git_branch] == branch } if branch
        snapshots.sort_by { |s| s[:extracted_at] || '' }.reverse.first(limit)
      end

      def find(git_sha)
        path = snapshot_path(git_sha)
        return nil unless File.exist?(path)

        data = read_snapshot(path)
        return nil unless data

        symbolize_snapshot(data).except(:units)
      end

      # Modified entries include changed +facets+ in stable
      # +[:source, :metadata, :dependencies]+ order, matching SnapshotStore.
      # Absent legacy hashes compare as nil, including nil-to-value changes.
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

        entries = snapshots.flat_map do |snap|
          snap[:units].values.select { |unit| unit[:identifier] == identifier }.map do |unit|
            unit.except(:identifier).merge(
              git_sha: snap[:git_sha], extracted_at: snap[:extracted_at], git_branch: snap[:git_branch]
            )
          end
        end.first(limit)

        mark_changed_entries(entries)
      end

      private

      # Resolve the retention count: an explicit positive value wins, then
      # the WOODS_PAYLOAD_RETENTION env var the payload store honors, then
      # the payload store's default.
      #
      # @param retention [Integer, nil]
      # @return [Integer]
      def resolve_retention(retention)
        return retention if retention.is_a?(Integer) && retention.positive?

        value = ENV.fetch('WOODS_PAYLOAD_RETENTION', nil).to_i
        value.positive? ? value : PayloadStore::DEFAULT_RETENTION
      end

      # Delete snapshots beyond the retention count, corrupt/unreadable files
      # first, then oldest by extracted_at. +protect+ names the snapshot just
      # captured; even an older timestamp must not cause its deletion.
      #
      # Failures are non-fatal: retention is housekeeping, and a failed
      # prune leaves the store growing as it did before rather than
      # breaking capture.
      #
      # @param protect [String] git SHA of the just-captured snapshot
      # @return [void]
      def prune_snapshots(protect:)
        summaries = retention_summaries
        overflow = summaries.size - @retention
        return unless overflow.positive?

        retention_victims(summaries, overflow, protect).each { |sha| FileUtils.rm_f(snapshot_path(sha)) }
      rescue StandardError => e
        warn "[Woods] Snapshot retention failed: #{IndexFile.failure_detail(e, on: 'snapshots/')}"
      end

      # Include unreadable snapshots in the bound. Only files named like a
      # snapshot are eligible; the filename owns identity, not JSON content.
      def retention_summaries
        Dir.glob(File.join(@dir, '*.json')).filter_map do |path|
          sha = File.basename(path, '.json')
          next unless sha.match?(/\A[0-9a-f]+\z/i) && File.file?(path)

          data = read_snapshot(path)
          { git_sha: sha, extracted_at: data&.[]('extracted_at') || '', corrupt: data.nil? }
        end
      end

      # Corrupt files, then oldest `overflow` snapshots, never the protected one.
      # The protected SHA is rejected before sorting and slicing: it is
      # captured last, so its extracted_at can tie or precede older entries,
      # and letting it occupy the victim slice would leave the store one file
      # over its bound with no replacement victim selected.
      #
      # @param summaries [Array<Hash>]
      # @param overflow [Integer]
      # @param protect [String] git SHA of the just-captured snapshot
      # @return [Array<String>]
      def retention_victims(summaries, overflow, protect)
        summaries.reject { |summary| summary[:git_sha] == protect }
                 .sort_by { |summary| [summary[:corrupt] ? 0 : 1, summary[:extracted_at], summary[:git_sha]] }
                 .first(overflow)
                 .map { |summary| summary[:git_sha] }
      end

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

          [JSON.generate([id, mget(uh, 'type').to_s]), {
            identifier: id,
            unit_type: mget(uh, 'type').to_s,
            source_hash: mget(uh, 'source_hash'),
            metadata_hash: mget(uh, 'metadata_hash'),
            dependencies_hash: mget(uh, 'dependencies_hash')
          }]
        end.to_h
      end

      def compute_diff(units_a, units_b)
        added = []
        modified = []
        deleted = []

        units_b.each do |identifier, data_b|
          if units_a.key?(identifier)
            data_a = units_a[identifier]
            facets = %i[source metadata dependencies].reject do |facet|
              data_a[:"#{facet}_hash"] == data_b[:"#{facet}_hash"]
            end
            unless facets.empty?
              modified << { identifier: data_b[:identifier], unit_type: data_b[:unit_type], facets: facets }
            end
          else
            added << { identifier: data_b[:identifier], unit_type: data_b[:unit_type] }
          end
        end

        units_a.each do |identifier, data_a|
          deleted << { identifier: data_a[:identifier], unit_type: data_a[:unit_type] } unless units_b.key?(identifier)
        end

        { added: added, modified: modified, deleted: deleted }
      end

      def mark_changed_entries(entries)
        entries.group_by { |entry| entry[:unit_type] }.each_value do |versions|
          versions.each_with_index do |entry, index|
            older = versions[index + 1]
            if older.nil?
              entry[:changed] = true
              entry[:changed_facets] = []
            else
              facets = HASH_FACETS.reject { |facet| entry[:"#{facet}_hash"] == older[:"#{facet}_hash"] }
              entry[:changed] = facets.any?
              entry[:changed_facets] = facets
            end
          end
        end
        entries
      end

      def snapshot_path(git_sha)
        raise ArgumentError, 'Invalid git SHA (expected hexadecimal)' unless git_sha.match?(/\A[0-9a-f]+\z/i)

        File.join(@dir, "#{git_sha}.json")
      end

      def write_snapshot(git_sha, data)
        AtomicFile.write(snapshot_path(git_sha), JSON.pretty_generate(data))
      end

      def load_snapshot_with_units(git_sha)
        path = snapshot_path(git_sha)
        return nil unless snapshot_present?(path)

        data = read_snapshot(path)
        data && symbolize_snapshot(data)
      end

      def load_all_summaries
        Dir.glob(File.join(@dir, '*.json')).filter_map do |path|
          data = read_snapshot(path)
          symbolize_snapshot(data).except(:units) if data
        end
      end

      def load_all_with_units
        Dir.glob(File.join(@dir, '*.json')).filter_map do |path|
          data = read_snapshot(path)
          symbolize_snapshot(data) if data
        end
      end

      # A snapshot is read through {IndexFile}, relative to the index
      # directory, so a symlinked snapshot or snapshots/ directory is skipped
      # with a warning, as a corrupt one is.
      def read_snapshot(path)
        data = JSON.parse(IndexFile.read(File.dirname(@dir), snapshot_relative(path)))
        validate_snapshot_shape!(data)
        unless data['git_sha'] == File.basename(path, '.json')
          raise InvalidSnapshot, 'git_sha does not match the snapshot filename'
        end

        data
      rescue InvalidSnapshot => e
        warn "[Woods] Skipping corrupt snapshot #{File.basename(path)}: #{e.message}"
        nil
      rescue JSON::ParserError => e
        # The class, never the parser's message: it can quote the file's bytes.
        warn "[Woods] Skipping corrupt snapshot #{File.basename(path)}: #{e.class}"
        nil
      rescue SystemCallError, IndexFile::Refused => e
        warn "[Woods] Skipping unreadable snapshot #{File.basename(path)}: #{e.message}"
        nil
      end

      # Whether a snapshot file is there. A symlinked snapshots/ directory is
      # skipped with a warning, as {#read_snapshot} skips it for a listing.
      def snapshot_present?(path)
        IndexFile.present?(File.dirname(@dir), snapshot_relative(path))
      rescue IndexFile::Refused => e
        warn "[Woods] Skipping unreadable snapshot #{File.basename(path)}: #{e.message}"
        false
      end

      # @param path [String] a snapshot file in {@dir}
      # @return [String] its path relative to the index directory
      def snapshot_relative(path)
        File.join(File.basename(@dir), File.basename(path))
      end

      # Guard only shapes consumed by conversion, sorting, and the next capture.
      # Legacy files can omit units/timestamps and optional per-unit hashes;
      # bare unit keys still supply identifiers when the record does not.
      def validate_snapshot_shape!(data)
        raise InvalidSnapshot, 'expected a JSON object' unless data.is_a?(Hash)

        sha = data['git_sha']
        unless sha.is_a?(String) && sha.match?(/\A[0-9a-f]+\z/i)
          raise InvalidSnapshot, 'expected git_sha to be a hexadecimal string'
        end

        timestamp = data['extracted_at']
        unless timestamp.nil? || timestamp.is_a?(String)
          raise InvalidSnapshot, 'expected extracted_at to be a string or null'
        end

        validate_snapshot_units!(data['units'])
      end

      def validate_snapshot_units!(units)
        return if units.nil?

        raise InvalidSnapshot, 'expected units to be an object or null' unless units.is_a?(Hash)
        return if units.each_value.all?(Hash)

        raise InvalidSnapshot, 'expected every unit record to be an object'
      end

      # @param exclude_sha [String, nil] SHA to leave out of the result
      # @return [Hash, nil]
      def find_latest(exclude_sha: nil)
        snapshots = load_all_summaries
        snapshots.reject! { |s| s[:git_sha] == exclude_sha } if exclude_sha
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

        units.to_h do |key, v|
          identifier = v['identifier'] || key
          [JSON.generate([identifier, v['unit_type']]), {
            identifier: identifier,
            unit_type: v['unit_type'],
            source_hash: v['source_hash'],
            metadata_hash: v['metadata_hash'],
            dependencies_hash: v['dependencies_hash']
          }]
        end
      end
    end
  end
end
