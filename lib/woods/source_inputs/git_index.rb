# frozen_string_literal: true

require 'digest'
require 'openssl'

module Woods
  module SourceInputs
    # Read-only parser for Git's binary dircache (`.git/index` v2/v3) used to
    # skip reading and hashing untouched tracked files during source-input
    # scans (WDS-156).
    #
    # Preserves all of {Scanner}'s security and freshness guarantees:
    # - Only regular-file stage-0 entries without assume-unchanged,
    #   skip-worktree, or intent-to-add flags are eligible.
    # - Every candidate must pass live `lstat` equality (size, mtime, ctime,
    #   dev, ino) AND Git's racy-git guard (`stat.mtime < index_mtime`).
    # - Identities remain keyed with the index's private HMAC-SHA256 key
    #   (`HMAC-SHA256(key, "git-sha1:<blob_oid>")`), and dirty/untracked/racy
    #   files compute the identical Git blob SHA-1 from disk before keying so
    #   `git add` never causes a false identity change.
    # - Verifies the trailing SHA-1 index checksum before trusting any entry.
    class GitIndex
      MAGIC = 'DIRC'
      SUPPORTED_VERSIONS = [2, 3].freeze
      REGULAR_FILE_MODE_MASK = 0o170000
      REGULAR_FILE_MODE = 0o100000
      STAGE_MASK = 0x3000
      ASSUME_VALID_FLAG = 0x8000
      EXTENDED_FLAG = 0x4000
      SKIP_OR_ITA_MASK = 0x6000
      MAX_INDEX_BYTES = 64 * 1024 * 1024
      UNSAFE_GITATTRIBUTES = /(?:^|\s)(?:filter=|working-tree-encoding=|ident(?:\s|$))/
      HMAC_PREFIX = 'git-sha1:'

      Entry = Struct.new(
        :ctime_sec, :ctime_nsec, :mtime_sec, :mtime_nsec, :dev, :ino, :byte_size, :oid,
        keyword_init: true
      )

      # Binary dircache v2/v3 parser separated from runtime stat matching.
      module Parser
        module_function

        def parse(bytes)
          return nil unless valid_checksum?(bytes)

          version, count = bytes.unpack('NN', offset: 4)
          return nil unless SUPPORTED_VERSIONS.include?(version)

          entries = {}
          pos = 12
          limit = bytes.bytesize - 20
          count.times do
            return nil if pos + 62 > limit

            entry, path, pos = parse_one_entry(bytes, pos, version, limit)
            return nil unless pos

            entries[path] = entry if entry && path
          end
          entries
        end

        def valid_checksum?(bytes)
          return false unless bytes.bytesize >= 32 && bytes.byteslice(0, 4) == MAGIC

          Digest::SHA1.digest(bytes.byteslice(0, bytes.bytesize - 20)) == bytes.byteslice(bytes.bytesize - 20, 20)
        end

        def parse_one_entry(bytes, pos, version, limit)
          flags = bytes.unpack1('n', offset: pos + 60)
          header_len, skip = entry_header_len(bytes, pos, flags, version, limit)
          return [nil, nil, nil] unless header_len

          nul = bytes.index("\0".b, pos + header_len)
          return [nil, nil, nil] unless nul && nul < limit

          next_pos = pos + (((nul - pos) + 8) & ~7)
          return [nil, nil, nil] if next_pos > limit

          fields = bytes.unpack('N10', offset: pos)
          return [nil, nil, next_pos] if skip || ineligible_entry?(fields[6], flags)

          [build_entry(fields, bytes, pos), decode_utf8_path(bytes, pos + header_len, nul), next_pos]
        end

        def build_entry(fields, bytes, pos)
          Entry.new(
            ctime_sec: fields[0], ctime_nsec: fields[1],
            mtime_sec: fields[2], mtime_nsec: fields[3],
            dev: fields[4], ino: fields[5], byte_size: fields[9],
            oid: bytes.byteslice(pos + 40, 20).unpack1('H*')
          )
        end

        def entry_header_len(bytes, pos, flags, version, limit)
          return [62, false] unless version >= 3 && flags.anybits?(EXTENDED_FLAG)
          return [nil, true] if pos + 64 > limit

          ext_flags = bytes.unpack1('n', offset: pos + 62)
          [64, ext_flags.anybits?(SKIP_OR_ITA_MASK)]
        end

        def ineligible_entry?(mode, flags)
          (mode & REGULAR_FILE_MODE_MASK) != REGULAR_FILE_MODE ||
            flags.anybits?(STAGE_MASK) ||
            flags.anybits?(ASSUME_VALID_FLAG)
        end

        def decode_utf8_path(bytes, start, nul)
          path = bytes.byteslice(start, nul - start).force_encoding(Encoding::UTF_8)
          path.valid_encoding? ? path : nil
        end
      end

      attr_reader :index_mtime

      # Load `.git/index` for `root` if present, readable, checksum-valid, and
      # free of content-transforming `.gitattributes` filters. Returns nil to
      # fall back to plain raw-byte HMAC scanning.
      #
      # @param root [String] expanded application root
      # @return [GitIndex, nil]
      def self.load(root)
        index_path = eligible_index_path(root)
        return nil unless index_path

        stat = File.stat(index_path)
        return nil unless stat.size.between?(32, MAX_INDEX_BYTES)

        entries = Parser.parse(File.binread(index_path))
        new(entries: entries, index_mtime: stat.mtime) if entries
      rescue StandardError
        nil
      end

      # Compute the keyed identity for a Git blob SHA-1 hex digest.
      #
      # @param key_bytes [String]
      # @param oid_hex [String] 40-char lowercase hex SHA-1
      # @return [String] 64-char hex HMAC-SHA256
      def self.keyed_identity(key_bytes, oid_hex)
        OpenSSL::HMAC.hexdigest('SHA256', key_bytes, "#{HMAC_PREFIX}#{oid_hex}")
      end

      # Compute the Git blob SHA-1 hex digest for in-memory binary `bytes`.
      #
      # @param bytes [String]
      # @return [String]
      def self.blob_oid_for_bytes(bytes)
        sha1 = Digest::SHA1.new
        sha1.update("blob #{bytes.bytesize}\0")
        sha1.update(bytes)
        sha1.hexdigest
      end

      def self.eligible_index_path(root)
        return nil if ENV.fetch('WOODS_GIT_INDEX_SCAN', nil) == '0' || unsafe_gitattributes?(root)

        path = resolve_index_path(root)
        path if path && File.file?(path)
      end
      private_class_method :eligible_index_path

      def self.resolve_index_path(root)
        dot_git = File.join(root, '.git')
        return File.join(dot_git, 'index') if File.directory?(dot_git)
        return nil unless File.file?(dot_git)

        line = File.read(dot_git, 4096, encoding: 'UTF-8').lines.first&.strip
        return nil unless line&.start_with?('gitdir:')

        File.join(File.expand_path(line.delete_prefix('gitdir:').strip, root), 'index')
      end
      private_class_method :resolve_index_path

      def self.unsafe_gitattributes?(root)
        attrs = File.join(root, '.gitattributes')
        return false unless File.file?(attrs)

        File.read(attrs, 131_072, encoding: 'UTF-8').match?(UNSAFE_GITATTRIBUTES)
      rescue StandardError
        true
      end
      private_class_method :unsafe_gitattributes?

      def initialize(entries:, index_mtime:)
        @entries = entries
        @index_mtime = index_mtime
      end

      # @return [Integer]
      def size
        @entries.size
      end

      # Return the Git blob SHA-1 hex OID if `relative`'s live `stat` proves it
      # is an unmodified, non-racy regular file matching `.git/index`.
      #
      # @param relative [String] root-relative path
      # @param stat [File::Stat] live `lstat` of the file
      # @return [String, nil] 40-char hex SHA-1 or nil
      def oid_for(relative, stat)
        entry = @entries[relative]
        return nil unless entry && stat.file? && !stat.symlink?
        return nil unless stat_matches?(entry, stat)
        return nil unless stat.mtime.to_r < @index_mtime.to_r

        entry.oid
      end

      private

      def stat_matches?(entry, stat)
        stat.size == entry.byte_size && stat.size < 0x1_0000_0000 &&
          timestamps_match?(entry, stat) &&
          device_and_inode_match?(entry, stat)
      end

      def timestamps_match?(entry, stat)
        time_matches?(entry.mtime_sec, entry.mtime_nsec, stat.mtime) &&
          time_matches?(entry.ctime_sec, entry.ctime_nsec, stat.ctime)
      end

      def device_and_inode_match?(entry, stat)
        (entry.ino.zero? || (stat.ino & 0xffff_ffff) == entry.ino) &&
          (entry.dev.zero? || (stat.dev & 0xffff_ffff) == entry.dev)
      end

      def time_matches?(sec, nsec, time)
        time.tv_sec == sec && (nsec.zero? || time.tv_nsec == nsec)
      end
    end
  end
end
