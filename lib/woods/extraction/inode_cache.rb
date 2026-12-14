# frozen_string_literal: true

module Woods
  module Extraction
    # Bounded, thread-safe, deep-freezing cache keyed by filesystem inode
    # identity `[dev, ino, size, mtime.to_r]`.
    #
    # Intentionally omits `ctime`: {Woods::PayloadStore#clone} hardlinks every
    # untouched payload file into the next generation, which updates `ctime`
    # without changing file bytes. Because payload files are immutable once
    # written (replacements always rename a fresh inode via {Woods::AtomicFile}),
    # `[dev, ino, size, mtime.to_r]` uniquely identifies unchanged payload bytes
    # across generations within one process.
    class InodeCache
      def initialize(max_entries: 16)
        @max_entries = max_entries
        @entries = {}
        @lock = Mutex.new
      end

      def self.key_for(stat)
        [stat.dev, stat.ino, stat.size, stat.mtime.to_r]
      end

      def self.deep_freeze(value)
        case value
        when Hash
          value.each_value { |item| deep_freeze(item) }
          value.freeze
        when Array
          value.each { |item| deep_freeze(item) }
          value.freeze
        when String
          value.freeze
        else
          value
        end
      end

      def fetch(stat)
        key = self.class.key_for(stat)
        @lock.synchronize { @entries[key] }
      end

      def store(stat, value, freeze: true)
        key = self.class.key_for(stat)
        stored = freeze ? self.class.deep_freeze(value) : value
        @lock.synchronize do
          @entries.clear if @entries.size >= @max_entries && !@entries.key?(key)
          @entries[key] = stored
        end
      end

      def clear
        @lock.synchronize { @entries.clear }
      end
    end
  end
end
