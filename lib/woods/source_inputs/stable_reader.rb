# frozen_string_literal: true

require 'openssl'

module Woods
  module SourceInputs
    # Reads bytes only when their descriptor and captured keyed identity agree.
    # Paths may be captured internal file symlinks, but their resolution must
    # remain stable and inside the real application root throughout the read.
    class StableReader
      DEFAULT_LIMITS = { max_bytes: 8 * 1024 * 1024, max_seconds: 2.0 }.freeze

      class Error < StandardError
        attr_reader :reason

        def initialize(reason)
          @reason = reason
          super
        end
      end

      # @param root [String] application root
      # @param key [PrivateKey] private identity key used by the source snapshot
      def initialize(root:, key:)
        @root = File.expand_path(root.to_s)
        @key = key
        @hmac_lock = Mutex.new
      end

      # Read original bytes without advancing any source-consumption ledger.
      # The time budget is cooperative between bounded regular-file reads.
      #
      # @param path [String] root-relative or absolute application path
      # @param identity [String] HMAC from the session snapshot
      # @param max_bytes [Numeric] maximum bytes retained in memory
      # @param max_seconds [Numeric] maximum elapsed read time
      # @return [Hash] frozen path, binary source bytes and captured HMAC
      # @raise [Error] if containment, stability, identity or bounds cannot be proven
      def read(path, identity:, max_bytes: DEFAULT_LIMITS[:max_bytes], max_seconds: DEFAULT_LIMITS[:max_seconds])
        limits = { max_bytes: max_bytes, max_seconds: max_seconds }
        validate_limits!(limits)
        started = monotonic
        absolute = File.expand_path(path.to_s, @root)
        resolved, resolved_root = resolve(absolute)
        expected = stamp(File.stat(resolved))
        context = { path: absolute, resolved: resolved, resolved_root: resolved_root,
                    expected: expected, limits: limits, started: started }
        source = read_stable(context)
        actual = compute_hmac(source)
        check_time!(started, limits)
        raise Error, 'source_snapshot_mismatch' unless actual == identity

        { 'path' => absolute.delete_prefix("#{@root}/").freeze, 'source' => source.freeze,
          'identity' => identity.dup.freeze }
      rescue SystemCallError, IOError
        raise Error, 'source_file_unreadable'
      end

      private

      def compute_hmac(source)
        @hmac_lock.synchronize do
          digest = (@hmac ||= OpenSSL::HMAC.new(@key.bytes, OpenSSL::Digest.new('SHA256'))).reset
          digest.update(source)
          digest.hexdigest
        end
      end

      def validate_limits!(limits)
        return if limits.values.all? { |value| value.is_a?(Numeric) && value.finite? && value.positive? }

        raise ArgumentError, 'source read limits must be finite and positive'
      end

      def resolve(path)
        raise Error, 'source_outside_root' unless path.start_with?("#{@root}/")

        resolved_root = File.realpath(@root)
        resolved = File.realpath(path)
        raise Error, 'source_outside_root' unless resolved.start_with?("#{resolved_root}/")

        [resolved, resolved_root]
      end

      def read_stable(context)
        flags = File::RDONLY | File::NONBLOCK
        flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
        File.open(context[:resolved], flags) do |file|
          file.binmode
          before = verify_before!(file, context)
          source = read_bytes(file, limits: context[:limits], started: context[:started])
          verify_after!(file, before, context[:path], context[:resolved], context[:resolved_root])
          source
        end
      end

      def verify_before!(file, context)
        opened_stat = file.stat
        before = stamp(opened_stat)
        raise Error, 'nonregular_source' unless opened_stat.file?

        unless before == context[:expected] && stable_path?(context[:path], context[:resolved], context[:resolved_root])
          raise Error, 'source_changed_during_read'
        end
        raise Error, 'source_read_byte_budget' if opened_stat.size > context[:limits][:max_bytes]

        before
      end

      def verify_after!(file, before, path, resolved, resolved_root)
        return if before == stamp(file.stat) && before == stamp(File.stat(resolved)) &&
                  stable_path?(path, resolved, resolved_root)

        raise Error, 'source_changed_during_read'
      end

      def read_bytes(file, limits:, started:)
        source = String.new(encoding: Encoding::BINARY)
        loop do
          check_time!(started, limits)
          chunk = file.read(16_384)
          break unless chunk
          raise Error, 'source_read_byte_budget' if source.bytesize + chunk.bytesize > limits[:max_bytes]

          source << chunk
        end
        check_time!(started, limits)
        source
      end

      def stable_path?(path, resolved, resolved_root)
        File.realpath(@root) == resolved_root && File.realpath(path) == resolved
      end

      def stamp(stat)
        [stat.dev, stat.ino, stat.size, stat.mtime.to_r, stat.ctime.to_r]
      end

      def check_time!(started, limits)
        raise Error, 'source_read_time_budget' if monotonic - started > limits[:max_seconds]
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
